use super::*;
use std::fs::{File, FileTimes};
use std::path::Path;

const NOW: f64 = 1_794_160_000.0;

fn scanner(dir: &Path) -> ZCodeUsageScanner {
    ZCodeUsageScanner::new(dir.join("db.sqlite"), dir.join("leveldb"))
        .with_cache_dir(dir.join("cache"))
}

fn usage(scanner: &ZCodeUsageScanner) -> ZCodeUsageResult {
    scanner
        .usage(Some(NOW), &ModelPricing::default())
        .unwrap()
        .unwrap()
}

fn restore_mtime(path: &Path, previous: &std::fs::Metadata) {
    File::options()
        .write(true)
        .open(path)
        .unwrap()
        .set_times(FileTimes::new().set_modified(previous.modified().unwrap()))
        .unwrap();
    let after = std::fs::metadata(path).unwrap();
    assert_eq!(after.len(), previous.len(), "fixture must preserve length");
    assert_eq!(after.modified().unwrap(), previous.modified().unwrap());
}

fn sqlite_rewrite(restart: bool) {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    crate::sqlite::execute(
        &scanner.sqlite_path,
        "CREATE TABLE model_usage(input_tokens, output_tokens, provider_id, started_at);
         INSERT INTO model_usage VALUES(100,20,'account:zai-start-plan',1794160000000);",
    )
    .unwrap();
    settle();
    let before = std::fs::metadata(&scanner.sqlite_path).unwrap();
    assert_eq!(usage(&scanner).total_tokens, Some(120.0));
    assert!(
        scanner.cache_path().exists(),
        "initial SQLite read must populate disk cache"
    );
    crate::sqlite::execute(
        &scanner.sqlite_path,
        "UPDATE model_usage SET input_tokens=900;",
    )
    .unwrap();
    restore_mtime(&scanner.sqlite_path, &before);
    let scanner = if restart {
        self::scanner(dir.path())
    } else {
        scanner
    };
    let result = usage(&scanner);
    assert_eq!(
        result.total_tokens,
        Some(920.0),
        "restored metadata hid changed ZCode usage"
    );
    assert_eq!(result.log_scan.unwrap().series.daily[0].total_tokens, 920);
}

#[test]
fn sqlite_same_size_rewrite_invalidates_memory_cache() {
    sqlite_rewrite(false);
}

#[test]
fn sqlite_same_size_rewrite_invalidates_disk_cache() {
    sqlite_rewrite(true);
}

fn entitlement(used: u64, remaining: u64) -> String {
    format!(
        "zcode:usage-entitlement:subscription-v2:account:fixture\0{}",
        serde_json::json!({
            "cachedAt":1794160000000u64,
            "snapshot":{"quota":{"level":"Start","limits":[{
                "planId":"zcode-build","period":"one_time","unit":500,
                "usage":used,"remaining":remaining,"nextResetTime":1794186000000u64
            }]}}
        })
    )
}

fn leveldb_rewrite(restart: bool) {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    write_sqlite(&scanner.sqlite_path, "");
    std::fs::create_dir(&scanner.leveldb_dir).unwrap();
    let path = scanner.leveldb_dir.join("001.log");
    std::fs::write(&path, entitlement(100, 400)).unwrap();
    settle();
    let before = std::fs::metadata(&path).unwrap();
    assert_eq!(usage(&scanner).weekend_build.unwrap().used, 100.0);
    assert!(
        scanner.cache_path().exists(),
        "initial entitlement read must populate disk cache"
    );
    std::fs::write(&path, entitlement(200, 300)).unwrap();
    restore_mtime(&path, &before);
    let scanner = if restart {
        self::scanner(dir.path())
    } else {
        scanner
    };
    assert_eq!(
        usage(&scanner).weekend_build.unwrap().used,
        200.0,
        "restored metadata hid changed ZCode entitlement"
    );
}

#[test]
fn leveldb_same_size_rewrite_invalidates_memory_cache() {
    leveldb_rewrite(false);
}

#[test]
fn leveldb_same_size_rewrite_invalidates_disk_cache() {
    leveldb_rewrite(true);
}

fn settle() {
    std::thread::sleep(std::time::Duration::from_millis(2100));
}

fn write_sqlite(path: &Path, plan: &str) {
    crate::sqlite::execute(
        path,
        &format!(
            "CREATE TABLE model_usage(input_tokens, output_tokens, provider_id, started_at);
         INSERT INTO model_usage VALUES(100,20,'{plan}',1794160000000);"
        ),
    )
    .unwrap();
}

fn ready_fixture(dir: &Path) -> ZCodeUsageScanner {
    let scanner = scanner(dir);
    write_sqlite(&scanner.sqlite_path, "");
    std::fs::create_dir(&scanner.leveldb_dir).unwrap();
    std::fs::write(scanner.leveldb_dir.join("001.log"), entitlement(100, 400)).unwrap();
    scanner
}

fn reads(scanner: &ZCodeUsageScanner) -> (usize, usize) {
    scanner.cache.lock().unwrap().reads
}

fn disk_writes(scanner: &ZCodeUsageScanner) -> usize {
    scanner.cache.lock().unwrap().disk_writes
}

#[test]
fn settled_sources_hit_memory_and_restart_caches() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    let first = usage(&scanner);
    assert_eq!(reads(&scanner), (1, 1));
    assert!(scanner.read_disk_cache().is_some(), "must actually persist");
    assert_eq!(usage(&scanner), first);
    assert_eq!(reads(&scanner), (1, 1), "must actually hit memory");
    let restarted = self::scanner(dir.path());
    assert_eq!(usage(&restarted), first);
    assert_eq!(reads(&restarted), (0, 0), "must actually hit disk");
    assert_eq!(usage(&restarted), first);
    assert_eq!(reads(&restarted), (0, 0), "disk hydration must warm memory");
}

#[test]
fn unchanged_scans_do_not_write_and_frequent_changes_coalesce_disk_cache_writes() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    let run = |scanner: &ZCodeUsageScanner, now| {
        scanner
            .usage(Some(now), &ModelPricing::default())
            .unwrap()
            .unwrap()
    };
    let first = run(&scanner, NOW);
    assert_eq!(disk_writes(&scanner), 1);
    assert_eq!(run(&scanner, NOW + 10.0), first);
    assert_eq!(disk_writes(&scanner), 1, "memory hit must not write");
    let restarted = self::scanner(dir.path());
    assert_eq!(run(&restarted, NOW + 10.0), first);
    assert_eq!(disk_writes(&restarted), 0, "disk hydration must not write");

    crate::sqlite::execute(
        &scanner.sqlite_path,
        "UPDATE model_usage SET input_tokens=900;",
    )
    .unwrap();
    settle();
    assert_eq!(run(&scanner, NOW + 20.0).total_tokens, Some(920.0));
    assert_eq!(
        disk_writes(&scanner),
        1,
        "frequent source changes must stay in memory until the interval passes"
    );

    crate::sqlite::execute(
        &scanner.sqlite_path,
        "UPDATE model_usage SET input_tokens=950;",
    )
    .unwrap();
    settle();
    assert_eq!(run(&scanner, NOW + 400.0).total_tokens, Some(970.0));
    assert_eq!(disk_writes(&scanner), 2);
    let restarted = self::scanner(dir.path());
    assert_eq!(run(&restarted, NOW + 400.0).total_tokens, Some(970.0));
    assert_eq!(reads(&restarted), (0, 0), "coalesced cache must hydrate");
}

#[test]
fn recent_sources_require_a_fresh_read_after_settling() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    usage(&scanner);
    usage(&scanner);
    assert_eq!(reads(&scanner), (2, 2));
    assert!(!scanner.cache_path().exists());
    settle();
    usage(&scanner);
    usage(&scanner);
    assert_eq!(reads(&scanner), (3, 3));
    assert!(scanner.cache_path().exists());
}

#[test]
fn changes_during_read_are_never_admitted_to_memory_or_disk() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    scanner
        .usage_with(
            Some(NOW),
            &ModelPricing::default(),
            source::calendar_key,
            || {
                crate::sqlite::execute(
                    &scanner.sqlite_path,
                    "UPDATE model_usage SET input_tokens=900",
                )
                .unwrap();
                std::fs::write(scanner.leveldb_dir.join("001.log"), entitlement(200, 300)).unwrap();
            },
        )
        .unwrap();
    let cache = scanner.cache.lock().unwrap();
    assert!(cache.sqlite_part.is_none());
    assert!(!cache.has_cached_entitlement);
    drop(cache);
    assert!(!scanner.cache_path().exists());
    let next = usage(&scanner);
    assert_eq!(next.total_tokens, Some(920.0));
    assert_eq!(next.weekend_build.unwrap().used, 200.0);
    assert_eq!(reads(&scanner), (2, 2));
}

#[test]
fn disk_hydration_keeps_plan_provenance_when_entitlement_changes() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    assert_eq!(usage(&scanner).plan_name.as_deref(), Some("Start Plan"));
    let restarted = self::scanner(dir.path());
    usage(&restarted);
    assert_eq!(reads(&restarted), (0, 0));
    let value = entitlement(200, 300).replace("Start", "Max");
    std::fs::write(scanner.leveldb_dir.join("001.log"), value).unwrap();
    let result = usage(&restarted);
    assert_eq!(result.plan_name.as_deref(), Some("Max Plan"));
    assert_eq!(reads(&restarted), (0, 1), "SQLite plan must remain absent");
}

fn calendar(zone: &str) -> Option<CalendarKey> {
    Some(CalendarKey {
        zone: zone.into(),
        offset: -7 * 3600,
    })
}

#[test]
fn same_offset_zone_changes_invalidate_memory_and_disk_history() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    let run = |scanner: &ZCodeUsageScanner, zone: &str| {
        scanner
            .usage_with(
                Some(NOW),
                &ModelPricing::default(),
                || calendar(zone),
                || {},
            )
            .unwrap();
    };
    run(&scanner, "America/Phoenix");
    run(&scanner, "America/Phoenix");
    assert_eq!(reads(&scanner), (1, 1));
    let restarted = self::scanner(dir.path());
    run(&restarted, "America/Denver");
    assert_eq!(
        reads(&restarted),
        (1, 1),
        "disk history is from a different zone"
    );
    run(&scanner, "America/Denver");
    assert_eq!(
        reads(&scanner),
        (1, 1),
        "may hydrate the freshly repriced disk history"
    );
    run(&scanner, "America/Phoenix");
    assert_eq!(
        reads(&scanner),
        (2, 1),
        "memory history must invalidate too"
    );
}

#[test]
fn unknown_or_changing_zone_cannot_cache_history() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    scanner
        .usage_with(Some(NOW), &ModelPricing::default(), || None, || {})
        .unwrap();
    assert!(scanner.cache.lock().unwrap().sqlite_part.is_none());
    assert!(!scanner.cache_path().exists());
    let calls = std::cell::Cell::new(0);
    scanner
        .usage_with(
            Some(NOW),
            &ModelPricing::default(),
            || {
                let call = calls.get();
                calls.set(call + 1);
                calendar(if call == 0 {
                    "America/Phoenix"
                } else {
                    "America/Denver"
                })
            },
            || {},
        )
        .unwrap();
    assert!(scanner.cache.lock().unwrap().sqlite_part.is_none());
    assert!(!scanner.cache_path().exists());
}

#[test]
fn partial_inventory_and_unreadable_files_are_retried_after_recovery() {
    use super::super::zcode_leveldb::{scan_leveldb_entitlement_tracked, LevelDBFile};
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    let blocked = scanner.leveldb_dir.join("002.ldb");
    std::fs::create_dir(&blocked).unwrap();
    settle();
    assert_eq!(usage(&scanner).weekend_build.unwrap().used, 100.0);
    assert!(!scanner.cache.lock().unwrap().has_cached_entitlement);
    assert!(!scanner.cache_path().exists());
    let (_, complete) = scan_leveldb_entitlement_tracked(
        &[LevelDBFile {
            path: blocked.clone(),
            size: 0,
            modified_ns: 0,
        }],
        Some(NOW),
    );
    assert!(!complete, "failed content read must be observable");
    std::fs::remove_dir(&blocked).unwrap();
    let newer = entitlement(200, 300).replace("1794160000000", "1794160001000");
    std::fs::write(&blocked, newer).unwrap();
    assert_eq!(usage(&scanner).weekend_build.unwrap().used, 200.0);
    assert_eq!(reads(&scanner), (1, 2));
}

#[test]
fn missing_and_unavailable_sqlite_sources_reach_reader_and_recover() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = scanner(dir.path());
    assert!(scanner
        .usage(Some(NOW), &ModelPricing::default())
        .unwrap()
        .is_none());
    assert!(!scanner.sqlite_path.exists());
    std::fs::create_dir(&scanner.sqlite_path).unwrap();
    assert!(scanner.usage(Some(NOW), &ModelPricing::default()).is_err());
    assert!(!scanner.cache_path().exists());
    std::fs::remove_dir(&scanner.sqlite_path).unwrap();
    write_sqlite(&scanner.sqlite_path, "account:zai-start-plan");
    assert_eq!(usage(&scanner).total_tokens, Some(120.0));
    assert_eq!(reads(&scanner).0, 3);
}

#[test]
fn legacy_schema_and_unreliable_persisted_stamps_require_reads() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    usage(&scanner);
    let original = std::fs::read(scanner.cache_path()).unwrap();
    let mut record: serde_json::Value = serde_json::from_slice(&original).unwrap();
    record["schema"] = 1.into();
    std::fs::write(scanner.cache_path(), serde_json::to_vec(&record).unwrap()).unwrap();
    let restarted = self::scanner(dir.path());
    usage(&restarted);
    assert_eq!(reads(&restarted), (1, 1));
    let mut record: serde_json::Value = serde_json::from_slice(&original).unwrap();
    record["sqliteStamp"][0]
        .as_object_mut()
        .unwrap()
        .remove("revision");
    std::fs::write(scanner.cache_path(), serde_json::to_vec(&record).unwrap()).unwrap();
    let restarted = self::scanner(dir.path());
    usage(&restarted);
    assert_eq!(reads(&restarted), (1, 1));
}

#[test]
fn actual_wal_updates_invalidate_memory_and_disk_without_main_file_changes() {
    for restart in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let scanner = ready_fixture(dir.path());
        let db = rusqlite::Connection::open(&scanner.sqlite_path).unwrap();
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; UPDATE model_usage SET input_tokens=200;").unwrap();
        let wal = dir.path().join("db.sqlite-wal");
        assert!(wal.exists());
        db.execute_batch("PRAGMA wal_checkpoint(RESTART);").unwrap();
        settle();
        assert_eq!(usage(&scanner).total_tokens, Some(220.0));
        assert!(
            scanner.read_disk_cache().is_some(),
            "WAL fixture must actually persist"
        );
        assert_eq!(usage(&scanner).total_tokens, Some(220.0));
        assert_eq!(
            reads(&scanner),
            (1, 1),
            "WAL fixture must actually hit memory"
        );
        let main_before = std::fs::metadata(&scanner.sqlite_path).unwrap();
        let wal_before = std::fs::metadata(&wal).unwrap();
        db.execute_batch("UPDATE model_usage SET input_tokens=900;")
            .unwrap();
        assert_eq!(
            main_before.modified().unwrap(),
            std::fs::metadata(&scanner.sqlite_path)
                .unwrap()
                .modified()
                .unwrap()
        );
        restore_mtime(&wal, &wal_before);
        let next = if restart {
            self::scanner(dir.path())
        } else {
            scanner
        };
        assert_eq!(usage(&next).total_tokens, Some(920.0));
    }
}

#[path = "zcode_cache_lifecycle_tests.rs"]
mod lifecycle_tests;

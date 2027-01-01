use super::*;
use std::fs::{File, FileTimes};
use std::time::Duration;

// Exercise actual cache hits after the shared metadata revision has settled.
fn settle() {
    std::thread::sleep(Duration::from_millis(2100));
}

fn restore_mtime(path: &Path, before: &fs::Metadata) {
    File::options()
        .write(true)
        .open(path)
        .unwrap()
        .set_times(FileTimes::new().set_modified(before.modified().unwrap()))
        .unwrap();
    let after = fs::metadata(path).unwrap();
    assert_eq!(after.len(), before.len());
    assert_eq!(after.modified().unwrap(), before.modified().unwrap());
}

#[test]
fn scans_minimal_history_without_counting_invalid_rows() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let db = Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id);
        INSERT INTO model_usage VALUES
            (1770206400000, 12, 4, 'account:zai:coding-plan'),
            (1770206400000, 'invalid', 5, NULL);",
    )
    .unwrap();
    let (rows, plan, damaged) = scan_history(&path).unwrap();
    assert_eq!(damaged, 1);
    assert_eq!(plan.as_deref(), Some("Coding Plan"));
    assert_eq!(rows[0]["totalTokens"], 16);
    assert!(rows[0]["totalCost"].is_null());
}

#[test]
fn selects_latest_entitlement_across_compacted_records() {
    let dir = tempfile::tempdir().unwrap();
    for (name, revision) in [("001.log", 11), ("002.ldb", 7)] {
        fs::write(dir.path().join(name), format!(
            "binary\0{ENTITLEMENT_KEY}example\0{{\"cachedAt\":{revision},\"snapshot\":{{\"revision\":{revision}}}}}tail"
        )).unwrap();
    }
    assert_eq!(read_entitlements(dir.path()).unwrap()["revision"], 11);
}

fn scan_counts(cache: &Mutex<ScanCache>) -> (u64, u64) {
    let guard = lock(cache);
    (guard.history_scans, guard.entitlement_scans)
}

fn write_leveldb(dir: &Path, name: &str, cached_at: i64, level: &str) {
    fs::write(
        dir.join(name),
        format!(
            "binary\0{ENTITLEMENT_KEY}example\0{{\"cachedAt\":{cached_at},\"snapshot\":{{\"quota\":{{\"level\":\"{level}\",\"limits\":[]}},\"subscription\":{{\"details\":[]}}}}}}tail"
        ),
    )
    .unwrap();
}

fn write_history_db(path: &Path) {
    let db = Connection::open(path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id, model_id);
         INSERT INTO model_usage VALUES (1770206400000, 12, 4, 'account:zai:coding-plan', 'glm-5');",
    )
    .unwrap();
}

#[test]
fn changing_zones_with_the_same_current_offset_invalidates_history() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    write_history_db(&db_path);
    settle();
    assert!(source_signature(&db_path).is_reusable());
    let cache = Mutex::new(ScanCache::default());
    for zone in ["America/Phoenix", "America/Denver", "America/Denver"] {
        history_through_cache(&db_path, 7, Some(zone.into()), -7 * 3600, &cache);
    }
    assert_eq!(scan_counts(&cache), (2, 0));
}

#[test]
fn repeated_scan_with_unchanged_sources_does_not_rescan() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    write_history_db(&db_path);
    let leveldb = dir.path().join("leveldb");
    fs::create_dir(&leveldb).unwrap();
    write_leveldb(&leveldb, "001.log", 11, "pro");
    settle();
    assert!(source_signature(&db_path).is_reusable());
    assert!(leveldb_signature(&leveldb).unwrap().is_reusable());
    let cache = Mutex::new(ScanCache::default());

    let first = scan_with(&db_path, &leveldb, 7, &cache);
    let second = scan_with(&db_path, &leveldb, 7, &cache);

    assert_eq!(first, second);
    assert_eq!(first["daily"][0]["totalTokens"], 16);
    assert_eq!(first["plan"], "Coding Plan");
    assert_eq!(first["entitlement"]["quota"]["level"], "pro");
    // One real SQL group-by and one LevelDB read served both probes.
    assert_eq!(scan_counts(&cache), (1, 1));
}

#[test]
fn sqlite_insert_and_leveldb_addition_invalidate_cache() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    write_history_db(&db_path);
    let leveldb = dir.path().join("leveldb");
    fs::create_dir(&leveldb).unwrap();
    write_leveldb(&leveldb, "001.log", 11, "pro");
    settle();
    assert!(source_signature(&db_path).is_reusable());
    assert!(leveldb_signature(&leveldb).unwrap().is_reusable());
    let cache = Mutex::new(ScanCache::default());
    let first = scan_with(&db_path, &leveldb, 7, &cache);
    assert_eq!(first["daily"][0]["totalTokens"], 16);
    assert_eq!(scan_counts(&cache), (1, 1));

    // Real invalidation: a new usage row changes the database stamp.
    {
        let db = Connection::open(&db_path).unwrap();
        db.execute(
            "INSERT INTO model_usage VALUES (1770206400000, 3, 1, NULL, 'glm-5')",
            [],
        )
        .unwrap();
    }
    // A newly added LevelDB file changes the entitlement stamp.
    write_leveldb(&leveldb, "002.ldb", 12, "max");
    settle();

    let after = scan_with(&db_path, &leveldb, 7, &cache);
    assert_eq!(after["daily"][0]["totalTokens"], 20);
    assert_eq!(after["entitlement"]["quota"]["level"], "max");
    assert_eq!(scan_counts(&cache), (2, 2));

    // The refreshed results are cached again for unchanged sources.
    let again = scan_with(&db_path, &leveldb, 7, &cache);
    assert_eq!(again, after);
    assert_eq!(scan_counts(&cache), (2, 2));
}

#[test]
fn pricing_revision_change_rescans_history_only() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    write_history_db(&db_path);
    let leveldb = dir.path().join("leveldb");
    fs::create_dir(&leveldb).unwrap();
    write_leveldb(&leveldb, "001.log", 11, "pro");
    settle();
    assert!(source_signature(&db_path).is_reusable());
    assert!(leveldb_signature(&leveldb).unwrap().is_reusable());
    let cache = Mutex::new(ScanCache::default());

    scan_with(&db_path, &leveldb, 7, &cache);
    scan_with(&db_path, &leveldb, 7, &cache);
    assert_eq!(scan_counts(&cache), (1, 1));

    scan_with(&db_path, &leveldb, 8, &cache);
    // Pricing feeds only the history costs; the entitlement stays cached.
    assert_eq!(scan_counts(&cache), (2, 1));
}

#[test]
fn sqlite_read_errors_are_not_cached() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    {
        // A valid SQLite file without the model_usage table fails the scan.
        let db = Connection::open(&db_path).unwrap();
        db.execute_batch("CREATE TABLE other(x);").unwrap();
    }
    let leveldb = dir.path().join("missing-leveldb");
    let cache = Mutex::new(ScanCache::default());

    let first = scan_with(&db_path, &leveldb, 7, &cache);
    let second = scan_with(&db_path, &leveldb, 7, &cache);

    assert!(first["daily"].as_array().unwrap().is_empty());
    assert_eq!(first, second);
    // History failures retry; a genuinely missing entitlement directory may cache absence.
    assert_eq!(scan_counts(&cache), (2, 1));
}

#[test]
fn sqlite_stamp_changes_when_wal_file_appears() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    {
        let db = Connection::open(&db_path).unwrap();
        db.execute_batch("CREATE TABLE t(x);").unwrap();
    }
    let before = source_signature(&db_path);
    assert!(before.0[1].is_none());

    fs::write(dir.path().join("db.sqlite-wal"), b"wal").unwrap();

    let after = source_signature(&db_path);
    assert!(after.0[1].is_some());
    assert_ne!(before, after);
}

#[test]
fn malformed_timestamps_are_damaged_not_misdated_to_the_epoch() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let db = Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 12, 4, 'account:zai:coding-plan', 'glm-5'),
             ('not-a-time', 10, 5, NULL, 'glm-5'),
             (NULL, 7, 3, NULL, 'glm-5'),
             (-1500, 1, 1, NULL, 'glm-5'),
             (9223372036854775807, 2, 2, NULL, 'glm-5');",
    )
    .unwrap();
    let (rows, plan, damaged) = scan_history(&path).unwrap();
    assert_eq!(damaged, 4);
    assert_eq!(plan.as_deref(), Some("Coding Plan"));
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["totalTokens"], 16);
}

#[test]
fn non_text_model_and_non_integer_cache_values_do_not_empty_history() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let db = Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 100, 20, 30, 0, 'glm-5'),
             (1770206400000, 10, 5, 1.5, 0, 42),
             (1770206400000, 3, 2, 0, 0, x'00ff'),
             (1770206400000, 1, 1, 'abc', 0, 'glm-5');",
    )
    .unwrap();
    let (rows, _plan, damaged) = scan_history(&path).unwrap();
    assert_eq!(damaged, 0);
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["totalTokens"], 142);
    // The non-text model rows have no readable price, so the day cost stays unknown.
    assert!(rows[0]["totalCost"].is_null());
}

#[test]
fn overflowing_token_sums_saturate_instead_of_emptying_history() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let db = Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 9223372036854775807, 0, 'glm-5'),
             (1770206400000, 9223372036854775807, 0, 'glm-5');",
    )
    .unwrap();
    let (rows, _plan, _damaged) = scan_history(&path).unwrap();
    assert_eq!(rows[0]["totalTokens"], i64::MAX);
    assert!(rows[0]["totalCost"].is_null());
}

#[test]
fn same_size_preserved_mtime_edits_invalidate_real_cached_sources() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    write_history_db(&db_path);
    let leveldb = dir.path().join("leveldb");
    fs::create_dir(&leveldb).unwrap();
    write_leveldb(&leveldb, "001.log", 11, "pro");
    settle();
    let cache = Mutex::new(ScanCache::default());
    assert_eq!(
        scan_with(&db_path, &leveldb, 7, &cache)["daily"][0]["totalTokens"],
        16
    );
    scan_with(&db_path, &leveldb, 7, &cache);
    assert_eq!(
        scan_counts(&cache),
        (1, 1),
        "the regression starts with both caches populated"
    );

    let db_before = fs::metadata(&db_path).unwrap();
    Connection::open(&db_path)
        .unwrap()
        .execute("UPDATE model_usage SET input_tokens=92", [])
        .unwrap();
    restore_mtime(&db_path, &db_before);
    let log_path = leveldb.join("001.log");
    let log_before = fs::metadata(&log_path).unwrap();
    write_leveldb(&leveldb, "001.log", 12, "max");
    restore_mtime(&log_path, &log_before);

    let after = scan_with(&db_path, &leveldb, 7, &cache);
    assert_eq!(after["daily"][0]["totalTokens"], 96);
    assert_eq!(after["entitlement"]["quota"]["level"], "max");
    assert_eq!(scan_counts(&cache), (2, 2));
}

#[test]
fn preserved_mtime_real_wal_edit_invalidates_cached_history() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    write_history_db(&db_path);
    let writer = Connection::open(&db_path).unwrap();
    writer.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; UPDATE model_usage SET input_tokens=22;").unwrap();
    let wal_path = dir.path().join("db.sqlite-wal");
    assert!(wal_path.exists());
    writer
        .execute_batch("PRAGMA wal_checkpoint(RESTART);")
        .unwrap();
    settle();
    let cache = Mutex::new(ScanCache::default());
    let scan = || history_through_cache(&db_path, 7, Some("UTC".into()), 0, &cache);
    assert_eq!(scan().0[0]["totalTokens"], 26);
    scan();
    assert_eq!(scan_counts(&cache), (1, 0));
    // Restart the WAL at the same length: its first frame is replaced in place.
    let main_before = source_signature(&db_path).0[0];
    let before = fs::metadata(&wal_path).unwrap();
    writer
        .execute_batch("UPDATE model_usage SET input_tokens=92;")
        .unwrap();
    restore_mtime(&wal_path, &before);
    assert_eq!(
        source_signature(&db_path).0[0],
        main_before,
        "only WAL changes invalidate this cached read"
    );
    assert_eq!(scan().0[0]["totalTokens"], 96);
    assert_eq!(scan_counts(&cache), (2, 0));
}

#[test]
fn journal_appearance_rewrite_and_removal_invalidate_cached_history() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    write_history_db(&db_path);
    settle();
    let cache = Mutex::new(ScanCache::default());
    let scan = || history_through_cache(&db_path, 7, Some("UTC".into()), 0, &cache);
    scan();
    scan();
    assert_eq!(scan_counts(&cache), (1, 0));
    // A non-hot journal is safe for the read-only reader but still changes source identity.
    let journal = dir.path().join("db.sqlite-journal");
    fs::write(&journal, [0; 512]).unwrap();
    settle();
    scan();
    scan();
    assert_eq!(scan_counts(&cache), (2, 0));
    let before = fs::metadata(&journal).unwrap();
    fs::write(&journal, [1; 512]).unwrap();
    restore_mtime(&journal, &before);
    scan();
    assert_eq!(scan_counts(&cache), (3, 0));
    fs::remove_file(&journal).unwrap();
    scan();
    assert_eq!(scan_counts(&cache), (4, 0));
}

#[test]
fn partial_entitlement_reads_retry_then_cache_recovered_inventory() {
    let dir = tempfile::tempdir().unwrap();
    write_leveldb(dir.path(), "001.log", 11, "pro");
    let bad = dir.path().join("002.ldb");
    fs::create_dir(&bad).unwrap();
    let cache = Mutex::new(ScanCache::default());
    for _ in 0..2 {
        assert_eq!(
            entitlement_through_cache(dir.path(), &cache).unwrap()["quota"]["level"],
            "pro"
        );
    }
    assert_eq!(scan_counts(&cache), (0, 2));
    assert!(lock(&cache).entitlement.is_none());
    fs::remove_dir(&bad).unwrap();
    write_leveldb(dir.path(), "002.ldb", 12, "max");
    settle();
    for _ in 0..2 {
        assert_eq!(
            entitlement_through_cache(dir.path(), &cache).unwrap()["quota"]["level"],
            "max"
        );
    }
    assert_eq!(scan_counts(&cache), (0, 3));
}

#[test]
fn unavailable_directory_does_not_cache_absence() {
    let dir = tempfile::tempdir().unwrap();
    let leveldb = dir.path().join("leveldb");
    fs::write(&leveldb, "a file is not a directory").unwrap();
    let cache = Mutex::new(ScanCache::default());
    assert!(entitlement_through_cache(&leveldb, &cache).is_none());
    assert!(entitlement_through_cache(&leveldb, &cache).is_none());
    assert_eq!(scan_counts(&cache), (0, 2));
    assert!(lock(&cache).entitlement.is_none());
    fs::remove_file(&leveldb).unwrap();
    fs::create_dir(&leveldb).unwrap();
    write_leveldb(&leveldb, "001.log", 11, "pro");
    assert_eq!(
        entitlement_through_cache(&leveldb, &cache).unwrap()["quota"]["level"],
        "pro"
    );
}

#[test]
fn missing_and_unavailable_history_retry_then_recover() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let cache = Mutex::new(ScanCache::default());
    let scan = || history_through_cache(&path, 7, Some("UTC".into()), 0, &cache);
    assert!(scan().0.is_empty());
    assert!(lock(&cache).history.is_none());
    fs::create_dir(&path).unwrap();
    assert!(scan().0.is_empty());
    assert!(scan().0.is_empty());
    assert!(lock(&cache).history.is_none());
    assert_eq!(scan_counts(&cache), (3, 0));
    fs::remove_dir(&path).unwrap();
    write_history_db(&path);
    settle();
    assert_eq!(scan().0[0]["totalTokens"], 16);
    assert_eq!(scan().0[0]["totalTokens"], 16);
    assert_eq!(scan_counts(&cache), (4, 0));
}

#[test]
fn captured_empty_inventory_cannot_read_a_transient_entitlement() {
    let dir = tempfile::tempdir().unwrap();
    let captured = leveldb_signature(dir.path()).unwrap();
    assert!(captured.is_reusable());
    write_leveldb(dir.path(), "001.log", 11, "pro");
    // A fresh enumeration sees the grant, but a scan of the captured empty
    // inventory cannot admit that grant if the file disappears before revalidation.
    assert_eq!(
        read_entitlements(dir.path()).unwrap()["quota"]["level"],
        "pro"
    );
    let (snapshot, complete) = read_entitlement_paths(captured.paths());
    fs::remove_file(dir.path().join("001.log")).unwrap();
    assert_eq!(leveldb_signature(dir.path()).unwrap(), captured);
    assert!(complete);
    assert!(snapshot.is_none());
}

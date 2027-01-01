use super::*;

#[test]
fn promotions_activate_and_expire_through_memory_and_restart_hits() {
    for restart in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let scanner = ready_fixture(dir.path());
        let grant = "zcode:usage-entitlement:subscription-v2:account:fixture\0".to_owned()
            + &serde_json::json!({"cachedAt":1794160000000u64,"snapshot":{
                "quota":{"level":"Start","limits":[{
                    "planId":"zcode-build","period":"one_time","unit":500,"usage":0,"remaining":500
                }]},
                "subscription":{"details":[{"productId":"zcode-build","billingCycle":"one_time",
                    "expireTime":"2026-11-10T01:00:00.000Z",
                    "entitlements":[{"effectiveTime":"2026-11-09T15:00:00.000Z"}]}]}
            }})
            .to_string();
        std::fs::write(scanner.leveldb_dir.join("001.log"), grant).unwrap();
        settle();
        let run = |scanner: &ZCodeUsageScanner, now| {
            scanner
                .usage(Some(now), &ModelPricing::default())
                .unwrap()
                .unwrap()
        };
        let first = run(&scanner, NOW);
        let allowance = first.weekend_build.unwrap();
        let starts = allowance.effective_at.expect("scheduled allowance");
        let ends = allowance.expires_at.expect("scheduled expiry");
        assert!(starts > NOW && ends > starts);
        run(&scanner, NOW);
        assert_eq!(reads(&scanner), (1, 1));
        let scanner = if restart {
            self::scanner(dir.path())
        } else {
            scanner
        };
        run(&scanner, starts);
        assert_eq!(
            reads(&scanner).1,
            if restart { 1 } else { 2 },
            "activation must reselect allowance"
        );
        let before_expiry = reads(&scanner).1;
        let expired = run(&scanner, ends);
        assert!(expired.weekend_build.is_none());
        assert_eq!(
            reads(&scanner).1,
            before_expiry + 1,
            "expiry must reselect allowance"
        );
    }
}

#[test]
fn drained_live_grant_still_hits_memory_and_disk() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    std::fs::write(scanner.leveldb_dir.join("001.log"), entitlement(500, 0)).unwrap();
    settle();
    let grant = usage(&scanner).weekend_build.unwrap();
    assert_eq!(grant.remaining, 0.0);
    assert!(grant.expires_at.unwrap() > NOW);
    usage(&scanner);
    assert_eq!(reads(&scanner), (1, 1));
    let restarted = self::scanner(dir.path());
    assert_eq!(usage(&restarted).weekend_build.unwrap(), grant);
    assert_eq!(reads(&restarted), (0, 0));
}

#[test]
fn sqlite_replacement_and_real_rollback_journal_invalidate_cache() {
    let dir = tempfile::tempdir().unwrap();
    let scanner = ready_fixture(dir.path());
    settle();
    usage(&scanner);
    let replacement = dir.path().join("replacement.sqlite");
    write_sqlite(&replacement, "account:zai-coding-plan");
    crate::sqlite::execute(&replacement, "UPDATE model_usage SET input_tokens=900").unwrap();
    let metadata = std::fs::metadata(&scanner.sqlite_path).unwrap();
    restore_mtime(&replacement, &metadata);
    std::fs::remove_file(&scanner.sqlite_path).unwrap();
    std::fs::rename(replacement, &scanner.sqlite_path).unwrap();
    assert_eq!(usage(&scanner).total_tokens, Some(920.0));
    settle();
    usage(&scanner);
    let prior_reads = reads(&scanner).0;
    let db = rusqlite::Connection::open(&scanner.sqlite_path).unwrap();
    db.execute_batch("BEGIN IMMEDIATE; UPDATE model_usage SET input_tokens=100;")
        .unwrap();
    let journal = dir.path().join("db.sqlite-journal");
    assert!(journal.exists(), "must exercise real rollback journal");
    // A reader sees the prior committed value while the writer holds its transaction.
    assert_eq!(usage(&scanner).total_tokens, Some(920.0));
    assert_eq!(reads(&scanner).0, prior_reads + 1);
    assert!(scanner.cache.lock().unwrap().sqlite_part.is_none());
    db.execute_batch("COMMIT;").unwrap();
    assert!(!journal.exists());
    assert_eq!(usage(&scanner).total_tokens, Some(120.0));
    assert_eq!(reads(&scanner).0, prior_reads + 2);
}

#[test]
fn equal_aggregate_leveldb_replacement_and_removal_invalidate_both_caches() {
    for restart in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let scanner = ready_fixture(dir.path());
        settle();
        usage(&scanner);
        let old = scanner.leveldb_dir.join("001.log");
        let new = scanner.leveldb_dir.join("002.ldb");
        let metadata = std::fs::metadata(&old).unwrap();
        std::fs::write(&new, entitlement(200, 300)).unwrap();
        restore_mtime(&new, &metadata);
        std::fs::remove_file(old).unwrap();
        let scanner = if restart {
            self::scanner(dir.path())
        } else {
            scanner
        };
        assert_eq!(usage(&scanner).weekend_build.unwrap().used, 200.0);
        std::fs::remove_file(new).unwrap();
        assert!(usage(&scanner).weekend_build.is_none());
    }
}

#[test]
fn captured_empty_inventory_never_reads_transient_files() {
    let dir = tempfile::tempdir().unwrap();
    let captured = source::leveldb_signature(dir.path()).unwrap();
    std::fs::write(dir.path().join("transient.log"), entitlement(100, 400)).unwrap();
    let (files, complete) = source::load_leveldb_files(dir.path(), Some(&captured));
    assert!(complete && files.is_empty());
    std::fs::remove_file(dir.path().join("transient.log")).unwrap();
    assert_eq!(source::leveldb_signature(dir.path()), Some(captured));
}

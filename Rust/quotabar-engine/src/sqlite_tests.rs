use super::*;

#[test]
fn cancellation_interrupts_an_active_sqlite_statement() {
    use rusqlite::functions::FunctionFlags;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;
    use std::sync::Arc;

    let conn = Connection::open_in_memory().unwrap();
    let cancel = CancelToken::new();
    bound_query(&conn, deadline_in(QUERY_TIMEOUT), Some(&cancel)).unwrap();
    let (started, ready) = mpsc::sync_channel(0);
    let (stopped, acknowledged) = mpsc::sync_channel(0);
    let steps = Arc::new(AtomicUsize::new(0));
    let observed = steps.clone();
    conn.create_scalar_function("scan_step", 1, FunctionFlags::SQLITE_UTF8, move |_| {
        if observed.fetch_add(1, Ordering::Relaxed) == 0 {
            started.send(()).unwrap();
            acknowledged.recv_timeout(Duration::from_secs(10)).unwrap();
        }
        Ok(1_i64)
    })
    .unwrap();
    let caller = std::thread::spawn(move || {
        ready.recv_timeout(Duration::from_secs(10)).unwrap();
        cancel.cancel();
        stopped.send(()).unwrap();
    });
    let result = conn.query_row(
        "WITH RECURSIVE rows(n) AS (SELECT scan_step(1) UNION ALL SELECT n+scan_step(n) FROM rows WHERE n<1000000000) SELECT sum(n) FROM rows",
        [],
        |row| row.get::<_, i64>(0),
    );
    caller.join().unwrap();
    assert_eq!(
        result.unwrap_err().sqlite_error_code(),
        Some(ErrorCode::OperationInterrupted)
    );
    assert!(
        steps.load(Ordering::Relaxed) < 1_000,
        "cancellation must stop the scan, not its later timeout"
    );
}

#[test]
fn cancellable_text_queries_keep_success_and_reject_expired_requests() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("usage.db");
    Connection::open(&db)
        .unwrap()
        .execute_batch("CREATE TABLE usage(tokens); INSERT INTO usage VALUES (42);")
        .unwrap();
    assert_eq!(
        query_text_cancellable(&db, "SELECT tokens FROM usage", false, &CancelToken::new())
            .unwrap()
            .as_deref(),
        Some("42")
    );
    let expired = CancelToken::with_deadline(Instant::now());
    assert!(query_text_cancellable(&db, "SELECT tokens FROM usage", false, &expired).is_err());
    let cancel = CancelToken::with_deadline(Instant::now() + Duration::from_millis(25));
    let result = query_text_cancellable(
        &db,
        "WITH RECURSIVE rows(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM rows WHERE n<1000000000) SELECT sum(n) FROM rows",
        false,
        &cancel,
    );
    assert!(result.is_err());
    assert!(cancel.is_stopped());
}

#[test]
fn immutable_uri_encodes_a_unc_source_without_an_authority() {
    let source = reqwest::Url::parse("file://server/share/db%20%23%3F.sqlite").unwrap();
    assert_eq!(
        immutable_sqlite_uri(source),
        "file:////server/share/db%20%23%3F.sqlite?immutable=1"
    );
}

#[test]
fn missing_database_is_absent_not_an_error() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("missing.db");
    assert!(query_value(&path, "SELECT 1").unwrap().is_none());
    assert_eq!(
        source_signature(&path),
        SourceSignature(vec![None, None, None])
    );
}

#[test]
fn reads_values_and_tracks_revisions() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("state.vscdb");
    {
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(
            "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);
                 INSERT INTO ItemTable VALUES ('k', '{\"apiKey\":\"abc\"}');",
        )
        .unwrap();
    }
    let before = source_signature(&path);
    let value = query_value(&path, "SELECT value FROM ItemTable WHERE key = 'k'").unwrap();
    assert_eq!(value.as_deref(), Some("{\"apiKey\":\"abc\"}"));
    assert!(
        query_value(&path, "SELECT value FROM ItemTable WHERE key = 'nope'")
            .unwrap()
            .is_none()
    );
    assert!(query_value(&path, "SELECT value FROM Missing").is_err());
    assert!(
        query_value_tolerating_missing_table(&path, "SELECT value FROM Missing")
            .unwrap()
            .is_none()
    );
    std::thread::sleep(Duration::from_millis(5));
    Connection::open(&path)
        .unwrap()
        .execute("INSERT INTO ItemTable VALUES ('x', 'y')", [])
        .unwrap();
    assert_ne!(before, source_signature(&path));
}

#[test]
fn a_pause_between_rows_does_not_use_up_the_query_limit() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("paused.sqlite");
    Connection::open(&path)
        .unwrap()
        .execute_batch("CREATE TABLE t (v INTEGER);")
        .unwrap();
    let limit = Duration::from_secs(1);
    let rows_after_a_pause = |pause: fn(Duration)| -> rusqlite::Result<()> {
        let conn = open_read_only_within(&path, limit).unwrap().unwrap();
        let mut statement = conn
                .prepare("WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM n LIMIT 5000) SELECT v FROM n")
                .unwrap();
        let mut rows = statement.query([]).unwrap();
        rows.next().unwrap();
        pause(limit + Duration::from_millis(100));
        while rows.next()?.is_some() {}
        Ok(())
    };
    assert!(rows_after_a_pause(crate::cpu_budget::pause_for_test).is_ok());
    // Time the scan spent on anything else still counts.
    assert!(rows_after_a_pause(std::thread::sleep).is_err());
}

#[test]
fn a_caller_budget_bounds_long_queries_and_is_clamped() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("big.sqlite");
    Connection::open(&path)
        .unwrap()
        .execute_batch("CREATE TABLE t (v INTEGER);")
        .unwrap();
    // A zero budget clamps to the floor instead of failing every query outright.
    assert_eq!(
        query_text_within(&path, "SELECT 42", false, Duration::ZERO)
            .unwrap()
            .as_deref(),
        Some("42")
    );
    // A runaway query stops at its budget rather than running unbounded.
    let started = Instant::now();
    let runaway =
        "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT count(*) FROM n";
    assert!(query_text_within(&path, runaway, false, Duration::from_millis(300)).is_err());
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "budget ignored: {:?}",
        started.elapsed()
    );
}

#[test]
fn reads_current_wal_rows_from_a_path_with_spaces() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("database with spaces.sqlite");
    let writer = Connection::open(&path).unwrap();
    writer
        .execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA wal_autocheckpoint = 0;
             CREATE TABLE usage (name TEXT);
             INSERT INTO usage VALUES ('in the WAL');",
        )
        .unwrap();
    assert_eq!(
        query_text(&path, "SELECT name FROM usage", false)
            .unwrap()
            .as_deref(),
        Some("in the WAL")
    );
}

#[test]
fn recovers_sidecarless_wal_database_without_touching_source_directory() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("sidecarless #1%.db");
    {
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
                 CREATE TABLE items (name TEXT);
                 INSERT INTO items VALUES ('ok');
                 PRAGMA wal_checkpoint(TRUNCATE);",
        )
        .unwrap();
    }
    // Simulate an unlinked -wal/-shm pair on a WAL-mode database.
    let _ = std::fs::remove_file(with_suffix(&path, "-wal"));
    let _ = std::fs::remove_file(with_suffix(&path, "-shm"));
    assert!(!with_suffix(&path, "-wal").exists());

    assert_eq!(
        query_text(&path, "SELECT name FROM items", false)
            .unwrap()
            .as_deref(),
        Some("ok")
    );
    assert!(!with_suffix(&path, "-wal").exists());
    assert!(!with_suffix(&path, "-shm").exists());

    let count: i64 = with_recovered_sidecarless_database(&path, |conn| {
        Ok(conn.query_row("SELECT count(*) FROM items", [], |r| r.get(0))?)
    })
    .unwrap();
    assert_eq!(count, 1);
    assert!(
        !with_suffix(&path, "-wal").exists(),
        "recovery must never create sidecars"
    );
    assert!(
        !with_suffix(&path, "-shm").exists(),
        "recovery must never create sidecars"
    );
}

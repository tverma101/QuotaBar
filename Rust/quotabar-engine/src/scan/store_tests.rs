use super::*;
use crate::scan::store_maintenance::{
    JOURNAL_SIZE_LIMIT_BYTES, RETENTION_SECONDS, WAL_AUTOCHECKPOINT_PAGES,
};

fn row(path: &str, size: u64) -> StoredFile {
    StoredFile {
        path: path.into(),
        revision: Revision {
            size,
            mtime_ns: 7,
            ctime_ns: 8,
            dev: u64::MAX,
            ino: 3,
        },
        committed_end: size,
        fragment_len: 0,
        anchor: Some([9; 16]),
        state: vec![],
        items: vec![1, 2, 3],
        fragment_items: vec![0],
    }
}

fn count_files(path: &Path, partition: &str) -> i64 {
    Connection::open(path)
        .unwrap()
        .query_row(
            "SELECT COUNT(*) FROM scan_files WHERE partition = ?1",
            params![partition],
            |row| row.get(0),
        )
        .unwrap()
}

#[test]
fn partitions_layouts_and_removals() {
    let dir = tempfile::tempdir().unwrap();
    let store = ScanStore::at(dir.path().join("nested/scan.sqlite3"));
    store.commit("claude:a", 1, &[row("/x", 10), row("/y", 20)], &[]);
    store.commit("claude:b", 1, &[row("/x", 30)], &[]);
    let a = store.load_partition("claude:a", 1);
    assert_eq!(a.len(), 2);
    assert_eq!(a.iter().find(|f| f.path == "/x").unwrap(), &row("/x", 10));
    assert!(store.load_partition("claude:a", 2).is_empty());

    let mut visited = Vec::new();
    store.for_each_file("claude:a", 1, |file| visited.push(file.path));
    assert_eq!(visited.len(), 2);

    store.commit("claude:a", 1, &[], &["/y".to_string()]);
    assert_eq!(store.load_partition("claude:a", 1).len(), 1);
    // A new layout replaces the old rows wholesale.
    store.commit("claude:a", 2, &[row("/z", 1)], &[]);
    assert!(store.load_partition("claude:a", 1).is_empty());
    assert_eq!(store.load_partition("claude:b", 1).len(), 1);

    store.store_result("k", b"fp1", b"value");
    assert_eq!(
        store.load_result("k", b"fp1").as_deref(),
        Some(&b"value"[..])
    );
    assert_eq!(store.load_result("k", b"fp2"), None);
}

/// Rows written on this connection so far.
fn writes(store: &ScanStore) -> u64 {
    store
        .with("changes", |conn| {
            conn.query_row("SELECT total_changes()", [], |row| row.get::<_, i64>(0))
        })
        .unwrap() as u64
}

#[test]
fn using_an_unchanged_cache_writes_one_small_stamp_a_day() {
    let dir = tempfile::tempdir().unwrap();
    let store = ScanStore::at(dir.path().join("scan.sqlite3"));
    let yesterday = unix_now() - 2 * 86_400;
    let rows: Vec<StoredFile> = (0..20).map(|i| row(&format!("/{i}"), 1)).collect();
    store.commit_at("p", 1, &rows, &[], yesterday);
    store.store_result_at("k", b"fp", b"value", yesterday);
    let use_everything = || {
        store.load_partition("p", 1);
        store.load_partition_revisions("p", 1);
        store.commit("p", 1, &[], &[]);
        store.load_result("k", b"fp");
        store.store_result("k", b"fp", b"value");
    };

    let before = writes(&store);
    use_everything();
    // One stamp for the partition and one for the result, however many rows they hold.
    assert_eq!(writes(&store) - before, 2);
    use_everything();
    assert_eq!(writes(&store) - before, 2);
}

#[test]
fn a_deleted_cache_directory_is_recreated() {
    let dir = tempfile::tempdir().unwrap();
    let store = ScanStore::at(dir.path().join("cache/scan.sqlite3"));
    store.commit("p", 1, &[row("/x", 1)], &[]);
    // Windows cannot remove an open SQLite database. Release its handle before the external
    // cleanup; Unix additionally exercises recovery from a directory unlinked while still open.
    #[cfg(windows)]
    {
        *store.conn.lock().unwrap() = None;
    }
    std::fs::remove_dir_all(dir.path().join("cache")).unwrap();
    store.commit("p", 1, &[row("/x", 2)], &[]);
    // The open handle may still point at the unlinked file; a fresh store must see a usable DB.
    let fresh = ScanStore::at(dir.path().join("cache/scan.sqlite3"));
    fresh.commit("p", 1, &[row("/y", 3)], &[]);
    assert!(fresh.load_partition("p", 1).iter().any(|f| f.path == "/y"));
}

#[test]
fn wal_growth_is_bounded_by_pragmas() {
    let dir = tempfile::tempdir().unwrap();
    let store = ScanStore::at(dir.path().join("scan.sqlite3"));
    store.commit("p", 1, &[row("/x", 1)], &[]);
    let mode: String = store
        .with("journal mode", |conn| {
            conn.query_row("PRAGMA journal_mode", [], |row| row.get(0))
        })
        .unwrap();
    assert_eq!(mode.to_ascii_lowercase(), "wal");
    let limit: i64 = store
        .with("size limit", |conn| {
            conn.query_row("PRAGMA journal_size_limit", [], |row| row.get(0))
        })
        .unwrap();
    assert_eq!(limit, JOURNAL_SIZE_LIMIT_BYTES);
    let auto: i64 = store
        .with("autocheckpoint", |conn| {
            conn.query_row("PRAGMA wal_autocheckpoint", [], |row| row.get(0))
        })
        .unwrap();
    assert_eq!(auto, WAL_AUTOCHECKPOINT_PAGES);
}

#[test]
fn maintenance_prunes_rows_unused_past_retention() {
    let dir = tempfile::tempdir().unwrap();
    let store = ScanStore::at(dir.path().join("scan.sqlite3"));
    let now: i64 = 2_000_000_000;
    let old = now - RETENTION_SECONDS - 10;
    let recent = now - RETENTION_SECONDS + 10;
    store.commit_at("stale", 1, &[row("/stale", 1)], &[], old);
    store.commit_at("recent", 1, &[row("/recent", 1)], &[], recent);
    store.store_result_at("stale-key", b"fp", b"stale", old);
    store.store_result_at("recent-key", b"fp", b"recent", recent);

    store.maintain_at(now);

    assert!(store.load_partition("stale", 1).is_empty());
    assert_eq!(store.load_partition("recent", 1).len(), 1);
    assert_eq!(store.load_result("stale-key", b"fp"), None);
    assert_eq!(
        store.load_result("recent-key", b"fp").as_deref(),
        Some(&b"recent"[..])
    );
}

#[test]
fn using_a_cache_entry_refreshes_its_retention_window() {
    let dir = tempfile::tempdir().unwrap();
    let store = ScanStore::at(dir.path().join("scan.sqlite3"));
    let now = unix_now();
    let old = now - RETENTION_SECONDS - 60;
    store.commit_at("p", 1, &[row("/x", 1)], &[], old);
    store.store_result_at("k", b"fp", b"value", old);

    assert_eq!(store.load_partition("p", 1).len(), 1);
    assert_eq!(
        store.load_result("k", b"fp").as_deref(),
        Some(&b"value"[..])
    );
    store.maintain_at(now + 10);

    assert_eq!(store.load_partition("p", 1).len(), 1);
    assert_eq!(
        store.load_result("k", b"fp").as_deref(),
        Some(&b"value"[..])
    );
}

#[test]
fn open_runs_maintenance_at_most_once_per_day() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("scan.sqlite3");
    let now = unix_now();
    let store = ScanStore::at(path.clone());
    store.commit("p", 1, &[row("/x", 1)], &[]);
    {
        let conn = Connection::open(&path).unwrap();
        conn.execute(
            "UPDATE scan_usage SET used_at = ?1",
            params![now - RETENTION_SECONDS - 60],
        )
        .unwrap();
    }

    // A fresh connection within the maintenance interval opens without pruning or touching.
    let reopened = ScanStore::at(path.clone());
    reopened.with("probe", |_| Ok(())).unwrap();
    assert_eq!(count_files(&path, "p"), 1);

    // An explicit maintenance pass removes the aged row.
    reopened.maintain_at(now);
    assert_eq!(count_files(&path, "p"), 0);
}

#[test]
fn long_lived_connection_runs_maintenance_when_due() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("scan.sqlite3");
    let now = unix_now();
    let store = ScanStore::at(path.clone());
    store.commit("p", 1, &[row("/x", 1)], &[]);
    store
        .with("age", |conn| {
            conn.execute(
                "UPDATE scan_usage SET used_at = ?1",
                params![now - RETENTION_SECONDS - 60],
            )?;
            conn.execute(
                "UPDATE scan_maintenance SET last_pruned_at = ?1",
                params![now - 2 * 86_400],
            )?;
            Ok(())
        })
        .unwrap();

    // The same open connection notices the next day is due without reopening the store.
    assert!(store.load_partition("p", 1).is_empty());
    assert_eq!(count_files(&path, "p"), 0);
}

#[test]
fn no_op_commit_refreshes_partition_retention() {
    let dir = tempfile::tempdir().unwrap();
    let store = ScanStore::at(dir.path().join("scan.sqlite3"));
    let now = unix_now();
    let old = now - RETENTION_SECONDS - 60;
    store.commit_at("p", 1, &[row("/x", 1)], &[], old);

    // An unchanged scan commits no rows, but still proves the partition is in use.
    store.commit("p", 1, &[], &[]);
    store.maintain_at(now + 10);

    assert_eq!(store.load_partition("p", 1).len(), 1);
}

#[test]
fn maintenance_reclaims_space_and_truncates_wal() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("scan.sqlite3");
    let wal_path = dir.path().join("scan.sqlite3-wal");
    let now = unix_now();
    let old = now - RETENTION_SECONDS - 60;
    let big: Vec<StoredFile> = (0..10)
        .map(|index| {
            let mut file = row(&format!("/big-{index}"), 1_024);
            file.items = vec![7u8; 1024 * 1024];
            file
        })
        .collect();
    let store = ScanStore::at(path.clone());
    store.commit_at("big", 1, &big, &[], old);
    store
        .with("checkpoint", |conn| {
            conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_row| Ok(()))
        })
        .unwrap();
    assert!(
        std::fs::metadata(&path).unwrap().len() > 8 * 1024 * 1024,
        "fixture must grow the database past the vacuum threshold"
    );

    store.maintain_at(now);

    let db_size = std::fs::metadata(&path).unwrap().len();
    let wal_size = std::fs::metadata(&wal_path).map_or(0, |meta| meta.len());
    assert!(store.load_partition("big", 1).is_empty());
    assert!(
        db_size < 4 * 1024 * 1024,
        "VACUUM should reclaim freed pages, got {db_size} bytes"
    );
    assert_eq!(wal_size, 0, "maintenance should truncate the WAL");
}

#[test]
fn a_database_without_usage_records_starts_its_retention_now() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("scan.sqlite3");
    {
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(
            "CREATE TABLE scan_files (
                partition TEXT NOT NULL, path TEXT NOT NULL, layout INTEGER NOT NULL,
                size INTEGER NOT NULL, mtime_ns INTEGER NOT NULL, ctime_ns INTEGER NOT NULL,
                dev INTEGER NOT NULL, ino INTEGER NOT NULL, committed_end INTEGER NOT NULL,
                fragment_len INTEGER NOT NULL, anchor BLOB, state BLOB NOT NULL,
                items BLOB NOT NULL, fragment_items BLOB NOT NULL,
                PRIMARY KEY (partition, path)
            ) WITHOUT ROWID;
            CREATE TABLE scan_results (
                key TEXT PRIMARY KEY NOT NULL, fingerprint BLOB NOT NULL, value BLOB NOT NULL
            ) WITHOUT ROWID;",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO scan_files
             (partition, path, layout, size, mtime_ns, ctime_ns, dev, ino, committed_end,
              fragment_len, anchor, state, items, fragment_items)
             VALUES ('old', '/legacy', 1, 5, 7, 8, 9, 3, 5, 0, NULL, x'', x'010203', x'00')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO scan_results (key, fingerprint, value) VALUES ('legacy-key', x'01', x'0405')",
            [],
        )
        .unwrap();
    }

    let store = ScanStore::at(path.clone());
    assert_eq!(store.load_partition("old", 1).len(), 1);
    assert_eq!(
        store.load_result("legacy-key", b"\x01").as_deref(),
        Some(&b"\x04\x05"[..])
    );

    store.maintain_at(unix_now() + RETENTION_SECONDS - 60);
    assert_eq!(count_files(&path, "old"), 1);
    store.maintain_at(unix_now() + RETENTION_SECONDS + 60);
    assert_eq!(count_files(&path, "old"), 0);
}

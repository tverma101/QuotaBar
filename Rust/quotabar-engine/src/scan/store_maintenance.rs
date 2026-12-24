//! SQLite schema and bounded housekeeping for `ScanStore`.
//!
//! The store keeps one connection open for the app's lifetime, so without a size limit its WAL never
//! shrinks. `scan_usage` records when each partition and result was last used, apart from the cached
//! rows: those carry large blobs, and stamping them in place would rewrite the whole cache every day.

use crate::qlog;
use rusqlite::{params, Connection, OptionalExtension};
use std::time::{SystemTime, UNIX_EPOCH};

/// Cap the WAL after a checkpoint instead of letting it keep every page written since the last
/// truncating checkpoint (a long-running connection otherwise leaves a WAL hundreds of pages deep).
pub(super) const JOURNAL_SIZE_LIMIT_BYTES: i64 = 4 * 1024 * 1024;
/// Checkpoint every 4,000 pages (~16 MiB at 4 KiB pages) rather than every 1,000, so a few small
/// incremental writes do not force a checkpoint and fsync on each refresh.
pub(super) const WAL_AUTOCHECKPOINT_PAGES: i64 = 4000;
/// Cached checkpoints and folded results unused for 35 days are removed. This matches the Swift
/// JSONL scan cache's stale-identity retention.
pub(super) const RETENTION_SECONDS: i64 = 35 * 86_400;
/// Last use is refreshed at most this often, so using the cache does not add a write to every scan.
const TOUCH_INTERVAL_SECONDS: i64 = 86_400;
/// Retention maintenance runs at most once per day per database.
const MAINTENANCE_INTERVAL_SECONDS: i64 = 86_400;
/// Rewrite the database after pruning only when this much space became free and freed pages are at
/// least a quarter of the file, so VACUUM work stays proportional to the space it reclaims.
const VACUUM_MIN_FREE_BYTES: i64 = 8 * 1024 * 1024;

pub(super) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS scan_files (
    partition TEXT NOT NULL,
    path TEXT NOT NULL,
    layout INTEGER NOT NULL,
    size INTEGER NOT NULL,
    mtime_ns INTEGER NOT NULL,
    ctime_ns INTEGER NOT NULL,
    dev INTEGER NOT NULL,
    ino INTEGER NOT NULL,
    committed_end INTEGER NOT NULL,
    fragment_len INTEGER NOT NULL,
    anchor BLOB,
    state BLOB NOT NULL,
    items BLOB NOT NULL,
    fragment_items BLOB NOT NULL,
    PRIMARY KEY (partition, path)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS scan_results (
    key TEXT PRIMARY KEY NOT NULL,
    fingerprint BLOB NOT NULL,
    value BLOB NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS scan_usage (
    kind INTEGER NOT NULL,
    name TEXT NOT NULL,
    used_at INTEGER NOT NULL,
    PRIMARY KEY (kind, name)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS scan_maintenance (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    last_pruned_at INTEGER NOT NULL
);
";

/// What a `scan_usage` row names: a partition of `scan_files`, or a key of `scan_results`.
#[derive(Clone, Copy)]
pub(super) enum Kind {
    Files = 0,
    Result = 1,
}

pub(super) fn unix_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |duration| duration.as_secs() as i64)
}

/// Record that `name` was used, at most once a day. Best effort: a busy cache only delays the stamp.
pub(super) fn mark_used(conn: &Connection, kind: Kind, name: &str, now: i64) {
    let stamp = || -> rusqlite::Result<()> {
        // Look first, because even an upsert that changes nothing takes the write lock.
        let used_at: Option<i64> = conn
            .prepare_cached("SELECT used_at FROM scan_usage WHERE kind = ?1 AND name = ?2")?
            .query_row(params![kind as i64, name], |row| row.get(0))
            .optional()?;
        if used_at.map_or(true, |at| at <= now.saturating_sub(TOUCH_INTERVAL_SECONDS)) {
            conn.execute(
                "INSERT INTO scan_usage (kind, name, used_at) VALUES (?1, ?2, ?3)
                 ON CONFLICT(kind, name) DO UPDATE SET used_at = excluded.used_at",
                params![kind as i64, name, now],
            )?;
        }
        Ok(())
    };
    if let Err(error) = stamp() {
        qlog!(Warn, "scan-cache", "could not record cache use: {error}");
    }
}

fn maintenance_due(conn: &Connection, now: i64) -> rusqlite::Result<bool> {
    let last: Option<i64> = conn
        .query_row(
            "SELECT last_pruned_at FROM scan_maintenance WHERE id = 1",
            [],
            |row| row.get(0),
        )
        .optional()?;
    Ok(last.map_or(true, |last| {
        now.saturating_sub(last) >= MAINTENANCE_INTERVAL_SECONDS
    }))
}

/// Run the daily pass when it is due. Called before every store operation, so a long-lived
/// connection still prunes and truncates its WAL once a day without waiting for a reopen.
pub(super) fn maintain_if_due(conn: &mut Connection, now: i64) -> rusqlite::Result<bool> {
    if !maintenance_due(conn, now)? {
        return Ok(false);
    }
    run_maintenance(conn, now)?;
    Ok(true)
}

pub(super) fn run_maintenance(conn: &mut Connection, now: i64) -> rusqlite::Result<()> {
    let cutoff = now.saturating_sub(RETENTION_SECONDS);
    let tx = conn.transaction()?;
    // Rows written by a build without usage records start their retention window now.
    tx.execute(
        "INSERT OR IGNORE INTO scan_usage (kind, name, used_at)
         SELECT DISTINCT 0, partition, ?1 FROM scan_files
         UNION ALL SELECT 1, key, ?1 FROM scan_results",
        params![now],
    )?;
    tx.execute(
        "DELETE FROM scan_files WHERE partition IN
            (SELECT name FROM scan_usage WHERE kind = 0 AND used_at < ?1)",
        params![cutoff],
    )?;
    tx.execute(
        "DELETE FROM scan_results WHERE key IN
            (SELECT name FROM scan_usage WHERE kind = 1 AND used_at < ?1)",
        params![cutoff],
    )?;
    tx.execute("DELETE FROM scan_usage WHERE used_at < ?1", params![cutoff])?;
    tx.execute(
        "INSERT INTO scan_maintenance (id, last_pruned_at) VALUES (1, ?1)
         ON CONFLICT(id) DO UPDATE SET last_pruned_at = excluded.last_pruned_at",
        params![now],
    )?;
    tx.commit()?;
    compact(conn);
    Ok(())
}

/// Truncate the WAL after a maintenance pass and reclaim file space when pruning freed enough
/// pages. Both steps are best effort: a busy reader or full scratch disk must not break the cache.
fn compact(conn: &mut Connection) {
    let _ = conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_row| Ok(()));
    let page_size: i64 = conn
        .query_row("PRAGMA page_size", [], |row| row.get(0))
        .unwrap_or(4096)
        .max(1);
    let page_count: i64 = conn
        .query_row("PRAGMA page_count", [], |row| row.get(0))
        .unwrap_or(0);
    let free_pages: i64 = conn
        .query_row("PRAGMA freelist_count", [], |row| row.get(0))
        .unwrap_or(0);
    let min_free_pages = VACUUM_MIN_FREE_BYTES / page_size;
    if free_pages >= min_free_pages && free_pages.saturating_mul(4) >= page_count {
        if conn.execute_batch("VACUUM").is_ok() {
            let _ = conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_row| Ok(()));
        }
    }
}

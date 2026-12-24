//! SQLite schema, migrations, and bounded-housekeeping for `ScanStore`.
//!
//! The store keeps one connection open for the app's lifetime. Without a WAL size limit and a
//! checkpoint floor, that connection's WAL grows with every write. The schema also carries a
//! `updated_at` stamp per file checkpoint and folded result so unused rows can be pruned after 35
//! days.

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
/// Reads, unchanged result writes, and no-op commits refresh `updated_at` at most once per day;
/// changed rows are stamped on write.
pub(super) const TOUCH_INTERVAL_SECONDS: i64 = 86_400;
/// Retention maintenance runs at most once per day per database.
const MAINTENANCE_INTERVAL_SECONDS: i64 = 86_400;
/// Rewrite the database after pruning only when this much space became free and freed pages are at
/// least a quarter of the file, so VACUUM work stays proportional to the space it reclaims.
const VACUUM_MIN_FREE_BYTES: i64 = 8 * 1024 * 1024;

pub(super) const SCHEMA_TABLES: &str = "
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
    updated_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (partition, path)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS scan_results (
    key TEXT PRIMARY KEY NOT NULL,
    updated_at INTEGER NOT NULL DEFAULT 0,
    fingerprint BLOB NOT NULL,
    value BLOB NOT NULL
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS scan_maintenance (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    last_pruned_at INTEGER NOT NULL
);
";

/// Indexes are created after the column migration: an older database does not have `updated_at`
/// until `migrate` adds it, so an index over that column cannot be part of the table batch.
pub(super) const SCHEMA_INDEXES: &str = "
CREATE INDEX IF NOT EXISTS scan_files_updated_at ON scan_files(updated_at);
CREATE INDEX IF NOT EXISTS scan_results_updated_at ON scan_results(updated_at);
";

pub(super) fn unix_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |duration| duration.as_secs() as i64)
}

fn has_column(conn: &Connection, table: &str, column: &str) -> rusqlite::Result<bool> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let name: String = row.get(1)?;
        if name == column {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(super) fn migrate(conn: &mut Connection, now: i64) -> rusqlite::Result<()> {
    let version: i64 = conn.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    if version >= 1 {
        return Ok(());
    }
    let files_missing = !has_column(conn, "scan_files", "updated_at")?;
    let results_missing = !has_column(conn, "scan_results", "updated_at")?;
    let tx = conn.transaction()?;
    if files_missing {
        tx.execute_batch(
            "ALTER TABLE scan_files ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0",
        )?;
    }
    if results_missing {
        tx.execute_batch(
            "ALTER TABLE scan_results ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0",
        )?;
    }
    // Rows from older builds have no timestamp; start their retention window now rather than
    // dropping caches a warm app still uses.
    tx.execute(
        "UPDATE scan_files SET updated_at = ?1 WHERE updated_at = 0",
        params![now],
    )?;
    tx.execute(
        "UPDATE scan_results SET updated_at = ?1 WHERE updated_at = 0",
        params![now],
    )?;
    tx.pragma_update(None, "user_version", 1)?;
    tx.commit()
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
    tx.execute(
        "DELETE FROM scan_files WHERE updated_at < ?1",
        params![cutoff],
    )?;
    tx.execute(
        "DELETE FROM scan_results WHERE updated_at < ?1",
        params![cutoff],
    )?;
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

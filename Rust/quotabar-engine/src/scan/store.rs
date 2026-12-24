//! Persistent per-file scan cache: one SQLite database for every scanner, so a cold start reads
//! compact blobs instead of re-parsing gigabytes of logs.
//!
//! Rows are keyed by `(partition, path)`; a partition is one parser over one set of roots. WAL mode
//! and a busy timeout let the dev and release builds share the file. A corrupt or foreign row is a
//! cache miss (the file is re-parsed), never an error the user sees.
//!
//! Disk use is bounded. The WAL is capped after checkpoints, and rows unused for 35 days are pruned
//! once per day when the store opens. Reads and unchanged result writes refresh a row's `updated_at`
//! at most once a day, so using the cache does not add a write to every refresh.

use super::discover::Revision;
use super::store_maintenance::{
    maintain_if_due, migrate, run_maintenance, unix_now, JOURNAL_SIZE_LIMIT_BYTES, SCHEMA_INDEXES,
    SCHEMA_TABLES, TOUCH_INTERVAL_SECONDS, WAL_AUTOCHECKPOINT_PAGES,
};
use crate::qlog;
use rusqlite::{params, Connection, OptionalExtension};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

/// One persisted file checkpoint, still encoded.
#[derive(Clone, Debug, PartialEq)]
pub struct StoredFile {
    pub path: String,
    pub revision: Revision,
    pub committed_end: u64,
    pub fragment_len: u64,
    pub anchor: Option<[u8; 16]>,
    pub state: Vec<u8>,
    pub items: Vec<u8>,
    pub fragment_items: Vec<u8>,
}

pub struct ScanStore {
    path: PathBuf,
    conn: Mutex<Option<Connection>>,
}

impl ScanStore {
    /// The engine-wide store under the app data directory.
    pub fn shared() -> &'static ScanStore {
        static STORE: OnceLock<ScanStore> = OnceLock::new();
        STORE.get_or_init(|| {
            #[cfg(test)]
            let path = test_store_path();
            #[cfg(not(test))]
            let path = crate::paths::cache_dir("scan").join("scan-cache.sqlite3");
            ScanStore::at(path)
        })
    }

    pub fn at(path: PathBuf) -> ScanStore {
        ScanStore {
            path,
            conn: Mutex::new(None),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    fn open(path: &Path) -> rusqlite::Result<Connection> {
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let mut conn = Connection::open(path)?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.pragma_update(None, "synchronous", "NORMAL")?;
        conn.pragma_update(None, "wal_autocheckpoint", WAL_AUTOCHECKPOINT_PAGES)?;
        conn.pragma_update(None, "journal_size_limit", JOURNAL_SIZE_LIMIT_BYTES)?;
        conn.execute_batch(SCHEMA_TABLES)?;
        let now = unix_now();
        migrate(&mut conn, now)?;
        conn.execute_batch(SCHEMA_INDEXES)?;
        Ok(conn)
    }

    /// Run `f` on the open connection, reopening once after a failure (a deleted cache directory).
    fn with<T>(
        &self,
        what: &str,
        mut f: impl FnMut(&mut Connection) -> rusqlite::Result<T>,
    ) -> Option<T> {
        let mut slot = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        for attempt in 0..2 {
            if slot.is_none() {
                match Self::open(&self.path) {
                    Ok(conn) => *slot = Some(conn),
                    Err(e) => {
                        qlog!(Error, "scan-cache", "open failed ({what}): {e}");
                        return None;
                    }
                }
            }
            let conn = slot.as_mut().expect("connection opened above");
            // Housekeeping is best effort and clock-gated to once a day: a busy or read-only
            // cache must never block an operation, and a long-lived connection still prunes.
            if let Err(error) = maintain_if_due(conn, unix_now()) {
                qlog!(Warn, "scan-cache", "maintenance skipped: {error}");
            }
            match f(conn) {
                Ok(value) => return Some(value),
                Err(e) => {
                    qlog!(
                        Warn,
                        "scan-cache",
                        "{what} failed (attempt {}): {e}",
                        attempt + 1
                    );
                    *slot = None;
                }
            }
        }
        None
    }

    /// Visit every row of a partition written with `layout` without materializing all encoded blobs
    /// at once. Rows of another layout are stale. Decoding each row inside the visitor keeps the
    /// warm-load peak to one row's encoded blobs instead of the whole partition's.
    pub fn for_each_file(&self, partition: &str, layout: u32, mut visit: impl FnMut(StoredFile)) {
        let _ = self.with("load", |conn| {
            let now = unix_now();
            let mut oldest: Option<i64> = None;
            {
                let mut stmt = conn.prepare_cached(
                    "SELECT path, size, mtime_ns, ctime_ns, dev, ino, committed_end, fragment_len, anchor,
                            state, items, fragment_items, updated_at
                     FROM scan_files WHERE partition = ?1 AND layout = ?2",
                )?;
                let mut rows = stmt.query(params![partition, layout])?;
                while let Some(row) = rows.next()? {
                    let updated_at: i64 = row.get(12)?;
                    oldest = Some(oldest.map_or(updated_at, |old| old.min(updated_at)));
                    let anchor: Option<Vec<u8>> = row.get(8)?;
                    visit(StoredFile {
                        path: row.get(0)?,
                        revision: Revision {
                            size: row.get::<_, i64>(1)? as u64,
                            mtime_ns: row.get(2)?,
                            ctime_ns: row.get(3)?,
                            dev: row.get::<_, i64>(4)? as u64,
                            ino: row.get::<_, i64>(5)? as u64,
                        },
                        committed_end: row.get::<_, i64>(6)? as u64,
                        fragment_len: row.get::<_, i64>(7)? as u64,
                        anchor: anchor.and_then(|a| a.try_into().ok()),
                        state: row.get(9)?,
                        items: row.get(10)?,
                        fragment_items: row.get(11)?,
                    });
                }
            }
            touch_files_if_stale(conn, partition, layout, oldest, now);
            Ok(())
        });
    }

    /// Every row of a partition written with `layout`. Rows of another layout are stale.
    pub fn load_partition(&self, partition: &str, layout: u32) -> Vec<StoredFile> {
        let mut rows = Vec::new();
        self.for_each_file(partition, layout, |row| rows.push(row));
        rows
    }

    /// Every revision of a partition written with `layout`, without the encoded state or rows.
    /// Proving a persisted fold unchanged needs only these small columns; fetching the blobs
    /// would read and materialize every checkpoint row. Rows whose sequence blobs are empty are
    /// omitted: an encoded sequence always holds at least its count, so an empty blob is corrupt
    /// and its file must take the normal decode-and-reparse path. The state blob is not checked,
    /// as a unit parser state legitimately encodes to nothing.
    pub fn load_partition_revisions(
        &self,
        partition: &str,
        layout: u32,
    ) -> Vec<(String, Revision)> {
        self.with("load revisions", |conn| {
            let now = unix_now();
            let mut oldest: Option<i64> = None;
            let rows = {
                let mut stmt = conn.prepare_cached(
                    "SELECT path, size, mtime_ns, ctime_ns, dev, ino, updated_at FROM scan_files
                     WHERE partition = ?1 AND layout = ?2
                       AND LENGTH(items) > 0 AND LENGTH(fragment_items) > 0",
                )?;
                let rows = stmt.query_map(params![partition, layout], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        Revision {
                            size: row.get::<_, i64>(1)? as u64,
                            mtime_ns: row.get(2)?,
                            ctime_ns: row.get(3)?,
                            dev: row.get::<_, i64>(4)? as u64,
                            ino: row.get::<_, i64>(5)? as u64,
                        },
                        row.get::<_, i64>(6)?,
                    ))
                })?;
                let mut collected = Vec::new();
                for row in rows {
                    let (path, revision, updated_at) = row?;
                    oldest = Some(oldest.map_or(updated_at, |old| old.min(updated_at)));
                    collected.push((path, revision));
                }
                collected
            };
            touch_files_if_stale(conn, partition, layout, oldest, now);
            Ok(rows)
        })
        .unwrap_or_default()
    }

    /// Upsert `changed`, delete `removed`, and drop rows of other layouts, in one transaction.
    /// An empty commit still refreshes the partition's retention stamp once a day: a scanner that
    /// keeps reusing its loaded rows must not lose them to the retention sweep.
    pub fn commit(&self, partition: &str, layout: u32, changed: &[StoredFile], removed: &[String]) {
        if changed.is_empty() && removed.is_empty() {
            self.touch_partition(partition, layout);
            return;
        }
        self.commit_at(partition, layout, changed, removed, unix_now());
    }

    fn touch_partition(&self, partition: &str, layout: u32) {
        let _ = self.with("touch", |conn| {
            let oldest: Option<i64> = conn.query_row(
                "SELECT MIN(updated_at) FROM scan_files WHERE partition = ?1 AND layout = ?2",
                params![partition, layout],
                |row| row.get(0),
            )?;
            touch_files_if_stale(conn, partition, layout, oldest, unix_now());
            Ok(())
        });
    }

    fn commit_at(
        &self,
        partition: &str,
        layout: u32,
        changed: &[StoredFile],
        removed: &[String],
        now: i64,
    ) {
        self.with("commit", |conn| {
            let tx = conn.transaction()?;
            {
                let mut upsert = tx.prepare_cached(
                    "INSERT OR REPLACE INTO scan_files
                     (partition, path, layout, size, mtime_ns, ctime_ns, dev, ino, committed_end,
                      fragment_len, anchor, state, items, fragment_items, updated_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
                )?;
                for file in changed {
                    upsert.execute(params![
                        partition,
                        file.path,
                        layout,
                        file.revision.size as i64,
                        file.revision.mtime_ns,
                        file.revision.ctime_ns,
                        file.revision.dev as i64,
                        file.revision.ino as i64,
                        file.committed_end as i64,
                        file.fragment_len as i64,
                        file.anchor.as_ref().map(|a| a.as_slice()),
                        file.state,
                        file.items,
                        file.fragment_items,
                        now,
                    ])?;
                }
                let mut delete =
                    tx.prepare_cached("DELETE FROM scan_files WHERE partition = ?1 AND path = ?2")?;
                for path in removed {
                    delete.execute(params![partition, path])?;
                }
                tx.execute(
                    "DELETE FROM scan_files WHERE partition = ?1 AND layout != ?2",
                    params![partition, layout],
                )?;
                // Keep unchanged rows of an active partition alive too: the scanner just proved
                // the partition is in use, even if those rows did not change.
                tx.execute(
                    "UPDATE scan_files SET updated_at = ?1 WHERE partition = ?2 AND updated_at <= ?3",
                    params![now, partition, now.saturating_sub(TOUCH_INTERVAL_SECONDS)],
                )?;
            }
            tx.commit()
        });
    }

    /// A folded result cached under `key`, valid only while `fingerprint` matches.
    pub fn load_result(&self, key: &str, fingerprint: &[u8]) -> Option<Vec<u8>> {
        self.with("load result", |conn| {
            let now = unix_now();
            let found: Option<(Vec<u8>, i64)> = conn
                .query_row(
                    "SELECT value, updated_at FROM scan_results WHERE key = ?1 AND fingerprint = ?2",
                    params![key, fingerprint],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .optional()?;
            if let Some((_, updated_at)) = &found {
                if *updated_at <= now.saturating_sub(TOUCH_INTERVAL_SECONDS) {
                    let _ = conn.execute(
                        "UPDATE scan_results SET updated_at = ?1 WHERE key = ?2 AND updated_at <= ?3",
                        params![now, key, now.saturating_sub(TOUCH_INTERVAL_SECONDS)],
                    );
                }
            }
            Ok(found.map(|(value, _)| value))
        })
        .flatten()
    }

    pub fn store_result(&self, key: &str, fingerprint: &[u8], value: &[u8]) {
        self.store_result_at(key, fingerprint, value, unix_now());
    }

    fn store_result_at(&self, key: &str, fingerprint: &[u8], value: &[u8], now: i64) {
        self.with("store result", |conn| {
            conn.execute(
                "INSERT INTO scan_results (key, updated_at, fingerprint, value)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(key) DO UPDATE SET
                    updated_at = excluded.updated_at,
                    fingerprint = excluded.fingerprint,
                    value = excluded.value
                 WHERE scan_results.fingerprint != excluded.fingerprint
                    OR scan_results.value != excluded.value
                    OR scan_results.updated_at <= ?5",
                params![
                    key,
                    now,
                    fingerprint,
                    value,
                    now.saturating_sub(TOUCH_INTERVAL_SECONDS)
                ],
            )?;
            Ok(())
        });
    }

    /// Run retention maintenance now. Production calls this from `open` at most once per day; the
    /// test seam pins the clock.
    #[cfg(test)]
    fn maintain_at(&self, now: i64) {
        let _ = self.with("maintain", |conn| run_maintenance(conn, now));
    }
}

fn touch_files_if_stale(
    conn: &Connection,
    partition: &str,
    layout: u32,
    oldest: Option<i64>,
    now: i64,
) {
    let cutoff = now.saturating_sub(TOUCH_INTERVAL_SECONDS);
    if oldest.is_some_and(|updated_at| updated_at <= cutoff) {
        let _ = conn.execute(
            "UPDATE scan_files SET updated_at = ?1
             WHERE partition = ?2 AND layout = ?3 AND updated_at <= ?4",
            params![now, partition, layout, cutoff],
        );
    }
}

#[cfg(test)]
fn test_store_path() -> PathBuf {
    const PREFIX: &str = "quotabar-engine-test-scan-";
    let dir = std::env::temp_dir();
    // Remove test caches left by old test processes so runs never accumulate files.
    if let Ok(entries) = std::fs::read_dir(&dir) {
        let cutoff =
            std::time::SystemTime::now().checked_sub(std::time::Duration::from_secs(86_400));
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            if !name.starts_with(PREFIX) {
                continue;
            }
            let stale = cutoff.is_some_and(|cutoff| {
                entry
                    .metadata()
                    .and_then(|metadata| metadata.modified())
                    .is_ok_and(|modified| modified < cutoff)
            });
            if stale {
                let _ = std::fs::remove_file(entry.path());
            }
        }
    }
    dir.join(format!("{PREFIX}{}.sqlite3", std::process::id()))
}

#[cfg(test)]
#[path = "store_tests.rs"]
mod tests;

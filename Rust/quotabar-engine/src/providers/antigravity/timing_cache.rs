//! Bounded in-memory cache of complete planner-response scans.

use super::AntigravityResponse;
use crate::scan::Revision;
use std::collections::VecDeque;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

const MAX_BYTES: usize = 4 * 1024 * 1024;
const MAX_DATABASES: usize = 1_024;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct DatabaseStamp {
    main: Revision,
    wal: Option<Revision>,
    journal: Option<Revision>,
}

impl DatabaseStamp {
    pub(super) fn read(path: &Path) -> io::Result<Self> {
        fn sidecar(path: &Path, suffix: &str) -> io::Result<Option<Revision>> {
            let mut name = path.as_os_str().to_owned();
            name.push(suffix);
            match Revision::read(Path::new(&name)) {
                Ok(revision) => Ok(Some(revision)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error),
            }
        }
        Ok(Self {
            main: Revision::read(path)?,
            wal: sidecar(path, "-wal")?,
            journal: sidecar(path, "-journal")?,
        })
    }

    /// Whether any write could have landed since `since_ms`. An empty sidecar holds no frames, so
    /// its timestamp says nothing about content: Antigravity resets every conversation's WAL on
    /// launch, which would otherwise make the whole history look fresh and force a full re-read.
    pub(super) fn updated_since(self, since_ms: i64) -> bool {
        let sidecars = [self.wal, self.journal].into_iter().flatten();
        std::iter::once(self.main)
            .chain(sidecars.filter(|revision| revision.size > 0))
            .any(|revision| revision.mtime_ns / 1_000_000 >= since_ms)
    }
}

struct Entry {
    path: PathBuf,
    stamp: DatabaseStamp,
    since_ms: i64,
    rows: Arc<[AntigravityResponse]>,
    bytes: usize,
}

#[derive(Default)]
struct Cache {
    entries: VecDeque<Entry>,
    bytes: usize,
}

fn cache() -> &'static Mutex<Cache> {
    static CACHE: OnceLock<Mutex<Cache>> = OnceLock::new();
    CACHE.get_or_init(Mutex::default)
}

pub(super) fn read(
    path: &Path,
    stamp: DatabaseStamp,
    since_ms: i64,
) -> Option<Arc<[AntigravityResponse]>> {
    let mut cache = cache().lock().unwrap_or_else(|error| error.into_inner());
    let index = cache.entries.iter().position(|entry| {
        entry.path == path && entry.stamp == stamp && entry.since_ms <= since_ms
    })?;
    let entry = cache.entries.remove(index)?;
    let rows = Arc::clone(&entry.rows);
    cache.entries.push_back(entry);
    Some(rows)
}

pub(super) fn store(
    path: &Path,
    stamp: DatabaseStamp,
    since_ms: i64,
    rows: Arc<[AntigravityResponse]>,
) {
    let bytes = std::mem::size_of_val(rows.as_ref())
        + rows
            .iter()
            .map(|row| row.key.capacity() + row.model.as_ref().map_or(0, String::capacity))
            .sum::<usize>();
    if bytes > MAX_BYTES {
        return;
    }
    let mut cache = cache().lock().unwrap_or_else(|error| error.into_inner());
    if let Some(index) = cache.entries.iter().position(|entry| entry.path == path) {
        if let Some(previous) = cache.entries.remove(index) {
            cache.bytes -= previous.bytes;
        }
    }
    while cache.entries.len() >= MAX_DATABASES || cache.bytes + bytes > MAX_BYTES {
        let Some(oldest) = cache.entries.pop_front() else {
            break;
        };
        cache.bytes -= oldest.bytes;
    }
    cache.bytes += bytes;
    cache.entries.push_back(Entry {
        path: path.to_path_buf(),
        stamp,
        since_ms,
        rows,
        bytes,
    });
}

pub(super) fn clear() {
    *cache().lock().unwrap_or_else(|error| error.into_inner()) = Cache::default();
}

#[cfg(test)]
mod tests {
    use super::DatabaseStamp;
    use std::fs::{self, File};
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    fn write(path: &std::path::Path, bytes: &[u8], age: Duration) {
        fs::write(path, bytes).unwrap();
        File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(SystemTime::now() - age)
            .unwrap();
    }

    #[test]
    fn an_empty_wal_touched_this_week_does_not_make_an_old_database_fresh() {
        let dir = tempfile::TempDir::new().unwrap();
        let db = dir.path().join("a.db");
        let wal = dir.path().join("a.db-wal");
        let week_ago = SystemTime::now() - Duration::from_secs(7 * 86_400);
        let since_ms = week_ago.duration_since(UNIX_EPOCH).unwrap().as_millis() as i64;
        write(&db, b"main", Duration::from_secs(30 * 86_400));
        write(&wal, b"", Duration::from_secs(3_600));
        assert!(!DatabaseStamp::read(&db).unwrap().updated_since(since_ms));

        // A WAL with frames written this week does mean new content.
        write(&wal, b"frames", Duration::from_secs(3_600));
        assert!(DatabaseStamp::read(&db).unwrap().updated_since(since_ms));
    }
}

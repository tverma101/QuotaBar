//! Bounded in-memory cache of complete planner-response scans, backed by the on-disk scan cache.

use super::AntigravityResponse;
use crate::generation_speed::store::{self, DatabaseRead, DatabaseStamp, SavedTiming};
use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

const MAX_BYTES: usize = 4 * 1024 * 1024;
const MAX_DATABASES: usize = 1_024;
const SOURCE: &str = "antigravity";

struct Entry {
    path: PathBuf,
    read: DatabaseRead,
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
    saved: SavedTiming,
) -> Option<Arc<[AntigravityResponse]>> {
    if let Some(rows) = read_memory(path, stamp, since_ms) {
        return Some(rows);
    }
    let saved = store::load::<DatabaseRead, _>(saved, SOURCE, path)?;
    if !saved.stamp.covers(stamp, since_ms) {
        return None;
    }
    let rows: Arc<[AntigravityResponse]> = saved.rows.into();
    keep(path, saved.stamp, Arc::clone(&rows));
    Some(rows)
}

fn read_memory(
    path: &Path,
    stamp: DatabaseStamp,
    since_ms: i64,
) -> Option<Arc<[AntigravityResponse]>> {
    let mut cache = cache().lock().unwrap_or_else(|error| error.into_inner());
    let index = cache
        .entries
        .iter()
        .position(|entry| entry.path == path && entry.read.covers(stamp, since_ms))?;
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
    saved: SavedTiming,
) {
    let read = DatabaseRead { stamp, since_ms };
    store::save(saved, SOURCE, path, &read, &rows);
    keep(path, read, rows);
}

fn keep(path: &Path, read: DatabaseRead, rows: Arc<[AntigravityResponse]>) {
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
        read,
        rows,
        bytes,
    });
}

pub(super) fn clear() {
    *cache().lock().unwrap_or_else(|error| error.into_inner()) = Cache::default();
}

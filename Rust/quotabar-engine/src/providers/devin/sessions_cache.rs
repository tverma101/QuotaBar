//! Persistent incremental fold cache and revision helper for `DevinSessionUsageReader`.

use super::sessions::DevinSessionEntry;
use crate::host::{diagnostic_gate, plugin_tag};
use crate::paths;
use crate::pricing::TokenBreakdown;
use crate::qlog;
use crate::scan::discover::Revision;
use crate::scan::{Reader, Writer};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};

pub(super) const CACHE_SCHEMA: i32 = 1;
const MAX_RECORD_BYTES: usize = 64 * 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredStamp {
    pub inode: i64,
    pub modified: f64,
    pub size: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredWinner {
    pub row_id: i64,
    pub timestamp: f64,
    pub model: String,
    pub input: i64,
    pub cache_write_5m: i64,
    pub cache_read: i64,
    pub output: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheRecord {
    pub schema: i32,
    pub revision: Vec<Option<StoredStamp>>,
    pub watermark: i64,
    pub row_count: i64,
    pub row_id_sum: i64,
    pub winners: HashMap<String, StoredWinner>,
}

pub(super) type DbRevision = [Option<StoredStamp>; 2];

pub(super) struct FoldState {
    pub watermark: i64,
    pub row_count: i64,
    pub row_id_sum: i64,
    pub winners: HashMap<String, StoredWinner>,
    pub revision: DbRevision,
}

/// Identity of the disk record last written or adopted by a reader. Comparing stamps instead
/// of whole records avoids cloning and deep-comparing the winners map on every fold. Any
/// database mutation changes the revision, so a changed winner always changes the stamp.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct PersistedStamp {
    pub revision: DbRevision,
    pub watermark: i64,
    pub row_count: i64,
    pub row_id_sum: i64,
}

impl PersistedStamp {
    pub(super) fn from_record(record: &CacheRecord) -> Option<Self> {
        if record.revision.len() != 2 {
            return None;
        }
        Some(PersistedStamp {
            revision: [record.revision[0].clone(), record.revision[1].clone()],
            watermark: record.watermark,
            row_count: record.row_count,
            row_id_sum: record.row_id_sum,
        })
    }

    pub(super) fn from_state(state: &FoldState) -> Self {
        PersistedStamp {
            revision: state.revision.clone(),
            watermark: state.watermark,
            row_count: state.row_count,
            row_id_sum: state.row_id_sum,
        }
    }
}

pub(super) fn revision_for(db_path: &Path) -> Option<DbRevision> {
    let db_stamp = to_stored_stamp(Revision::read(db_path).ok()?);
    let mut wal_os = db_path.as_os_str().to_os_string();
    wal_os.push("-wal");
    let wal_stamp = Revision::read(Path::new(&wal_os)).ok().map(to_stored_stamp);
    Some([Some(db_stamp), wal_stamp])
}

fn to_stored_stamp(rev: Revision) -> StoredStamp {
    StoredStamp {
        inode: rev.ino as i64,
        modified: rev.mtime_ns as f64 / 1_000_000_000.0,
        size: rev.size as i64,
    }
}

pub(super) fn sorted_entries(winners: &HashMap<String, StoredWinner>) -> Vec<DevinSessionEntry> {
    let mut vals: Vec<_> = winners.iter().collect();
    vals.sort_by_key(|(_, w)| w.row_id);
    vals.into_iter()
        .filter_map(|(key, w)| {
            let tokens = TokenBreakdown {
                input: w.input,
                cache_write_5m: w.cache_write_5m,
                cache_write_1h: 0,
                cache_read: w.cache_read,
                output: w.output,
                is_fast: false,
            };
            (tokens.total_tokens() > 0).then(|| DevinSessionEntry {
                timestamp: w.timestamp,
                model: w.model.clone(),
                tokens,
                request_id: key.strip_prefix("r:").map(str::to_owned),
            })
        })
        .collect()
}

fn stable_fingerprint(s: &str) -> String {
    Sha256::digest(s.as_bytes())
        .iter()
        .take(8)
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn cache_file_path(db_path: &Path, dir_override: Option<&Path>) -> PathBuf {
    let base = dir_override
        .map(PathBuf::from)
        .unwrap_or_else(|| paths::cache_dir("devin-session-usage"));
    let fp = stable_fingerprint(&db_path.to_string_lossy());
    base.join(format!("{fp}.bin"))
}

fn legacy_json_cache_path(db_path: &Path, dir_override: Option<&Path>) -> PathBuf {
    let base = dir_override
        .map(PathBuf::from)
        .unwrap_or_else(|| paths::cache_dir("devin-session-usage"));
    let fp = stable_fingerprint(&db_path.to_string_lossy());
    base.join(format!("{fp}.json"))
}

const BINARY_MAGIC: &[u8; 4] = b"QBDV";

fn encode_binary_record(
    revision: &DbRevision,
    watermark: i64,
    row_count: i64,
    row_id_sum: i64,
    winners: &HashMap<String, StoredWinner>,
) -> Vec<u8> {
    let mut w = Writer::new();
    w.bytes(BINARY_MAGIC);
    w.i64(i64::from(CACHE_SCHEMA));
    w.varint(revision.len() as u64);
    for stamp in revision {
        match stamp {
            None => w.bool(false),
            Some(s) => {
                w.bool(true);
                w.i64(s.inode);
                w.f64(s.modified);
                w.i64(s.size);
            }
        }
    }
    w.i64(watermark);
    w.i64(row_count);
    w.i64(row_id_sum);
    w.varint(winners.len() as u64);
    for (key, winner) in winners {
        w.str(key);
        w.i64(winner.row_id);
        w.f64(winner.timestamp);
        w.str(&winner.model);
        w.i64(winner.input);
        w.i64(winner.cache_write_5m);
        w.i64(winner.cache_read);
        w.i64(winner.output);
    }
    w.into_bytes()
}

fn decode_binary_record(data: &[u8]) -> Option<CacheRecord> {
    let mut r = Reader::new(data);
    if r.bytes()? != BINARY_MAGIC {
        return None;
    }
    let schema = i32::try_from(r.i64()?).ok()?;
    if schema != CACHE_SCHEMA {
        return None;
    }
    let rev_len = usize::try_from(r.varint()?).ok()?;
    if rev_len > 8 {
        return None;
    }
    let mut revision = Vec::with_capacity(rev_len);
    for _ in 0..rev_len {
        if r.bool()? {
            revision.push(Some(StoredStamp {
                inode: r.i64()?,
                modified: r.f64()?,
                size: r.i64()?,
            }));
        } else {
            revision.push(None);
        }
    }
    let watermark = r.i64()?;
    let row_count = r.i64()?;
    let row_id_sum = r.i64()?;
    let count = usize::try_from(r.varint()?).ok()?;
    let mut winners = HashMap::with_capacity(count.min(data.len() / 8));
    for _ in 0..count {
        let key = r.str()?.to_string();
        let row_id = r.i64()?;
        let timestamp = r.f64()?;
        let model = r.str()?.to_string();
        let input = r.i64()?;
        let cache_write_5m = r.i64()?;
        let cache_read = r.i64()?;
        let output = r.i64()?;
        winners.insert(
            key,
            StoredWinner {
                row_id,
                timestamp,
                model,
                input,
                cache_write_5m,
                cache_read,
                output,
            },
        );
    }
    r.is_empty().then_some(CacheRecord {
        schema,
        revision,
        watermark,
        row_count,
        row_id_sum,
        winners,
    })
}

pub(super) fn read_cache_record(
    db_path: &Path,
    dir_override: Option<&Path>,
) -> Option<CacheRecord> {
    let bin_path = cache_file_path(db_path, dir_override);
    if let Ok(data) = std::fs::read(&bin_path) {
        if let Some(rec) = decode_binary_record(&data) {
            return Some(rec);
        }
    }
    let json_path = legacy_json_cache_path(db_path, dir_override);
    let data = std::fs::read(&json_path).ok()?;
    let rec: CacheRecord = serde_json::from_slice(&data).ok()?;
    if rec.schema != CACHE_SCHEMA {
        return None;
    }
    // Reading a legacy JSON record upgrades it to the binary cache and removes the old file.
    // A mismatched revision width stays readable for the caller, which discards it anyway.
    if rec.revision.len() == 2 {
        let revision: DbRevision = [rec.revision[0].clone(), rec.revision[1].clone()];
        write_cache_record(
            &revision,
            rec.watermark,
            rec.row_count,
            rec.row_id_sum,
            &rec.winners,
            db_path,
            dir_override,
        );
    }
    Some(rec)
}

pub(super) fn write_cache_record(
    revision: &DbRevision,
    watermark: i64,
    row_count: i64,
    row_id_sum: i64,
    winners: &HashMap<String, StoredWinner>,
    db_path: &Path,
    dir_override: Option<&Path>,
) {
    let url = cache_file_path(db_path, dir_override);
    let legacy_json = legacy_json_cache_path(db_path, dir_override);
    let fp = stable_fingerprint(&db_path.to_string_lossy());
    let bytes = encode_binary_record(revision, watermark, row_count, row_id_sum, winners);
    if bytes.len() > MAX_RECORD_BYTES {
        diagnostic_gate::log_once(
            &format!("provider.devin.session-usage-record-oversized.{fp}"),
            || {
                qlog!(
                    Warn,
                    plugin_tag("devin"),
                    "devin session usage record for {fp} is {} MB; not persisting it",
                    bytes.len() / 1_048_576
                );
            },
        );
        return;
    }
    let Some(dir) = url.parent() else { return };
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    let _lock = match acquire_cache_lock(dir) {
        Ok(lock) => lock,
        Err(err) => {
            qlog!(
                Warn,
                plugin_tag("devin"),
                "could not lock Devin session usage cache for {fp}: {err}"
            );
            return;
        }
    };
    if let Ok(mut tmp) = tempfile::NamedTempFile::new_in(dir) {
        use std::io::Write;
        if tmp.write_all(&bytes).is_ok() && tmp.flush().is_ok() {
            match tmp.persist(&url) {
                Ok(_) => {
                    let _ = std::fs::remove_file(&legacy_json);
                }
                Err(err) => {
                    qlog!(
                        Warn,
                        plugin_tag("devin"),
                        "devin session usage cache write failed for {fp}: {}",
                        err.error
                    );
                }
            }
        }
    }
}

fn acquire_cache_lock(dir: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(dir.join(".devin-session-usage.lock"))?;
    file.lock()?;
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_lock_excludes_an_independent_handle_until_dropped() {
        let dir = tempfile::tempdir().unwrap();
        let lock = acquire_cache_lock(dir.path()).unwrap();
        let concurrent = OpenOptions::new()
            .read(true)
            .write(true)
            .open(dir.path().join(".devin-session-usage.lock"))
            .unwrap();
        assert!(matches!(
            concurrent.try_lock(),
            Err(std::fs::TryLockError::WouldBlock)
        ));
        drop(lock);
        concurrent.try_lock().unwrap();
    }

    #[test]
    fn binary_cache_round_trips_and_upgrades_legacy_json() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("sessions.db");
        let rev: DbRevision = [
            Some(StoredStamp {
                inode: 42,
                modified: 1_800_000_000.5,
                size: 1024,
            }),
            None,
        ];
        let mut winners = HashMap::new();
        winners.insert(
            "r:req-1".to_string(),
            StoredWinner {
                row_id: 7,
                timestamp: 1_800_000_001.0,
                model: "claude-opus-4-6".to_string(),
                input: 100,
                cache_write_5m: 20,
                cache_read: 500,
                output: 80,
            },
        );
        let legacy_path = legacy_json_cache_path(&db_path, Some(dir.path()));
        let legacy = CacheRecord {
            schema: CACHE_SCHEMA,
            revision: rev.to_vec(),
            watermark: 7,
            row_count: 1,
            row_id_sum: 7,
            winners: winners.clone(),
        };
        std::fs::write(&legacy_path, serde_json::to_vec(&legacy).unwrap()).unwrap();
        // Reading a legacy JSON record migrates it to the binary cache and removes the old file.
        assert_eq!(
            read_cache_record(&db_path, Some(dir.path())),
            Some(legacy.clone())
        );
        assert!(
            !legacy_path.exists(),
            "legacy json should be removed after automatic migration"
        );
        assert!(cache_file_path(&db_path, Some(dir.path())).exists());
        assert_eq!(
            read_cache_record(&db_path, Some(dir.path())),
            Some(legacy.clone())
        );

        // Explicit writes keep working and leave the same binary record.
        write_cache_record(&rev, 7, 1, 7, &winners, &db_path, Some(dir.path()));
        assert!(
            !legacy_path.exists(),
            "stale legacy json should be removed after binary write"
        );
        assert!(cache_file_path(&db_path, Some(dir.path())).exists());
        assert_eq!(read_cache_record(&db_path, Some(dir.path())), Some(legacy));
    }
}

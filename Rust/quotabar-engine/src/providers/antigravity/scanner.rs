//! Antigravity local conversation accounting (`Providers/Antigravity/AntigravityDbUsageScanner`).
//!
//! The IDE stores each generation's opaque protobuf in `gen_metadata`. We decode only the token
//! fields (see [`super::proto`]), attribute each generation to a local day, price it through the
//! shared engine, and keep revision-keyed parse results across worker launches.

mod acp;
mod checkpoint;
pub mod projection;
pub(super) mod roots;

use super::proto::{self, GenerationEvent, StepIdentity};
use crate::accounting::{
    format_day, DailyUsageAccumulator, DayZone, LogUsageScan, SAVED_TOTALS_LAYOUT,
};
use crate::context::CancelToken;
use crate::host;
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::providers::claude::util::zone_signature;
use crate::qlog;
use crate::scan::ScanStore;
use checkpoint::{Checkpoint, DatabaseRevision};
use chrono::NaiveDate;
use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

pub const MAXIMUM_BLOB_BYTES: i64 = 1_048_576;
const BATCH_SIZE: i64 = 256;
const CACHE_BYTES: usize = 8 * 1024 * 1024;
/// Antigravity creates one database per conversation. Real installations routinely exceed 64,
/// so the old count cap evicted every entry before the next pass and re-decoded all of them; the
/// byte budget is the real bound. Keep a high count cap for zero-byte databases only.
const CACHE_DATABASES: usize = 1_024;

#[derive(Clone)]
struct CachedFold {
    revision: DatabaseRevision,
    events: Arc<[GenerationEvent]>,
    bytes: usize,
}

#[derive(Default)]
struct FoldCache {
    entries: VecDeque<CachedFold>,
    bytes: usize,
}

impl FoldCache {
    fn get(&mut self, revision: &DatabaseRevision) -> Option<Arc<[GenerationEvent]>> {
        let index = self
            .entries
            .iter()
            .position(|entry| &entry.revision == revision)?;
        let entry = self.entries.remove(index)?;
        let events = Arc::clone(&entry.events);
        self.entries.push_back(entry);
        Some(events)
    }

    fn insert(&mut self, revision: DatabaseRevision, events: Arc<[GenerationEvent]>) {
        let bytes = std::mem::size_of_val(events.as_ref())
            .saturating_add(events.iter().map(|event| event.model.capacity()).sum());
        if bytes > CACHE_BYTES || self.get(&revision).is_some() {
            return;
        }
        while self.entries.len() >= CACHE_DATABASES || self.bytes + bytes > CACHE_BYTES {
            let Some(oldest) = self.entries.pop_front() else {
                break;
            };
            self.bytes = self.bytes.saturating_sub(oldest.bytes);
        }
        self.bytes = self.bytes.saturating_add(bytes);
        self.entries.push_back(CachedFold {
            revision,
            events,
            bytes,
        });
    }

    fn clear(&mut self) {
        self.entries.clear();
        self.bytes = 0;
    }
}

fn folds() -> &'static Mutex<FoldCache> {
    static FOLDS: OnceLock<Mutex<FoldCache>> = OnceLock::new();
    FOLDS.get_or_init(|| Mutex::new(FoldCache::default()))
}

/// One scan's result. `scan == None` with `has_read_failures == true` means the provider should keep
/// the last-good history and surface a lower-bound warning.
#[derive(Clone, Debug, Default)]
pub struct AntigravityScanResult {
    pub scan: Option<LogUsageScan>,
    pub has_read_failures: bool,
    #[cfg(test)]
    pub whole_fold_hit: bool,
}

#[derive(Serialize, Deserialize)]
struct StoredAntigravityFold {
    oldest_included: Option<f64>,
    newest_excluded: Option<f64>,
    scan: Option<LogUsageScan>,
}

fn whole_fold_key(home: &Path) -> String {
    let mut hasher = Sha256::new();
    let bytes = home.as_os_str().as_encoded_bytes();
    hasher.update(bytes.len().to_le_bytes());
    hasher.update(bytes);
    format!("antigravity-fold-v1:{:x}", hasher.finalize())
}

fn whole_fold_fingerprint(
    sources: &[(PathBuf, DatabaseRevision)],
    zone: DayZone,
    since: f64,
    now: f64,
    pricing_token: &str,
) -> Vec<u8> {
    let mut hasher = Sha256::new();
    hasher.update(SAVED_TOTALS_LAYOUT);
    match zone {
        DayZone::Local => {
            hasher.update([0u8]);
            let sig = zone_signature(since, now);
            hasher.update(sig.len().to_le_bytes());
            hasher.update(sig.as_bytes());
        }
        DayZone::Fixed(offset) => {
            hasher.update([1u8]);
            hasher.update(offset.local_minus_utc().to_le_bytes());
        }
    }
    hasher.update(pricing_token.len().to_le_bytes());
    hasher.update(pricing_token.as_bytes());
    hasher.update((sources.len() as u64).to_le_bytes());
    for (path, rev) in sources {
        let bytes = path.as_os_str().as_encoded_bytes();
        hasher.update(bytes.len().to_le_bytes());
        hasher.update(bytes);
        hasher.update(rev.main.size.to_le_bytes());
        hasher.update(rev.main.mtime_ns.to_le_bytes());
        hasher.update(rev.main.ctime_ns.to_le_bytes());
        hasher.update(rev.main.dev.to_le_bytes());
        hasher.update(rev.main.ino.to_le_bytes());
        let sidecar = rev.sidecar_state();
        hasher.update(sidecar.len().to_le_bytes());
        hasher.update(&sidecar);
    }
    hasher.finalize().to_vec()
}

pub struct AntigravityScanner {
    home: PathBuf,
    checkpoint_path: Option<PathBuf>,
}

impl AntigravityScanner {
    pub fn live() -> Self {
        AntigravityScanner {
            home: crate::paths::home(),
            checkpoint_path: Some(
                crate::paths::app_data()
                    .join("usage-accounting")
                    .join("antigravity.sqlite3"),
            ),
        }
    }

    #[cfg(test)]
    pub fn with_home(home: PathBuf) -> Self {
        AntigravityScanner {
            home,
            checkpoint_path: None,
        }
    }

    #[cfg(test)]
    pub fn with_checkpoint(home: PathBuf, checkpoint_path: PathBuf) -> Self {
        AntigravityScanner {
            home,
            checkpoint_path: Some(checkpoint_path),
        }
    }

    pub fn scan(
        &self,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> AntigravityScanResult {
        self.scan_in_zone(days_back, now, pricing, cancel, DayZone::Local)
    }

    /// Events are cached and checkpointed zone-free; each scan buckets them into the calendar the
    /// caller is in, so a time-zone change re-days cached history instead of serving stale keys.
    fn scan_in_zone(
        &self,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
        zone: DayZone,
    ) -> AntigravityScanResult {
        if cancel.is_cancelled() {
            return AntigravityScanResult::default();
        }
        let since = now - (days_back as f64 * 86_400.0);
        let mut read_failures = false;
        // Swift `AntigravityConversationRoots.discover`: every local client store, not just the
        // native app's. The roots module only lists directories; no credential or network access.
        let discovered = roots::ConversationRoots::discover(&self.home);
        for (root, error) in &discovered.failures {
            qlog!(
                Warn,
                host::plugin_tag("antigravity"),
                "conversation root {} could not be listed: {error}",
                root.display()
            );
            read_failures = true;
        }
        let mut paths = std::collections::BTreeMap::new();
        for dir in &discovered.directories {
            match database_files(dir) {
                Ok(files) => {
                    let acp = discovered.acp_directories.contains(dir);
                    for path in files {
                        paths
                            .entry(path)
                            .and_modify(|mode| *mode |= acp)
                            .or_insert(acp);
                    }
                }
                Err(error) => {
                    qlog!(
                        Warn,
                        host::plugin_tag("antigravity"),
                        "conversation directory {} could not be read: {error}",
                        dir.display()
                    );
                    read_failures = true;
                }
            }
        }

        let discovery_complete = !read_failures;
        let mut indexes = HashMap::new();
        let mut sources: Vec<(PathBuf, DatabaseRevision)> = Vec::new();
        let mut unreadable_paths: Vec<PathBuf> = Vec::new();
        for (path, acp) in paths {
            if cancel.is_cancelled() {
                return AntigravityScanResult::default();
            }
            let Ok(revision) = DatabaseRevision::read(&path) else {
                read_failures = true;
                unreadable_paths.push(path);
                continue;
            };
            let revision = DatabaseRevision {
                acp_steps: acp,
                ..revision
            };
            match indexes.entry(database_identity(&path, revision)) {
                std::collections::hash_map::Entry::Vacant(slot) => {
                    slot.insert(sources.len());
                    sources.push((path, revision));
                }
                std::collections::hash_map::Entry::Occupied(slot) => {
                    let candidate = &mut sources[*slot.get()];
                    if acp && !candidate.1.acp_steps {
                        *candidate = (path, revision);
                    }
                }
            }
        }
        // Stat-only whole-fold shortcut: when every conversation database revision, time-zone
        // signature, and pricing token match the stored fold and the sliding `since` boundary has
        // not crossed any included or excluded event, skip opening and decoding all per-conversation
        // checkpoint rows in `antigravity.sqlite3`.
        let fold_key_and_fp = (discovery_complete && !read_failures).then(|| {
            (
                whole_fold_key(&self.home),
                whole_fold_fingerprint(&sources, zone, since, now, pricing.aggregate_cache_token()),
            )
        });
        if let (Some(cp_path), Some((fold_key, fold_fp))) =
            (self.checkpoint_path.as_ref(), fold_key_and_fp.as_ref())
        {
            if let Some(bytes) = ScanStore::at(cp_path.clone()).load_result(fold_key, fold_fp) {
                if let Ok(stored) = serde_json::from_slice::<StoredAntigravityFold>(&bytes) {
                    let included_ok = stored.oldest_included.is_none_or(|t| t >= since);
                    let excluded_ok = stored.newest_excluded.is_none_or(|t| t < since);
                    if included_ok && excluded_ok && !cancel.is_cancelled() {
                        return AntigravityScanResult {
                            scan: stored.scan,
                            has_read_failures: false,
                            #[cfg(test)]
                            whole_fold_hit: true,
                        };
                    }
                }
            }
        }
        let mut checkpoint = self.checkpoint_path.clone().map(Checkpoint::open);
        if let Some(cache) = checkpoint.as_mut() {
            for path in &unreadable_paths {
                cache.keep_previous(path);
            }
        }
        let mut accumulator = DailyUsageAccumulator::new();
        let mut day_keys: HashMap<NaiveDate, String> = HashMap::new();
        let mut oldest_included: Option<f64> = None;
        let mut newest_excluded: Option<f64> = None;
        for (path, revision) in &sources {
            if cancel.is_cancelled() {
                return AntigravityScanResult::default();
            }
            let result = self.read_fold(path, *revision, checkpoint.as_mut(), cancel);
            if cancel.is_cancelled() {
                return AntigravityScanResult::default();
            }
            let events = match result {
                Some((events, false)) => Some(events),
                incomplete => {
                    read_failures = true;
                    let last_good = checkpoint.as_mut().and_then(|cache| {
                        cache.keep_previous(path);
                        cache.last_good(path, *revision).map(Arc::from)
                    });
                    last_good.or_else(|| incomplete.map(|(events, _)| events))
                }
            };
            if let Some(events) = events {
                for event in events.iter() {
                    if cancel.is_cancelled() {
                        return AntigravityScanResult::default();
                    }
                    let ts = event.timestamp_seconds as f64;
                    if ts < since {
                        newest_excluded =
                            Some(newest_excluded.map_or(ts, |current| current.max(ts)));
                    } else {
                        oldest_included =
                            Some(oldest_included.map_or(ts, |current| current.min(ts)));
                    }
                    accumulate(event, since, pricing, &mut accumulator, zone, &mut day_keys);
                }
            }
        }
        if cancel.is_cancelled() {
            return AntigravityScanResult::default();
        }
        let scan = accumulator.build();
        let scan_opt = (!scan.series.daily.is_empty()).then_some(scan);
        if let Some(checkpoint) = checkpoint.filter(|_| discovery_complete) {
            if !read_failures {
                if let Some((fold_key, fold_fp)) = fold_key_and_fp.as_ref() {
                    let stored = StoredAntigravityFold {
                        oldest_included,
                        newest_excluded,
                        scan: scan_opt.clone(),
                    };
                    if let Ok(bytes) = serde_json::to_vec(&stored) {
                        checkpoint.store().store_result(fold_key, fold_fp, &bytes);
                    }
                }
            }
            checkpoint.commit();
        }
        AntigravityScanResult {
            scan: scan_opt,
            has_read_failures: read_failures,
            #[cfg(test)]
            whole_fold_hit: false,
        }
    }

    fn read_fold(
        &self,
        path: &Path,
        revision: DatabaseRevision,
        checkpoint: Option<&mut Checkpoint>,
        cancel: &CancelToken,
    ) -> Option<(Arc<[GenerationEvent]>, bool)> {
        let disk_events = checkpoint
            .as_ref()
            .and_then(|cache| cache.read(path, revision));
        let from_checkpoint = disk_events.is_some();
        let (events, incomplete, from_cache): (Arc<[GenerationEvent]>, bool, bool) =
            if let Some(events) = disk_events {
                (events.into(), false, true)
            } else if let Some(events) = cached_events(&revision) {
                (events, false, true)
            } else {
                if cancel.is_cancelled() {
                    return None;
                }
                let (events, incomplete) = match read_database(path, revision, cancel) {
                    Ok(result) => result,
                    Err(error) => {
                        qlog!(
                            Warn,
                            host::plugin_tag("antigravity"),
                            "conversation database read failed: {error}"
                        );
                        return None;
                    }
                };
                if incomplete {
                    qlog!(
                        Warn,
                        host::plugin_tag("antigravity"),
                        "some generation records could not be accounted"
                    );
                }
                (events.into(), incomplete, false)
            };
        // Do not cache a fold whose database changed while it was being read; the next pass retries.
        // A reused fold was keyed on the revision observed at discovery, so a later change is
        // picked up by the next pass instead of discarding this pass's consistent snapshot.
        if cancel.is_cancelled()
            || (!from_cache
                && DatabaseRevision::read(path)
                    .ok()
                    .map(|current| DatabaseRevision {
                        acp_steps: revision.acp_steps,
                        ..current
                    })
                    != Some(revision))
        {
            return None;
        }
        if !incomplete {
            if let Some(cache) = checkpoint {
                cache.retain(path, revision, &events, from_checkpoint);
            }
            if let Ok(mut cache) = folds().lock() {
                cache.insert(revision, Arc::clone(&events));
            }
        }
        Some((events, incomplete))
    }

    pub fn unload_caches() {
        folds().lock().unwrap_or_else(|e| e.into_inner()).clear();
    }

    pub fn home(&self) -> &Path {
        &self.home
    }

    /// A stat-only fingerprint of every conversation database and its WAL/journal (size, times,
    /// inode). It changes whenever any Antigravity client records a turn, so callers can tell that
    /// quota may have moved without opening a database or launching anything. Covers one home, so
    /// work in one account does not relaunch `agy` for the others.
    pub fn activity_fingerprint(home: &Path) -> u64 {
        use std::hash::{Hash, Hasher};
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        for dir in roots::ConversationRoots::discover_in(home).directories {
            for path in database_files(&dir).unwrap_or_default() {
                path.hash(&mut hasher);
                let Ok(revision) = DatabaseRevision::read(&path) else {
                    continue;
                };
                for part in [Some(revision.main), revision.wal, revision.journal]
                    .into_iter()
                    .flatten()
                {
                    (part.size, part.mtime_ns, part.ctime_ns, part.dev, part.ino).hash(&mut hasher);
                }
            }
        }
        hasher.finish()
    }

    /// Silent, local-only setup probe for public builds: true when a conversation database exists
    /// under a known client root. Lists directories and file names only — no database open, no
    /// credential read, and no network access.
    pub fn has_local_history(&self) -> bool {
        roots::ConversationRoots::discover(&self.home)
            .directories
            .iter()
            .any(|dir| {
                database_files(dir)
                    .map(|paths| !paths.is_empty())
                    .unwrap_or(false)
            })
    }
}

fn cached_events(revision: &DatabaseRevision) -> Option<Arc<[GenerationEvent]>> {
    folds().lock().ok()?.get(revision)
}

#[derive(Hash, PartialEq, Eq)]
enum DatabaseIdentity {
    #[cfg(unix)]
    Inode(u64, u64),
    #[cfg(not(unix))]
    Path(PathBuf),
}

fn database_identity(_path: &Path, _revision: DatabaseRevision) -> DatabaseIdentity {
    #[cfg(unix)]
    {
        DatabaseIdentity::Inode(_revision.main.dev, _revision.main.ino)
    }
    #[cfg(not(unix))]
    {
        DatabaseIdentity::Path(fs::canonicalize(_path).unwrap_or_else(|_| _path.to_path_buf()))
    }
}

fn database_files(dir: &Path) -> std::io::Result<Vec<PathBuf>> {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let mut paths: Vec<PathBuf> = entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| {
            path.extension().is_some_and(|extension| extension == "db") && path.is_file()
        })
        .collect();
    paths.sort();
    Ok(paths)
}

fn open_readonly(
    path: &Path,
    allows_immutable_read: bool,
) -> Result<(Connection, bool), rusqlite::Error> {
    match Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY) {
        Ok(connection) => Ok((connection, false)),
        Err(error) if !allows_immutable_read => Err(error),
        Err(error) => {
            let encoded = path
                .to_string_lossy()
                .replace('%', "%25")
                .replace(' ', "%20");
            let uri = format!("file:{encoded}?immutable=1");
            Connection::open_with_flags(
                &uri,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI,
            )
            .map(|connection| (connection, true))
            .map_err(|_| error)
        }
    }
}

fn page_sql() -> String {
    format!(
        "SELECT idx, length(data) AS byte_count, \
         CASE WHEN length(data) <= {MAXIMUM_BLOB_BYTES} THEN data ELSE NULL END AS data \
         FROM gen_metadata WHERE idx > ?1 AND data IS NOT NULL ORDER BY idx LIMIT {BATCH_SIZE}"
    )
}

struct StepIndex {
    by_identity: HashMap<StepIdentity, Option<i64>>,
    legacy_by_index: HashMap<i64, i64>,
    acp: Option<acp::AcpSteps>,
    /// A steps row whose metadata was not a blob, or ACP rows that overflowed the supplement
    /// budget. The timestamp index stays usable for the readable rows; the caller marks the
    /// source incomplete instead of discarding the whole database.
    malformed_rows: bool,
}

impl StepIndex {
    fn read(
        connection: &Connection,
        include_acp: bool,
        cancel: &CancelToken,
    ) -> Result<Option<Self>, rusqlite::Error> {
        let has_steps = connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('steps') WHERE name = 'metadata') \
             AND EXISTS(SELECT 1 FROM pragma_table_info('steps') WHERE name = 'idx' AND pk = 1) \
             AND (SELECT COUNT(*) FROM pragma_table_info('steps') WHERE pk > 0) = 1",
            [],
            |row| row.get::<_, bool>(0),
        )?;
        if !has_steps {
            return Ok(None);
        }
        let mut index = StepIndex {
            by_identity: HashMap::new(),
            legacy_by_index: HashMap::new(),
            acp: include_acp.then(acp::AcpSteps::default),
            malformed_rows: false,
        };
        let sql = format!(
            "SELECT idx, metadata FROM steps WHERE length(metadata) BETWEEN 1 AND {MAXIMUM_BLOB_BYTES} ORDER BY idx"
        );
        let mut statement = connection.prepare(&sql)?;
        let mut rows = statement.query([])?;
        while let Some(row) = rows.next()? {
            if cancel.is_cancelled() {
                return Ok(None);
            }
            let idx: i64 = row.get(0)?;
            let blob = match row.get_ref(1)? {
                rusqlite::types::ValueRef::Blob(blob) => blob,
                _ => {
                    index.malformed_rows = true;
                    continue;
                }
            };
            let Some((identity, timestamp)) = proto::step_identity_timestamp(blob) else {
                continue;
            };
            if index.acp.is_some() {
                // The supplement is auxiliary: overflowing its budget drops only the
                // supplement, never the measured generation rows.
                if index
                    .acp
                    .as_mut()
                    .expect("checked above")
                    .record(&identity, timestamp, blob)
                    .is_err()
                {
                    index.acp = None;
                    index.malformed_rows = true;
                }
            }
            if identity.uuid.is_none() && identity.bot_id.is_none() {
                index.legacy_by_index.insert(idx, timestamp);
            } else {
                index
                    .by_identity
                    .entry(identity)
                    .and_modify(|slot| {
                        *slot = match *slot {
                            Some(previous) => Some(previous.min(timestamp)),
                            None => None,
                        };
                    })
                    .or_insert(Some(timestamp));
            }
        }
        Ok(Some(index))
    }

    fn timestamp(&self, idx: i64, blob: &[u8]) -> Option<i64> {
        let identity = proto::generation_identity(blob)?;
        if identity.uuid.is_none() && identity.bot_id.is_none() {
            self.legacy_by_index.get(&idx).copied()
        } else {
            self.by_identity.get(&identity).copied().flatten()
        }
    }
}

fn read_database(
    path: &Path,
    revision: DatabaseRevision,
    cancel: &CancelToken,
) -> Result<(Vec<GenerationEvent>, bool), rusqlite::Error> {
    let (connection, _immutable) = open_readonly(path, revision.allows_immutable_read())?;
    let transaction = connection.unchecked_transaction()?;
    let mut steps = StepIndex::read(&transaction, revision.acp_steps, cancel)?;
    let mut acp = steps.as_mut().and_then(|index| index.acp.take());
    // Row-level damage (a non-blob steps row, an exhausted ACP supplement budget, a generation
    // row stored as text/a number, or an unprojectable oversized record) marks the fold
    // incomplete so the caller prefers the last-good checkpoint, but the readable rows still
    // count as a lower bound. Only generation rows whose identity cannot be attributed also
    // suppress the ACP supplement, because a mirrored step cannot be proven disjoint from them.
    let mut incomplete = steps.as_ref().is_some_and(|index| index.malformed_rows);
    let mut suppress_acp_supplement = false;
    let sql = page_sql();
    let mut statement = transaction.prepare(&sql)?;
    let mut last_index: i64 = -1;
    let mut events = Vec::new();
    while !cancel.is_cancelled() {
        let mut rows = statement.query(params![last_index])?;
        let mut count = 0;
        while let Some(row) = rows.next()? {
            if cancel.is_cancelled() {
                break;
            }
            let idx: i64 = row.get(0)?;
            if idx <= last_index {
                return Err(rusqlite::Error::InvalidQuery);
            }
            last_index = idx;
            count += 1;
            let projected;
            let blob = match row.get_ref(2)? {
                rusqlite::types::ValueRef::Blob(blob) => blob,
                rusqlite::types::ValueRef::Null => {
                    let byte_count: i64 = row.get(1)?;
                    if byte_count <= MAXIMUM_BLOB_BYTES {
                        incomplete = true;
                        suppress_acp_supplement = true;
                        continue;
                    }
                    projected =
                        match projection::read_projection(&transaction, idx, byte_count as usize) {
                            Ok(Some(blob)) => blob,
                            Ok(None) | Err(projection::ProjectionError::Invalid) => {
                                incomplete = true;
                                suppress_acp_supplement = true;
                                continue;
                            }
                            Err(projection::ProjectionError::Sqlite(error)) => return Err(error),
                        };
                    projected.as_slice()
                }
                _ => {
                    incomplete = true;
                    suppress_acp_supplement = true;
                    continue;
                }
            };
            if let Some(event) = proto::generation_event_with_timestamp(blob, || {
                steps.as_ref()?.timestamp(idx, blob)
            }) {
                if acp.is_some() {
                    match proto::generation_identity(blob).and_then(|identity| identity.bot_id) {
                        Some(bot_id) => acp
                            .as_mut()
                            .expect("checked above")
                            .remove_generation(&bot_id),
                        // Without a generation identity its step mirror cannot safely be ruled out.
                        None => acp = None,
                    }
                }
                events.push(event);
            }
        }
        if count < BATCH_SIZE {
            break;
        }
    }
    if !suppress_acp_supplement && !cancel.is_cancelled() {
        if let Some(acp) = acp {
            events.extend(acp.into_events());
        }
    }
    Ok((events, incomplete))
}

fn accumulate(
    event: &GenerationEvent,
    since: f64,
    pricing: &ModelPricing,
    accumulator: &mut DailyUsageAccumulator,
    zone: DayZone,
    day_keys: &mut HashMap<NaiveDate, String>,
) {
    if (event.timestamp_seconds as f64) < since {
        return;
    }
    let input_and_cached = event.input_tokens.checked_add(event.cache_read_tokens);
    let total = input_and_cached.and_then(|value| value.checked_add(event.output_tokens));
    let Some(total) = total.filter(|&value| value > 0) else {
        return;
    };
    // A timestamp with no calendar date is corrupt (measured records carry ordinary epoch
    // seconds); exclude the row rather than inventing a year-zero bucket in the dated series.
    let Some(date) = zone.local_date(event.timestamp_seconds as f64) else {
        return;
    };
    let day = day_keys
        .entry(date)
        .or_insert_with(|| format_day(date))
        .as_str();
    let tokens = TokenBreakdown {
        input: event.input_tokens,
        cache_read: event.cache_read_tokens,
        output: event.output_tokens,
        ..Default::default()
    };
    let estimate = pricing.estimated_cost_dollars(
        &event.model,
        &tokens,
        Some(event.timestamp_seconds as f64),
        true,
    );
    accumulator.record_api_estimate(day, estimate, total);
    let timestamp = event.timestamp_seconds as f64;
    accumulator.place_in_hour(day, timestamp, zone, total, estimate, true);
    match estimate {
        Some(cost) => accumulator.add(day, total, Some(cost), &event.model),
        None => {
            accumulator.add_unknown_model(day, &event.model);
            accumulator.add(day, total, None, &event.model);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pricing::{ModelRates, PricingCatalog, PricingSupplement};
    use tempfile::TempDir;

    #[test]
    fn activity_fingerprint_moves_only_when_a_database_changes() {
        let home = TempDir::new().unwrap();
        let conversations = home.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let db = conversations.join("a.db");
        fs::write(&db, b"one").unwrap();
        let before = AntigravityScanner::activity_fingerprint(home.path());
        assert_eq!(
            before,
            AntigravityScanner::activity_fingerprint(home.path())
        );
        fs::write(conversations.join("a.db-wal"), b"turn").unwrap();
        assert_ne!(
            before,
            AntigravityScanner::activity_fingerprint(home.path())
        );
    }

    fn pricing() -> ModelPricing {
        let mut entries = HashMap::new();
        entries.insert(
            "gemini-2.5-flash".to_string(),
            ModelRates::new(1.0, 2.0, 1.0, 0.1),
        );
        ModelPricing::new(
            PricingSupplement::default(),
            PricingCatalog::from_entries(entries),
            PricingCatalog::default(),
            PricingCatalog::default(),
            None,
        )
    }

    fn seed(path: &Path, rows: &[(i64, Option<Vec<u8>>)]) {
        let connection = Connection::open(path).unwrap();
        connection
            .execute(
                "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)",
                [],
            )
            .unwrap();
        for (idx, data) in rows {
            connection
                .execute(
                    "INSERT INTO gen_metadata (idx, data) VALUES (?1, ?2)",
                    params![idx, data],
                )
                .unwrap();
        }
    }

    fn measured_oversized_blob(timestamp: u64) -> Vec<u8> {
        let mut blob = proto::encode_generation_blob("gemini-2.5-flash", 10, 20, 7, 3, timestamp);
        let padding_len = MAXIMUM_BLOB_BYTES as usize + 1;
        blob.extend(proto::encode_varint(99 << 3 | 2));
        blob.extend(proto::encode_varint(padding_len as u64));
        blob.resize(blob.len() + padding_len, 7);
        blob
    }

    fn malformed_oversized_blob() -> Vec<u8> {
        vec![0xffu8; MAXIMUM_BLOB_BYTES as usize + 1]
    }

    fn generation_with_bot(bot_id: &str, input: u64, output: u64, timestamp: u64) -> Vec<u8> {
        let mut usage = Vec::new();
        usage.extend(proto::encode_varint_field(2, input));
        usage.extend(proto::encode_varint_field(3, output));
        usage.extend(proto::encode_bytes_field(7, bot_id.as_bytes()));
        let wall = proto::encode_varint_field(1, timestamp);
        let timing = proto::encode_bytes_field(4, &wall);
        let mut wrapped = Vec::new();
        wrapped.extend(proto::encode_bytes_field(19, b"gemini-2.5-flash"));
        wrapped.extend(proto::encode_bytes_field(4, &usage));
        wrapped.extend(proto::encode_bytes_field(9, &timing));
        proto::encode_bytes_field(1, &wrapped)
    }

    fn acp_step(bot_id: &str, uuid: &str, input: u64, output: u64, timestamp: u64) -> Vec<u8> {
        let mut usage = Vec::new();
        usage.extend(proto::encode_bytes_field(7, bot_id.as_bytes()));
        usage.extend(proto::encode_varint_field(2, input));
        usage.extend(proto::encode_varint_field(3, output));
        let wall = proto::encode_varint_field(1, timestamp);
        let mut step = Vec::new();
        step.extend(proto::encode_bytes_field(1, &wall));
        step.extend(proto::encode_bytes_field(9, &usage));
        step.extend(proto::encode_bytes_field(12, uuid.as_bytes()));
        step
    }

    fn seed_steps(connection: &Connection, rows: &[(i64, Vec<u8>)]) {
        connection
            .execute(
                "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB)",
                [],
            )
            .unwrap();
        for (idx, data) in rows {
            connection
                .execute(
                    "INSERT INTO steps (idx, metadata) VALUES (?1, ?2)",
                    params![idx, data],
                )
                .unwrap();
        }
    }

    fn seed_acp_shape(path: &Path, timestamp: u64) {
        seed(
            path,
            &[(1, Some(generation_with_bot("bot-1", 10, 5, timestamp)))],
        );
        let connection = Connection::open(path).unwrap();
        seed_steps(
            &connection,
            &[
                (9, acp_step("bot-1", "uuid-1", 10, 5, timestamp)),
                (10, acp_step("bot-2", "uuid-2", 20, 10, timestamp)),
                (11, acp_step("bot-2", "uuid-2", 20, 10, timestamp)),
            ],
        );
    }

    #[test]
    fn cached_generation_events_follow_the_current_calendar() {
        let dir = TempDir::new().unwrap();
        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let timestamp = 1_800_000_000u64 - (1_800_000_000u64 % 86_400) + 60;
        seed(
            &database,
            &[(
                1,
                Some(proto::encode_generation_blob(
                    "gemini-2.5-flash",
                    10,
                    20,
                    7,
                    3,
                    timestamp,
                )),
            )],
        );
        let scanner = AntigravityScanner::with_home(dir.path().to_path_buf());
        let cancel = CancelToken::new();
        let pricing = pricing();
        let now = timestamp as f64 + 60.0;
        let utc = scanner.scan_in_zone(30, now, &pricing, &cancel, DayZone::utc());
        let west = scanner.scan_in_zone(
            30,
            now,
            &pricing,
            &cancel,
            DayZone::fixed_east(-3600).unwrap(),
        );
        let utc = utc.scan.unwrap().series.daily;
        let west = west.scan.unwrap().series.daily;
        assert_eq!(utc.len(), 1);
        assert_eq!(west.len(), 1);
        assert_ne!(utc[0].date, west[0].date);
        assert_eq!(utc[0].total_tokens, west[0].total_tokens);
    }

    #[test]
    fn scans_generation_blobs_with_pricing_and_unknown_models() {
        let dir = TempDir::new().unwrap();
        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let timestamp = 1_800_000_000u64;
        seed(
            &database,
            &[
                (
                    1,
                    Some(proto::encode_generation_blob(
                        "gemini-2.5-flash",
                        10,
                        20,
                        7,
                        3,
                        timestamp,
                    )),
                ),
                (
                    2,
                    Some(proto::encode_generation_blob(
                        "mystery-model",
                        0,
                        5,
                        1,
                        0,
                        timestamp,
                    )),
                ),
                (3, None),
            ],
        );
        let scanner = AntigravityScanner::with_home(dir.path().to_path_buf());
        let result = scanner.scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new());
        assert!(!result.has_read_failures);
        let scan = result.scan.expect("scan");
        assert_eq!(scan.series.daily.len(), 1);
        assert_eq!(scan.series.daily[0].total_tokens, 46);
        assert!(scan.series.daily[0].cost_usd.unwrap() > 0.0);
        assert_eq!(
            scan.unknown_models_by_day
                .values()
                .flatten()
                .next()
                .map(String::as_str),
            Some("mystery-model")
        );

        // A second scan reuses the fold cache; the result stays identical.
        let again = scanner.scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new());
        assert_eq!(again.scan.unwrap().series, scan.series);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn checkpoint_survives_a_worker_restart_and_observes_wal_edits_and_database_removal() {
        let dir = TempDir::new().unwrap();
        let conversations = dir
            .path()
            .join(".gemini")
            .join("antigravity")
            .join("conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let checkpoint_path = dir.path().join("engine-cache/antigravity.sqlite3");
        let timestamp = 1_800_000_000u64;
        let blob =
            |tokens| proto::encode_generation_blob("gemini-2.5-flash", tokens, 0, 0, 0, timestamp);
        seed(&database, &[(1, Some(blob(10)))]);
        let writer = Connection::open(&database).unwrap();
        writer.pragma_update(None, "journal_mode", "WAL").unwrap();
        writer
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 1",
                params![blob(20)],
            )
            .unwrap();

        let scan = || {
            AntigravityScanner {
                home: dir.path().to_path_buf(),
                checkpoint_path: Some(checkpoint_path.clone()),
            }
            .scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new())
        };
        let cold = scan().scan.unwrap();
        let revision = DatabaseRevision::read(&database).unwrap();
        assert!(!revision.allows_immutable_read());
        let checkpoint = Checkpoint::open(checkpoint_path.clone());
        assert_eq!(
            checkpoint.read(&database, revision).unwrap()[0].input_tokens,
            20
        );
        AntigravityScanner::unload_caches();
        let warm = scan();
        assert!(!warm.has_read_failures);
        assert_eq!(warm.scan.unwrap().series, cold.series);

        writer
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 1",
                params![blob(30)],
            )
            .unwrap();
        let edited = DatabaseRevision::read(&database).unwrap();
        assert_eq!(edited.main, revision.main);
        assert!(checkpoint.read(&database, edited).is_none());
        assert_eq!(scan().scan.unwrap().series.daily[0].total_tokens, 30);

        drop(writer);
        fs::remove_file(&database).unwrap();
        assert!(scan().scan.is_none());
        assert!(Checkpoint::open(checkpoint_path)
            .read(&database, edited)
            .is_none());
    }

    #[test]
    fn missing_roots_are_empty_not_failures_and_broken_database_is_a_failure() {
        let dir = TempDir::new().unwrap();
        let scanner = AntigravityScanner::with_home(dir.path().to_path_buf());
        let empty = scanner.scan(
            30,
            1_800_000_000.0,
            &ModelPricing::default(),
            &CancelToken::new(),
        );
        assert!(empty.scan.is_none());
        assert!(!empty.has_read_failures);

        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        fs::write(conversations.join("broken.db"), b"not sqlite").unwrap();
        let broken = scanner.scan(
            30,
            1_800_000_000.0,
            &ModelPricing::default(),
            &CancelToken::new(),
        );
        assert!(broken.scan.is_none());
        assert!(broken.has_read_failures);
    }

    #[test]
    fn scans_every_local_conversation_root() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let timestamp = 1_800_000_000u64;
        let native = dir.path().join(".gemini/antigravity/conversations");
        let xdg = dir.path().join(roots::XDG_CONVERSATIONS_SUBPATH);
        let t3 = dir
            .path()
            .join(roots::T3_PROFILES_ROOT_SUBPATH)
            .join("instance-a/antigravity-acp/conversations");
        for (root, tokens) in [(&native, 11u64), (&xdg, 300), (&t3, 50_000)] {
            fs::create_dir_all(root).unwrap();
            seed(
                &root.join("session.db"),
                &[(
                    1,
                    Some(proto::encode_generation_blob(
                        "gemini-2.5-flash",
                        tokens,
                        0,
                        0,
                        0,
                        timestamp,
                    )),
                )],
            );
        }
        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            timestamp as f64 + 60.0,
            &pricing(),
            &CancelToken::new(),
        );
        assert!(!result.has_read_failures);
        let scan = result.scan.expect("scan");
        assert_eq!(scan.series.daily.len(), 1);
        assert_eq!(scan.series.daily[0].total_tokens, 11 + 300 + 50_000);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn deduplicates_a_store_reached_by_multiple_roots() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let timestamp = 1_800_000_000u64;
        let native = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&native).unwrap();
        seed(
            &native.join("session.db"),
            &[(
                1,
                Some(proto::encode_generation_blob(
                    "gemini-2.5-flash",
                    9_000_000,
                    0,
                    0,
                    0,
                    timestamp,
                )),
            )],
        );
        let t3_parent = dir
            .path()
            .join(roots::T3_PROFILES_ROOT_SUBPATH)
            .join("alias/antigravity-acp");
        fs::create_dir_all(&t3_parent).unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&native, t3_parent.join("conversations")).unwrap();

        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            timestamp as f64 + 60.0,
            &pricing(),
            &CancelToken::new(),
        );
        assert!(!result.has_read_failures);
        let scan = result.scan.expect("scan");
        assert_eq!(scan.series.daily.len(), 1);
        assert_eq!(scan.series.daily[0].total_tokens, 9_000_000);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn oversized_generation_projection_is_checkpointed_and_survives_restart() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir
            .path()
            .join(".gemini")
            .join("antigravity")
            .join("conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let checkpoint_path = dir.path().join("usage-accounting/antigravity.sqlite3");
        let timestamp = 1_800_000_000u64;
        seed(
            &database,
            &[
                (
                    1,
                    Some(proto::encode_generation_blob(
                        "gemini-2.5-flash",
                        10,
                        20,
                        7,
                        3,
                        timestamp,
                    )),
                ),
                (2, Some(measured_oversized_blob(timestamp))),
            ],
        );
        let scan = || {
            AntigravityScanner {
                home: dir.path().to_path_buf(),
                checkpoint_path: Some(checkpoint_path.clone()),
            }
            .scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new())
        };

        let cold_result = scan();
        assert!(!cold_result.has_read_failures);
        let cold = cold_result.scan.expect("scan");
        assert_eq!(
            cold.series
                .daily
                .iter()
                .map(|day| day.total_tokens)
                .sum::<i64>(),
            2 * (10 + 20 + 7 + 3)
        );
        let revision = DatabaseRevision::read(&database).unwrap();
        assert!(revision.allows_immutable_read());
        let events = Checkpoint::open(checkpoint_path.clone())
            .read(&database, revision)
            .expect("checkpoint");
        assert_eq!(events.len(), 2);
        assert!(events.iter().all(|event| {
            event.input_tokens == 10 + 20
                && event.cache_read_tokens == 3
                && event.output_tokens == 7
        }));

        AntigravityScanner::unload_caches();
        let warm_result = scan();
        assert!(!warm_result.has_read_failures);
        assert_eq!(warm_result.scan.expect("warm scan"), cold);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn changed_unreadable_database_uses_same_file_checkpoint_until_repaired() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir
            .path()
            .join(".gemini")
            .join("antigravity")
            .join("conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database_a = conversations.join("a.db");
        let database_b = conversations.join("b.db");
        let checkpoint_path = dir
            .path()
            .join("engine-cache/antigravity/conversations.sqlite3");
        let timestamp = 1_800_000_000u64;
        let blob =
            |tokens| proto::encode_generation_blob("gemini-2.5-flash", tokens, 0, 0, 0, timestamp);
        seed(&database_a, &[(1, Some(blob(10)))]);
        seed(&database_b, &[(1, Some(blob(20)))]);
        let writer_a = Connection::open(&database_a).unwrap();
        writer_a.pragma_update(None, "journal_mode", "WAL").unwrap();
        writer_a
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 1",
                params![blob(10)],
            )
            .unwrap();
        let scan = || {
            AntigravityScanner {
                home: dir.path().to_path_buf(),
                checkpoint_path: Some(checkpoint_path.clone()),
            }
            .scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new())
        };

        let initial = scan();
        assert!(!initial.has_read_failures);
        assert_eq!(initial.scan.unwrap().series.daily[0].total_tokens, 30);
        let original_a = DatabaseRevision::read(&database_a).unwrap();

        writer_a
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 1",
                params![malformed_oversized_blob()],
            )
            .unwrap();
        Connection::open(&database_b)
            .unwrap()
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 1",
                params![blob(40)],
            )
            .unwrap();
        let damaged_a = DatabaseRevision::read(&database_a).unwrap();
        let damaged = scan();
        assert!(damaged.has_read_failures);
        assert_eq!(damaged.scan.unwrap().series.daily[0].total_tokens, 50);

        let checkpoint = Checkpoint::open(checkpoint_path.clone());
        assert_eq!(
            checkpoint.read(&database_a, original_a).unwrap()[0].input_tokens,
            10
        );
        assert!(checkpoint.read(&database_a, damaged_a).is_none());
        let current_b = DatabaseRevision::read(&database_b).unwrap();
        assert_eq!(
            checkpoint.read(&database_b, current_b).unwrap()[0].input_tokens,
            40
        );
        drop(checkpoint);

        AntigravityScanner::unload_caches();
        let reread = scan();
        assert!(reread.has_read_failures);
        assert_eq!(reread.scan.unwrap().series.daily[0].total_tokens, 50);

        writer_a
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 1",
                params![blob(60)],
            )
            .unwrap();
        let repaired = scan();
        assert!(!repaired.has_read_failures);
        assert_eq!(repaired.scan.unwrap().series.daily[0].total_tokens, 100);
        let repaired_a = DatabaseRevision::read(&database_a).unwrap();
        assert_eq!(
            Checkpoint::open(checkpoint_path)
                .read(&database_a, repaired_a)
                .unwrap()[0]
                .input_tokens,
            60
        );
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn first_incomplete_scan_keeps_fresh_sibling_without_bad_checkpoint() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let bad = conversations.join("bad.db");
        let good = conversations.join("good.db");
        let checkpoint_path = dir
            .path()
            .join("engine-cache/antigravity/conversations.sqlite3");
        let timestamp = 1_800_000_000u64;
        seed(&bad, &[(1, Some(malformed_oversized_blob()))]);
        seed(
            &good,
            &[(
                1,
                Some(proto::encode_generation_blob(
                    "gemini-2.5-flash",
                    11,
                    0,
                    0,
                    0,
                    timestamp,
                )),
            )],
        );

        let result = AntigravityScanner {
            home: dir.path().to_path_buf(),
            checkpoint_path: Some(checkpoint_path.clone()),
        }
        .scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new());
        assert!(result.has_read_failures);
        assert_eq!(result.scan.unwrap().series.daily[0].total_tokens, 11);
        let bad_revision = DatabaseRevision::read(&bad).unwrap();
        assert!(Checkpoint::open(checkpoint_path)
            .read(&bad, bad_revision)
            .is_none());
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn cached_fold_is_kept_when_source_changes_after_discovery_revision() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir
            .path()
            .join(".gemini")
            .join("antigravity")
            .join("conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let checkpoint_path = dir.path().join("usage-accounting/antigravity.sqlite3");
        let timestamp = 1_800_000_000u64;
        let blob =
            |tokens| proto::encode_generation_blob("gemini-2.5-flash", tokens, 0, 0, 0, timestamp);
        seed(&database, &[(1, Some(blob(10)))]);
        let scanner = AntigravityScanner {
            home: dir.path().to_path_buf(),
            checkpoint_path: Some(checkpoint_path.clone()),
        };
        let cold = scanner.scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new());
        assert!(!cold.has_read_failures);
        assert_eq!(cold.scan.unwrap().series.daily[0].total_tokens, 10);
        let discovered = DatabaseRevision::read(&database).unwrap();

        // A turn lands after the scan observed this revision but before the fold is reused.
        // The reused fold is a consistent snapshot of the observed revision — the same events
        // the last-good fallback would serve — so it must not be discarded as a torn read.
        Connection::open(&database)
            .unwrap()
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 1",
                params![blob(99)],
            )
            .unwrap();
        assert!(DatabaseRevision::read(&database).unwrap() != discovered);

        // Require the saved checkpoint; parallel tests may clear the shared memory fold cache.
        AntigravityScanner::unload_caches();
        let mut checkpoint = Checkpoint::open(checkpoint_path.clone());
        let reused = scanner.read_fold(
            &database,
            discovered,
            Some(&mut checkpoint),
            &CancelToken::new(),
        );
        let (events, incomplete) = reused.expect("cached fold for the observed revision");
        assert!(!incomplete);
        assert_eq!(events[0].input_tokens, 10);

        // The next pass observes the new revision and reads the database afresh.
        let next = scanner.scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new());
        assert!(!next.has_read_failures);
        assert_eq!(next.scan.unwrap().series.daily[0].total_tokens, 99);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn t3_acp_steps_supplement_generation_rows_without_double_counting() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let native = dir.path().join(".gemini/antigravity/conversations");
        let t3 = dir
            .path()
            .join(roots::T3_PROFILES_ROOT_SUBPATH)
            .join("instance/antigravity-acp/conversations");
        fs::create_dir_all(&native).unwrap();
        fs::create_dir_all(&t3).unwrap();
        let timestamp = 1_800_000_000u64;
        let native_db = native.join("session.db");
        let acp_db = t3.join("session.db");
        seed_acp_shape(&native_db, timestamp);
        let checkpoint_path = dir.path().join("usage-accounting/antigravity.sqlite3");
        let scan = || {
            AntigravityScanner {
                home: dir.path().to_path_buf(),
                checkpoint_path: Some(checkpoint_path.clone()),
            }
            .scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new())
        };

        let native_only = scan().scan.expect("native scan");
        assert_eq!(native_only.series.daily[0].total_tokens, 15);
        seed_acp_shape(&acp_db, timestamp);
        AntigravityScanner::unload_caches();
        let combined_result = scan();
        assert!(!combined_result.has_read_failures);
        let combined = combined_result.scan.expect("combined scan");
        assert_eq!(combined.series.daily[0].total_tokens, 60);
        let unknown_tokens: i64 = combined
            .model_usage
            .as_ref()
            .expect("model usage")
            .daily
            .iter()
            .flat_map(|day| day.models.iter())
            .filter(|model| model.model == GenerationEvent::UNKNOWN_MODEL)
            .map(|model| model.total_tokens)
            .sum();
        assert_eq!(unknown_tokens, 30);
        let revision = DatabaseRevision {
            acp_steps: true,
            ..DatabaseRevision::read(&acp_db).unwrap()
        };
        let events = Checkpoint::open(checkpoint_path.clone())
            .read(&fs::canonicalize(&acp_db).unwrap(), revision)
            .expect("ACP checkpoint");
        assert_eq!(events.len(), 2);
        assert!(events
            .iter()
            .any(|event| event.input_tokens == 10 && event.output_tokens == 5));
        assert!(events.iter().any(|event| {
            event.input_tokens == 20
                && event.output_tokens == 10
                && event.model == GenerationEvent::UNKNOWN_MODEL
        }));
        AntigravityScanner::unload_caches();
        assert_eq!(scan().scan.expect("warm scan"), combined);

        Connection::open(&acp_db)
            .unwrap()
            .execute(
                "INSERT INTO gen_metadata (idx, data) VALUES (2, ?1)",
                params![generation_with_bot("bot-2", 25, 10, timestamp)],
            )
            .unwrap();
        let authoritative = scan().scan.expect("authoritative scan");
        assert_eq!(authoritative.series.daily[0].total_tokens, 65);
        assert!(authoritative.unknown_models_by_day.is_empty());
        let refreshed_revision = DatabaseRevision {
            acp_steps: true,
            ..DatabaseRevision::read(&acp_db).unwrap()
        };
        let refreshed = Checkpoint::open(checkpoint_path)
            .read(&fs::canonicalize(&acp_db).unwrap(), refreshed_revision)
            .expect("refreshed ACP checkpoint");
        assert_eq!(refreshed.len(), 2);
        assert!(refreshed
            .iter()
            .any(|event| event.input_tokens == 25 && event.output_tokens == 10));
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn acp_conflicting_or_unresolved_mirrors_do_not_overcount() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let timestamp = 1_800_000_000u64;
        let t3_root = dir.path().join(roots::T3_PROFILES_ROOT_SUBPATH);

        let conflict_dir = t3_root.join("conflict/antigravity-acp/conversations");
        fs::create_dir_all(&conflict_dir).unwrap();
        let conflict_db = conflict_dir.join("session.db");
        seed(
            &conflict_db,
            &[(1, Some(generation_with_bot("bot-1", 7, 0, timestamp)))],
        );
        let conflict = Connection::open(&conflict_db).unwrap();
        seed_steps(
            &conflict,
            &[
                (10, acp_step("bot-2", "uuid-2", 20, 10, timestamp)),
                (11, acp_step("bot-2", "uuid-2", 21, 10, timestamp)),
            ],
        );

        let unresolved_dir = t3_root.join("unresolved/antigravity-acp/conversations");
        fs::create_dir_all(&unresolved_dir).unwrap();
        let unresolved_db = unresolved_dir.join("session.db");
        seed(
            &unresolved_db,
            &[(
                1,
                Some(proto::encode_generation_blob(
                    "gemini-2.5-flash",
                    0,
                    5,
                    0,
                    0,
                    timestamp,
                )),
            )],
        );
        let unresolved = Connection::open(&unresolved_db).unwrap();
        seed_steps(
            &unresolved,
            &[
                (10, acp_step("bot-4", "uuid-4", 20, 10, timestamp)),
                (11, acp_step("bot-4", "uuid-4", 20, 10, timestamp)),
            ],
        );

        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            timestamp as f64 + 60.0,
            &pricing(),
            &CancelToken::new(),
        );
        assert!(!result.has_read_failures);
        assert_eq!(result.scan.unwrap().series.daily[0].total_tokens, 12);
        AntigravityScanner::unload_caches();
    }

    #[cfg(unix)]
    #[test]
    fn explicit_t3_acp_classification_wins_a_native_hard_link_alias() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let native = dir.path().join(".gemini/antigravity/conversations");
        let t3 = dir
            .path()
            .join(roots::T3_PROFILES_ROOT_SUBPATH)
            .join("instance/antigravity-acp/conversations");
        fs::create_dir_all(&native).unwrap();
        fs::create_dir_all(&t3).unwrap();
        let timestamp = 1_800_000_000u64;
        let acp_db = t3.join("session.db");
        let native_alias = native.join("alias.db");
        seed_acp_shape(&acp_db, timestamp);
        fs::hard_link(&acp_db, &native_alias).unwrap();

        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            timestamp as f64 + 60.0,
            &pricing(),
            &CancelToken::new(),
        );
        assert!(!result.has_read_failures);
        assert_eq!(result.scan.unwrap().series.daily[0].total_tokens, 45);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn no_conversation_roots_yields_no_scan_without_failure() {
        let dir = TempDir::new().unwrap();
        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            1_800_000_000.0,
            &pricing(),
            &CancelToken::new(),
        );
        assert!(result.scan.is_none());
        assert!(!result.has_read_failures);
    }

    #[test]
    fn non_blob_generation_rows_mark_source_incomplete_without_losing_siblings() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let checkpoint_path = dir.path().join("usage-accounting/antigravity.sqlite3");
        let timestamp = 1_800_000_000u64;
        let blob =
            |tokens| proto::encode_generation_blob("gemini-2.5-flash", tokens, 0, 0, 0, timestamp);
        seed(&database, &[(1, Some(blob(10))), (4, Some(blob(20)))]);
        let writer = Connection::open(&database).unwrap();
        writer
            .execute(
                "INSERT INTO gen_metadata VALUES (2, ?1)",
                params!["garbage"],
            )
            .unwrap();
        writer
            .execute("INSERT INTO gen_metadata VALUES (3, 42)", [])
            .unwrap();
        let scan = || {
            AntigravityScanner {
                home: dir.path().to_path_buf(),
                checkpoint_path: Some(checkpoint_path.clone()),
            }
            .scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new())
        };

        // One text row and one integer row must not discard the readable generations around
        // them: the fresh rows count as a lower bound and the source is marked incomplete.
        let damaged = scan();
        assert!(damaged.has_read_failures);
        assert_eq!(damaged.scan.unwrap().series.daily[0].total_tokens, 30);
        let damaged_revision = DatabaseRevision::read(&database).unwrap();
        assert!(
            Checkpoint::open(checkpoint_path.clone())
                .read(&database, damaged_revision)
                .is_none(),
            "an incomplete fold must not be checkpointed"
        );

        writer
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 2",
                params![blob(5)],
            )
            .unwrap();
        writer
            .execute(
                "UPDATE gen_metadata SET data = ?1 WHERE idx = 3",
                params![blob(7)],
            )
            .unwrap();
        let repaired = scan();
        assert!(!repaired.has_read_failures);
        assert_eq!(repaired.scan.unwrap().series.daily[0].total_tokens, 42);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn non_blob_steps_row_marks_source_incomplete_without_losing_the_generation() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let timestamp = 1_800_000_000u64;
        seed(
            &database,
            &[(
                1,
                Some(proto::encode_generation_blob(
                    "gemini-2.5-flash",
                    10,
                    0,
                    0,
                    0,
                    timestamp,
                )),
            )],
        );
        let writer = Connection::open(&database).unwrap();
        seed_steps(
            &writer,
            &[(9, acp_step("bot-1", "uuid-1", 10, 5, timestamp))],
        );
        writer
            .execute("INSERT INTO steps VALUES (10, ?1)", params!["garbage"])
            .unwrap();
        let scanner = AntigravityScanner::with_home(dir.path().to_path_buf());

        // The generations carry embedded dates, so the malformed steps row is auxiliary
        // damage: it marks the source incomplete instead of discarding the database.
        let damaged = scanner.scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new());
        assert!(damaged.has_read_failures);
        assert_eq!(damaged.scan.unwrap().series.daily[0].total_tokens, 10);

        writer
            .execute("DELETE FROM steps WHERE idx = 10", [])
            .unwrap();
        let repaired = scanner.scan(30, timestamp as f64 + 60.0, &pricing(), &CancelToken::new());
        assert!(!repaired.has_read_failures);
        assert_eq!(repaired.scan.unwrap().series.daily[0].total_tokens, 10);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn absurd_token_counts_and_undateable_timestamps_are_excluded() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("session.db");
        let timestamp = 1_800_000_000u64;
        seed(
            &database,
            &[
                (
                    1,
                    Some(proto::encode_generation_blob(
                        "gemini-2.5-flash",
                        10,
                        0,
                        0,
                        0,
                        timestamp,
                    )),
                ),
                (
                    2,
                    Some(proto::encode_generation_blob(
                        "gemini-2.5-flash",
                        9_000_000_000_000_000_000,
                        0,
                        0,
                        0,
                        timestamp,
                    )),
                ),
                (
                    3,
                    Some(proto::encode_generation_blob(
                        "gemini-2.5-flash",
                        20,
                        0,
                        0,
                        0,
                        10_000_000_000_000,
                    )),
                ),
            ],
        );
        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            timestamp as f64 + 60.0,
            &pricing(),
            &CancelToken::new(),
        );
        let scan = result.scan.expect("scan");
        assert_eq!(scan.series.daily.len(), 1);
        assert_ne!(scan.series.daily[0].date, "0000-00-00");
        assert_eq!(scan.series.daily[0].total_tokens, 10);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn acp_supplement_budget_overflow_drops_only_the_supplement() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let t3 = dir
            .path()
            .join(roots::T3_PROFILES_ROOT_SUBPATH)
            .join("instance/antigravity-acp/conversations");
        fs::create_dir_all(&t3).unwrap();
        let database = t3.join("session.db");
        let timestamp = 1_800_000_000u64;
        seed(
            &database,
            &[(1, Some(generation_with_bot("bot-gen", 10, 5, timestamp)))],
        );
        // Each distinct bot costs ~200 KiB of supplement budget (a 100 KiB bot id, counted
        // twice in the budget model), so 48 rows overflow the 8 MiB cap. Before the fix the
        // overflow failed the whole database read; now only the supplement is dropped.
        let padding = "x".repeat(100_000);
        let rows: Vec<(i64, Vec<u8>)> = (0..48)
            .map(|i| {
                (
                    100 + i,
                    acp_step(
                        &format!("{padding}-{i}"),
                        &format!("uuid-{i}"),
                        20,
                        10,
                        timestamp,
                    ),
                )
            })
            .collect();
        seed_steps(&Connection::open(&database).unwrap(), &rows);

        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            timestamp as f64 + 60.0,
            &pricing(),
            &CancelToken::new(),
        );
        assert!(result.has_read_failures);
        assert_eq!(result.scan.unwrap().series.daily[0].total_tokens, 15);
        AntigravityScanner::unload_caches();
    }

    #[test]
    fn whole_fold_cache_hits_across_fresh_scanners_and_respects_window_and_db_changes() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let convs = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&convs).unwrap();
        let db = convs.join("conv.db");
        let checkpoint = dir.path().join("antigravity.sqlite3");
        let timestamp = 1_800_000_000u64;
        seed(
            &db,
            &[(1, Some(generation_with_bot("g1", 100, 50, timestamp)))],
        );
        let pricing = pricing();
        let cancel = CancelToken::new();

        let cold =
            AntigravityScanner::with_checkpoint(dir.path().to_path_buf(), checkpoint.clone());
        let first = cold.scan(30, timestamp as f64 + 60.0, &pricing, &cancel);
        assert!(!first.whole_fold_hit);
        assert_eq!(
            first.scan.as_ref().unwrap().series.daily[0].total_tokens,
            150
        );

        // Fresh scanner (simulating a new scan worker) hits the persisted whole-fold cache.
        AntigravityScanner::unload_caches();
        let warm =
            AntigravityScanner::with_checkpoint(dir.path().to_path_buf(), checkpoint.clone());
        let second = warm.scan(30, timestamp as f64 + 120.0, &pricing, &cancel);
        assert!(second.whole_fold_hit);
        assert_eq!(second.scan, first.scan);

        // Advancing `since` past `oldest_included` must miss and drop the expired event.
        let expired =
            AntigravityScanner::with_checkpoint(dir.path().to_path_buf(), checkpoint.clone());
        let third = expired.scan(1, timestamp as f64 + 2.0 * 86_400.0, &pricing, &cancel);
        assert!(!third.whole_fold_hit);
        assert!(third.scan.is_none());

        // Mutating the conversation DB invalidates the whole-fold cache and picks up the new row.
        Connection::open(&db)
            .unwrap()
            .execute(
                "INSERT INTO gen_metadata (idx, data) VALUES (?1, ?2)",
                params![2i64, generation_with_bot("g2", 200, 100, timestamp + 10)],
            )
            .unwrap();
        let updated = AntigravityScanner::with_checkpoint(dir.path().to_path_buf(), checkpoint);
        let fourth = updated.scan(30, timestamp as f64 + 180.0, &pricing, &cancel);
        assert!(!fourth.whole_fold_hit);
        assert_eq!(fourth.scan.unwrap().series.daily[0].total_tokens, 450);
        AntigravityScanner::unload_caches();
    }
}

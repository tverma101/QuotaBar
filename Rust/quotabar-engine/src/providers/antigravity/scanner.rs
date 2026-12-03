//! Antigravity local conversation accounting (`Providers/Antigravity/AntigravityDbUsageScanner`).
//!
//! The IDE stores each generation's opaque protobuf in `gen_metadata`. We decode only the token
//! fields (see [`super::proto`]), attribute each generation to a local day, price it through the
//! shared engine, and keep a small revision-keyed fold cache so an unchanged database is not
//! decoded again on every panel-open pass.

#[path = "projection.rs"]
pub(super) mod projection;
pub(super) mod roots;

use super::proto::{self, GenerationEvent, StepIdentity};
use crate::accounting::{format_day, DailyUsageAccumulator, DayZone, LogUsageScan};
use crate::context::CancelToken;
use crate::host;
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::qlog;
use crate::scan::discover::Revision;
use chrono::NaiveDate;
use rusqlite::{params, Connection, OpenFlags};
use std::collections::{HashMap, HashSet, VecDeque};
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

#[derive(Clone, PartialEq, Eq)]
struct DatabaseRevision {
    main: Revision,
    wal: Option<Revision>,
    #[cfg(not(unix))]
    path: PathBuf,
}

impl DatabaseRevision {
    fn identity(&self) -> DatabaseIdentity {
        #[cfg(unix)]
        {
            DatabaseIdentity::Inode(self.main.dev, self.main.ino)
        }
        #[cfg(not(unix))]
        {
            DatabaseIdentity::Path(self.path.clone())
        }
    }

    fn read(path: &Path) -> Option<Self> {
        let main = Revision::read(path).ok()?;
        let mut wal_path = path.as_os_str().to_owned();
        wal_path.push("-wal");
        let wal = Revision::read(Path::new(&wal_path)).ok();
        Some(DatabaseRevision {
            main,
            wal,
            #[cfg(not(unix))]
            path: fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf()),
        })
    }
}

#[derive(Clone)]
struct CachedFold {
    revision: DatabaseRevision,
    events: Arc<[GenerationEvent]>,
    bytes: usize,
    incomplete: bool,
}

#[derive(Default)]
struct FoldCache {
    entries: VecDeque<CachedFold>,
    bytes: usize,
}

impl FoldCache {
    fn get(&mut self, revision: &DatabaseRevision) -> Option<(Arc<[GenerationEvent]>, bool)> {
        let index = self
            .entries
            .iter()
            .position(|entry| &entry.revision == revision)?;
        let entry = self.entries.remove(index)?;
        let events = Arc::clone(&entry.events);
        let incomplete = entry.incomplete;
        self.entries.push_back(entry);
        Some((events, incomplete))
    }

    fn insert(
        &mut self,
        revision: DatabaseRevision,
        events: Arc<[GenerationEvent]>,
        incomplete: bool,
    ) {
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
            incomplete,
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
}

pub struct AntigravityScanner {
    home: PathBuf,
}

impl AntigravityScanner {
    pub fn live() -> Self {
        AntigravityScanner {
            home: crate::paths::home(),
        }
    }

    pub fn with_home(home: PathBuf) -> Self {
        AntigravityScanner { home }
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
        let mut paths = Vec::new();
        for dir in &discovered.directories {
            match database_files(dir) {
                Ok(files) => paths.extend(files),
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
        paths.sort();
        paths.dedup();

        let mut accumulator = DailyUsageAccumulator::new();
        let mut day_keys: HashMap<NaiveDate, String> = HashMap::new();
        let mut seen = HashSet::new();
        for path in paths {
            if cancel.is_cancelled() {
                return AntigravityScanResult::default();
            }
            let Some(revision) = DatabaseRevision::read(&path) else {
                read_failures = true;
                continue;
            };
            if !seen.insert(revision.identity()) {
                continue;
            }
            match self.read_fold(&path, revision, cancel) {
                Some((events, incomplete)) => {
                    read_failures |= incomplete;
                    for event in events.iter() {
                        accumulate(event, since, pricing, &mut accumulator, zone, &mut day_keys);
                    }
                }
                None if cancel.is_cancelled() => return AntigravityScanResult::default(),
                None => read_failures = true,
            }
        }
        let scan = accumulator.build();
        AntigravityScanResult {
            scan: (!scan.series.daily.is_empty()).then_some(scan),
            has_read_failures: read_failures,
        }
    }

    fn read_fold(
        &self,
        path: &Path,
        revision: DatabaseRevision,
        cancel: &CancelToken,
    ) -> Option<(Arc<[GenerationEvent]>, bool)> {
        if let Ok(mut cache) = folds().lock() {
            if let Some(events) = cache.get(&revision) {
                return Some(events);
            }
        }
        if cancel.is_cancelled() {
            return None;
        }
        let (events, incomplete) = match read_database(path) {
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
                "some oversized generation records could not be accounted"
            );
        }
        // Do not cache a fold whose database changed while it was being read; the next pass retries.
        if DatabaseRevision::read(path).as_ref() != Some(&revision) {
            return None;
        }
        let events: Arc<[GenerationEvent]> = events.into();
        if let Ok(mut cache) = folds().lock() {
            cache.insert(revision, Arc::clone(&events), incomplete);
        }
        Some((events, incomplete))
    }

    pub fn unload_caches() {
        folds().lock().unwrap_or_else(|e| e.into_inner()).clear();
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

#[derive(Hash, PartialEq, Eq)]
enum DatabaseIdentity {
    #[cfg(unix)]
    Inode(u64, u64),
    #[cfg(not(unix))]
    Path(PathBuf),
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

pub(super) fn open_readonly(path: &Path) -> Result<(Connection, bool), rusqlite::Error> {
    match Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY) {
        Ok(connection) => Ok((connection, false)),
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
}

impl StepIndex {
    fn read(connection: &Connection) -> Result<Option<Self>, rusqlite::Error> {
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
        };
        let sql = format!(
            "SELECT idx, metadata FROM steps WHERE length(metadata) BETWEEN 1 AND {MAXIMUM_BLOB_BYTES} ORDER BY idx"
        );
        let mut statement = connection.prepare(&sql)?;
        let mut rows = statement.query([])?;
        while let Some(row) = rows.next()? {
            let idx: i64 = row.get(0)?;
            let blob = row
                .get_ref(1)?
                .as_blob()
                .map_err(|_| rusqlite::Error::InvalidQuery)?;
            let Some((identity, timestamp)) = proto::step_identity_timestamp(blob) else {
                continue;
            };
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

fn read_database(path: &Path) -> Result<(Vec<GenerationEvent>, bool), rusqlite::Error> {
    let (connection, _immutable) = open_readonly(path)?;
    let transaction = connection.unchecked_transaction()?;
    let steps = StepIndex::read(&transaction)?;
    let sql = page_sql();
    let mut statement = transaction.prepare(&sql)?;
    let mut last_index: i64 = -1;
    let mut events = Vec::new();
    let mut oversized = false;
    loop {
        let rows = statement.query_map(params![last_index], |row| {
            let idx: i64 = row.get(0)?;
            let byte_count: i64 = row.get(1)?;
            let data: Option<Vec<u8>> = row.get(2)?;
            Ok((idx, byte_count, data))
        })?;
        let batch: Vec<(i64, i64, Option<Vec<u8>>)> = rows.collect::<Result<_, _>>()?;
        if batch.is_empty() {
            break;
        }
        let count = batch.len();
        let mut stalled = false;
        for (idx, byte_count, data) in batch {
            if idx <= last_index {
                stalled = true;
                break;
            }
            last_index = idx;
            let blob = match data {
                Some(blob) => Some(blob),
                None if byte_count > MAXIMUM_BLOB_BYTES => {
                    match projection::read_projection(&transaction, idx, byte_count as usize) {
                        Ok(projected) => projected,
                        Err(projection::ProjectionError::Sqlite(error)) => return Err(error),
                        Err(projection::ProjectionError::Invalid) => None,
                    }
                }
                None => {
                    oversized = true;
                    None
                }
            };
            let Some(blob) = blob else {
                oversized = true;
                continue;
            };
            if let Some(event) = proto::generation_event_with_timestamp(&blob, || {
                steps.as_ref()?.timestamp(idx, &blob)
            }) {
                events.push(event);
            }
        }
        if stalled || count < BATCH_SIZE as usize {
            break;
        }
    }
    Ok((events, oversized))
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
    let day = match zone.local_date(event.timestamp_seconds as f64) {
        Some(date) => day_keys
            .entry(date)
            .or_insert_with(|| format_day(date))
            .as_str(),
        None => "0000-00-00",
    };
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

    fn oversized_generation_blob() -> Vec<u8> {
        let encoded =
            proto::encode_generation_blob("gemini-2.5-flash", 10, 20, 7, 3, 1_800_000_000);
        assert_eq!(encoded[0], 0x0a);
        let nested_len = usize::from(encoded[1]);
        let nested = encoded[2..2 + nested_len].to_vec();
        let mut blob = vec![0x0a];
        blob.extend(proto::encode_varint(nested.len() as u64));
        blob.extend(nested);
        blob.extend(proto::encode_varint(99 << 3 | 2));
        let padding = vec![9u8; (MAXIMUM_BLOB_BYTES as usize) + 128];
        blob.extend(proto::encode_varint(padding.len() as u64));
        blob.extend(padding);
        blob
    }

    #[test]
    fn oversized_generation_records_are_projected_not_dropped() {
        AntigravityScanner::unload_caches();
        let dir = TempDir::new().unwrap();
        let conversations = dir.path().join(".gemini/antigravity/conversations");
        fs::create_dir_all(&conversations).unwrap();
        let database = conversations.join("oversized.db");
        seed(&database, &[(1, Some(oversized_generation_blob()))]);
        assert!(
            fs::metadata(&database).unwrap().len() > MAXIMUM_BLOB_BYTES as u64,
            "fixture must exercise the oversized-row path"
        );

        let result = AntigravityScanner::with_home(dir.path().to_path_buf()).scan(
            30,
            1_800_000_060.0,
            &pricing(),
            &CancelToken::new(),
        );

        assert!(!result.has_read_failures);
        let scan = result.scan.expect("oversized row should still scan");
        assert_eq!(scan.series.daily[0].total_tokens, 40);
        assert!(scan.series.daily[0].cost_usd.unwrap() > 0.0);
        AntigravityScanner::unload_caches();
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
        {
            fs::create_dir_all(t3_parent.join("conversations")).unwrap();
            fs::hard_link(
                native.join("session.db"),
                t3_parent.join("conversations/alias.db"),
            )
            .unwrap();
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
        assert_eq!(scan.series.daily[0].total_tokens, 9_000_000);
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
}

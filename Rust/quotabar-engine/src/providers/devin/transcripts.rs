//! Devin local transcript (`ATIF-v1.7`) and session-DB combiner (Swift `DevinTranscriptUsageScanner`).

use super::auth::ID;
use super::native_pricing::DevinNativePricing;
use super::session_logs::SessionLogs;
use super::sessions::{DevinSessionEntry, DevinSessionUsageReader};
pub use super::transcript_file::{parse_bytes, parse_file};
use crate::accounting::{day_key, DailyUsageAccumulator, DayZone, LogUsageScan, RowOptions};
use crate::context::CancelToken;
use crate::host::diagnostic_gate;
use crate::model::ModelUsageEntry;
use crate::paths;
use crate::pricing::{self, ModelPricing};
use crate::providers::claude::util::since_date;
use crate::qlog;
use crate::scan::discover::{DiscoveredFile, Revision};
use crate::scan::incremental::FUTURE_TOLERANCE_SECONDS;
use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

const FUTURE_TIMESTAMP_KEY: &str = "devin.transcripts.future-timestamp";
const ENUMERATION_KEY: &str = "devin.transcripts.enumeration";
const SESSION_DB_KEY: &str = "devin.sessions.read";

pub struct DevinTranscriptUsageScanner {
    fixed: Option<(PathBuf, Option<PathBuf>)>,
    session_reader: Mutex<DevinSessionUsageReader>,
    session_logs: Mutex<SessionLogs>,
    // Shared immutable row vectors: reuse costs one refcount, not a deep copy of a transcript.
    transcript_cache: Mutex<HashMap<PathBuf, (Revision, Arc<Vec<DevinSessionEntry>>)>>,
    // Last priced fold, reused while source, window, and pricing snapshot are unchanged.
    // Repricing every retained call on each refresh dominated scan time on large histories.
    aggregate_cache: Mutex<Option<CachedAggregate>>,
    aggregate_cache_hits: AtomicUsize,
}

struct CachedAggregate {
    source: CachedSource,
    since_bits: u64,
    pricing: Arc<ModelPricing>,
    scan: LogUsageScan,
}

enum CachedSource {
    Sessions(Arc<Vec<DevinSessionEntry>>, Arc<Vec<DevinSessionEntry>>),
    Transcripts(Vec<(PathBuf, Revision)>),
}

impl DevinTranscriptUsageScanner {
    pub fn live() -> Self {
        DevinTranscriptUsageScanner {
            fixed: None,
            session_reader: Mutex::new(DevinSessionUsageReader::default()),
            session_logs: Mutex::default(),
            transcript_cache: Mutex::new(HashMap::new()),
            aggregate_cache: Mutex::new(None),
            aggregate_cache_hits: AtomicUsize::new(0),
        }
    }

    pub fn new(
        transcripts_dir: PathBuf,
        session_db: Option<PathBuf>,
        cache_dir_override: Option<PathBuf>,
    ) -> Self {
        DevinTranscriptUsageScanner {
            fixed: Some((transcripts_dir, session_db)),
            session_reader: Mutex::new(DevinSessionUsageReader::new(cache_dir_override)),
            session_logs: Mutex::default(),
            transcript_cache: Mutex::new(HashMap::new()),
            aggregate_cache: Mutex::new(None),
            aggregate_cache_hits: AtomicUsize::new(0),
        }
    }

    pub fn unload_caches(&self) {
        self.session_reader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        *self.session_logs.lock().unwrap_or_else(|e| e.into_inner()) = SessionLogs::default();
        self.transcript_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        *self
            .aggregate_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
    }

    fn cached_aggregate(
        &self,
        source: &CachedSource,
        since: f64,
        pricing: &Arc<ModelPricing>,
    ) -> Option<LogUsageScan> {
        let cache = self
            .aggregate_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let cached = cache.as_ref()?;
        let source_matches = match (&cached.source, source) {
            (CachedSource::Sessions(cached_db, cached_logs), CachedSource::Sessions(db, logs)) => {
                (Arc::ptr_eq(cached_db, db) || (cached_db.is_empty() && db.is_empty()))
                    && Arc::ptr_eq(cached_logs, logs)
            }
            (CachedSource::Transcripts(cached_files), CachedSource::Transcripts(files)) => {
                cached_files == files
            }
            _ => false,
        };
        if source_matches
            && cached.since_bits == since.to_bits()
            && Arc::ptr_eq(&cached.pricing, pricing)
        {
            self.aggregate_cache_hits.fetch_add(1, Ordering::Relaxed);
            Some(cached.scan.clone())
        } else {
            None
        }
    }

    fn store_aggregate(
        &self,
        source: CachedSource,
        since: f64,
        pricing: Arc<ModelPricing>,
        scan: &LogUsageScan,
    ) {
        let mut cache = self
            .aggregate_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        *cache = Some(CachedAggregate {
            source,
            since_bits: since.to_bits(),
            pricing,
            scan: scan.clone(),
        });
    }

    #[cfg(test)]
    pub(crate) fn cached_rows_shared_for_test(
        &self,
        path: &Path,
    ) -> Option<Arc<Vec<DevinSessionEntry>>> {
        self.transcript_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(path)
            .map(|(_, rows)| rows.clone())
    }

    #[cfg(test)]
    pub(crate) fn aggregate_cache_hits_for_test(&self) -> usize {
        self.aggregate_cache_hits.load(Ordering::Relaxed)
    }

    fn locations(&self) -> io::Result<(PathBuf, Option<PathBuf>)> {
        match &self.fixed {
            Some((t, db)) => Ok((t.clone(), db.clone())),
            None => {
                let platform = paths::Platform::current();
                let home = paths::home();
                let env = crate::host::env_var;
                let xdg = env("XDG_DATA_HOME")
                    .map(|value| value.trim().to_string())
                    .filter(|value| !value.is_empty())
                    .map(|value| paths::expand_home(&value))
                    .unwrap_or_else(|| home.join(".local/share"));
                let roots = if platform == paths::Platform::Windows {
                    let roaming = paths::roaming_app_data_for(
                        platform,
                        &home,
                        &env,
                        paths::known_roaming_app_data().as_deref(),
                    );
                    let local = paths::local_app_data_for(
                        platform,
                        &home,
                        &env,
                        paths::known_local_app_data().as_deref(),
                    );
                    super::history_source::data_roots(
                        Some(xdg.clone()),
                        Some(roaming),
                        Some(home.clone()),
                        Some(local),
                    )
                } else {
                    vec![xdg.clone()]
                };
                // Visit the normal root even when its sources disappeared. The scanner
                // clears its session checkpoints on that path, so a later recreation
                // cannot reuse a stale in-memory session fold.
                let cli = super::history_source::locate_cli(roots)?
                    .unwrap_or_else(|| xdg.join("devin/cli"));
                Ok((cli.join("transcripts"), Some(cli.join("sessions.db"))))
            }
        }
    }

    pub fn scan(
        &self,
        days_back: usize,
        now: f64,
        pricing_provider: &dyn Fn() -> Arc<ModelPricing>,
        cancel: &CancelToken,
    ) -> Option<LogUsageScan> {
        self.scan_checked(days_back, now, pricing_provider, cancel)
            .ok()
            .flatten()
    }

    pub fn scan_checked(
        &self,
        days_back: usize,
        now: f64,
        pricing_provider: &dyn Fn() -> Arc<ModelPricing>,
        cancel: &CancelToken,
    ) -> io::Result<Option<LogUsageScan>> {
        if cancel.is_cancelled() {
            return Err(io::ErrorKind::Interrupted.into());
        }
        let since = since_date(days_back, now);
        let max_ts = now + FUTURE_TOLERANCE_SECONDS;
        let (transcripts_dir, session_db) = self.locations().inspect_err(|_| {
            diagnostic_gate::log_once("devin.history.discovery", || {
                qlog!(
                    Warn,
                    crate::host::plugin_tag(ID),
                    "Devin history locations could not be checked"
                );
            });
        })?;
        diagnostic_gate::clear("devin.history.discovery");

        let db_entries = if let Some(db_path) = session_db {
            if db_path.try_exists()? {
                let db_entries = match self
                    .session_reader
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .entries(&db_path)
                {
                    Ok(entries) => {
                        diagnostic_gate::clear(SESSION_DB_KEY);
                        entries
                    }
                    Err(err) => {
                        diagnostic_gate::log_once(SESSION_DB_KEY, || {
                            qlog!(Warn, crate::host::plugin_tag(ID), "session database usage could not be read; preserving last-good history: {err}");
                        });
                        return Err(io::Error::other(err));
                    }
                };
                if cancel.is_cancelled() {
                    return Err(io::ErrorKind::Interrupted.into());
                }
                db_entries
            } else {
                self.session_reader
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clear();
                Arc::default()
            }
        } else {
            Arc::default()
        };

        let logs = match transcripts_dir.parent() {
            Some(parent) => self
                .session_logs
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .scan(&parent.join("sessions"), cancel),
            None => Ok(Arc::default()),
        }
        .map_err(|error| {
            if error.kind() != io::ErrorKind::Interrupted {
                diagnostic_gate::log_once("devin.session-logs.read", || {
                    qlog!(
                        Warn,
                        crate::host::plugin_tag(ID),
                        "session logs could not be read; preserving last-good history"
                    );
                });
            }
            error
        })?;
        diagnostic_gate::clear("devin.session-logs.read");
        if !db_entries.is_empty() || !logs.is_empty() {
            if db_entries
                .iter()
                .chain(logs.iter())
                .any(|entry| entry.timestamp > max_ts)
            {
                log_future_timestamp();
                return Err(io::ErrorKind::InvalidData.into());
            }
            diagnostic_gate::clear(FUTURE_TIMESTAMP_KEY);
            let pricing = pricing_provider();
            let source = CachedSource::Sessions(db_entries.clone(), logs.clone());
            if let Some(cached) = self.cached_aggregate(&source, since, &pricing) {
                return Ok(Some(cached));
            }
            let log_requests: HashSet<_> = logs
                .iter()
                .filter_map(|e| e.request_id.as_deref())
                .collect();
            let entries = db_entries
                .iter()
                .filter(|e| {
                    e.request_id
                        .as_deref()
                        .is_none_or(|id| !log_requests.contains(id))
                })
                .chain(logs.iter());
            let mut accumulator = DailyUsageAccumulator::new();
            accumulate(&mut accumulator, entries, since, &pricing);
            let scan = accumulator.build();
            self.store_aggregate(source, since, pricing, &scan);
            return Ok(Some(scan));
        }

        let files = match discover_transcripts(&transcripts_dir) {
            Ok(files) => {
                diagnostic_gate::clear(ENUMERATION_KEY);
                files
            }
            Err(err) => {
                diagnostic_gate::log_once(ENUMERATION_KEY, || {
                    qlog!(Warn, crate::host::plugin_tag(ID), "transcript files could not be completely enumerated; preserving last-good history: {err}");
                });
                return Err(err);
            }
        };
        if files.is_empty() {
            return Ok(None);
        }

        // Keep only cheap shared references while aggregating. Copying every cached transcript
        // into one flat vector duplicated the whole corpus on each fold and dominated allocation
        // churn on large Devin histories.
        let fingerprint: Vec<(PathBuf, Revision)> =
            files.iter().map(|f| (f.path.clone(), f.revision)).collect();
        let mut by_file = Vec::new();
        {
            let mut cache = self
                .transcript_cache
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            for file in files {
                if cancel.is_cancelled() {
                    return Err(io::ErrorKind::Interrupted.into());
                }
                let entries = if let Some((rev, cached)) = cache.get(&file.path) {
                    if *rev == file.revision {
                        cached.clone()
                    } else {
                        let shared = read_transcript(&file.path)?;
                        cache.insert(file.path.clone(), (file.revision, shared.clone()));
                        shared
                    }
                } else {
                    let shared = read_transcript(&file.path)?;
                    cache.insert(file.path.clone(), (file.revision, shared.clone()));
                    shared
                };
                by_file.push(entries);
            }
        }
        if by_file
            .iter()
            .flat_map(|entries| entries.iter())
            .any(|e| e.timestamp > max_ts)
        {
            log_future_timestamp();
            return Err(io::ErrorKind::InvalidData.into());
        }
        diagnostic_gate::clear(FUTURE_TIMESTAMP_KEY);
        if cancel.is_cancelled() {
            return Err(io::ErrorKind::Interrupted.into());
        }
        let pricing = pricing_provider();
        let source = CachedSource::Transcripts(fingerprint);
        if let Some(cached) = self.cached_aggregate(&source, since, &pricing) {
            return Ok(Some(cached));
        }
        let mut accumulator = DailyUsageAccumulator::new();
        for entries in &by_file {
            accumulate(&mut accumulator, entries.iter(), since, &pricing);
        }
        let scan = accumulator.build();
        self.store_aggregate(source, since, pricing, &scan);
        Ok(Some(scan))
    }
}

fn read_transcript(path: &Path) -> io::Result<Arc<Vec<DevinSessionEntry>>> {
    parse_file(path).map(Arc::new).ok_or_else(|| {
        diagnostic_gate::log_once("devin.transcripts.read", || {
            qlog!(
                Warn,
                crate::host::plugin_tag(ID),
                "transcript could not be read; preserving last-good history"
            );
        });
        io::ErrorKind::InvalidData.into()
    })
}

fn log_future_timestamp() {
    diagnostic_gate::log_once(FUTURE_TIMESTAMP_KEY, || {
        qlog!(
            Warn,
            crate::host::plugin_tag(ID),
            "transcript usage contains a timestamp more than five minutes ahead; preserving last-good history"
        );
    });
}

fn discover_transcripts(dir: &Path) -> std::io::Result<Vec<DiscoveredFile>> {
    match std::fs::metadata(dir) {
        Ok(meta) => {
            if !meta.is_dir() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "transcripts path is not a directory",
                ));
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e),
    }
    let mut files = Vec::new();
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let kind = entry.file_type()?;
        if kind.is_file() && path.extension().and_then(|s| s.to_str()) == Some("json") {
            let revision = Revision::read(&path)?;
            files.push(DiscoveredFile { path, revision });
        }
    }
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(files)
}

pub fn aggregate(
    entries: &[DevinSessionEntry],
    since: f64,
    pricing: &ModelPricing,
) -> LogUsageScan {
    let mut accumulator = DailyUsageAccumulator::new();
    accumulate(&mut accumulator, entries.iter(), since, pricing);
    accumulator.build()
}

fn accumulate<'a>(
    accumulator: &mut DailyUsageAccumulator,
    entries: impl Iterator<Item = &'a DevinSessionEntry>,
    since: f64,
    pricing: &ModelPricing,
) {
    for entry in entries {
        if entry.timestamp < since {
            continue;
        }
        let day = day_key(entry.timestamp);
        // Devin's own dated rate card wins for SWE calls: its prices are not in the shared
        // catalogues and each call must be priced at the rate in effect when it ran. Everything
        // else keeps the neon exact-route override and the shared catalogue fallback.
        let (model, canonical, estimate) = if let Some(native) =
            DevinNativePricing::from_model(&entry.model)
        {
            let model = native.canonical_name().to_string();
            let estimate = native.estimate(&entry.tokens, entry.timestamp);
            (model.clone(), model, estimate)
        } else if entry.model.eq_ignore_ascii_case("compactor") {
            let estimate =
                super::native_pricing::compactor_estimate(&entry.tokens, entry.timestamp);
            (entry.model.clone(), "compactor".to_string(), estimate)
        } else if entry.model.eq_ignore_ascii_case("gemini-4-neon")
            || entry.model.eq_ignore_ascii_case("gemini-4-neon-xhigh")
        {
            let route = "google/gemini-4-neon";
            let rates = pricing.open_router.find_exact(route).map(|(_, r)| r);
            if rates.is_none() {
                let _ = pricing.resolve(route);
            }
            (
                "gemini-4-neon".to_string(),
                route.to_string(),
                rates.map(|r| r.cost_dollars(&entry.tokens, Some(entry.timestamp), false)),
            )
        } else {
            let model = entry.model.clone();
            let canonical = pricing
                .canonical_name(&model)
                .unwrap_or_else(|| pricing::catalog::normalized_key(&model).to_ascii_lowercase());
            let estimate =
                pricing.estimated_cost_dollars(&model, &entry.tokens, Some(entry.timestamp), false);
            (model, canonical, estimate)
        };
        if estimate.is_none() {
            if model == ModelUsageEntry::UNATTRIBUTED {
                accumulator.add_unknown_model(&day, &model);
            } else {
                accumulator.add_named_unpriced_model(&day, &model);
            }
        }
        accumulator.place_in_hour(
            &day,
            entry.timestamp,
            DayZone::Local,
            entry.tokens.total_tokens(),
            estimate,
            true,
        );
        accumulator.add_with(
            &day,
            entry.tokens.total_tokens(),
            estimate,
            &model,
            RowOptions {
                canonical: Some(&canonical),
                cost_is_complete: estimate.is_some(),
                token_count_saturated: false,
            },
        );
        accumulator.record_api_estimate(&day, estimate, entry.tokens.total_tokens());
        if estimate.is_some() {
            accumulator.mark_estimated_cost(&day);
        }
    }
}

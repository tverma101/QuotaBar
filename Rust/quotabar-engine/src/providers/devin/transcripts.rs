//! Devin local transcript (`ATIF-v1.7`) and session-DB combiner (Swift `DevinTranscriptUsageScanner`).

use super::auth::ID;
use super::native_pricing::DevinNativePricing;
use super::sessions::{DevinSessionEntry, DevinSessionUsageReader};
use crate::accounting::{day_key, DailyUsageAccumulator, LogUsageScan, RowOptions};
use crate::context::CancelToken;
use crate::host::diagnostic_gate;
use crate::model::ModelUsageEntry;
use crate::paths;
use crate::pricing::{self, ModelPricing, TokenBreakdown};
use crate::providers::claude::util::since_date;
use crate::qlog;
use crate::scan::discover::{DiscoveredFile, Revision};
use crate::scan::incremental::FUTURE_TOLERANCE_SECONDS;
use crate::time;
use serde_json::Value;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

const FUTURE_TIMESTAMP_KEY: &str = "devin.transcripts.future-timestamp";
const ENUMERATION_KEY: &str = "devin.transcripts.enumeration";
const SESSION_DB_KEY: &str = "devin.sessions.read";

pub struct DevinTranscriptUsageScanner {
    fixed: Option<(PathBuf, Option<PathBuf>)>,
    session_reader: Mutex<DevinSessionUsageReader>,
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
    Db(Arc<Vec<DevinSessionEntry>>),
    Transcripts(Vec<(PathBuf, Revision)>),
}

impl DevinTranscriptUsageScanner {
    pub fn live() -> Self {
        DevinTranscriptUsageScanner {
            fixed: None,
            session_reader: Mutex::new(DevinSessionUsageReader::default()),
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
            (CachedSource::Db(cached_entries), CachedSource::Db(entries)) => {
                Arc::ptr_eq(cached_entries, entries)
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

    fn locations(&self) -> (PathBuf, Option<PathBuf>) {
        match &self.fixed {
            Some((t, db)) => (t.clone(), db.clone()),
            None => {
                let cli = paths::xdg_data_home().join("devin/cli");
                (cli.join("transcripts"), Some(cli.join("sessions.db")))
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
        if cancel.is_cancelled() {
            return None;
        }
        let since = since_date(days_back, now);
        let max_ts = now + FUTURE_TOLERANCE_SECONDS;
        let (transcripts_dir, session_db) = self.locations();

        if let Some(db_path) = session_db {
            if db_path.exists() {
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
                        return None;
                    }
                };
                if cancel.is_cancelled() {
                    return None;
                }
                if db_entries.iter().any(|e| e.timestamp > max_ts) {
                    log_future_timestamp();
                    return None;
                }
                if !db_entries.is_empty() {
                    diagnostic_gate::clear(FUTURE_TIMESTAMP_KEY);
                    let pricing = pricing_provider();
                    let source = CachedSource::Db(db_entries.clone());
                    if let Some(cached) = self.cached_aggregate(&source, since, &pricing) {
                        return Some(cached);
                    }
                    let scan = aggregate(&db_entries, since, &pricing);
                    self.store_aggregate(source, since, pricing, &scan);
                    return Some(scan);
                }
            } else {
                self.session_reader
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clear();
            }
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
                return None;
            }
        };
        if files.is_empty() {
            return None;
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
                    return None;
                }
                let entries = if let Some((rev, cached)) = cache.get(&file.path) {
                    if *rev == file.revision {
                        cached.clone()
                    } else {
                        let shared = Arc::new(parse_file(&file.path)?);
                        cache.insert(file.path.clone(), (file.revision, shared.clone()));
                        shared
                    }
                } else {
                    let shared = Arc::new(parse_file(&file.path)?);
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
            return None;
        }
        diagnostic_gate::clear(FUTURE_TIMESTAMP_KEY);
        if cancel.is_cancelled() {
            return None;
        }
        let pricing = pricing_provider();
        let source = CachedSource::Transcripts(fingerprint);
        if let Some(cached) = self.cached_aggregate(&source, since, &pricing) {
            return Some(cached);
        }
        let mut accumulator = DailyUsageAccumulator::new();
        for entries in &by_file {
            accumulate(&mut accumulator, entries.iter(), since, &pricing);
        }
        let scan = accumulator.build();
        self.store_aggregate(source, since, pricing, &scan);
        Some(scan)
    }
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

pub fn parse_file(path: &Path) -> Option<Vec<DevinSessionEntry>> {
    let data = std::fs::read(path).ok()?;
    parse_bytes(&data)
}

pub fn parse_bytes(data: &[u8]) -> Option<Vec<DevinSessionEntry>> {
    let Value::Object(root) = serde_json::from_slice::<Value>(data).ok()? else {
        return None;
    };
    let steps = root.get("steps")?.as_array()?;
    let session_model = root
        .get("agent")
        .and_then(Value::as_object)
        .and_then(|a| a.get("model_name"))
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("")
        .to_string();

    let mut out = Vec::new();
    for step in steps {
        let obj = step.as_object()?;
        let Some(metrics) = obj.get("metrics").and_then(Value::as_object) else {
            if obj.contains_key("metrics") && !obj["metrics"].is_null() {
                return None;
            }
            continue;
        };
        let prompt = optional_count(metrics.get("prompt_tokens"))?;
        let completion = optional_count(metrics.get("completion_tokens"))?;
        let cached = optional_count(metrics.get("cached_tokens"))?;
        let (Some(prompt_val), completion_val, cached_val) =
            (prompt, completion.unwrap_or(0), cached.unwrap_or(0))
        else {
            if completion.is_none() && cached.is_none() {
                continue;
            }
            if cached.unwrap_or(0) > 0 {
                return None;
            }
            // completion present without prompt
            let timestamp = parse_step_timestamp(obj.get("timestamp"))?;
            let model = step_model_name(obj.get("model_name"), &session_model);
            let tokens = TokenBreakdown {
                input: 0,
                cache_write_5m: 0,
                cache_write_1h: 0,
                cache_read: 0,
                output: completion.unwrap_or(0),
                is_fast: false,
            };
            if tokens.total_tokens() > 0 {
                out.push(DevinSessionEntry {
                    timestamp,
                    model,
                    tokens,
                });
            }
            continue;
        };
        if cached_val > prompt_val {
            return None;
        }
        let timestamp = parse_step_timestamp(obj.get("timestamp"))?;
        let model = step_model_name(obj.get("model_name"), &session_model);
        let tokens = TokenBreakdown {
            input: prompt_val - cached_val,
            cache_write_5m: 0,
            cache_write_1h: 0,
            cache_read: cached_val,
            output: completion_val,
            is_fast: false,
        };
        if tokens.total_tokens() > 0 {
            out.push(DevinSessionEntry {
                timestamp,
                model,
                tokens,
            });
        }
    }
    Some(out)
}

fn optional_count(val: Option<&Value>) -> Option<Option<i64>> {
    match val {
        None | Some(Value::Null) => Some(None),
        Some(Value::Bool(_)) => None,
        Some(Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                (0..=1_000_000_000_000_000).contains(&i).then_some(Some(i))
            } else {
                let f = n.as_f64()?;
                (f.is_finite() && f >= 0.0 && f <= 1e15 && f.trunc() == f).then_some(Some(f as i64))
            }
        }
        _ => None,
    }
}

fn parse_step_timestamp(val: Option<&Value>) -> Option<f64> {
    let raw = val.and_then(Value::as_str)?;
    time::parse_iso8601(raw)
}

fn step_model_name(val: Option<&Value>, fallback: &str) -> String {
    let raw = val
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let chosen = raw.unwrap_or(fallback).trim();
    if chosen.is_empty() {
        ModelUsageEntry::UNATTRIBUTED.to_string()
    } else {
        chosen.to_string()
    }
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

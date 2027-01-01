//! Daily token/cost estimates for Claude from Claude Code's local session logs
//! (`<config dir>/projects/**/*.jsonl`), replacing the external `ccusage` CLI (Swift
//! `ClaudeLogUsageScanner`).
//!
//! Ports ccusage's Claude adapter semantics:
//! - Roots come from `CLAUDE_CONFIG_DIR` (comma-separated; each entry is a config dir containing
//!   `projects/`, or the `projects/` dir itself), else `$XDG_CONFIG_HOME/claude` and `~/.claude`,
//!   plus Cowork's per-session sandboxes (see `roots`).
//! - A usage line must parse (see `log_parse`); entries are deduplicated by `(message.id, requestId)`
//!   with a second pass for sidechain replays (see `dedup`).
//! - Cost mode "auto": a line's `costUSD` when present, else tokens priced through `ModelPricing`.
//!
//! Parsed files live in the engine's shared incremental scanner (memory plus the persistent scan
//! store), so a refresh parses only changed or appended files. The dedup and day aggregation over
//! them is the expensive part, so its result is kept in the scanner's in-memory fold cache and in
//! the same persistent scan store (one row per account scope, keyed by the fold fingerprint): a
//! fresh scanner or a one-shot scan-worker process reuses the completed totals while the sources
//! are unchanged instead of folding every entry again. On a warm restart that reuse is proven
//! from file revisions alone (`fast_fold`) before the incremental scan decodes any checkpoint
//! row; anything the metadata cannot prove takes the full scan path.

use super::aggregate::aggregate_entries;
use super::dedup::Deduplication;
use super::entry::ClaudeEntry;
use super::fold_cache::FoldCache;
use super::gateway::is_hosted_gateway_model;
use super::log_parse::ClaudeLineParser;
use super::ownership::OwnershipLookup;
use super::util::{since_date, stable_fingerprint, zone_signature};
use crate::accounting::{LogUsageScan, SAVED_TOTALS_LAYOUT};
use crate::context::CancelToken;
use crate::host::{self, diagnostic_gate};
use crate::pricing::ModelPricing;
use crate::qlog;
use crate::scan::{
    codec, fingerprint, fingerprint_discovered, first_future_dated, DiscoveredFile, FileItems,
    IncrementalScanner, Reader, Record, ScanError, ScanStore, Writer, FUTURE_TOLERANCE_SECONDS,
};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

pub type ClaudeIncrementalScanner = IncrementalScanner<ClaudeLineParser>;

fn shared_registry() -> &'static Mutex<HashMap<String, Arc<ClaudeIncrementalScanner>>> {
    static REGISTRY: OnceLock<Mutex<HashMap<String, Arc<ClaudeIncrementalScanner>>>> =
        OnceLock::new();
    REGISTRY.get_or_init(Default::default)
}

fn incremental_for_identity(identity: &str) -> Arc<ClaudeIncrementalScanner> {
    let partition = format!("claude:{}", stable_fingerprint(identity));
    let mut registry = lock(shared_registry());
    crate::scan::make_room_for_registry(&mut registry, &partition, |scanner| {
        Arc::strong_count(scanner) == 1
    });
    registry
        .entry(partition.clone())
        .or_insert_with(|| {
            Arc::new(IncrementalScanner::new(
                ClaudeLineParser::new(),
                partition,
                Some(ScanStore::shared()),
            ))
        })
        .clone()
}
pub type EnvLookup = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;
/// Injected session-ownership lookup (tests; Swift `ownershipLookup`).
pub type OwnershipFn = Arc<dyn Fn(&DiscoveredFile) -> OwnershipLookup + Send + Sync>;

/// Lets a provider distinguish a complete empty log scan from a source read that was incomplete.
#[derive(Clone, Debug, PartialEq)]
pub enum ClaudeScanResult {
    Complete(Option<LogUsageScan>),
    Incomplete,
}

/// The persisted aggregate fold plus the two proofs a warm restart needs before it may return
/// the fold without materializing parsed rows: when the fold was completed (a backwards clock
/// refuses it, mirroring `FoldCache`) and the latest contributing timestamp it was built from
/// (the future-timestamp guard, rechecked against the caller's `now`). Rows stored before this
/// envelope existed hold the bare `LogUsageScan`; they take the existing scan path once, which
/// rewrites them in this form.
#[derive(serde::Serialize, serde::Deserialize)]
struct StoredFold {
    max_latest: Option<f64>,
    stored_at: f64,
    result: LogUsageScan,
}

/// Persisted hosted-gateway projection (`gateway_entries`) encoded with the compact binary scan
/// codec so OpenCode's short-lived scan worker reuses unchanged Claude logs without decoding
/// megabytes of native Claude checkpoints.
struct StoredGatewayFold {
    max_latest: Option<f64>,
    stored_at: f64,
    entries: Vec<ClaudeEntry>,
}

impl Record for StoredGatewayFold {
    fn encode(&self, w: &mut Writer) {
        w.opt_f64(self.max_latest);
        w.f64(self.stored_at);
        w.seq(&self.entries);
    }

    fn decode(r: &mut Reader<'_>) -> Option<Self> {
        Some(StoredGatewayFold {
            max_latest: r.opt_f64()?,
            stored_at: r.f64()?,
            entries: r.seq()?,
        })
    }
}

/// The latest contributing timestamp across a scanned source, for [`StoredFold`]. A non-finite
/// value (unreachable from parsed timestamps) is pinned so the fast-path proof refuses it
/// instead of serializing it away.
fn source_max_latest(source: &Source) -> Option<f64> {
    source
        .files
        .iter()
        .filter_map(|file| file.latest_timestamp)
        .reduce(f64::max)
        .map(|latest| if latest.is_finite() { latest } else { f64::MAX })
}

/// OpenCode needs only hosted gateway entries. Bound that projection independently of the much larger
/// native history; oversized projections are recomputed every time.
const MAXIMUM_CACHED_GATEWAY_ENTRIES: usize = 4_096;

#[derive(Clone)]
pub struct ClaudeLogConfig {
    pub home: PathBuf,
    /// Desktop history roots, independent of CLI credential/profile selection.
    pub desktop_data_directories: Vec<PathBuf>,
    pub env: EnvLookup,
    pub account_uuid: Option<String>,
    pub organization_uuid: Option<String>,
    pub allows_unattributed_sessions: bool,
    /// Extra config directories with projects logs. They are never credential sources.
    pub additional_history_directories: Vec<PathBuf>,
    pub history_only: bool,
    /// Scoped provider instances pass their stable parse-source identity here. Account or time
    /// filters over the same physical roots deliberately pass the same value and share whole-file
    /// records.
    pub cache_identity_override: Option<String>,
    pub ownership_lookup: Option<OwnershipFn>,
    /// Use this scanner instead of the process-wide one for the parse source (tests inject an
    /// isolated memory-only scanner, as Swift's `incrementalScanner`).
    pub incremental: Option<Arc<ClaudeIncrementalScanner>>,
    /// Store for the durable aggregate fold. `None` resolves to the shared scan store for live
    /// scanners and to no store when `incremental` is injected (isolated tests stay isolated);
    /// tests may inject a temporary store explicitly.
    pub fold_store: Option<&'static ScanStore>,
}

impl ClaudeLogConfig {
    /// The user's real home and process environment (as the host reports it).
    pub fn live() -> Self {
        let mut config = Self::new(crate::paths::home());
        config.desktop_data_directories = super::desktop_paths::live(&config.home);
        config
    }

    pub fn new(home: PathBuf) -> Self {
        ClaudeLogConfig {
            desktop_data_directories: super::desktop_paths::for_home(&home),
            home,
            env: Arc::new(host::env_var),
            account_uuid: None,
            organization_uuid: None,
            allows_unattributed_sessions: false,
            additional_history_directories: Vec::new(),
            history_only: false,
            cache_identity_override: None,
            ownership_lookup: None,
            incremental: None,
            fold_store: None,
        }
    }
}

pub struct ClaudeLogScanner {
    pub(super) home: PathBuf,
    pub(super) desktop_data_directories: Vec<PathBuf>,
    pub(super) env: EnvLookup,
    pub(super) organization_id: Option<String>,
    pub(super) account_id: Option<String>,
    pub(super) allows_unattributed_sessions: bool,
    pub(super) additional_history_directories: Vec<PathBuf>,
    pub(super) history_only: bool,
    cache_identity_override: Option<String>,
    pub(super) ownership_lookup: Option<OwnershipFn>,
    incremental: Option<Arc<ClaudeIncrementalScanner>>,
    fold_store: Option<&'static ScanStore>,
    aggregate_cache: Mutex<Option<FoldCache<LogUsageScan>>>,
    gateway_cache: Mutex<Option<FoldCache<Vec<ClaudeEntry>>>>,
    #[cfg(test)]
    aggregate_hits: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    gateway_hits: std::sync::atomic::AtomicUsize,
}

/// One scan's source files, parsed and checked for completeness.
struct Source {
    files: Vec<FileItems<ClaudeEntry>>,
    identity: String,
}

impl ClaudeLogScanner {
    pub fn new(config: ClaudeLogConfig) -> Self {
        assert!(
            config.cache_identity_override.as_deref() != Some(""),
            "cache identity override must not be empty"
        );
        ClaudeLogScanner {
            home: config.home,
            desktop_data_directories: config.desktop_data_directories,
            env: config.env,
            organization_id: config.organization_uuid.map(|v| v.to_lowercase()),
            account_id: config.account_uuid.map(|v| v.to_lowercase()),
            allows_unattributed_sessions: config.allows_unattributed_sessions,
            additional_history_directories: config.additional_history_directories,
            history_only: config.history_only,
            cache_identity_override: config.cache_identity_override,
            ownership_lookup: config.ownership_lookup,
            fold_store: match config.fold_store {
                Some(store) => Some(store),
                None if config.incremental.is_none() => Some(ScanStore::shared()),
                None => None,
            },
            incremental: config.incremental,
            aggregate_cache: Mutex::new(None),
            gateway_cache: Mutex::new(None),
            #[cfg(test)]
            aggregate_hits: std::sync::atomic::AtomicUsize::new(0),
            #[cfg(test)]
            gateway_hits: std::sync::atomic::AtomicUsize::new(0),
        }
    }

    #[cfg(test)]
    pub(crate) fn aggregate_hits_for_test(&self) -> usize {
        self.aggregate_hits
            .load(std::sync::atomic::Ordering::Relaxed)
    }

    #[cfg(test)]
    pub(crate) fn gateway_hits_for_test(&self) -> usize {
        self.gateway_hits.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Scan the last `days_back` days of Claude logs. `None` when no Claude data directory or no log
    /// files exist (the spend tiles then render "No data") or the scan was incomplete; an empty series
    /// when logs exist but have no usage in the window.
    pub fn scan(
        &self,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> Option<LogUsageScan> {
        match self.scan_result(days_back, now, pricing, cancel) {
            ClaudeScanResult::Complete(scan) => scan,
            ClaudeScanResult::Incomplete => None,
        }
    }

    /// Completeness-aware form used by the Claude provider so an ownership/read failure cannot be
    /// mistaken for a clean scan that simply found no Claude rows.
    pub fn scan_result(
        &self,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> ClaudeScanResult {
        let since = since_date(days_back, now);
        let identity = self.parse_cache_identity();
        let Some(roots) = self.claude_roots() else {
            return ClaudeScanResult::Incomplete;
        };
        let Some(files) = self.source_files(&roots, cancel) else {
            return ClaudeScanResult::Incomplete;
        };
        if cancel.is_cancelled() {
            return ClaudeScanResult::Incomplete;
        }
        if files.is_empty() {
            *lock(&self.aggregate_cache) = None;
            self.prune(&identity, since, cancel);
            diagnostic_gate::clear(&self.future_gate_key("sessions", &identity));
            return ClaudeScanResult::Complete(None);
        }
        // Warm restart (fresh scanner, one-shot scan worker): prove the persisted fold from
        // stat-only inputs first, so an unchanged source returns it without the incremental
        // scan decoding every checkpoint row. Any condition the metadata cannot prove falls
        // through to the existing scan below, unchanged.
        if let Some((key, result)) = self.fast_fold(&identity, &files, since, now, pricing, cancel)
        {
            diagnostic_gate::clear(&self.future_gate_key("sessions", &identity));
            #[cfg(test)]
            self.aggregate_hits
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            *lock(&self.aggregate_cache) = Some(FoldCache::new(key, now, result.clone()));
            return ClaudeScanResult::Complete(Some(result));
        }
        let Some(source) = self.scan_source("sessions", identity, &files, since, now, cancel)
        else {
            return ClaudeScanResult::Incomplete;
        };
        let key = self.fold_key(
            &source,
            "aggregate",
            since,
            now,
            Some(pricing.aggregate_cache_token()),
        );
        if let Some(cached) = lock(&self.aggregate_cache)
            .as_ref()
            .and_then(|c| c.lookup(&key, now))
        {
            #[cfg(test)]
            self.aggregate_hits
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            return ClaudeScanResult::Complete(Some(cached));
        }
        *lock(&self.aggregate_cache) = None;
        if cancel.is_cancelled() {
            return ClaudeScanResult::Incomplete;
        }
        // A fresh scanner (one-shot scan worker, app restart) reuses the completed fold from the
        // shared scan store. The stored fingerprint is the fold key itself — source revisions,
        // identity/ownership scope, window, time zone and pricing token — so a hit is exact, and
        // a corrupt or foreign row is simply a miss that the fold below overwrites. The scan
        // above has just passed the future-timestamp guard, so a legacy bare fold (stored before
        // the envelope carried that proof) is rewritten in envelope form for the next restart.
        let store_key = self.fold_store_key("aggregate", &source.identity);
        if let Some(store) = self.fold_store {
            if let Some(bytes) = store.load_result(&store_key, &key) {
                let parsed = serde_json::from_slice::<StoredFold>(&bytes)
                    .map(|fold| fold.result)
                    .or_else(|_| {
                        serde_json::from_slice::<LogUsageScan>(&bytes).map(|result| {
                            let fold = StoredFold {
                                max_latest: source_max_latest(&source),
                                stored_at: now,
                                result: result.clone(),
                            };
                            if let Ok(bytes) = serde_json::to_vec(&fold) {
                                store.store_result(&store_key, &key, &bytes);
                            }
                            result
                        })
                    });
                if let Ok(result) = parsed {
                    #[cfg(test)]
                    self.aggregate_hits
                        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    *lock(&self.aggregate_cache) = Some(FoldCache::new(key, now, result.clone()));
                    return ClaudeScanResult::Complete(Some(result));
                }
            }
        }
        let deduped = dedup_source(&source);
        if cancel.is_cancelled() {
            return ClaudeScanResult::Incomplete;
        }
        let result = aggregate_entries(deduped, since, pricing);
        *lock(&self.aggregate_cache) = Some(FoldCache::new(key, now, result.clone()));
        if !cancel.is_cancelled() {
            if let Some(store) = self.fold_store {
                let fold = StoredFold {
                    max_latest: source_max_latest(&source),
                    stored_at: now,
                    result: result.clone(),
                };
                if let Ok(bytes) = serde_json::to_vec(&fold) {
                    store.store_result(&store_key, &key, &bytes);
                }
            }
        }
        ClaudeScanResult::Complete(Some(result))
    }

    /// The deduplicated hosted-gateway entries of the last `days_back` days (Swift
    /// `foldParsedEntries(hostedGatewayOnly: true)`), sharing the native card's parse cache so
    /// unchanged session logs are never re-parsed. The complete source is deduplicated first: a native
    /// replay may win a cross-file collision, so filtering first could count a turn owned by the Claude
    /// card. `roots` overrides discovery with explicit config dirs. `None` means the source was
    /// incomplete (nothing may be published).
    pub fn gateway_entries(
        &self,
        days_back: usize,
        now: f64,
        roots: Option<Vec<PathBuf>>,
        cancel: &CancelToken,
    ) -> Option<Vec<ClaudeEntry>> {
        self.fold_entries(days_back, now, roots, true, cancel)
    }

    /// Swift `foldParsedEntries`: every deduplicated entry, or only the hosted-gateway ones.
    pub(super) fn fold_entries(
        &self,
        days_back: usize,
        now: f64,
        roots: Option<Vec<PathBuf>>,
        hosted_gateway_only: bool,
        cancel: &CancelToken,
    ) -> Option<Vec<ClaudeEntry>> {
        let since = since_date(days_back, now);
        let (roots, identity) = match roots {
            Some(roots) => {
                let identity = self
                    .cache_identity_override
                    .clone()
                    .unwrap_or_else(|| super::roots::roots_identity(&roots));
                (roots, identity)
            }
            None => (self.claude_roots()?, self.parse_cache_identity()),
        };
        let files = self.source_files(&roots, cancel)?;
        if files.is_empty() {
            *lock(&self.gateway_cache) = None;
            self.prune(&identity, since, cancel);
            diagnostic_gate::clear(&self.future_gate_key("gateway", &identity));
            return Some(Vec::new());
        }
        if hosted_gateway_only {
            if let Some((key, entries)) =
                self.fast_gateway_fold(&identity, &files, since, now, cancel)
            {
                diagnostic_gate::clear(&self.future_gate_key("gateway", &identity));
                #[cfg(test)]
                self.gateway_hits
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                *lock(&self.gateway_cache) = Some(FoldCache::new(key, now, entries.clone()));
                return Some(entries);
            }
        }
        let source = self.scan_source("gateway", identity, &files, since, now, cancel)?;
        let key = self.fold_key(&source, "gateway", since, now, None);
        let store_key = self.fold_store_key("gateway", &source.identity);
        if hosted_gateway_only {
            if let Some(cached) = lock(&self.gateway_cache)
                .as_ref()
                .and_then(|c| c.lookup(&key, now))
            {
                #[cfg(test)]
                self.gateway_hits
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                return Some(cached);
            }
            *lock(&self.gateway_cache) = None;
            if let Some(store) = self.fold_store {
                if let Some(bytes) = store.load_result(&store_key, &key) {
                    if let Some(fold) = codec::from_bytes::<StoredGatewayFold>(&bytes) {
                        #[cfg(test)]
                        self.gateway_hits
                            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                        *lock(&self.gateway_cache) =
                            Some(FoldCache::new(key, now, fold.entries.clone()));
                        return Some(fold.entries);
                    }
                }
            }
        }
        let mut selected = dedup_source(&source);
        if cancel.is_cancelled() {
            return None;
        }
        if hosted_gateway_only {
            selected.retain(|e| {
                e.model
                    .as_deref()
                    .is_some_and(|m| is_hosted_gateway_model(m.trim()))
            });
        }
        let entries: Vec<_> = selected.into_iter().cloned().collect();
        if hosted_gateway_only && entries.len() <= MAXIMUM_CACHED_GATEWAY_ENTRIES {
            *lock(&self.gateway_cache) = Some(FoldCache::new(key, now, entries.clone()));
            if let Some(store) = self.fold_store {
                let fold = StoredGatewayFold {
                    max_latest: source_max_latest(&source),
                    stored_at: now,
                    entries: entries.clone(),
                };
                store.store_result(&store_key, &key, &codec::to_bytes(&fold));
            }
        }
        Some(entries)
    }

    /// Parse what changed among `files` and apply the future-timestamp guard. `None` means the scan is
    /// incomplete: a source could not be read or holds a malformed record (logged with the file's
    /// name only), a row is dated in the future, or the scan was cancelled.
    fn scan_source(
        &self,
        kind: &str,
        identity: String,
        files: &[DiscoveredFile],
        since: f64,
        now: f64,
        cancel: &CancelToken,
    ) -> Option<Source> {
        let scanner = self.incremental_for(&identity);
        let scanned = match if self.organization_id.is_some() {
            scanner.scan_subset(files, Some(since), cancel)
        } else {
            scanner.scan(files, Some(since), cancel)
        } {
            Ok(scanned) => scanned,
            Err(ScanError::Cancelled) => return None,
            Err(error) => {
                qlog!(
                    Warn,
                    host::plugin_tag("claude"),
                    "session scan is incomplete, preserving last-good history: {error}"
                );
                return None;
            }
        };
        let gate = self.future_gate_key(kind, &identity);
        if first_future_dated(&scanned, now).is_some() {
            diagnostic_gate::log_once(&gate, || {
                qlog!(
                    Warn,
                    host::plugin_tag("claude"),
                    "session usage contains a timestamp more than five minutes ahead; preserving last-good history"
                );
            });
            return None;
        }
        diagnostic_gate::clear(&gate);
        Some(Source {
            files: scanned,
            identity,
        })
    }

    /// Drop this source's cached files when nothing is in scope any more (Swift scans an empty list).
    fn prune(&self, identity: &str, since: f64, cancel: &CancelToken) {
        if self.organization_id.is_some() {
            return;
        }
        if let Err(error) = self
            .incremental_for(identity)
            .scan(&[], Some(since), cancel)
        {
            if !matches!(error, ScanError::Cancelled) {
                qlog!(
                    Warn,
                    host::plugin_tag("claude"),
                    "could not prune the session cache: {error}"
                );
            }
        }
    }

    /// Shared per parse source, so every card over the same roots reuses one cache.
    fn incremental_for(&self, identity: &str) -> Arc<ClaudeIncrementalScanner> {
        if let Some(scanner) = &self.incremental {
            return scanner.clone();
        }
        incremental_for_identity(identity)
    }

    /// The stat-only warm-restart proof for the persisted aggregate fold. Returns the fold only
    /// when every condition the existing scan-plus-fold path validates is proven from metadata:
    /// ownership and root enumeration already ran in `source_files`; the checkpoint revisions
    /// must match the in-window discovered files exactly (stale, deleted, rotated, rewritten or
    /// appended files, and files never checkpointed, all refuse); the fold fingerprint over
    /// those discovered revisions must match the stored row (source identity, window, calendar
    /// zone, pricing token and account scope included); and the stored envelope's completion
    /// time must not be ahead of `now` while its latest contributing timestamp must still pass
    /// the future-timestamp guard at `now`. Legacy bare folds carry no such envelope and refuse
    /// here. Any refusal leaves the existing scan path to decide.
    fn fast_fold(
        &self,
        identity: &str,
        files: &[DiscoveredFile],
        since: f64,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> Option<([u8; 16], LogUsageScan)> {
        if cancel.is_cancelled() {
            return None;
        }
        let store = self.fold_store?;
        let checkpoints = self.incremental_for(identity).checkpoint_revisions()?;
        let in_window: Vec<DiscoveredFile> = files
            .iter()
            .filter(|file| file.revision.mtime() >= since)
            .cloned()
            .collect();
        // Account-scoped scans see a subset of the shared partition's files; the fold key below
        // hashes the exact discovered `in_window` set and revisions, so any added, deleted,
        // rotated, or corrupted file still misses even when other accounts' checkpoints remain.
        if in_window.is_empty()
            || (self.organization_id.is_none() && checkpoints.len() != in_window.len())
        {
            return None;
        }
        if in_window
            .iter()
            .any(|file| checkpoints.get(&file.path) != Some(&file.revision))
        {
            return None;
        }
        let key = self.fold_key_discovered(
            &in_window,
            "aggregate",
            identity,
            since,
            now,
            Some(pricing.aggregate_cache_token()),
        );
        let bytes = store.load_result(&self.fold_store_key("aggregate", identity), &key)?;
        let fold: StoredFold = serde_json::from_slice(&bytes).ok()?;
        if !fold.stored_at.is_finite() || fold.stored_at > now {
            return None;
        }
        if let Some(latest) = fold.max_latest {
            if !latest.is_finite() || latest > now + FUTURE_TOLERANCE_SECONDS {
                return None;
            }
        }
        if cancel.is_cancelled() {
            return None;
        }
        Some((key, fold.result))
    }

    /// Stat-only warm-restart proof for the persisted hosted-gateway projection (`gateway_entries`),
    /// mirroring [`Self::fast_fold`] so OpenCode workers never decode unchanged Claude checkpoints.
    fn fast_gateway_fold(
        &self,
        identity: &str,
        files: &[DiscoveredFile],
        since: f64,
        now: f64,
        cancel: &CancelToken,
    ) -> Option<([u8; 16], Vec<ClaudeEntry>)> {
        if cancel.is_cancelled() {
            return None;
        }
        let store = self.fold_store?;
        let checkpoints = self.incremental_for(identity).checkpoint_revisions()?;
        let in_window: Vec<DiscoveredFile> = files
            .iter()
            .filter(|file| file.revision.mtime() >= since)
            .cloned()
            .collect();
        if in_window.is_empty()
            || (self.organization_id.is_none() && checkpoints.len() != in_window.len())
        {
            return None;
        }
        if in_window
            .iter()
            .any(|file| checkpoints.get(&file.path) != Some(&file.revision))
        {
            return None;
        }
        let key = self.fold_key_discovered(&in_window, "gateway", identity, since, now, None);
        let bytes = store.load_result(&self.fold_store_key("gateway", identity), &key)?;
        let fold = codec::from_bytes::<StoredGatewayFold>(&bytes)?;
        if !fold.stored_at.is_finite() || fold.stored_at > now {
            return None;
        }
        if let Some(latest) = fold.max_latest {
            if !latest.is_finite() || latest > now + FUTURE_TOLERANCE_SECONDS {
                return None;
            }
        }
        if cancel.is_cancelled() {
            return None;
        }
        Some((key, fold.entries))
    }

    fn fold_context(
        &self,
        kind: &str,
        identity: &str,
        since: f64,
        now: f64,
        pricing_token: Option<&str>,
    ) -> Vec<String> {
        vec![
            kind.to_string(),
            SAVED_TOTALS_LAYOUT.to_string(),
            identity.to_string(),
            since.to_string(),
            zone_signature(since, now),
            pricing_token.unwrap_or("").to_string(),
            self.organization_id
                .as_deref()
                .unwrap_or("no-organization")
                .to_string(),
            self.account_id
                .as_deref()
                .unwrap_or("no-account")
                .to_string(),
            if self.allows_unattributed_sessions {
                "allows-unattributed"
            } else {
                "requires-owned-session"
            }
            .to_string(),
        ]
    }

    fn fold_key(
        &self,
        source: &Source,
        kind: &str,
        since: f64,
        now: f64,
        pricing_token: Option<&str>,
    ) -> [u8; 16] {
        let context = self.fold_context(kind, &source.identity, since, now, pricing_token);
        let context: Vec<&str> = context.iter().map(String::as_str).collect();
        fingerprint(&source.files, &context)
    }

    /// [`Self::fold_key`] over stat-only discovered files. Equal whenever the discovered
    /// revisions are the ones the scanned source would carry, which the checkpoint proof in
    /// [`Self::fast_fold`] establishes before this key is trusted.
    fn fold_key_discovered(
        &self,
        files: &[DiscoveredFile],
        kind: &str,
        identity: &str,
        since: f64,
        now: f64,
        pricing_token: Option<&str>,
    ) -> [u8; 16] {
        let context = self.fold_context(kind, identity, since, now, pricing_token);
        let context: Vec<&str> = context.iter().map(String::as_str).collect();
        fingerprint_discovered(files, &context)
    }

    /// The account scope a fold belongs to, shared by the diagnostic gate key and the durable
    /// fold-store key so both partition identically.
    fn scope_key(&self, kind: &str, identity: &str) -> String {
        [
            kind,
            identity,
            self.organization_id.as_deref().unwrap_or("no-organization"),
            self.account_id.as_deref().unwrap_or("no-account"),
            if self.allows_unattributed_sessions {
                "allows-unattributed"
            } else {
                "requires-owned-session"
            },
        ]
        .join("\n")
    }

    fn future_gate_key(&self, kind: &str, identity: &str) -> String {
        format!(
            "claude.sessions.future-timestamp.{}",
            stable_fingerprint(&self.scope_key(kind, identity))
        )
    }

    /// One durable row per scope: the fold fingerprint column carries the changing revisions,
    /// window, zone and pricing token, so changed sources overwrite instead of accumulating rows.
    fn fold_store_key(&self, kind: &str, identity: &str) -> String {
        format!(
            "claude-{kind}-v1:{}",
            stable_fingerprint(&self.scope_key(kind, identity))
        )
    }

    /// Stable source configuration identity rather than the discovered root list: Cowork adds session
    /// roots over time, and a new session must extend the same cache instead of cold-parsing every old
    /// file. Scoped root overrides pass an explicit identity so distinct homes stay partitioned.
    pub(super) fn parse_cache_identity(&self) -> String {
        match &self.cache_identity_override {
            Some(identity) => identity.clone(),
            None => super::roots::parse_source_identity(&self.home, self.env.as_ref()),
        }
    }
}

/// Every contributing entry in file order, deduplicated across the whole source.
fn dedup_source(source: &Source) -> Vec<&ClaudeEntry> {
    let mut deduplication = Deduplication::default();
    for file in &source.files {
        for entry in file.iter().filter(|e| e.contributes_usage()) {
            deduplication.append(entry);
        }
    }
    deduplication.into_entries()
}

pub(super) fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

#[cfg(test)]
mod cache_bound_tests {
    use super::*;

    #[test]
    fn active_scanner_retains_identity_under_registry_pressure() {
        let held = incremental_for_identity("bound-held");
        for index in 0..=crate::scan::MAX_SCANNER_REGISTRY_ENTRIES {
            let _ = incremental_for_identity(&format!("bound-{index}"));
        }
        assert!(Arc::ptr_eq(&held, &incremental_for_identity("bound-held")));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scan::{DiscoveredFile, Extensions, LineParser, Revision};
    use serde_json::json;
    use std::io::Write;
    use std::path::{Path, PathBuf};

    const NOW: f64 = 1_796_854_800.0;
    const RECORD_TS: &str = "2026-12-09T21:00:00Z";

    fn record(id: &str, input: i64, output: i64) -> String {
        record_at(id, RECORD_TS, "claude-sonnet-4", input, output)
    }

    fn record_at(id: &str, timestamp: &str, model: &str, input: i64, output: i64) -> String {
        json!({
            "type": "assistant",
            "timestamp": timestamp,
            "message": {"id": id, "model": model, "usage": {"input_tokens": input, "output_tokens": output}}
        })
        .to_string()
    }

    fn iso(epoch: f64) -> String {
        chrono::DateTime::from_timestamp(epoch as i64, 0)
            .unwrap()
            .format("%Y-%m-%dT%H:%M:%SZ")
            .to_string()
    }

    fn total_tokens(scan: &LogUsageScan) -> i64 {
        scan.series.daily.iter().map(|day| day.total_tokens).sum()
    }

    fn write_logs(home: &Path, name: &str, records: &[String]) -> PathBuf {
        let projects = home.join(".claude/projects");
        std::fs::create_dir_all(&projects).unwrap();
        let path = projects.join(name);
        let mut content = records.join("\n");
        if !content.is_empty() {
            content.push('\n');
        }
        std::fs::write(&path, content).unwrap();
        path
    }

    /// A scanner pair wired like the live worker: checkpoint partition and fold rows share one
    /// store, so a new pair starts with nothing decoded in memory.
    fn fast_scanner(
        home: &Path,
        store: &'static ScanStore,
        partition: &str,
        account_uuid: Option<&str>,
    ) -> (Arc<ClaudeIncrementalScanner>, ClaudeLogScanner) {
        let incremental = Arc::new(ClaudeIncrementalScanner::new(
            ClaudeLineParser::default(),
            partition,
            Some(store),
        ));
        let mut config = ClaudeLogConfig::new(home.to_path_buf());
        config.env = Arc::new(|_| None);
        config.account_uuid = account_uuid.map(ToOwned::to_owned);
        config.incremental = Some(incremental.clone());
        config.fold_store = Some(store);
        (incremental, ClaudeLogScanner::new(config))
    }

    fn complete_scan(
        scanner: &ClaudeLogScanner,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> LogUsageScan {
        match scanner.scan_result(days_back, now, pricing, cancel) {
            ClaudeScanResult::Complete(Some(scan)) => scan,
            ClaudeScanResult::Complete(None) => panic!("expected usage, got an empty scan"),
            ClaudeScanResult::Incomplete => panic!("expected a complete scan"),
        }
    }

    /// Cold-scan a small priced fixture and assert its token total.
    fn cold_with(
        partition: &str,
        specs: &[(&str, &[(i64, i64)])],
        expected_total: i64,
    ) -> (tempfile::TempDir, &'static ScanStore, LogUsageScan) {
        let home = tempfile::tempdir().unwrap();
        for (name, rows) in specs {
            let records: Vec<String> = rows
                .iter()
                .enumerate()
                .map(|(index, (input, output))| record(&format!("{name}-{index}"), *input, *output))
                .collect();
            write_logs(home.path(), name, &records);
        }
        let store: &'static ScanStore =
            Box::leak(Box::new(ScanStore::at(home.path().join("scan.sqlite3"))));
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let (_incremental, scanner) = fast_scanner(home.path(), store, partition, None);
        let cold = complete_scan(&scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&cold), expected_total);
        (home, store, cold)
    }

    /// The provider used to build a new scanner per refresh, discarding the fold cache: unchanged
    /// sources re-folded every entry. The completed fold is now reused in memory per scanner and
    /// durably through the shared scan store, so a fresh scanner (one-shot worker) hits it too —
    /// until a source revision changes the fold fingerprint.
    #[test]
    fn unchanged_fold_is_reused_across_scanners_until_a_source_changes() {
        let home = tempfile::tempdir().unwrap();
        let projects = home.path().join(".claude/projects");
        std::fs::create_dir_all(&projects).unwrap();
        let log = projects.join("log.jsonl");
        std::fs::write(&log, format!("{}\n", record("first", 100, 5))).unwrap();

        let store: &'static ScanStore =
            Box::leak(Box::new(ScanStore::at(home.path().join("scan.sqlite3"))));
        let incremental = Arc::new(ClaudeIncrementalScanner::new(
            ClaudeLineParser::default(),
            "claude-fold-reuse-test",
            None,
        ));
        let make_scanner = || {
            let mut config = ClaudeLogConfig::new(home.path().into());
            config.env = Arc::new(|_| None);
            config.incremental = Some(incremental.clone());
            config.fold_store = Some(store);
            ClaudeLogScanner::new(config)
        };
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let now = 1_796_854_800.0;

        let scanner = make_scanner();
        let ClaudeScanResult::Complete(Some(first)) =
            scanner.scan_result(2, now, &pricing, &cancel)
        else {
            panic!("first scan must complete with usage");
        };
        assert_eq!(total_tokens(&first), 105);
        assert_eq!(scanner.aggregate_hits_for_test(), 0);

        let ClaudeScanResult::Complete(Some(again)) =
            scanner.scan_result(2, now, &pricing, &cancel)
        else {
            panic!("unchanged scan must complete with usage");
        };
        assert_eq!(again, first);
        assert_eq!(scanner.aggregate_hits_for_test(), 1);

        // A fresh scanner has an empty in-memory cache; the durable fold serves it.
        let fresh = make_scanner();
        let ClaudeScanResult::Complete(Some(restarted)) =
            fresh.scan_result(2, now, &pricing, &cancel)
        else {
            panic!("scan after restart must complete with usage");
        };
        assert_eq!(restarted, first);
        assert_eq!(fresh.aggregate_hits_for_test(), 1);

        // Appending a turn changes the source revision and forces one re-fold.
        std::fs::OpenOptions::new()
            .append(true)
            .open(&log)
            .unwrap()
            .write_all(format!("{}\n", record("second", 50, 5)).as_bytes())
            .unwrap();
        let ClaudeScanResult::Complete(Some(appended)) =
            fresh.scan_result(2, now, &pricing, &cancel)
        else {
            panic!("appended scan must complete with usage");
        };
        assert_eq!(total_tokens(&appended), 160);
        assert_eq!(fresh.aggregate_hits_for_test(), 1);
        let ClaudeScanResult::Complete(Some(appended_again)) =
            fresh.scan_result(2, now, &pricing, &cancel)
        else {
            panic!("unchanged appended scan must complete with usage");
        };
        assert_eq!(appended_again, appended);
        assert_eq!(fresh.aggregate_hits_for_test(), 2);
    }

    /// A fresh scanner with a fresh incremental scanner (nothing decoded in memory) is the
    /// one-shot scan-worker warm restart. Before the fast path it decoded every checkpoint row
    /// in `load_from_store` before consulting the persisted fold; now the fold is proven from
    /// revisions and returned intact — unknown-model tokens and estimate metadata included —
    /// until a source actually changes.
    #[test]
    fn warm_restart_returns_persisted_fold_without_decoding_checkpoints() {
        let home = tempfile::tempdir().unwrap();
        let log_a = write_logs(
            home.path(),
            "a.jsonl",
            &[record("a1", 100, 5), record("a2", 10, 1)],
        );
        write_logs(
            home.path(),
            "b.jsonl",
            &[
                record_at("b1", RECORD_TS, "acme-unpriced-9", 40, 2),
                record("b2", 20, 0),
            ],
        );
        write_logs(
            home.path(),
            "c.jsonl",
            &[record("c1", 30, 5), record("c2", 0, 7)],
        );
        let store: &'static ScanStore =
            Box::leak(Box::new(ScanStore::at(home.path().join("scan.sqlite3"))));
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let partition = "claude-fast-path-warm";

        let (_inc_cold, cold_scanner) = fast_scanner(home.path(), store, partition, None);
        let cold = complete_scan(&cold_scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&cold), 220);
        assert_eq!(cold_scanner.aggregate_hits_for_test(), 0);
        assert!(cold
            .unknown_models_by_day
            .values()
            .any(|models| models.contains("acme-unpriced-9")));

        // The exact checkpoint payload a warm restart used to decode before the fold lookup.
        let rows = store.load_partition(partition, ClaudeLineParser::LAYOUT);
        let avoided_bytes: usize = rows
            .iter()
            .map(|row| row.state.len() + row.items.len() + row.fragment_items.len())
            .sum();
        assert_eq!(rows.len(), 3);
        assert!(avoided_bytes > 0);

        let (inc_warm, warm_scanner) = fast_scanner(home.path(), store, partition, None);
        let warm = complete_scan(&warm_scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(warm, cold);
        assert_eq!(warm_scanner.aggregate_hits_for_test(), 1);
        assert_eq!(
            inc_warm.decoded_rows_for_test(),
            0,
            "warm restart must not decode any of the {avoided_bytes} checkpoint bytes"
        );

        // The fast hit leaves the partition unloaded, so a second fresh restart proves it again.
        let (inc_warm2, warm2_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            complete_scan(&warm2_scanner, 2, NOW, &pricing, &cancel),
            cold
        );
        assert_eq!(inc_warm2.decoded_rows_for_test(), 0);

        // An append changes one revision: that restart takes the existing scan path (decoding
        // every checkpoint row), then the next warm restart fast-paths the new fold.
        std::fs::OpenOptions::new()
            .append(true)
            .open(&log_a)
            .unwrap()
            .write_all(format!("{}\n", record("a3", 50, 5)).as_bytes())
            .unwrap();
        let (inc_appended, appended_scanner) = fast_scanner(home.path(), store, partition, None);
        let appended = complete_scan(&appended_scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&appended), 275);
        assert_eq!(appended_scanner.aggregate_hits_for_test(), 0);
        assert_eq!(inc_appended.decoded_rows_for_test(), 3);

        let (inc_after, after_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            complete_scan(&after_scanner, 2, NOW, &pricing, &cancel),
            appended
        );
        assert_eq!(after_scanner.aggregate_hits_for_test(), 1);
        assert_eq!(inc_after.decoded_rows_for_test(), 0);
    }

    /// The discovered-file fold key must be the scanned-source fold key, and must move with the
    /// pricing token and the window: those equalities are what make the stat-only fingerprint a
    /// proof of the stored fold rather than a similar-looking hash.
    #[test]
    fn discovered_fold_key_matches_scanned_fold_key_and_covers_context() {
        let home = tempfile::tempdir().unwrap();
        let mut config = ClaudeLogConfig::new(home.path().into());
        config.env = Arc::new(|_| None);
        let scanner = ClaudeLogScanner::new(config);
        let first = Revision {
            size: 42,
            mtime_ns: 7,
            ctime_ns: 8,
            dev: 9,
            ino: 10,
        };
        let discovered = vec![
            DiscoveredFile {
                path: PathBuf::from("/tmp/one.jsonl"),
                revision: first,
            },
            DiscoveredFile {
                path: PathBuf::from("/tmp/two.jsonl"),
                revision: Revision { size: 43, ..first },
            },
        ];
        let scanned: Vec<FileItems<ClaudeEntry>> = discovered
            .iter()
            .map(|file| FileItems {
                path: file.path.clone(),
                revision: file.revision,
                items: Arc::new(Vec::new()),
                fragment: Arc::new(Vec::new()),
                latest_timestamp: None,
            })
            .collect();
        let source = Source {
            files: scanned,
            identity: "identity".to_string(),
        };
        let since = NOW - 86_400.0;
        let scanned_key = scanner.fold_key(&source, "aggregate", since, NOW, Some("pricing-a"));
        let discovered_key = scanner.fold_key_discovered(
            &discovered,
            "aggregate",
            "identity",
            since,
            NOW,
            Some("pricing-a"),
        );
        assert_eq!(scanned_key, discovered_key);
        assert_ne!(
            discovered_key,
            scanner.fold_key_discovered(
                &discovered,
                "aggregate",
                "identity",
                since,
                NOW,
                Some("pricing-b")
            )
        );
        assert_ne!(
            discovered_key,
            scanner.fold_key_discovered(
                &discovered,
                "aggregate",
                "identity",
                since - 86_400.0,
                NOW,
                Some("pricing-a")
            )
        );
    }

    /// A wider window or a different account scope changes the fold fingerprint (and the scope
    /// row), so the fast path must refuse even though every checkpoint revision still matches.
    #[test]
    fn fast_path_misses_on_window_and_scope_change() {
        let specs: &[(&str, &[(i64, i64)])] = &[("a.jsonl", &[(100, 5)]), ("b.jsonl", &[(20, 0)])];
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();

        let (home, store, cold) = cold_with("claude-fast-path-window", specs, 125);
        let (inc_wide, wide_scanner) =
            fast_scanner(home.path(), store, "claude-fast-path-window", None);
        assert_eq!(
            complete_scan(&wide_scanner, 5, NOW, &pricing, &cancel),
            cold
        );
        assert_eq!(wide_scanner.aggregate_hits_for_test(), 0);
        assert_eq!(inc_wide.decoded_rows_for_test(), 2);

        let (home, store, cold) = cold_with("claude-fast-path-scope", specs, 125);
        let (inc_scoped, scoped_scanner) = fast_scanner(
            home.path(),
            store,
            "claude-fast-path-scope",
            Some("11111111-1111-1111-1111-111111111111"),
        );
        assert_eq!(
            complete_scan(&scoped_scanner, 2, NOW, &pricing, &cancel),
            cold
        );
        assert_eq!(scoped_scanner.aggregate_hits_for_test(), 0);
        assert_eq!(inc_scoped.decoded_rows_for_test(), 2);
    }

    /// The stored fold passed the future-timestamp guard at its completion `now`, within the
    /// five-minute tolerance. Replaying that fold at an earlier `now` (backwards clock) must
    /// refuse the fast path and let the existing guard report the source incomplete, while the
    /// same fold at the original `now` still fast-paths.
    #[test]
    fn fast_path_refuses_future_dated_fold_at_earlier_now() {
        let home = tempfile::tempdir().unwrap();
        write_logs(
            home.path(),
            "future.jsonl",
            &[record_at(
                "future",
                &iso(NOW + 240.0),
                "claude-sonnet-4",
                11,
                5,
            )],
        );
        let store: &'static ScanStore =
            Box::leak(Box::new(ScanStore::at(home.path().join("scan.sqlite3"))));
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let partition = "claude-fast-path-future";

        let (_inc_cold, cold_scanner) = fast_scanner(home.path(), store, partition, None);
        let cold = complete_scan(&cold_scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&cold), 16);

        let (inc_early, early_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            early_scanner.scan_result(2, NOW - 3_600.0, &pricing, &cancel),
            ClaudeScanResult::Incomplete
        );
        assert_eq!(inc_early.decoded_rows_for_test(), 1);

        let (inc_now, now_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(complete_scan(&now_scanner, 2, NOW, &pricing, &cancel), cold);
        assert_eq!(inc_now.decoded_rows_for_test(), 0);
    }

    fn three_file_specs() -> [(&'static str, &'static [(i64, i64)]); 3] {
        [
            ("a.jsonl", &[(100, 5)]),
            ("b.jsonl", &[(20, 0)]),
            ("c.jsonl", &[(30, 5)]),
        ]
    }

    /// An org-scoped scanner sees only the subset of files its organization owns while sharing the
    /// physical-root checkpoint partition with the unscoped scanner. Scanning its subset must not
    /// prune the sibling account's checkpoints, and a warm restart must hit `fast_fold` for the
    /// org-scoped account without decoding any checkpoint rows.
    #[test]
    fn fast_path_serves_account_subset_without_pruning_siblings() {
        let partition = "claude-fast-path-subset";
        let (home, store, _full) = cold_with(partition, &three_file_specs(), 160);
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();

        let make_scoped = |org: &'static str| {
            let incremental = Arc::new(ClaudeIncrementalScanner::new(
                ClaudeLineParser::default(),
                partition,
                Some(store),
            ));
            let mut config = ClaudeLogConfig::new(home.path().to_path_buf());
            config.env = Arc::new(|_| None);
            config.organization_uuid = Some(org.to_string());
            config.incremental = Some(incremental.clone());
            config.fold_store = Some(store);
            config.ownership_lookup = Some(Arc::new(|file| OwnershipLookup::Readable {
                organization_id: Some(if file.path.ends_with("b.jsonl") {
                    "org-b".to_string()
                } else {
                    "org-a".to_string()
                }),
                account_id: None,
                is_ambiguous: false,
            }));
            (incremental, ClaudeLogScanner::new(config))
        };

        let (_inc_cold, cold_scoped) = make_scoped("org-b");
        let scoped = complete_scan(&cold_scoped, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&scoped), 20);
        assert_eq!(
            store
                .load_partition_revisions(partition, ClaudeLineParser::LAYOUT)
                .len(),
            3,
            "org-scoped subset scan must not prune sibling checkpoints"
        );

        let (inc_warm, warm_scoped) = make_scoped("org-b");
        assert_eq!(
            complete_scan(&warm_scoped, 2, NOW, &pricing, &cancel),
            scoped
        );
        assert_eq!(warm_scoped.aggregate_hits_for_test(), 1);
        assert_eq!(inc_warm.decoded_rows_for_test(), 0);

        let (inc_full_warm, full_warm) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            total_tokens(&complete_scan(&full_warm, 2, NOW, &pricing, &cancel)),
            160
        );
        assert_eq!(full_warm.aggregate_hits_for_test(), 1);
        assert_eq!(inc_full_warm.decoded_rows_for_test(), 0);
    }

    /// Deleting a checkpointed file must not return the stale fold: the discovered set no
    /// longer matches the checkpoint revisions, and the existing path re-folds the remainder.
    #[test]
    fn fast_path_misses_when_a_file_is_deleted() {
        let (home, store, _cold) = cold_with("claude-fast-path-delete", &three_file_specs(), 160);
        std::fs::remove_file(home.path().join(".claude/projects/c.jsonl")).unwrap();
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let (inc, scanner) = fast_scanner(home.path(), store, "claude-fast-path-delete", None);
        let scan = complete_scan(&scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&scan), 125);
        assert_eq!(scanner.aggregate_hits_for_test(), 0);
        assert_eq!(inc.decoded_rows_for_test(), 3);
    }

    /// Rotating a file (recreated under the same path with a new inode and content) changes its
    /// revision, so the stale fold must not be returned.
    #[test]
    fn fast_path_misses_when_a_file_is_rotated() {
        let (home, store, _cold) = cold_with("claude-fast-path-rotate", &three_file_specs(), 160);
        let projects = home.path().join(".claude/projects");
        let staged = projects.join("rotated.tmp");
        std::fs::write(&staged, format!("{}\n", record("b-new", 200, 0))).unwrap();
        std::fs::rename(&staged, projects.join("b.jsonl")).unwrap();
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let (inc, scanner) = fast_scanner(home.path(), store, "claude-fast-path-rotate", None);
        let scan = complete_scan(&scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&scan), 340);
        assert_eq!(scanner.aggregate_hits_for_test(), 0);
        assert_eq!(inc.decoded_rows_for_test(), 3);
    }

    /// A checkpoint row emptied of its encoded rows cannot prove its file (the revisions query
    /// omits it), so the restart takes the existing path: the corrupt row is reported and the
    /// file re-parsed (repairing the checkpoint), while the intact fold row still serves
    /// durably that once; only then does the fast path serve again.
    #[test]
    fn fast_path_misses_on_corrupt_checkpoint_and_repairs_it() {
        let partition = "claude-fast-path-corrupt";
        let (home, store, cold) = cold_with(partition, &three_file_specs(), 160);
        let mut corrupt = store
            .load_partition(partition, ClaudeLineParser::LAYOUT)
            .into_iter()
            .find(|row| row.path.ends_with("b.jsonl"))
            .unwrap();
        corrupt.items.clear();
        store.commit(partition, ClaudeLineParser::LAYOUT, &[corrupt], &[]);

        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let (inc, scanner) = fast_scanner(home.path(), store, partition, None);
        let repaired = complete_scan(&scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(repaired, cold);
        assert_eq!(scanner.aggregate_hits_for_test(), 1);
        assert_eq!(inc.decoded_rows_for_test(), 2);

        let (inc_after, after_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            complete_scan(&after_scanner, 2, NOW, &pricing, &cancel),
            cold
        );
        assert_eq!(inc_after.decoded_rows_for_test(), 0);
    }

    /// Folds persisted before the envelope existed hold the bare result. The first warm restart
    /// cannot fast-path them (no future-date or completion proof travels along), so it takes
    /// the existing scan, hits the bare fold, and rewrites it as an envelope; the next restart
    /// fast-paths.
    #[test]
    fn legacy_bare_fold_is_upgraded_then_fast_paths() {
        let partition = "claude-fast-path-legacy";
        let specs: &[(&str, &[(i64, i64)])] = &[("a.jsonl", &[(100, 5)]), ("b.jsonl", &[(20, 0)])];
        let (home, store, cold) = cold_with(partition, specs, 125);
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();

        let (inc_setup, scanner) = fast_scanner(home.path(), store, partition, None);
        let identity = scanner.parse_cache_identity();
        let discovered =
            crate::scan::discover(&home.path().join(".claude/projects"), Extensions::Jsonl)
                .unwrap();
        assert_eq!(discovered.len(), 2);
        let since = since_date(2, NOW);
        let scanned = inc_setup.scan(&discovered, Some(since), &cancel).unwrap();
        let source = Source {
            files: scanned,
            identity: identity.clone(),
        };
        let key = scanner.fold_key(
            &source,
            "aggregate",
            since,
            NOW,
            Some(pricing.aggregate_cache_token()),
        );
        let store_key = scanner.fold_store_key("aggregate", &identity);
        assert!(store.load_result(&store_key, &key).is_some());
        store.store_result(&store_key, &key, &serde_json::to_vec(&cold).unwrap());

        let (inc_upgraded, upgraded_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            complete_scan(&upgraded_scanner, 2, NOW, &pricing, &cancel),
            cold
        );
        assert_eq!(upgraded_scanner.aggregate_hits_for_test(), 1);
        assert_eq!(inc_upgraded.decoded_rows_for_test(), 2);

        let (inc_fast, fast_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            complete_scan(&fast_scanner, 2, NOW, &pricing, &cancel),
            cold
        );
        assert_eq!(inc_fast.decoded_rows_for_test(), 0);
    }

    /// A writer holding a trailing line open leaves provisional fragment rows in the fold. The
    /// fast path returns that fold intact while the revision is unchanged, and the completed
    /// line is picked up by the existing path once the newline lands.
    #[test]
    fn fast_path_preserves_partial_tail_until_the_line_completes() {
        let home = tempfile::tempdir().unwrap();
        let projects = home.path().join(".claude/projects");
        std::fs::create_dir_all(&projects).unwrap();
        let log = projects.join("tail.jsonl");
        std::fs::write(
            &log,
            format!("{}\n{}", record("p1", 10, 1), record("p2", 20, 2)),
        )
        .unwrap();
        let store: &'static ScanStore =
            Box::leak(Box::new(ScanStore::at(home.path().join("scan.sqlite3"))));
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let partition = "claude-fast-path-tail";

        let (_inc_cold, cold_scanner) = fast_scanner(home.path(), store, partition, None);
        let cold = complete_scan(&cold_scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&cold), 33);

        let (inc_warm, warm_scanner) = fast_scanner(home.path(), store, partition, None);
        assert_eq!(
            complete_scan(&warm_scanner, 2, NOW, &pricing, &cancel),
            cold
        );
        assert_eq!(inc_warm.decoded_rows_for_test(), 0);

        std::fs::OpenOptions::new()
            .append(true)
            .open(&log)
            .unwrap()
            .write_all(format!("\n{}\n", record("p3", 30, 3)).as_bytes())
            .unwrap();
        let (inc_done, done_scanner) = fast_scanner(home.path(), store, partition, None);
        let completed = complete_scan(&done_scanner, 2, NOW, &pricing, &cancel);
        assert_eq!(total_tokens(&completed), 66);
        assert_eq!(inc_done.decoded_rows_for_test(), 1);
    }

    /// Cancellation refuses the fast path like every other stage: nothing is published.
    #[test]
    fn fast_path_never_publishes_when_cancelled() {
        let specs: &[(&str, &[(i64, i64)])] = &[("a.jsonl", &[(100, 5)])];
        let (home, store, _cold) = cold_with("claude-fast-path-cancel", specs, 105);
        let pricing = ModelPricing::default();
        let (_inc, scanner) = fast_scanner(home.path(), store, "claude-fast-path-cancel", None);
        let cancel = CancelToken::new();
        cancel.cancel();
        assert_eq!(
            scanner.scan_result(2, NOW, &pricing, &cancel),
            ClaudeScanResult::Incomplete
        );
    }

    #[test]
    fn fast_gateway_fold_reuses_persisted_entries_across_fresh_scanners() {
        let home = tempfile::tempdir().unwrap();
        let store: &'static ScanStore =
            Box::leak(Box::new(ScanStore::at(home.path().join("scan.sqlite3"))));
        write_logs(
            home.path(),
            "a.jsonl",
            &[
                record_at("m1", RECORD_TS, "anthropic/opencode_go/glm-5.2", 120, 30),
                record_at("m2", RECORD_TS, "claude-sonnet-4", 500, 50),
            ],
        );
        let cancel = CancelToken::new();
        let partition = "claude-fast-gateway";

        let (inc_cold, cold_scanner) = fast_scanner(home.path(), store, partition, None);
        let cold = cold_scanner.gateway_entries(2, NOW, None, &cancel).unwrap();
        assert_eq!(cold.len(), 1);
        assert_eq!(cold[0].tokens.total_tokens(), 150);
        assert_eq!(inc_cold.decoded_rows_for_test(), 0);

        let (inc_warm, warm_scanner) = fast_scanner(home.path(), store, partition, None);
        let warm = warm_scanner.gateway_entries(2, NOW, None, &cancel).unwrap();
        assert_eq!(warm, cold);
        assert_eq!(warm_scanner.gateway_hits_for_test(), 1);
        assert_eq!(
            inc_warm.decoded_rows_for_test(),
            0,
            "warm gateway fold must not decode checkpoint rows"
        );

        // Append a new gateway record and confirm invalidation picks it up.
        let log = home.path().join(".claude/projects/a.jsonl");
        std::fs::OpenOptions::new()
            .append(true)
            .open(&log)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    record_at("m3", RECORD_TS, "anthropic/opencode/big-pickle", 40, 10)
                )
                .as_bytes(),
            )
            .unwrap();
        let (_inc_after, after_scanner) = fast_scanner(home.path(), store, partition, None);
        let after = after_scanner
            .gateway_entries(2, NOW, None, &cancel)
            .unwrap();
        assert_eq!(after.len(), 2);
    }
}

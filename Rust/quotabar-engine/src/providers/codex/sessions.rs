//! Codex rollout discovery and native session accounting (Swift `CodexLogUsageScanner`).
//!
//! The line parser and parser state already live in `rollout_parse` / `rollout_state`; this module
//! adds the shared incremental scanner, home/peer attribution, deduplication and the priced fold.

use super::archive_owners::retain_account_files;
use super::event::Event;
use super::rollout_parse::CodexLineParser;
use crate::accounting::{
    day_key, DailyUsageAccumulator, DayZone, LogUsageScan, RowOptions, SAVED_TOTALS_LAYOUT,
};
use crate::context::CancelToken;
use crate::model::ModelUsageEntry;
use crate::pricing::{ModelPricing, ModelRates, TokenBreakdown};
use crate::providers::claude::gateway::is_hosted_gateway_model;
use crate::scan::{
    codec, discover_all, first_future_dated, DiscoveredFile, Extensions, IncrementalScanner,
    Reader, Record, ScanStore, Writer, FUTURE_TOLERANCE_SECONDS,
};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

#[derive(Clone, Debug, PartialEq)]
pub enum CodexScanResult {
    Complete(Option<LogUsageScan>),
    Incomplete,
}

/// Per-file account attribution for a shared `~/.codex` tree. A rollout names its creator in
/// `session_meta.payload.creator_account_id`; files under `home` are kept only for `identity` (plus
/// unattributed files when `keeps_unattributed`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SharedAttribution {
    pub home: PathBuf,
    pub identity: String,
    pub keeps_unattributed: bool,
}

/// The last completed priced fold for one shared scanner, served again while the discovered
/// files, pricing token, zone and window still describe it exactly (the router/proxy scanners
/// cache the same way). Without it every refresh re-clones every cached event and re-prices the
/// whole lifetime corpus even when no file changed; with it an unchanged refresh costs discovery
/// plus this fingerprint check.
#[derive(Clone, Debug)]
struct CachedNativeFold {
    fingerprint: [u8; 32],
    days_back: usize,
    pricing_token: String,
    zone: String,
    observed_at: f64,
    /// Earliest event timestamp the fold included; a later, narrower window may only reuse the
    /// fold while this still lies inside it.
    oldest_in_window: Option<f64>,
    result: Option<LogUsageScan>,
    recent_quota_events: Option<Arc<Vec<Event>>>,
}

#[derive(serde::Serialize, serde::Deserialize)]
struct PersistedNativeFold {
    observed_at: f64,
    oldest_in_window: Option<f64>,
    result: Option<LogUsageScan>,
    recent_quota_events: Option<Arc<Vec<Event>>>,
}

fn native_fold_fingerprint(
    file_fingerprint: &[u8; 32],
    days_back: usize,
    pricing_token: &str,
    zone: &str,
) -> [u8; 16] {
    let mut hasher = Sha256::new();
    hasher.update(SAVED_TOTALS_LAYOUT);
    hasher.update(file_fingerprint);
    hasher.update((days_back as u64).to_le_bytes());
    hasher.update((pricing_token.len() as u64).to_le_bytes());
    hasher.update(pricing_token.as_bytes());
    hasher.update((zone.len() as u64).to_le_bytes());
    hasher.update(zone.as_bytes());
    let digest = hasher.finalize();
    let mut out = [0u8; 16];
    out.copy_from_slice(&digest[..16]);
    out
}

pub struct CodexSessionScanner {
    homes: Vec<PathBuf>,
    peer_homes: Vec<PathBuf>,
    default_home: PathBuf,
    shared_attribution: Option<SharedAttribution>,
    scanner: Arc<IncrementalScanner<CodexLineParser>>,
    fold_cache: Arc<Mutex<Option<CachedNativeFold>>>,
    fold_store: Option<&'static ScanStore>,
    native_cache_key: String,
    gateway_cache_key: String,
}

impl CodexSessionScanner {
    pub fn new(
        home: PathBuf,
        homes: Vec<PathBuf>,
        peer_homes: Vec<PathBuf>,
        shared_attribution: Option<SharedAttribution>,
    ) -> Self {
        let default_home = home.join(".codex");
        let partition = partition_key(&homes, &peer_homes, shared_attribution.as_ref());
        let shared = shared_scanner(&partition);
        CodexSessionScanner {
            homes,
            peer_homes,
            default_home,
            shared_attribution,
            scanner: shared.scanner,
            fold_cache: shared.fold_cache,
            fold_store: Some(ScanStore::shared()),
            native_cache_key: format!("codex-native-v3:{partition}"),
            gateway_cache_key: format!("codex-gateway-v3:{partition}"),
        }
    }

    /// Test construction with an in-memory-only parse cache, so scans never touch the shared
    /// on-disk store. The fold cache still lives behind one `Arc` for the scanner's lifetime,
    /// which is how the registry shares it across the per-refresh instances production builds.
    #[cfg(test)]
    fn in_memory(home: PathBuf, homes: Vec<PathBuf>) -> Self {
        let default_home = home.join(".codex");
        let partition = format!(
            "codex-test:{}",
            homes
                .first()
                .map(|h| h.display().to_string())
                .unwrap_or_default()
        );
        CodexSessionScanner {
            homes,
            peer_homes: Vec::new(),
            default_home,
            shared_attribution: None,
            scanner: Arc::new(IncrementalScanner::new(
                CodexLineParser::default(),
                partition.clone(),
                None,
            )),
            fold_cache: Arc::new(Mutex::new(None)),
            fold_store: None,
            native_cache_key: format!("codex-native-v3:{partition}"),
            gateway_cache_key: format!("codex-gateway-v3:{partition}"),
        }
    }

    pub fn scan_result(
        &self,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> CodexScanResult {
        let files = match self.session_files(cancel) {
            Ok(files) => files,
            Err(()) => return CodexScanResult::Incomplete,
        };
        let since = now - days_back as f64 * 86_400.0;
        if cancel.is_cancelled() {
            return CodexScanResult::Incomplete;
        }
        // Serve the last completed fold while nothing it folded has changed. The fingerprint
        // covers every discovered file's path and revision, so an append, rewrite or new file
        // misses; the pricing token, zone signature, window width and earliest included event
        // cover the inputs discovery cannot see. Only complete folds are cached, and a cached
        // fold passed the future-timestamp guard when it was built, so an unchanged file set is
        // still inside the guard at any later `now`.
        let fingerprint = gateway_file_fingerprint(&files);
        let pricing_token = pricing.aggregate_cache_token().to_string();
        let zone = crate::providers::claude::util::zone_signature(since, now);
        {
            let cache = self.fold_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(cached) = cache.as_ref() {
                if cached.fingerprint == fingerprint
                    && cached.days_back == days_back
                    && cached.pricing_token == pricing_token
                    && cached.zone == zone
                    && now >= cached.observed_at
                    && cached
                        .oldest_in_window
                        .map_or(true, |oldest| oldest >= since)
                {
                    return CodexScanResult::Complete(cached.result.clone());
                }
            }
        }
        let persisted_fp = native_fold_fingerprint(&fingerprint, days_back, &pricing_token, &zone);
        if let Some(store) = self.fold_store {
            if let Some(bytes) = store.load_result(&self.native_cache_key, &persisted_fp) {
                if let Ok(persisted) = serde_json::from_slice::<PersistedNativeFold>(&bytes) {
                    if persisted.observed_at.is_finite()
                        && now >= persisted.observed_at
                        && persisted
                            .oldest_in_window
                            .map_or(true, |oldest| oldest >= since)
                    {
                        let result = persisted.result.clone();
                        *self.fold_cache.lock().unwrap_or_else(|e| e.into_inner()) =
                            Some(CachedNativeFold {
                                fingerprint,
                                days_back,
                                pricing_token,
                                zone,
                                observed_at: persisted.observed_at,
                                oldest_in_window: persisted.oldest_in_window,
                                result: result.clone(),
                                recent_quota_events: persisted.recent_quota_events,
                            });
                        return CodexScanResult::Complete(result);
                    }
                }
            }
        }
        if files.is_empty() {
            return match self.scanner.scan(&[], None, cancel) {
                Ok(_) => {
                    self.store_fold(CachedNativeFold {
                        fingerprint,
                        days_back,
                        pricing_token,
                        zone,
                        observed_at: now,
                        oldest_in_window: None,
                        result: None,
                        recent_quota_events: Some(Arc::new(Vec::new())),
                    });
                    CodexScanResult::Complete(None)
                }
                Err(_) => CodexScanResult::Incomplete,
            };
        }
        let parsed = match self.scanner.scan(&files, Some(since), cancel) {
            Ok(parsed) => parsed,
            Err(_) => return CodexScanResult::Incomplete,
        };
        if first_future_dated(&parsed, now).is_some() {
            return CodexScanResult::Incomplete;
        }
        let events: Vec<Event> = parsed
            .iter()
            .flat_map(|file| file.items.iter().cloned())
            .collect();
        if cancel.is_cancelled() {
            return CodexScanResult::Incomplete;
        }
        let oldest_in_window = events
            .iter()
            .filter(|event| event.timestamp >= since)
            .map(|event| event.timestamp)
            .reduce(f64::min);
        let result = aggregate(&events, since, pricing);
        self.store_fold(CachedNativeFold {
            fingerprint,
            days_back,
            pricing_token,
            zone,
            observed_at: now,
            oldest_in_window,
            result: Some(result.clone()),
            recent_quota_events: super::quota_speed::recent_events(events.iter(), now, |e| {
                e.timestamp
            }),
        });
        CodexScanResult::Complete(Some(result))
    }

    pub(super) fn recent_quota_events(&self, now: f64) -> Option<Arc<Vec<Event>>> {
        let cache = self
            .fold_cache
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let fold = cache.as_ref()?;
        (now >= fold.observed_at).then_some(())?;
        fold.recent_quota_events.clone()
    }

    fn store_fold(&self, fold: CachedNativeFold) {
        if let Some(store) = self.fold_store {
            let fp = native_fold_fingerprint(
                &fold.fingerprint,
                fold.days_back,
                &fold.pricing_token,
                &fold.zone,
            );
            let persisted = PersistedNativeFold {
                observed_at: fold.observed_at,
                oldest_in_window: fold.oldest_in_window,
                result: fold.result.clone(),
                recent_quota_events: fold.recent_quota_events.clone(),
            };
            if let Ok(bytes) = serde_json::to_vec(&persisted) {
                store.store_result(&self.native_cache_key, &fp, &bytes);
            }
        }
        *self.fold_cache.lock().unwrap_or_else(|e| e.into_inner()) = Some(fold);
    }

    /// Hosted-gateway turns only (OpenCode Go/Zen), for the OpenCode card's combined fold. The
    /// native card excludes these; without this projection they would be counted nowhere. `None`
    /// means the source was incomplete and nothing may be published.
    pub fn hosted_gateway_events(
        &self,
        days_back: usize,
        now: f64,
        cancel: &CancelToken,
    ) -> Option<Vec<Event>> {
        let since = now - days_back as f64 * 86_400.0;
        let files = self.session_files(cancel).ok()?;
        if cancel.is_cancelled() {
            return None;
        }
        let files: Vec<_> = files
            .into_iter()
            .filter(|file| file.revision.mtime() >= since)
            .collect();
        if files.is_empty() {
            return Some(Vec::new());
        }
        let fingerprint = gateway_file_fingerprint(&files);
        let store = ScanStore::shared();
        let cached = store
            .load_result(&self.gateway_cache_key, &fingerprint)
            .and_then(|bytes| codec::from_bytes::<GatewayProjection>(&bytes));
        let projection = match cached {
            Some(projection) => projection,
            None => {
                // The existing scanner retains parser state across restarts and reads only
                // appended source bytes. Persist a compact projection of its completed result so
                // later OpenCode-only passes never hydrate every native Codex turn.
                let parsed = self.scanner.scan(&files, None, cancel).ok()?;
                let projection = GatewayProjection {
                    latest: parsed
                        .iter()
                        .filter_map(|file| file.latest_timestamp)
                        .reduce(f64::max),
                    events: parsed
                        .iter()
                        .flat_map(|file| file.items.iter())
                        .filter(|event| {
                            event.has_token_usage() && is_hosted_gateway_model(event.model.trim())
                        })
                        .cloned()
                        .collect(),
                };
                if cancel.is_cancelled() {
                    return None;
                }
                // An append accepted by the scanner leaves its discovery revision intact.
                // Only checkpoint the projection if all files still match that revision.
                if files
                    .iter()
                    .all(|file| crate::scan::Revision::read(&file.path).ok() == Some(file.revision))
                {
                    store.store_result(
                        &self.gateway_cache_key,
                        &fingerprint,
                        &codec::to_bytes(&projection),
                    );
                }
                projection
            }
        };
        if cancel.is_cancelled()
            || projection
                .latest
                .is_some_and(|latest| latest > now + FUTURE_TOLERANCE_SECONDS)
        {
            return None;
        }
        let mut seen: HashSet<EventKey> = HashSet::new();
        let mut events = Vec::new();
        for event in projection.events {
            if event.timestamp < since {
                continue;
            }
            let key = EventKey {
                timestamp: event.timestamp.to_bits(),
                model: event.model.clone(),
                pricing_model: event.pricing_model.clone(),
                input: event.input,
                cached: event.cached,
                output: event.output,
                reasoning: event.reasoning,
                total: event.total,
                has_complete_cost_breakdown: event.has_complete_cost_breakdown,
                is_fast: event.is_fast,
                service_tier: event.service_tier.clone(),
            };
            if seen.insert(key) {
                events.push(event);
            }
        }
        Some(events)
    }

    fn session_files(&self, cancel: &CancelToken) -> Result<Vec<DiscoveredFile>, ()> {
        let default_canonical = canonical(&self.default_home);
        let mut non_default: Vec<&PathBuf> = Vec::new();
        let mut default_homes: Vec<&PathBuf> = Vec::new();
        for home in &self.homes {
            if canonical(home) == default_canonical {
                default_homes.push(home);
            } else {
                non_default.push(home);
            }
        }
        let peer_inodes: HashSet<(u64, u64)> = if non_default.is_empty() {
            HashSet::new()
        } else {
            let mut inodes = HashSet::new();
            for peer in &self.peer_homes {
                collect_inodes(peer, &mut inodes, cancel)?;
            }
            inodes
        };
        let ordered: Vec<&PathBuf> = default_homes.into_iter().chain(non_default).collect();
        let mut files = Vec::new();
        let mut seen_dirs: HashSet<PathBuf> = HashSet::new();
        let mut seen_inodes: HashSet<(u64, u64)> = HashSet::new();
        let mut seen_rollouts: HashSet<String> = HashSet::new();
        for home in ordered {
            if cancel.is_cancelled() {
                return Err(());
            }
            let skip_peer_links = canonical(home) != default_canonical && !peer_inodes.is_empty();
            let mut seen_relative: HashSet<PathBuf> = HashSet::new();
            for name in ["sessions", "archived_sessions"] {
                let dir = canonical(&home.join(name));
                if !dir.exists() {
                    continue;
                }
                if !dir.is_dir() {
                    return Err(());
                }
                if !seen_dirs.insert(dir.clone()) {
                    continue;
                }
                let discovered =
                    discover_all(&[dir.clone()], Extensions::JsonlAndZstd).map_err(|_| ())?;
                for file in discovered {
                    if cancel.is_cancelled() {
                        return Err(());
                    }
                    let relative = file
                        .path
                        .strip_prefix(&dir)
                        .unwrap_or(&file.path)
                        .to_path_buf();
                    if !seen_relative.insert(relative) {
                        continue;
                    }
                    let inode = (file.revision.dev, file.revision.ino);
                    if skip_peer_links && peer_inodes.contains(&inode) {
                        continue;
                    }
                    if !seen_inodes.insert(inode) {
                        continue;
                    }
                    if let Some(rollout) = rollout_name(&file.path) {
                        if !seen_rollouts.insert(rollout) {
                            continue;
                        }
                    }
                    files.push(file);
                }
            }
        }
        if let Some(attribution) = &self.shared_attribution {
            files = retain_account_files(files, attribution, cancel, ScanStore::shared())?;
        }
        Ok(files)
    }
}

struct GatewayProjection {
    latest: Option<f64>,
    events: Vec<Event>,
}

impl Record for GatewayProjection {
    fn encode(&self, writer: &mut Writer) {
        writer.opt_f64(self.latest);
        writer.seq(&self.events);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            latest: reader.opt_f64()?,
            events: reader.seq()?,
        })
    }
}

fn gateway_file_fingerprint(files: &[DiscoveredFile]) -> [u8; 32] {
    let mut fingerprint = Sha256::new();
    for file in files {
        let path = file.path.as_os_str().as_encoded_bytes();
        fingerprint.update(path.len().to_le_bytes());
        fingerprint.update(path);
        let revision = file.revision;
        fingerprint.update(revision.size.to_le_bytes());
        fingerprint.update(revision.mtime_ns.to_le_bytes());
        fingerprint.update(revision.ctime_ns.to_le_bytes());
        fingerprint.update(revision.dev.to_le_bytes());
        fingerprint.update(revision.ino.to_le_bytes());
    }
    fingerprint.finalize().into()
}

#[derive(Clone)]
struct SharedScanner {
    scanner: Arc<IncrementalScanner<CodexLineParser>>,
    fold_cache: Arc<Mutex<Option<CachedNativeFold>>>,
}

fn shared_registry() -> &'static Mutex<HashMap<String, SharedScanner>> {
    static REGISTRY: OnceLock<Mutex<HashMap<String, SharedScanner>>> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

fn shared_scanner(partition: &str) -> SharedScanner {
    let key = format!("codex:{}", partition);
    let mut registry = shared_registry().lock().unwrap_or_else(|e| e.into_inner());
    crate::scan::make_room_for_registry(&mut registry, &key, |scanner| {
        Arc::strong_count(&scanner.scanner) == 1 && Arc::strong_count(&scanner.fold_cache) == 1
    });
    registry
        .entry(key.clone())
        .or_insert_with(|| SharedScanner {
            scanner: Arc::new(IncrementalScanner::new(
                CodexLineParser::default(),
                key,
                Some(ScanStore::shared()),
            )),
            fold_cache: Arc::new(Mutex::new(None)),
        })
        .clone()
}

fn partition_key(
    homes: &[PathBuf],
    peers: &[PathBuf],
    attribution: Option<&SharedAttribution>,
) -> String {
    let mut hasher = Sha256::new();
    let mut home_paths: Vec<String> = homes
        .iter()
        .map(|h| canonical(h).to_string_lossy().into_owned())
        .collect();
    home_paths.sort();
    let mut peer_paths: Vec<String> = peers
        .iter()
        .map(|h| canonical(h).to_string_lossy().into_owned())
        .collect();
    peer_paths.sort();
    hasher.update(home_paths.len().to_le_bytes());
    for value in home_paths.iter().chain(peer_paths.iter()) {
        hasher.update(value.as_bytes());
        hasher.update([0]);
    }
    // Attribution decides which of the shared home's files enter this scanner's scans. It scopes
    // the parse cache too: one incremental scanner evicts (and persistently deletes) cached files
    // outside its latest scan, so cards sharing homes under different identities — or the
    // identity-less gateway projection beside an attributed card — must not share a partition,
    // or each refresh evicts the other's rows and pays a full re-parse (archives included).
    match attribution {
        None => {
            hasher.update([1]);
        }
        Some(attribution) => {
            hasher.update([2]);
            hasher.update(canonical(&attribution.home).to_string_lossy().as_bytes());
            hasher.update([0]);
            hasher.update(attribution.identity.to_ascii_lowercase().as_bytes());
            hasher.update([0]);
            hasher.update([u8::from(attribution.keeps_unattributed)]);
        }
    }
    let digest = hasher.finalize();
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn canonical(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn collect_inodes(
    home: &Path,
    out: &mut HashSet<(u64, u64)>,
    cancel: &CancelToken,
) -> Result<(), ()> {
    for name in ["sessions", "archived_sessions"] {
        let dir = canonical(&home.join(name));
        if !dir.exists() {
            continue;
        }
        if !dir.is_dir() {
            return Err(());
        }
        let discovered = discover_all(&[dir], Extensions::JsonlAndZstd).map_err(|_| ())?;
        for file in discovered {
            if cancel.is_cancelled() {
                return Err(());
            }
            out.insert((file.revision.dev, file.revision.ino));
        }
    }
    Ok(())
}

fn rollout_name(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_str()?;
    let base = name
        .strip_suffix(".jsonl.zst")
        .or_else(|| name.strip_suffix(".jsonl"))?;
    base.starts_with("rollout-").then(|| base.to_string())
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct EventKey {
    timestamp: u64,
    model: Arc<str>,
    pricing_model: Option<Arc<str>>,
    input: i64,
    cached: i64,
    output: i64,
    reasoning: i64,
    total: i64,
    has_complete_cost_breakdown: bool,
    is_fast: bool,
    service_tier: Option<Arc<str>>,
}

pub fn aggregate(events: &[Event], since: f64, pricing: &ModelPricing) -> LogUsageScan {
    let mut seen: HashSet<EventKey> = HashSet::new();
    let mut accumulator = DailyUsageAccumulator::new();
    for event in events {
        if event.timestamp < since {
            continue;
        }
        let key = EventKey {
            timestamp: event.timestamp.to_bits(),
            model: event.model.clone(),
            pricing_model: event.pricing_model.clone(),
            input: event.input,
            cached: event.cached,
            output: event.output,
            reasoning: event.reasoning,
            total: event.total,
            has_complete_cost_breakdown: event.has_complete_cost_breakdown,
            is_fast: event.is_fast,
            service_tier: event.service_tier.clone(),
        };
        if !seen.insert(key) {
            continue;
        }
        let day = day_key(event.timestamp);
        let trimmed = event.model.trim();
        let model = if trimmed.is_empty() {
            ModelUsageEntry::UNATTRIBUTED
        } else {
            trimmed
        };
        if is_hosted_gateway_model(model) {
            continue;
        }
        let pricing_model = event.pricing_model.as_deref().unwrap_or(model);
        let canonical = pricing
            .canonical_key(&[
                pricing_model.to_string(),
                bare_model(pricing_model).to_string(),
            ])
            .unwrap_or_else(|| pricing_model.to_string());
        let rate_model = canonical
            .strip_suffix("-fast")
            .unwrap_or(&canonical)
            .to_string();
        let base_rates = pricing.resolve(&rate_model);
        let resolved_rates = base_rates
            .clone()
            .or_else(|| pricing.resolve(pricing_model));
        let api_estimate = event
            .has_complete_cost_breakdown
            .then(|| {
                resolved_rates.as_ref().map(|rates| {
                    rates.cost_dollars(
                        &TokenBreakdown {
                            input: (event.input - event.cached).max(0),
                            cache_write_5m: 0,
                            cache_write_1h: 0,
                            cache_read: event.cached,
                            output: event.output,
                            is_fast: false,
                        },
                        None,
                        true,
                    )
                })
            })
            .flatten();
        accumulator.record_api_estimate(
            &day,
            if event.has_complete_cost_breakdown {
                api_estimate
            } else {
                None
            },
            event.total,
        );

        let Some(rates) = resolved_rates else {
            if event.total > 0 {
                accumulator.add_unknown_model(&day, model);
            }
            accumulator.place_in_hour(
                &day,
                event.timestamp,
                DayZone::Local,
                event.total,
                None,
                true,
            );
            accumulator.add_with(
                &day,
                event.total,
                None,
                model,
                RowOptions {
                    canonical: Some(&canonical),
                    cost_is_complete: event.has_complete_cost_breakdown,
                    token_count_saturated: false,
                },
            );
            continue;
        };
        let is_fast_alias = canonical.ends_with("-fast");
        let applies_fast = if is_fast_alias {
            base_rates.is_some()
        } else {
            event.is_fast
        };
        let service_multiplier = codex_service_tier_multiplier(
            &rate_model,
            event.service_tier.as_deref(),
            event.timestamp,
        );
        let multiplier =
            service_multiplier.unwrap_or_else(|| codex_priority_multiplier(&rate_model, &rates));
        let event_cost = if event.has_complete_cost_breakdown {
            Some(cost(
                &rates,
                event,
                &rate_model,
                service_multiplier.is_some() || applies_fast,
                multiplier,
            ))
        } else {
            None
        };
        accumulator.place_in_hour(
            &day,
            event.timestamp,
            DayZone::Local,
            event.total,
            event_cost,
            true,
        );
        accumulator.add_with(
            &day,
            event.total,
            event_cost,
            model,
            RowOptions {
                canonical: Some(&canonical),
                cost_is_complete: event.has_complete_cost_breakdown,
                token_count_saturated: false,
            },
        );
    }
    accumulator.build()
}

fn bare_model(model: &str) -> &str {
    let trimmed = model.trim();
    trimmed
        .split('/')
        .filter(|part| !part.is_empty())
        .next_back()
        .unwrap_or(trimmed)
}

pub(crate) fn cost(
    rates: &ModelRates,
    event: &Event,
    model: &str,
    fast_tier: bool,
    fast_multiplier: f64,
) -> f64 {
    let mut effective = rates.clone();
    if let Some((input, output, cache_read)) = codex_long_context_rates(model) {
        effective.input_above_200k_per_million = Some(input);
        effective.output_above_200k_per_million = Some(output);
        effective.cache_read_above_200k_per_million = Some(cache_read);
        effective.long_context_threshold_tokens = 272_000;
    }
    if codex_model_has_no_cache_discount(model) || !rates.cache_read_is_explicit {
        effective.cache_read_per_million = effective.input_per_million;
        effective.cache_read_above_200k_per_million = effective.input_above_200k_per_million;
    }
    effective.fast_multiplier = fast_multiplier;
    effective.cost_dollars(
        &TokenBreakdown {
            input: (event.input - event.cached).max(0),
            cache_write_5m: 0,
            cache_write_1h: 0,
            cache_read: event.cached,
            output: event.output,
            is_fast: fast_tier,
        },
        None,
        true,
    )
}

pub(crate) fn codex_priority_multiplier(model: &str, rates: &ModelRates) -> f64 {
    match dated_base_model(model).as_str() {
        "gpt-5.5" | "gpt-5.5-pro" => 2.5,
        "gpt-5.4" | "gpt-5.4-pro" | "gpt-5.6-sol" | "gpt-5.6-terra" | "gpt-5.6-luna"
        | "gpt-6-sol" | "gpt-6-terra" | "gpt-6-luna" | "gpt-6-astra" => 2.0,
        _ => {
            if rates.fast_multiplier == 1.0 {
                2.0
            } else {
                rates.fast_multiplier
            }
        }
    }
}

/// GPT-6.2's promotional Ultrafast price ends when March 1, 2027 starts in Pacific time.
const GPT62_ULTRAFAST_PROMOTION_END: f64 = 1_803_888_000.0;

/// OpenAI publishes service-tier multipliers for the models that offer Ultrafast
/// (https://developers.openai.com/api/docs/pricing); other models and unknown tiers stay standard.
pub(crate) fn codex_service_tier_multiplier(
    model: &str,
    service_tier: Option<&str>,
    timestamp: f64,
) -> Option<f64> {
    let base = dated_base_model(model);
    let slug = base
        .split('/')
        .filter(|s| !s.is_empty())
        .next_back()
        .unwrap_or(&base);
    let ultrafast = match slug {
        "gpt-6.1-sol" | "gpt-6-astra" => 6.0,
        "gpt-6.2-sol" | "gpt-6.2-astra" if timestamp < GPT62_ULTRAFAST_PROMOTION_END => 3.0,
        "gpt-6.2-sol" | "gpt-6.2-astra" => 6.0,
        _ => return None,
    };
    match service_tier?.to_lowercase().as_str() {
        "fast" | "priority" => Some(2.0),
        "flex" | "batch" => Some(0.5),
        "ultrafast" => Some(ultrafast),
        _ => None,
    }
}

fn codex_model_has_no_cache_discount(model: &str) -> bool {
    matches!(
        dated_base_model(model).as_str(),
        "gpt-5.4-pro" | "gpt-5.5-pro"
    )
}

fn codex_long_context_rates(model: &str) -> Option<(f64, f64, f64)> {
    match dated_base_model(model).as_str() {
        "gpt-5.4" => Some((5.0, 22.5, 0.5)),
        "gpt-5.4-pro" => Some((60.0, 270.0, 60.0)),
        "gpt-5.5" => Some((10.0, 45.0, 1.0)),
        "gpt-5.5-pro" => Some((60.0, 270.0, 60.0)),
        "gpt-5.6-sol" => Some((10.0, 45.0, 1.0)),
        "gpt-5.6-terra" | "gpt-6-terra" => Some((4.0, 18.0, 0.4)),
        "gpt-5.6-luna" => Some((0.4, 1.8, 0.04)),
        "gpt-6-sol" => Some((4.0, 15.0, 0.4)),
        "gpt-6-astra" => Some((20.0, 75.0, 2.0)),
        "gpt-6-luna" => Some((0.2, 0.75, 0.02)),
        _ => None,
    }
}

fn dated_base_model(model: &str) -> String {
    strip_dated_suffix(model, true)
        .or_else(|| strip_dated_suffix(model, false))
        .unwrap_or_else(|| model.to_string())
}

fn strip_dated_suffix(model: &str, separated: bool) -> Option<String> {
    let bytes = model.as_bytes();
    let suffix_len = if separated { 11 } else { 9 };
    if bytes.len() < suffix_len {
        return None;
    }
    let start = bytes.len() - suffix_len;
    if bytes[start] != b'-' {
        return None;
    }
    if separated {
        for offset in 1..=10 {
            if offset == 5 || offset == 8 {
                if bytes[start + offset] != b'-' {
                    return None;
                }
            } else if !bytes[start + offset].is_ascii_digit() {
                return None;
            }
        }
    } else if !(1..=8).all(|offset| bytes[start + offset].is_ascii_digit()) {
        return None;
    }
    Some(model[..start].to_string())
}

/// Convenience for the provider: fold pi's scan beside native events.
pub fn merged_scan(native: Option<LogUsageScan>, pi: Option<LogUsageScan>) -> Option<LogUsageScan> {
    DailyUsageAccumulator::merged(&[native, pi], None)
}

#[cfg(test)]
mod cache_bound_tests {
    use super::*;

    #[test]
    fn active_scanner_retains_identity_under_registry_pressure() {
        let held = shared_scanner("bound-held");
        for index in 0..=crate::scan::MAX_SCANNER_REGISTRY_ENTRIES {
            let _ = shared_scanner(&format!("bound-{index}"));
        }
        let again = shared_scanner("bound-held");
        assert!(Arc::ptr_eq(&held.scanner, &again.scanner));
        assert!(Arc::ptr_eq(&held.fold_cache, &again.fold_cache));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pricing::ModelPricing;
    use std::sync::Arc;

    fn event(model: &str, input: i64, cached: i64, output: i64) -> Event {
        Event {
            timestamp: 1_800_000_000.0,
            model: Arc::from(model),
            pricing_model: None,
            input,
            cached,
            output,
            reasoning: 0,
            total: input + output,
            has_complete_cost_breakdown: true,
            is_fast: false,
            service_tier: None,
            quota: None,
        }
    }

    #[test]
    fn dedupes_identical_events_and_counts_tokens_without_a_price() {
        let events = [
            event("unpriced-codename", 10, 2, 5),
            event("unpriced-codename", 10, 2, 5),
        ];
        let scan = aggregate(&events, 0.0, &ModelPricing::default());
        assert_eq!(scan.series.daily.len(), 1);
        assert_eq!(scan.series.daily[0].total_tokens, 15);
        assert!(scan
            .unknown_models_by_day
            .values()
            .flatten()
            .any(|m| m == "unpriced-codename"));
    }

    #[test]
    fn hosted_gateway_rows_are_excluded_from_native_totals() {
        let events = [
            event("anthropic/opencode_go/gpt-5", 10, 0, 2),
            event("gpt-5", 10, 0, 2),
        ];
        let scan = aggregate(&events, 0.0, &ModelPricing::default());
        assert_eq!(scan.series.daily[0].total_tokens, 12);
    }

    #[test]
    fn gateway_projection_retains_the_future_guard_and_invalidates_on_append() {
        use crate::scan::Revision;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rollout.jsonl");
        std::fs::write(&path, b"old").unwrap();
        let file = DiscoveredFile {
            path: path.clone(),
            revision: Revision::read(&path).unwrap(),
        };
        let before = gateway_file_fingerprint(std::slice::from_ref(&file));
        let native_timestamp = 1_800_000_500.0;
        let turn = event("anthropic/opencode_go/gpt-5", 10, 0, 2);
        let projection = GatewayProjection {
            latest: Some(native_timestamp),
            events: vec![turn.clone()],
        };
        let cached = codec::from_bytes::<GatewayProjection>(&codec::to_bytes(&projection)).unwrap();
        assert_eq!(cached.latest, Some(native_timestamp));
        assert_eq!(cached.events, vec![turn]);

        std::fs::write(&path, b"old plus append").unwrap();
        let changed = DiscoveredFile {
            path: path.clone(),
            revision: Revision::read(&path).unwrap(),
        };
        assert_ne!(before, gateway_file_fingerprint(&[changed]));
    }

    #[test]
    fn dated_suffix_and_long_context_helpers_match_swift() {
        assert_eq!(dated_base_model("gpt-5.4-2025-08-07"), "gpt-5.4");
        assert_eq!(dated_base_model("gpt-5.4-20250807"), "gpt-5.4");
        assert_eq!(
            codex_long_context_rates("gpt-5.4-2025-08-07"),
            Some((5.0, 22.5, 0.5))
        );
        let tier = |model, at| codex_service_tier_multiplier(model, Some("ultrafast"), at);
        let (before, after) = (
            GPT62_ULTRAFAST_PROMOTION_END - 1.0,
            GPT62_ULTRAFAST_PROMOTION_END,
        );
        assert_eq!(tier("gpt-6.1-sol", before), Some(6.0));
        assert_eq!(tier("openai/gpt-6-astra", before), Some(6.0));
        assert_eq!(tier("gpt-6.2-astra", before), Some(3.0));
        assert_eq!(tier("gpt-6.2-sol", after), Some(6.0));
        assert_eq!(tier("gpt-6.1-terra", before), None);
        assert!(codex_model_has_no_cache_discount("gpt-5.5-pro-2025-01-01"));
    }

    #[test]
    fn partition_key_scopes_the_parse_cache_to_the_attribution() {
        let home = PathBuf::from("/tmp/quotabar-codex-partition-home");
        let attributed = |identity: &str, keeps_unattributed: bool| SharedAttribution {
            home: home.clone(),
            identity: identity.into(),
            keeps_unattributed,
        };
        let plain = partition_key(std::slice::from_ref(&home), &[], None);
        let account_a = partition_key(
            std::slice::from_ref(&home),
            &[],
            Some(&attributed("acct-a", true)),
        );
        let account_b = partition_key(
            std::slice::from_ref(&home),
            &[],
            Some(&attributed("acct-b", true)),
        );
        let unattributed_dropped = partition_key(
            std::slice::from_ref(&home),
            &[],
            Some(&attributed("acct-a", false)),
        );
        let account_a_upper = partition_key(
            std::slice::from_ref(&home),
            &[],
            Some(&attributed("ACCT-A", true)),
        );
        assert_ne!(plain, account_a);
        assert_ne!(account_a, account_b);
        assert_ne!(account_a, unattributed_dropped);
        assert_eq!(account_a, account_a_upper);
    }

    fn token_count_line(timestamp: &str, last: (i64, i64, i64), total: (i64, i64, i64)) -> String {
        let usage = |u: (i64, i64, i64)| {
            format!(
                "{{\"input_tokens\":{},\"cached_input_tokens\":{},\"output_tokens\":{},\"reasoning_output_tokens\":0,\"total_tokens\":{}}}",
                u.0,
                u.1,
                u.2,
                u.0 + u.2
            )
        };
        format!(
            "{{\"timestamp\":\"{timestamp}\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"token_count\",\"info\":{{\"last_token_usage\":{},\"total_token_usage\":{}}}}}}}\n",
            usage(last),
            usage(total)
        )
    }

    fn total_tokens(scan: &LogUsageScan) -> i64 {
        scan.series.daily.iter().map(|day| day.total_tokens).sum()
    }

    #[test]
    fn native_fold_cache_serves_unchanged_then_refreshes_on_append_and_window_slide() {
        use crate::time::parse_iso8601;
        use std::io::Write;

        let temp = tempfile::tempdir().unwrap();
        let codex_home = temp.path().join(".codex");
        let rollouts = codex_home.join("sessions/2026/01/01");
        std::fs::create_dir_all(&rollouts).unwrap();
        let rollout = rollouts.join("rollout-fold-cache.jsonl");
        let first = token_count_line("2026-01-01T12:00:00Z", (10, 2, 5), (10, 2, 5));
        let second = token_count_line("2026-01-01T12:30:00Z", (20, 4, 7), (30, 6, 12));
        std::fs::write(&rollout, format!("{first}{second}")).unwrap();

        let scanner =
            CodexSessionScanner::in_memory(temp.path().to_path_buf(), vec![codex_home.clone()]);
        let pricing = ModelPricing::default();
        let cancel = crate::context::CancelToken::new();
        let now = parse_iso8601("2026-01-02T00:00:00Z").unwrap();

        let CodexScanResult::Complete(Some(scan)) = scanner.scan_result(30, now, &pricing, &cancel)
        else {
            panic!("first scan must complete with usage");
        };
        assert_eq!(total_tokens(&scan), 42);
        assert_eq!(scanner.scanner.last_stats().full, 1);

        // Unchanged files: the cached fold is served without touching the incremental scanner,
        // whose stats therefore still describe the first (full) parse.
        let CodexScanResult::Complete(Some(again)) =
            scanner.scan_result(30, now, &pricing, &cancel)
        else {
            panic!("unchanged scan must complete with usage");
        };
        assert_eq!(again, scan);
        assert_eq!(scanner.scanner.last_stats().full, 1);
        assert_eq!(scanner.scanner.last_stats().reused, 0);

        // The window slides past the earliest included turn: the cached fold must not be served.
        let later = parse_iso8601("2026-01-31T12:00:01Z").unwrap();
        let CodexScanResult::Complete(Some(narrowed)) =
            scanner.scan_result(30, later, &pricing, &cancel)
        else {
            panic!("narrowed scan must complete with usage");
        };
        assert_eq!(total_tokens(&narrowed), 27);

        // An appended turn changes the fingerprint and is counted exactly once.
        let third = token_count_line("2026-01-01T13:00:00Z", (30, 6, 8), (60, 12, 20));
        std::fs::OpenOptions::new()
            .append(true)
            .open(&rollout)
            .unwrap()
            .write_all(third.as_bytes())
            .unwrap();
        let CodexScanResult::Complete(Some(appended)) =
            scanner.scan_result(30, now + 60.0, &pricing, &cancel)
        else {
            panic!("appended scan must complete with usage");
        };
        assert_eq!(total_tokens(&appended), 80);
    }

    #[test]
    fn native_fold_cache_does_not_stick_on_an_empty_home() {
        use crate::time::parse_iso8601;

        let temp = tempfile::tempdir().unwrap();
        let codex_home = temp.path().join(".codex");
        let scanner =
            CodexSessionScanner::in_memory(temp.path().to_path_buf(), vec![codex_home.clone()]);
        let pricing = ModelPricing::default();
        let cancel = crate::context::CancelToken::new();
        let now = parse_iso8601("2026-01-02T00:00:00Z").unwrap();

        assert_eq!(
            scanner.scan_result(30, now, &pricing, &cancel),
            CodexScanResult::Complete(None)
        );
        assert_eq!(
            scanner.scan_result(30, now, &pricing, &cancel),
            CodexScanResult::Complete(None)
        );

        let rollouts = codex_home.join("sessions/2026/01/01");
        std::fs::create_dir_all(&rollouts).unwrap();
        std::fs::write(
            rollouts.join("rollout-late.jsonl"),
            token_count_line("2026-01-01T12:00:00Z", (10, 2, 5), (10, 2, 5)),
        )
        .unwrap();
        let CodexScanResult::Complete(Some(scan)) = scanner.scan_result(30, now, &pricing, &cancel)
        else {
            panic!("scan after the first rollout appears must complete with usage");
        };
        assert_eq!(total_tokens(&scan), 15);
    }
}

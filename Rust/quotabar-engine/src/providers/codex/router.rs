//! CodexRouter's append-only `usage-events.jsonl` ledger (Swift `CodexRouterUsageScanner`).
//!
//! The ledger meters routed Codex turns, including turns served through alternate providers. Rows
//! are account-scoped with CodexRouter's FCC-compatible fingerprint or a raw `accountId`; pool
//! aliases map opaque router ids onto the ChatGPT UUID QuotaBar cards use. Unscoped legacy rows are
//! absorbed only by the default (identity-less) card so multi-account installs never cross-attribute
//! history. The incremental scanner keeps an append-only parse checkpoint, and the priced fold is
//! cached by the provider when the window and pricing token are unchanged.

use super::cost::codex_priority_multiplier;
use super::event::Event;
use super::service_tier::codex_service_tier_multiplier;
use super::sessions::cost;
use crate::accounting::{
    day_key, DailyUsageAccumulator, DayZone, LogUsageScan, RowOptions, SAVED_TOTALS_LAYOUT,
};
use crate::context::CancelToken;
use crate::host;
use crate::model::ModelUsageEntry;
use crate::paths;
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::providers::claude::gateway::is_hosted_gateway_model;
use crate::scan::{DiscoveredFile, IncrementalScanner, LineError, LineParser, Revision, ScanStore};
use crate::time::format_iso8601;
use chrono::Utc;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

#[derive(Clone, Debug, PartialEq)]
pub enum CodexRouterScanResult {
    Complete(Option<LogUsageScan>),
    Incomplete,
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct RouterEvent {
    pub timestamp: f64,
    pub model: Arc<str>,
    pub provider: Arc<str>,
    pub status: i64,
    pub input: i64,
    pub cached: i64,
    pub output: i64,
    pub reasoning: i64,
    pub has_input_tokens: bool,
    pub has_output_tokens: bool,
    pub has_response_start: bool,
    pub total: Option<i64>,
    pub estimated_input: Option<i64>,
    pub account_id: Option<Arc<str>>,
    pub account_fingerprint: Option<Arc<str>>,
    pub service_tier: Option<Arc<str>>,
    pub(crate) effort: Option<Arc<str>>,
    pub(crate) request_id: Option<Arc<str>>,
    pub valid_status: bool,
    pub valid_timestamp: bool,
    pub valid_model: bool,
    pub valid_numbers: bool,
    pub valid_provider: bool,
    pub valid_service_tier: bool,
    pub token_count_saturated: bool,
}

impl RouterEvent {
    pub(super) fn is_malformed(&self) -> bool {
        !self.valid_status
            || !self.valid_timestamp
            || !self.valid_model
            || !self.valid_numbers
            || !self.valid_provider
    }

    pub(super) fn is_success(&self) -> bool {
        self.valid_status && (200..300).contains(&self.status)
    }

    pub(crate) fn measured_total(&self) -> Option<i64> {
        let component = self.input.checked_add(self.output);
        match self.total {
            Some(total)
                if total == 0
                    && (self.input > 0
                        || self.output > 0
                        || self.cached > 0
                        || self.reasoning > 0) =>
            {
                component.filter(|value| *value > 0)
            }
            Some(total) => Some(total),
            None if self.has_input_tokens || self.has_output_tokens => component,
            None => None,
        }
    }

    fn has_no_measured_fields(&self) -> bool {
        self.total.is_none()
            && !self.has_input_tokens
            && !self.has_output_tokens
            && self.cached == 0
            && self.reasoning == 0
    }

    pub(crate) fn opencode_measured_total(&self) -> Option<i64> {
        self.measured_total().or_else(|| {
            // Reasoning is already part of output when output is available. For a zeroed
            // breakdown it is the only measured lower bound; estimated input is never added.
            (self.has_input_tokens
                && self.has_output_tokens
                && self.input == 0
                && self.cached == 0
                && self.output == 0
                && self.total == Some(0)
                && self.reasoning > 0)
                .then_some(self.reasoning)
        })
    }

    pub(crate) fn complete_cost_breakdown(&self) -> bool {
        self.valid_numbers
            && self.has_input_tokens
            && self.has_output_tokens
            && self.cached <= self.input
            && self.total.map_or(true, |total| {
                total == self.input.saturating_add(self.output)
            })
            && self.estimated_input.map_or(true, |value| value <= 0)
            && self.valid_service_tier
            && !self.token_count_saturated
    }
}

impl crate::scan::Record for RouterEvent {
    fn encode(&self, w: &mut crate::scan::Writer) {
        w.f64(self.timestamp);
        w.str(&self.model);
        w.str(&self.provider);
        w.i64(self.status);
        for value in [self.input, self.cached, self.output, self.reasoning] {
            w.i64(value);
        }
        w.bool(self.has_input_tokens);
        w.bool(self.has_output_tokens);
        w.bool(self.has_response_start);
        w.bool(self.valid_status);
        w.bool(self.valid_timestamp);
        w.bool(self.valid_model);
        w.bool(self.valid_numbers);
        w.bool(self.valid_provider);
        w.bool(self.valid_service_tier);
        w.bool(self.token_count_saturated);
        w.bool(self.total.is_some());
        if let Some(total) = self.total {
            w.i64(total);
        }
        w.bool(self.estimated_input.is_some());
        if let Some(value) = self.estimated_input {
            w.i64(value);
        }
        w.opt_str(self.account_id.as_deref());
        w.opt_str(self.account_fingerprint.as_deref());
        w.opt_str(self.service_tier.as_deref());
        w.opt_str(self.effort.as_deref());
        w.opt_str(self.request_id.as_deref());
    }

    fn decode(r: &mut crate::scan::Reader<'_>) -> Option<Self> {
        let timestamp = r.f64()?;
        let model = r.str()?;
        let provider = r.str()?;
        let status = r.i64()?;
        let mut values = [0i64; 4];
        for value in &mut values {
            *value = r.i64()?;
        }
        let has_input_tokens = r.bool()?;
        let has_output_tokens = r.bool()?;
        let has_response_start = r.bool()?;
        let valid_status = r.bool()?;
        let valid_timestamp = r.bool()?;
        let valid_model = r.bool()?;
        let valid_numbers = r.bool()?;
        let valid_provider = r.bool()?;
        let valid_service_tier = r.bool()?;
        let token_count_saturated = r.bool()?;
        let has_total = r.bool()?;
        let total = if has_total { Some(r.i64()?) } else { None };
        let has_estimated = r.bool()?;
        let estimated_input = if has_estimated { Some(r.i64()?) } else { None };
        Some(RouterEvent {
            timestamp,
            model,
            provider,
            status,
            input: values[0],
            cached: values[1],
            output: values[2],
            reasoning: values[3],
            has_input_tokens,
            has_output_tokens,
            has_response_start,
            valid_status,
            valid_timestamp,
            valid_model,
            valid_numbers,
            valid_provider,
            valid_service_tier,
            token_count_saturated,
            total,
            estimated_input,
            account_id: r.opt_str()?,
            account_fingerprint: r.opt_str()?,
            service_tier: r.opt_str()?,
            effort: r.opt_str()?,
            request_id: r.opt_str()?,
        })
    }
}

/// Parser for one retention window. Rows older than `since` are dropped before caching so a long
/// ledger does not keep its full history resident.
#[derive(Clone)]
struct RouterParser {
    since: f64,
}

impl LineParser for RouterParser {
    type Item = RouterEvent;
    type State = ();
    const LAYOUT: u32 = 6;

    fn wants(&self, line: &[u8]) -> bool {
        line.iter()
            .position(|byte| !byte.is_ascii_whitespace())
            .is_some_and(|index| line[index] == b'{')
    }

    fn parse(
        &self,
        _state: &mut (),
        line: &[u8],
        out: &mut Vec<RouterEvent>,
    ) -> Result<(), LineError> {
        let text = std::str::from_utf8(line).map_err(|_| LineError("router line is not UTF-8"))?;
        let parsed: Value = match serde_json::from_str(text) {
            Ok(value) => value,
            Err(_) => {
                let trimmed = text.trim();
                if trimmed.is_empty() {
                    return Ok(());
                }
                return Err(LineError("malformed router event"));
            }
        };
        let Some(object) = parsed.as_object() else {
            return Ok(());
        };
        let recognized = [
            "at",
            "model",
            "provider",
            "status",
            "inputTokens",
            "cachedInputTokens",
            "outputTokens",
            "reasoningTokens",
            "totalTokens",
            "estimatedInputTokens",
            "accountId",
            "accountFingerprint",
            "serviceTier",
        ]
        .iter()
        .any(|key| object.contains_key(*key));
        if !recognized {
            return Ok(());
        }
        let event = parse_event(object)?;
        if event.is_malformed() || event.timestamp >= self.since {
            out.push(event);
        }
        Ok(())
    }

    fn contributing_timestamp(&self, item: &RouterEvent) -> Option<f64> {
        Some(item.timestamp)
    }
}

pub(super) fn parse_event(
    object: &serde_json::Map<String, Value>,
) -> Result<RouterEvent, LineError> {
    let string = |key: &str| object.get(key).and_then(Value::as_str).map(str::to_string);
    let number = |key: &str| object.get(key).and_then(Value::as_f64);
    let integer = |key: &str| {
        number(key)
            .filter(|value| {
                value.is_finite()
                    && value.fract() == 0.0
                    && *value >= 0.0
                    && *value <= i64::MAX as f64
            })
            .map(|value| value as i64)
    };

    let timestamp_text = string("at").unwrap_or_default();
    let timestamp = parse_iso(&timestamp_text);
    let model_raw = string("model");
    let provider_raw = string("provider");
    let status = integer("status");
    let input = integer("inputTokens");
    let cached = integer("cachedInputTokens");
    let output = integer("outputTokens");
    let reasoning = integer("reasoningTokens");
    let total = integer("totalTokens");
    let estimated_input = integer("estimatedInputTokens");
    let mut valid_numbers = true;
    for key in [
        "inputTokens",
        "cachedInputTokens",
        "outputTokens",
        "reasoningTokens",
        "totalTokens",
        "estimatedInputTokens",
    ] {
        if object.get(key).is_some_and(|value| !value.is_null()) && integer(key).is_none() {
            valid_numbers = false;
        }
    }
    let mut valid_status = status.is_some();
    if let Some(status) = status {
        valid_status = status == 0 || (100..600).contains(&status);
    }
    let service_tier = string("serviceTier")
        .map(|value| value.trim().to_lowercase())
        .filter(|value| !value.is_empty());
    let known_tiers = [
        "auto",
        "default",
        "standard",
        "priority",
        "fast",
        "flex",
        "batch",
        "ultrafast",
    ];
    let valid_service_tier = service_tier
        .as_ref()
        .map_or(true, |value| known_tiers.contains(&value.as_str()));
    let model = model_raw
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(ModelUsageEntry::UNATTRIBUTED)
        .to_string();
    let provider = provider_raw
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or("unknown")
        .to_string();
    let provider_valid = object.get("provider").map_or(true, Value::is_string)
        && provider_raw
            .as_ref()
            .map_or(true, |value| !value.trim().is_empty());
    Ok(RouterEvent {
        timestamp: timestamp.unwrap_or(0.0),
        model: Arc::from(model),
        provider: Arc::from(provider),
        status: status.unwrap_or(0),
        input: input.unwrap_or(0).max(0),
        cached: cached.unwrap_or(0).max(0),
        output: output.unwrap_or(0).max(0),
        reasoning: reasoning.unwrap_or(0).max(0),
        has_input_tokens: input.is_some(),
        has_output_tokens: output.is_some(),
        has_response_start: number("responseStartMs")
            .is_some_and(|value| value.is_finite() && value >= 0.0),
        total,
        estimated_input,
        account_id: string("accountId")
            .map(|value| Arc::<str>::from(value.trim()))
            .filter(|value| !value.is_empty()),
        account_fingerprint: string("accountFingerprint")
            .map(|value| Arc::<str>::from(value.trim()))
            .filter(|value| !value.is_empty()),
        service_tier: service_tier.map(Arc::from),
        effort: string("reasoningEffort")
            .filter(|value| value.len() <= 32)
            .map(Arc::from),
        request_id: string("requestId")
            .filter(|value| !value.is_empty() && value.len() <= 180)
            .map(Arc::from),
        valid_status,
        valid_timestamp: timestamp.is_some(),
        valid_model: object.get("model").map_or(true, Value::is_string),
        valid_numbers,
        valid_provider: provider_valid,
        valid_service_tier,
        token_count_saturated: false,
    })
}

fn parse_iso(value: &str) -> Option<f64> {
    let text = value.trim();
    if text.is_empty() {
        return None;
    }
    chrono::DateTime::parse_from_rfc3339(text)
        .ok()
        .map(|date| date.timestamp_millis() as f64 / 1000.0)
        .or_else(|| {
            chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%dT%H:%M:%S%.f")
                .ok()
                .map(|date| date.and_utc().timestamp_millis() as f64 / 1000.0)
        })
}

#[derive(Debug, PartialEq, Eq, Hash)]
struct FoldKey {
    identity: Option<String>,
    allows_unscoped_events: bool,
    days: usize,
}

#[derive(serde::Serialize, serde::Deserialize)]
struct PersistedRouterFold {
    observed_at: f64,
    oldest_in_window: Option<f64>,
    next_future: Option<f64>,
    result: Option<LogUsageScan>,
    recent_quota_events: Option<Arc<Vec<RouterEvent>>>,
}

fn router_fold_store_key(key: &FoldKey, ledgers: &[PathBuf]) -> String {
    let mut hasher = Sha256::new();
    for path in ledgers {
        let bytes = path.as_os_str().as_encoded_bytes();
        hasher.update((bytes.len() as u64).to_le_bytes());
        hasher.update(bytes);
    }
    let id = key.identity.as_deref().unwrap_or("");
    hasher.update((id.len() as u64).to_le_bytes());
    hasher.update(id.as_bytes());
    hasher.update([u8::from(key.allows_unscoped_events)]);
    hasher.update((key.days as u64).to_le_bytes());
    let hex: String = hasher
        .finalize()
        .iter()
        .take(12)
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("codex-router-fold-v2:{hex}")
}

fn router_fold_fingerprint(
    files: &[DiscoveredFile],
    aliases: &HashMap<String, String>,
    pricing_token: &str,
    zone: &str,
) -> [u8; 16] {
    let mut hasher = Sha256::new();
    hasher.update(SAVED_TOTALS_LAYOUT);
    hasher.update((files.len() as u64).to_le_bytes());
    for file in files {
        let bytes = file.path.as_os_str().as_encoded_bytes();
        hasher.update((bytes.len() as u64).to_le_bytes());
        hasher.update(bytes);
        hasher.update(file.revision.size.to_le_bytes());
        hasher.update(file.revision.mtime_ns.to_le_bytes());
        hasher.update(file.revision.ctime_ns.to_le_bytes());
        hasher.update(file.revision.dev.to_le_bytes());
        hasher.update(file.revision.ino.to_le_bytes());
    }
    let mut sorted_aliases: Vec<(&String, &String)> = aliases.iter().collect();
    sorted_aliases.sort_unstable();
    hasher.update((sorted_aliases.len() as u64).to_le_bytes());
    for (k, v) in sorted_aliases {
        hasher.update((k.len() as u64).to_le_bytes());
        hasher.update(k.as_bytes());
        hasher.update((v.len() as u64).to_le_bytes());
        hasher.update(v.as_bytes());
    }
    hasher.update((pricing_token.len() as u64).to_le_bytes());
    hasher.update(pricing_token.as_bytes());
    hasher.update((zone.len() as u64).to_le_bytes());
    hasher.update(zone.as_bytes());
    let digest = hasher.finalize();
    let mut out = [0u8; 16];
    out.copy_from_slice(&digest[..16]);
    out
}

fn router_opencode_store_key(ledgers: &[PathBuf], retention_days: usize) -> String {
    let mut hasher = Sha256::new();
    for path in ledgers {
        let bytes = path.as_os_str().as_encoded_bytes();
        hasher.update((bytes.len() as u64).to_le_bytes());
        hasher.update(bytes);
    }
    hasher.update((retention_days as u64).to_le_bytes());
    let hex: String = hasher
        .finalize()
        .iter()
        .take(12)
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("codex-router-opencode-v2:{hex}")
}

fn encode_opencode_projection(
    observed_at: f64,
    next_future: Option<f64>,
    events: &[RouterEvent],
) -> Vec<u8> {
    let mut w = crate::scan::Writer::new();
    w.f64(observed_at);
    w.opt_f64(next_future);
    w.seq(events);
    w.into_bytes()
}

fn decode_opencode_projection(bytes: &[u8]) -> Option<(f64, Option<f64>, Vec<RouterEvent>)> {
    let mut r = crate::scan::Reader::new(bytes);
    let observed_at = r.f64()?;
    let next_future = r.opt_f64()?;
    let events = r.seq()?;
    r.is_empty().then_some((observed_at, next_future, events))
}

#[derive(Clone, Debug)]
struct CachedFold {
    files: Vec<DiscoveredFile>,
    aliases: HashMap<String, String>,
    pricing_token: String,
    zone: String,
    observed_at: f64,
    oldest_in_window: Option<f64>,
    next_future: Option<f64>,
    result: Option<LogUsageScan>,
    recent_quota_events: Option<Arc<Vec<RouterEvent>>>,
}

pub struct CodexRouterScanner {
    home: PathBuf,
    ledger_paths: Option<Vec<PathBuf>>,
    pool_paths: Option<Vec<PathBuf>>,
    optional_default_ledger: Option<PathBuf>,
    cache: Mutex<HashMap<FoldKey, CachedFold>>,
    #[cfg(test)]
    test_scanner: Option<Arc<IncrementalScanner<RouterParser>>>,
}

impl CodexRouterScanner {
    pub fn live(home: PathBuf) -> Self {
        let configured = configured_ledger_paths();
        CodexRouterScanner {
            home: home.clone(),
            ledger_paths: if configured.is_empty() {
                None
            } else {
                Some(configured)
            },
            pool_paths: None,
            optional_default_ledger: Some(home.join(".codex/codex-router/usage-events.jsonl")),
            cache: Mutex::new(HashMap::new()),
            #[cfg(test)]
            test_scanner: None,
        }
    }

    pub fn new(home: PathBuf, ledger_paths: Vec<PathBuf>, pool_paths: Vec<PathBuf>) -> Self {
        CodexRouterScanner {
            home,
            ledger_paths: Some(ledger_paths),
            pool_paths: Some(pool_paths),
            optional_default_ledger: None,
            cache: Mutex::new(HashMap::new()),
            #[cfg(test)]
            test_scanner: None,
        }
    }

    fn ledgers(&self) -> Vec<PathBuf> {
        match &self.ledger_paths {
            Some(paths) => paths.clone(),
            None => vec![self.home.join(".codex/codex-router/usage-events.jsonl")],
        }
    }

    fn pools(&self) -> Vec<PathBuf> {
        match &self.pool_paths {
            Some(paths) => paths.clone(),
            None => configured_pool_paths(&self.home),
        }
    }

    fn incremental_scanner(
        &self,
        ledgers: &[PathBuf],
        retention_days: usize,
    ) -> Arc<IncrementalScanner<RouterParser>> {
        #[cfg(test)]
        if let Some(scanner) = &self.test_scanner {
            return scanner.clone();
        }
        shared_scanner(ledgers, retention_days)
    }

    /// Successful routed turns served by an OpenCode-hosted provider. The native Codex card skips
    /// these; the OpenCode card folds them so they are counted exactly once. `None` means a ledger
    /// was incomplete or a row was implausibly future-dated.
    pub fn opencode_events(
        &self,
        days_back: usize,
        now: f64,
        cancel: &CancelToken,
    ) -> Option<Vec<RouterEvent>> {
        let ledgers = self.ledgers();
        let Some(files) = discover_ledgers(&ledgers, self.optional_default_ledger.as_deref())
        else {
            return None;
        };
        let days = days_back.max(1);
        let retention_days = days.max(35);
        let since = now - (days.saturating_sub(1)) as f64 * 86_400.0;
        let use_store = !cfg!(test);
        let projection_key = router_opencode_store_key(&ledgers, retention_days);
        let projection_fp = router_fold_fingerprint(&files, &HashMap::new(), "", "");
        if use_store {
            if let Some(bytes) = ScanStore::shared().load_result(&projection_key, &projection_fp) {
                if let Some((observed_at, next_future, all_events)) =
                    decode_opencode_projection(&bytes)
                {
                    if now >= observed_at && next_future.map_or(true, |future| now + 300.0 < future)
                    {
                        let filtered = all_events
                            .into_iter()
                            .filter(|event| {
                                event.timestamp >= since && event.timestamp <= now + 300.0
                            })
                            .collect();
                        return Some(filtered);
                    }
                }
            }
        }
        let scanner = self.incremental_scanner(&ledgers, retention_days);
        let parsed = scanner.scan(&files, None, cancel).ok()?;
        if cancel.is_cancelled() {
            return None;
        }
        let mut all_events = Vec::new();
        let mut next_future: Option<f64> = None;
        for file in &parsed {
            for event in file.iter() {
                if cancel.is_cancelled() {
                    return None;
                }
                if event.is_malformed() {
                    return None;
                }
                if !event.is_success() {
                    continue;
                }
                if event.timestamp > now + 300.0 {
                    next_future =
                        Some(next_future.map_or(event.timestamp, |next| next.min(event.timestamp)));
                    continue;
                }
                if !is_opencode_served(event) {
                    continue;
                }
                if event.opencode_measured_total().unwrap_or(0) <= 0
                    && event.estimated_input.unwrap_or(0) <= 0
                {
                    continue;
                }
                all_events.push(event.clone());
            }
        }
        if !ledger_scan_is_stable(&ledgers, self.optional_default_ledger.as_deref(), &files) {
            return None;
        }
        if use_store && !cancel.is_cancelled() {
            let encoded = encode_opencode_projection(now, next_future, &all_events);
            ScanStore::shared().store_result(&projection_key, &projection_fp, &encoded);
        }
        Some(
            all_events
                .into_iter()
                .filter(|event| event.timestamp >= since)
                .collect(),
        )
    }

    pub(super) fn recent_quota_events(
        &self,
        account: &str,
        allows_unscoped_events: bool,
        days: usize,
        now: f64,
    ) -> Option<Arc<Vec<RouterEvent>>> {
        let key = FoldKey {
            identity: Some(account.to_lowercase()),
            allows_unscoped_events,
            days: days.max(1),
        };
        let cache = self.cache.lock().unwrap_or_else(|error| error.into_inner());
        let fold = cache.get(&key)?;
        (now >= fold.observed_at).then_some(())?;
        fold.recent_quota_events.clone()
    }

    pub fn scan_result(
        &self,
        account_identity_key: Option<&str>,
        allows_unscoped_events: bool,
        days_back: usize,
        now: f64,
        pricing: &ModelPricing,
        cancel: &CancelToken,
    ) -> CodexRouterScanResult {
        if cancel.is_cancelled() || !now.is_finite() {
            return CodexRouterScanResult::Incomplete;
        }
        let days = days_back.max(1);
        let pricing_token = pricing.aggregate_cache_token().to_string();
        let identity = account_identity_key
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_lowercase);
        let key = FoldKey {
            identity,
            allows_unscoped_events,
            days,
        };
        let ledgers = self.ledgers();
        let Some(files) = discover_ledgers(&ledgers, self.optional_default_ledger.as_deref())
        else {
            return CodexRouterScanResult::Incomplete;
        };
        let window_since = now - (days.saturating_sub(1)) as f64 * 86_400.0;
        let zone = crate::providers::claude::util::zone_signature(window_since, now);
        let aliases = load_pool_aliases(&self.pools());
        {
            let cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(cached) = cache.get(&key) {
                if cached.files == files
                    && cached.aliases == aliases
                    && cached.pricing_token == pricing_token
                    && cached.zone == zone
                    && now >= cached.observed_at
                    && cached
                        .oldest_in_window
                        .map_or(true, |oldest| oldest >= window_since)
                    && cached.next_future.map_or(true, |next| now < next)
                {
                    return CodexRouterScanResult::Complete(cached.result.clone());
                }
            }
        }

        let use_store = !cfg!(test);
        let store_key = router_fold_store_key(&key, &ledgers);
        let store_fp = router_fold_fingerprint(&files, &aliases, &pricing_token, &zone);
        if use_store {
            if let Some(bytes) = ScanStore::shared().load_result(&store_key, &store_fp) {
                if let Ok(persisted) = serde_json::from_slice::<PersistedRouterFold>(&bytes) {
                    if persisted.observed_at.is_finite()
                        && now >= persisted.observed_at
                        && persisted
                            .oldest_in_window
                            .map_or(true, |oldest| oldest >= window_since)
                        && persisted.next_future.map_or(true, |next| now < next)
                    {
                        let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
                        if cache.len() >= 16 && !cache.contains_key(&key) {
                            cache.clear();
                        }
                        cache.insert(
                            key,
                            CachedFold {
                                files,
                                aliases,
                                pricing_token,
                                zone,
                                observed_at: persisted.observed_at,
                                oldest_in_window: persisted.oldest_in_window,
                                next_future: persisted.next_future,
                                result: persisted.result.clone(),
                                recent_quota_events: persisted.recent_quota_events,
                            },
                        );
                        return CodexRouterScanResult::Complete(persisted.result);
                    }
                }
            }
        }

        let retention_days = days.max(35);
        let scanner = self.incremental_scanner(&ledgers, retention_days);
        let parsed = match scanner.scan(&files, None, cancel) {
            Ok(parsed) => parsed,
            Err(_) => return CodexRouterScanResult::Incomplete,
        };
        if cancel.is_cancelled() {
            return CodexRouterScanResult::Incomplete;
        }
        if !ledger_scan_is_stable(&ledgers, self.optional_default_ledger.as_deref(), &files) {
            return CodexRouterScanResult::Incomplete;
        }
        let expected_fingerprint =
            super::proxy::CodexProxyScanner::account_fingerprint(key.identity.as_deref());
        let expected_account_id = key.identity.as_deref();
        let mut accumulator = DailyUsageAccumulator::new();
        let mut pricing_cache: HashMap<(String, String), Option<PricingResolution>> =
            HashMap::new();
        let mut saw_rows = false;
        let mut oldest_in_window: Option<f64> = None;
        let mut next_future: Option<f64> = None;
        let mut quota_events = Vec::new();
        for file in &parsed {
            for event in file.iter() {
                if cancel.is_cancelled() {
                    return CodexRouterScanResult::Incomplete;
                }
                if event.is_malformed() {
                    if !belongs_to_account(
                        event,
                        expected_fingerprint.as_deref(),
                        expected_account_id,
                        &aliases,
                        allows_unscoped_events,
                    ) {
                        continue;
                    }
                    return CodexRouterScanResult::Incomplete;
                }
                if !event.is_success() {
                    continue;
                }
                if quota_events.len() <= crate::limit_speed::MAX_EVENTS
                    && event.timestamp >= now - crate::limit_speed::LOOKBACK
                    && event.timestamp <= now
                    && event.provider.as_ref() == "openai"
                    && !is_hosted_gateway_model(&event.model)
                    && (belongs_to_account(
                        event,
                        expected_fingerprint.as_deref(),
                        expected_account_id,
                        &aliases,
                        false,
                    ) || (event.account_id.is_none() && event.account_fingerprint.is_none()))
                {
                    quota_events.push(event.clone());
                }
                if !belongs_to_account(
                    event,
                    expected_fingerprint.as_deref(),
                    expected_account_id,
                    &aliases,
                    allows_unscoped_events,
                ) {
                    continue;
                }
                if event.timestamp < window_since {
                    continue;
                }
                if event.timestamp > now {
                    next_future = Some(
                        next_future.map_or(event.timestamp, |next: f64| next.min(event.timestamp)),
                    );
                    continue;
                }
                oldest_in_window = Some(
                    oldest_in_window
                        .map_or(event.timestamp, |oldest: f64| oldest.min(event.timestamp)),
                );
                if is_opencode_served(event) {
                    continue;
                }
                if is_hosted_gateway_model(&event.model) {
                    continue;
                }
                let Some(total) = event.measured_total() else {
                    if event.has_no_measured_fields() {
                        if event.has_response_start {
                            saw_rows = true;
                            accumulator.mark_unmeasured_usage(&day_key(event.timestamp));
                        }
                        continue;
                    }
                    return CodexRouterScanResult::Incomplete;
                };
                if total <= 0 {
                    continue;
                }
                saw_rows = true;
                let day = day_key(event.timestamp);
                let model = event.model.trim();
                let model = if model.is_empty() {
                    ModelUsageEntry::UNATTRIBUTED
                } else {
                    model
                };
                // `resolve_router_pricing` depends on the event timestamp only through the UTC
                // date used for fallback models, not the local usage day key.
                let cache_key = (model.to_string(), pricing_cache_day(event.timestamp));
                let resolved = if let Some(cached) = pricing_cache.get(&cache_key) {
                    cached.clone()
                } else {
                    let computed = resolve_router_pricing(model, event.timestamp, pricing);
                    pricing_cache.insert(cache_key, computed.clone());
                    computed
                };
                let Some(resolution) = resolved else {
                    if total > 0 {
                        accumulator.add_unknown_model(&day, model);
                    }
                    accumulator.place_in_hour(
                        &day,
                        event.timestamp,
                        DayZone::Local,
                        total,
                        None,
                        true,
                    );
                    accumulator.add_with(
                        &day,
                        total,
                        None,
                        model,
                        RowOptions {
                            canonical: Some(model),
                            cost_is_complete: false,
                            token_count_saturated: event.token_count_saturated,
                        },
                    );
                    continue;
                };
                let input = event.input.max(0);
                let cached = event.cached.min(input);
                let breakdown = TokenBreakdown {
                    input: (input - cached).max(0),
                    cache_write_5m: 0,
                    cache_write_1h: 0,
                    cache_read: cached,
                    output: event.output.max(0),
                    is_fast: false,
                };
                let api_estimate = event
                    .complete_cost_breakdown()
                    .then(|| resolution.rates.cost_dollars(&breakdown, None, true));
                accumulator.record_api_estimate(&day, api_estimate, total);
                let is_priority =
                    matches!(event.service_tier.as_deref(), Some("fast" | "priority"));
                let service_multiplier = codex_service_tier_multiplier(
                    &resolution.pricing_model,
                    event.service_tier.as_deref(),
                    event.timestamp,
                );
                let log_event = Event {
                    timestamp: event.timestamp,
                    model: Arc::from(model),
                    pricing_model: Some(Arc::from(resolution.pricing_model.as_str())),
                    input,
                    cached,
                    output: event.output.max(0),
                    reasoning: event.reasoning.max(0),
                    total,
                    has_complete_cost_breakdown: event.complete_cost_breakdown(),
                    is_fast: is_priority || service_multiplier.is_some(),
                    service_tier: event.service_tier.clone(),
                    quota: None,
                };
                let dollars = cost(
                    &resolution.rates,
                    &log_event,
                    &resolution.pricing_model,
                    is_priority || service_multiplier.is_some(),
                    service_multiplier.unwrap_or(resolution.priority_multiplier),
                );
                let priced = event.complete_cost_breakdown().then_some(dollars);
                accumulator.place_in_hour(
                    &day,
                    event.timestamp,
                    DayZone::Local,
                    total,
                    priced,
                    true,
                );
                accumulator.add_with(
                    &day,
                    total,
                    priced,
                    model,
                    RowOptions {
                        canonical: Some(&resolution.canonical_model),
                        cost_is_complete: event.complete_cost_breakdown(),
                        token_count_saturated: event.token_count_saturated,
                    },
                );
                if !event.complete_cost_breakdown() {
                    accumulator.mark_cost_incomplete(
                        &day,
                        model,
                        Some(&resolution.canonical_model),
                    );
                }
            }
        }
        if cancel.is_cancelled() {
            return CodexRouterScanResult::Incomplete;
        }
        let result = if saw_rows {
            let scan = accumulator.build();
            (!scan.series.daily.is_empty()
                || !scan.unknown_models_by_day.is_empty()
                || scan.unmeasured_usage_days.is_some())
            .then_some(scan)
        } else {
            None
        };
        let recent_quota_events =
            (quota_events.len() <= crate::limit_speed::MAX_EVENTS).then(|| Arc::new(quota_events));
        if use_store && !cancel.is_cancelled() {
            let persisted = PersistedRouterFold {
                observed_at: now,
                oldest_in_window,
                next_future,
                result: result.clone(),
                recent_quota_events: recent_quota_events.clone(),
            };
            if let Ok(bytes) = serde_json::to_vec(&persisted) {
                ScanStore::shared().store_result(&store_key, &store_fp, &bytes);
            }
        }
        let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
        if cache.len() >= 16 && !cache.contains_key(&key) {
            cache.clear();
        }
        cache.insert(
            key,
            CachedFold {
                files,
                aliases,
                pricing_token,
                zone,
                observed_at: now,
                oldest_in_window,
                next_future,
                result: result.clone(),
                recent_quota_events,
            },
        );
        CodexRouterScanResult::Complete(result)
    }
}

#[derive(Clone)]
struct PricingResolution {
    pricing_model: String,
    canonical_model: String,
    rates: Arc<crate::pricing::ModelRates>,
    priority_multiplier: f64,
}

fn resolve_router_pricing(
    model: &str,
    timestamp: f64,
    pricing: &ModelPricing,
) -> Option<PricingResolution> {
    let candidates = pricing_candidates(model);
    if let Some(pricing_model) = pricing.canonical_key(&candidates).or_else(|| {
        candidates
            .iter()
            .find(|candidate| pricing.is_priced(candidate))
            .cloned()
    }) {
        if let Some(rates) = pricing.resolve(&pricing_model) {
            let canonical = crate::pricing::gateway_identity(model, Some(pricing_model.as_str()));
            return Some(PricingResolution {
                priority_multiplier: codex_priority_multiplier(&pricing_model, &rates),
                canonical_model: canonical,
                pricing_model,
                rates,
            });
        }
    }
    let fallback = pricing_fallback_model(model, timestamp)?;
    let rates = pricing.resolve(&fallback)?;
    Some(PricingResolution {
        priority_multiplier: codex_priority_multiplier(&fallback, &rates),
        canonical_model: model.to_string(),
        pricing_model: fallback,
        rates,
    })
}

fn pricing_candidates(model: &str) -> Vec<String> {
    let mut candidates = vec![model.to_string()];
    let mut remainder = model;
    while let Some((_, rest)) = remainder.split_once('/') {
        if rest.is_empty() {
            break;
        }
        candidates.push(rest.to_string());
        remainder = rest;
    }
    candidates
}

fn pricing_cache_day(timestamp: f64) -> String {
    format_iso8601(timestamp)
        .get(..10)
        .unwrap_or("")
        .to_string()
}

fn pricing_fallback_model(model: &str, timestamp: f64) -> Option<String> {
    let trimmed = model.trim();
    let bare = trimmed
        .split('/')
        .filter(|part| !part.is_empty())
        .next_back()?;
    let normalized = bare.to_lowercase();
    if !(normalized == "codex-auto-review"
        || normalized == "gpt-reserve"
        || normalized.starts_with("gpt-reserve")
        || normalized.ends_with("-reserve"))
    {
        return None;
    }
    let date = format_iso8601(timestamp);
    Some(auto_review_fallback(&date))
}

fn auto_review_fallback(timestamp: &str) -> String {
    let day = timestamp.get(..10).unwrap_or("");
    let fallbacks = [
        ("2026-09-22", "gpt-6-luna"),
        ("2026-07-09", "gpt-5.6-luna"),
        ("2026-04-23", "gpt-5.5"),
        ("2026-03-05", "gpt-5.4"),
        ("2026-02-05", "gpt-5.3-codex"),
        ("2025-12-11", "gpt-5.2-codex"),
        ("2025-11-13", "gpt-5.1-codex"),
        ("2025-09-15", "gpt-5-codex"),
        ("2025-08-07", "gpt-5"),
    ];
    if !is_iso_day(day) {
        return "gpt-5".into();
    }
    fallbacks
        .iter()
        .find(|(released, _)| day >= *released)
        .map(|(_, model)| (*model).to_string())
        .unwrap_or_else(|| "gpt-5".into())
}

fn is_iso_day(value: &str) -> bool {
    value.len() == 10
        && value.as_bytes()[4] == b'-'
        && value.as_bytes()[7] == b'-'
        && value
            .as_bytes()
            .iter()
            .enumerate()
            .all(|(index, byte)| matches!(index, 4 | 7) || byte.is_ascii_digit())
}

fn is_opencode_served(event: &RouterEvent) -> bool {
    event.provider.trim().to_lowercase().starts_with("opencode")
        || is_hosted_gateway_model(&event.model)
}

fn belongs_to_account(
    event: &RouterEvent,
    expected_fingerprint: Option<&str>,
    expected_account_id: Option<&str>,
    aliases: &HashMap<String, String>,
    allows_unscoped_events: bool,
) -> bool {
    let has_identity = event.account_fingerprint.is_some() || event.account_id.is_some();
    if !has_identity {
        return allows_unscoped_events;
    }
    let fingerprint_matches = event
        .account_fingerprint
        .as_deref()
        .and_then(|fingerprint| {
            expected_fingerprint.map(|expected| fingerprint.eq_ignore_ascii_case(expected))
        });
    let account_matches = event.account_id.as_deref().and_then(|account_id| {
        let alias = aliases.get(&account_id.to_lowercase()).cloned();
        if let Some(expected) = expected_account_id {
            return Some(
                account_id.eq_ignore_ascii_case(expected)
                    || alias.is_some_and(|value| value.eq_ignore_ascii_case(expected)),
            );
        }
        alias.is_some().then_some(true)
    });
    if let (Some(fingerprint), Some(account)) = (fingerprint_matches, account_matches) {
        if fingerprint != account {
            return false;
        }
    }
    if fingerprint_matches == Some(true) || account_matches == Some(true) {
        return true;
    }
    if expected_fingerprint.is_some() || expected_account_id.is_some() {
        return false;
    }
    allows_unscoped_events
}

fn discover_ledgers(
    paths: &[PathBuf],
    optional_default: Option<&Path>,
) -> Option<Vec<DiscoveredFile>> {
    let mut files = Vec::new();
    let mut seen = HashSet::new();
    for path in paths {
        let canonical = std::fs::canonicalize(path).unwrap_or_else(|_| path.clone());
        if !seen.insert(canonical.clone()) {
            continue;
        }
        match std::fs::metadata(&canonical) {
            Ok(meta) if meta.is_file() => {
                let revision = Revision::of(&meta);
                files.push(DiscoveredFile {
                    path: canonical.clone(),
                    revision,
                });
            }
            Ok(_) => return None,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                if !optional_default.is_some_and(|optional| path == optional) {
                    return None;
                }
            }
            Err(_) => return None,
        }
        if canonical.file_name().and_then(|name| name.to_str()) != Some("usage-events.jsonl") {
            continue;
        }
        let parent = canonical.parent()?;
        if !no_pending_prune(parent) {
            return None;
        }
        if let Some(parts) = read_optional_dir(&parent.join("usage-events-archive")).ok()? {
            for part in parts {
                let part = part.ok()?;
                let name = part.file_name();
                let Some(name) = name.to_str() else { continue };
                if !name.starts_with("pruned-") || !name.ends_with(".jsonl.gz") {
                    continue;
                }
                let path = part.path();
                if !part.file_type().ok()?.is_file() {
                    return None;
                }
                if seen.insert(path.clone()) {
                    files.push(DiscoveredFile {
                        revision: Revision::read(&path).ok()?,
                        path,
                    });
                }
            }
        }
        if !no_pending_prune(parent) {
            return None;
        }
    }
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Some(files)
}

fn read_optional_dir(path: &Path) -> std::io::Result<Option<std::fs::ReadDir>> {
    match std::fs::read_dir(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        result => result.map(Some),
    }
}

fn no_pending_prune(parent: &Path) -> bool {
    match read_optional_dir(&parent.join(".usage-events-coordination")) {
        Ok(None) => true,
        Ok(Some(mut dir)) => dir.all(|entry| {
            entry.is_ok_and(|entry| {
                let name = entry.file_name();
                let name = name.to_string_lossy();
                !name.starts_with(".prune-transaction-") || !name.ends_with(".json")
            })
        }),
        Err(_) => false,
    }
}

/// A prune publishes the gzip part before replacing the active ledger. Never fold both views
/// of the same turn, or neither. Plain appends may safely follow the observed byte boundary.
fn ledger_scan_is_stable(
    ledgers: &[PathBuf],
    optional_default: Option<&Path>,
    before: &[DiscoveredFile],
) -> bool {
    discover_ledgers(ledgers, optional_default).is_some_and(|after| {
        before.len() == after.len()
            && before.iter().zip(after).all(|(old, new)| {
                old.path == new.path
                    && (old.revision == new.revision
                        || (!old.is_gzip()
                            && old.revision.same_file(&new.revision)
                            && new.revision.size > old.revision.size))
            })
    })
}

fn shared_registry() -> &'static Mutex<HashMap<String, Arc<IncrementalScanner<RouterParser>>>> {
    static REGISTRY: OnceLock<Mutex<HashMap<String, Arc<IncrementalScanner<RouterParser>>>>> =
        OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

fn shared_scanner(
    paths: &[PathBuf],
    retention_days: usize,
) -> Arc<IncrementalScanner<RouterParser>> {
    let mut hasher = Sha256::new();
    for path in paths {
        hasher.update(path.display().to_string().as_bytes());
        hasher.update([0]);
    }
    let digest = hasher.finalize();
    let key = format!(
        "codex-router:{}:{}",
        digest
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>(),
        retention_days
    );
    let mut registry = shared_registry().lock().unwrap_or_else(|e| e.into_inner());
    crate::scan::make_room_for_registry(&mut registry, &key, |scanner| {
        Arc::strong_count(scanner) == 1
    });
    registry
        .entry(key.clone())
        .or_insert_with(|| {
            let since = Utc::now().timestamp() as f64 - retention_days as f64 * 86_400.0;
            Arc::new(IncrementalScanner::new(
                RouterParser { since },
                key,
                Some(ScanStore::shared()),
            ))
        })
        .clone()
}

fn configured_ledger_paths() -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(value) = host::env_var("OPENUSAGE_CODEX_ROUTER_USAGE_EVENTS") {
        paths.extend(
            split_paths(&value)
                .into_iter()
                .map(|p| paths::expand_home(&p)),
        );
    }
    for key in ["CODEX_ROUTER_STATE_DIR", "MODEL_ROUTER_STATE_DIR"] {
        if let Some(value) = host::env_var(key) {
            for state in split_paths(&value) {
                paths.push(paths::expand_home(&state).join("usage-events.jsonl"));
            }
        }
    }
    paths
}

fn configured_pool_paths(home: &Path) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(value) = host::env_var("MODEL_ROUTER_CHATGPT_ACCOUNT_POOL") {
        paths.extend(
            split_paths(&value)
                .into_iter()
                .map(|p| paths::expand_home(&p)),
        );
    }
    for key in ["CODEX_ROUTER_STATE_DIR", "MODEL_ROUTER_STATE_DIR"] {
        if let Some(value) = host::env_var(key) {
            for state in split_paths(&value) {
                paths.push(paths::expand_home(&state).join("chatgpt-account-pool.json"));
            }
        }
    }
    paths.push(home.join(".codex/codex-router/chatgpt-account-pool.json"));
    paths
}

fn split_paths(raw: &str) -> Vec<String> {
    raw.split([',', '\n', '\r'])
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .collect()
}

fn load_pool_aliases(paths: &[PathBuf]) -> HashMap<String, String> {
    let mut aliases: HashMap<String, String> = HashMap::new();
    let mut conflicts: HashSet<String> = HashSet::new();
    fn merge(
        aliases: &mut HashMap<String, String>,
        conflicts: &mut HashSet<String>,
        alias: &str,
        account: &str,
    ) {
        let key = alias.to_lowercase();
        if key.is_empty() || conflicts.contains(&key) {
            return;
        }
        match aliases.get(&key) {
            Some(existing) if existing != account => {
                aliases.remove(&key);
                conflicts.insert(key);
            }
            _ => {
                aliases.insert(key, account.to_lowercase());
            }
        }
    }
    for path in paths {
        let Ok(text) = std::fs::read_to_string(path) else {
            continue;
        };
        let Ok(Value::Object(root)) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        let Some(Value::Object(accounts)) = root.get("accounts") else {
            continue;
        };
        for (pool_id, value) in accounts {
            let Value::Object(account) = value else {
                continue;
            };
            let identity = account.get("identity").and_then(Value::as_object);
            let id = identity
                .and_then(|identity| identity.get("accountId"))
                .or_else(|| account.get("accountId"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|value| !value.is_empty());
            let Some(id) = id else { continue };
            merge(&mut aliases, &mut conflicts, pool_id, id);
            if let Some(fingerprint) =
                super::proxy::CodexProxyScanner::account_fingerprint(Some(id))
            {
                merge(&mut aliases, &mut conflicts, &fingerprint, id);
            }
        }
    }
    aliases
}

#[cfg(test)]
mod cache_bound_tests {
    use super::*;

    #[test]
    fn active_scanner_retains_identity_under_registry_pressure() {
        let path = PathBuf::from("/tmp/codex-router-bound-held.jsonl");
        let held = shared_scanner(&[path.clone()], 35);
        for index in 0..=crate::scan::MAX_SCANNER_REGISTRY_ENTRIES {
            let path = PathBuf::from(format!("/tmp/codex-router-bound-{index}.jsonl"));
            let _ = shared_scanner(&[path], 35);
        }
        assert!(Arc::ptr_eq(&held, &shared_scanner(&[path], 35)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn parse_line(value: Value) -> RouterEvent {
        let line = serde_json::to_vec(&value).unwrap();
        let parser = RouterParser { since: 0.0 };
        let mut out = Vec::new();
        parser.parse(&mut (), &line, &mut out).unwrap();
        out.pop().expect("event")
    }

    #[test]
    fn parses_router_event_fields() {
        let event = parse_line(json!({
            "at": "2026-11-24T10:00:00Z",
            "model": "gpt-6-luna",
            "provider": "openai",
            "status": 200,
            "inputTokens": 100,
            "cachedInputTokens": 20,
            "outputTokens": 30,
            "reasoningTokens": 5,
            "totalTokens": 130,
            "accountFingerprint": "acct_abc"
        }));
        assert_eq!(event.measured_total(), Some(130));
        assert!(event.complete_cost_breakdown());
        assert!(event.is_success());
        assert_eq!(event.account_fingerprint.as_deref(), Some("acct_abc"));
    }

    #[test]
    fn account_attribution_never_crosses_scoped_cards() {
        let unscoped = parse_line(json!({
            "at": "2026-11-24T10:00:00Z", "model": "gpt-6-luna", "status": 200,
            "inputTokens": 1, "outputTokens": 1
        }));
        let scoped = parse_line(json!({
            "at": "2026-11-24T10:00:00Z", "model": "gpt-6-luna", "status": 200,
            "inputTokens": 1, "outputTokens": 1, "accountId": "account-b"
        }));
        assert!(!belongs_to_account(
            &unscoped,
            None,
            None,
            &HashMap::new(),
            false
        ));
        assert!(belongs_to_account(
            &unscoped,
            None,
            None,
            &HashMap::new(),
            true
        ));
        // The default card still owns stamped Codex traffic when it allows unscoped rows.
        assert!(belongs_to_account(
            &scoped,
            None,
            None,
            &HashMap::new(),
            true
        ));
        // A scoped card never absorbs another card's stamped rows, even with unscoped access.
        assert!(!belongs_to_account(
            &scoped,
            None,
            Some("account-a"),
            &HashMap::new(),
            true
        ));
        assert!(belongs_to_account(
            &scoped,
            None,
            Some("account-b"),
            &HashMap::new(),
            false
        ));
    }

    #[test]
    fn only_2xx_events_are_successful() {
        let event = parse_line(json!({
            "at": "2026-11-24T10:00:00Z", "model": "gpt-6-luna", "status": 500,
            "inputTokens": 1, "outputTokens": 1
        }));
        assert!(!event.is_success());
    }

    fn total_tokens(scan: &CodexRouterScanResult) -> i64 {
        match scan {
            CodexRouterScanResult::Complete(Some(scan)) => {
                scan.series.daily.iter().map(|day| day.total_tokens).sum()
            }
            CodexRouterScanResult::Complete(None) => 0,
            CodexRouterScanResult::Incomplete => -1,
        }
    }

    fn router_jsonl(at: f64, input: i64, output: i64) -> String {
        let date = chrono::DateTime::from_timestamp(at as i64, 0).expect("valid test timestamp");
        let mut line = serde_json::to_string(&json!({
            "at": date.to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
            "model": "fixture-model",
            "provider": "openai",
            "status": 200,
            "inputTokens": input,
            "outputTokens": output,
            "totalTokens": input + output
        }))
        .unwrap();
        line.push('\n');
        line
    }

    #[test]
    fn router_marks_only_started_generations_with_missing_usage_as_partial() {
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path();
        let ledger = root.join("usage-events.jsonl");
        let now = Utc::now().timestamp() as f64;
        let row = |seconds_ago: f64, response_started: bool, explicit_zero: bool| {
            let mut row = json!({
                "at": format_iso8601(now - seconds_ago), "accountId": "account-a",
                "model": "fixture-model", "provider": "openai", "status": 200
            });
            if response_started {
                row["responseStartMs"] = json!(20);
            } else {
                row["responseStartMs"] = Value::Null;
            }
            if explicit_zero {
                row["inputTokens"] = json!(0);
                row["outputTokens"] = json!(0);
            }
            format!("{row}\n")
        };
        std::fs::write(
            &ledger,
            row(172_800.0, false, false) + &row(86_400.0, true, true) + &row(1.0, true, false),
        )
        .unwrap();
        let mut scanner = CodexRouterScanner::new(root.to_path_buf(), vec![ledger], vec![]);
        scanner.test_scanner = Some(Arc::new(IncrementalScanner::new(
            RouterParser { since: 0.0 },
            "test-router-coverage",
            None,
        )));
        let CodexRouterScanResult::Complete(Some(report)) = scanner.scan_result(
            Some("account-a"),
            false,
            7,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        ) else {
            panic!("missing unmeasured usage report");
        };
        assert_eq!(
            report.unmeasured_usage_days.unwrap(),
            [day_key(now - 1.0)].into()
        );
    }

    #[test]
    fn router_includes_archives_without_crossing_account_or_opencode_boundaries() {
        use std::io::Write;
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path();
        let ledger = root.join("usage-events.jsonl");
        let archive_dir = root.join("usage-events-archive");
        std::fs::create_dir(&archive_dir).unwrap();
        let archive = archive_dir.join("pruned-2026-12-01-part-0000000001-fixture.jsonl.gz");
        let current = Utc::now().timestamp() as f64;
        let at = current - 3.0 * 86_400.0;
        let row = |provider: &str, account: Option<&str>, tokens: i64| {
            let mut row: Value = serde_json::from_str(&router_jsonl(at, tokens - 1, 1)).unwrap();
            row["provider"] = json!(provider);
            row["accountId"] = json!(account);
            format!("{row}\n")
        };
        let gzip = |text: String| {
            let mut out = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
            out.write_all(text.as_bytes()).unwrap();
            out.finish().unwrap()
        };
        let mut contents = gzip(row("openai", Some("account-a"), 100) + &row("openai", None, 40));
        contents.extend(gzip(
            row("opencode-go", None, 200) + &row("openai", Some("account-b"), 50),
        ));
        std::fs::write(&archive, &contents).unwrap();
        std::fs::write(
            archive_dir.join("pruned-in-flight.jsonl.gz.tmp-1"),
            b"ignored",
        )
        .unwrap();
        std::fs::write(&ledger, row("openai", Some("account-a"), 33)).unwrap();
        let mut scanner = CodexRouterScanner::new(root.to_path_buf(), vec![ledger], vec![]);
        let parsed = Arc::new(IncrementalScanner::new(
            RouterParser { since: 0.0 },
            "test-router-archives",
            None,
        ));
        scanner.test_scanner = Some(parsed.clone());
        let cancel = CancelToken::new();
        let pricing = ModelPricing::default();
        let scan = |account: Option<&str>| {
            total_tokens(&scanner.scan_result(
                account,
                account.is_none(),
                7,
                current,
                &pricing,
                &cancel,
            ))
        };
        assert_eq!(scan(Some("account-a")), 133);
        assert_eq!(scan(Some("account-b")), 50);
        assert_eq!(scan(None), 223);
        let gateway = scanner.opencode_events(7, current, &cancel).unwrap();
        assert_eq!(
            gateway
                .iter()
                .map(|row| row.measured_total().unwrap())
                .sum::<i64>(),
            200,
        );
        assert_eq!(parsed.last_stats().reused, 2);

        let coordination = root.join(".usage-events-coordination");
        std::fs::create_dir(&coordination).unwrap();
        let pending = coordination.join(".prune-transaction-fixture.json");
        std::fs::write(&pending, "{}").unwrap();
        assert_eq!(scan(Some("account-a")), -1);
        assert!(scanner.opencode_events(7, current, &cancel).is_none());
        std::fs::remove_file(pending).unwrap();
        contents.truncate(contents.len() - 1);
        std::fs::write(&archive, &contents).unwrap();
        assert_eq!(scan(Some("account-a")), -1);
    }

    #[test]
    fn router_event_codec_round_trips_optional_and_boolean_fields() {
        let with_total = parse_line(json!({
            "at": "2026-11-24T10:00:00Z",
            "model": "gpt-6-luna",
            "provider": "openai",
            "status": 200,
            "inputTokens": 100,
            "cachedInputTokens": 20,
            "outputTokens": 30,
            "reasoningTokens": 5,
            "totalTokens": 130,
            "estimatedInputTokens": 0,
            "responseStartMs": 25,
            "accountId": "account-a",
            "accountFingerprint": "acct_abc",
            "serviceTier": "priority"
        }));
        let without_total = parse_line(json!({
            "at": "2026-11-24T10:00:01Z",
            "model": "gpt-6-luna",
            "provider": "openai",
            "status": 200,
            "inputTokens": 100,
            "cachedInputTokens": 20,
            "outputTokens": 30,
            "reasoningTokens": 5,
            "estimatedInputTokens": 75,
            "accountId": "account-b",
            "serviceTier": "not-a-real-tier"
        }));
        assert!(with_total.valid_service_tier);
        assert!(!without_total.valid_service_tier);
        assert!(without_total.total.is_none());
        assert_eq!(without_total.estimated_input, Some(75));
        let rows = vec![with_total, without_total];
        assert_eq!(
            crate::scan::codec::seq_from_bytes::<RouterEvent>(&crate::scan::codec::seq_to_bytes(
                &rows
            ))
            .as_deref(),
            Some(rows.as_slice())
        );
    }

    #[test]
    fn persisted_router_checkpoint_reuses_unchanged_files_and_reads_only_appends() {
        let logs = tempfile::tempdir().unwrap();
        let cache = tempfile::tempdir().unwrap();
        let store: &'static ScanStore =
            Box::leak(Box::new(ScanStore::at(cache.path().join("scan.sqlite3"))));
        let path = logs.path().join("usage-events.jsonl");
        let line = router_jsonl(1_800_000_000.0, 1_000, 2_000);
        let prefix = line.repeat(80);
        std::fs::write(&path, prefix.as_bytes()).unwrap();
        let partition = format!("router-test-{}", cache.path().display());
        let cancel = CancelToken::new();
        let discover_one = || {
            vec![DiscoveredFile {
                path: path.clone(),
                revision: Revision::read(&path).unwrap(),
            }]
        };

        let cold =
            IncrementalScanner::new(RouterParser { since: 0.0 }, partition.clone(), Some(store));
        let cold_rows = cold.scan(&discover_one(), None, &cancel).unwrap();
        assert_eq!(cold.last_stats().full, 1);
        assert_eq!(cold_rows[0].len(), 80);
        drop(cold);

        let unchanged =
            IncrementalScanner::new(RouterParser { since: 0.0 }, partition.clone(), Some(store));
        let unchanged_rows = unchanged.scan(&discover_one(), None, &cancel).unwrap();
        assert_eq!(unchanged.last_stats().reused, 1);
        assert_eq!(unchanged.last_stats().bytes_read, 0);
        assert_eq!(unchanged_rows[0].len(), 80);
        drop(unchanged);

        let before_len = std::fs::metadata(&path).unwrap().len();
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap();
        std::io::Write::write_all(&mut file, line.as_bytes()).unwrap();
        drop(file);
        let appended = IncrementalScanner::new(RouterParser { since: 0.0 }, partition, Some(store));
        let rows = appended.scan(&discover_one(), None, &cancel).unwrap();
        assert_eq!(appended.last_stats().appended, 1);
        assert!(appended.last_stats().bytes_read < before_len + line.len() as u64);
        assert_eq!(rows[0].len(), 81);
        let old_rows: Vec<RouterEvent> = rows[0].items.iter().take(80).cloned().collect();
        let original_rows: Vec<RouterEvent> = unchanged_rows[0].items.iter().cloned().collect();
        assert_eq!(old_rows, original_rows);
    }

    #[test]
    fn priced_fold_cache_tracks_appends_future_entries_window_expiry_and_cancel() {
        let fixture = tempfile::tempdir().unwrap();
        let ledger = fixture.path().join("usage-events.jsonl");
        std::fs::write(&ledger, "").unwrap();
        let mut scanner = CodexRouterScanner::new(
            fixture.path().to_path_buf(),
            vec![ledger.clone()],
            vec![fixture.path().join("absent-pool.json")],
        );
        scanner.test_scanner = Some(Arc::new(IncrementalScanner::new(
            RouterParser { since: 0.0 },
            "test-priced-router",
            None,
        )));
        let pricing = ModelPricing::default();
        let cancel = CancelToken::new();
        let start = Utc::now().timestamp() as f64;
        let scan_at = |now: f64| scanner.scan_result(None, true, 2, now, &pricing, &cancel);
        assert_eq!(total_tokens(&scan_at(start)), 0);

        let old_event = router_jsonl(start - 10.0, 60, 40);
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&ledger)
            .unwrap();
        std::io::Write::write_all(&mut file, old_event.as_bytes()).unwrap();
        drop(file);
        assert_eq!(total_tokens(&scan_at(start)), 100);

        let future_event = router_jsonl(start + 10.0, 30, 20);
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&ledger)
            .unwrap();
        std::io::Write::write_all(&mut file, future_event.as_bytes()).unwrap();
        drop(file);
        assert_eq!(
            total_tokens(&scan_at(start)),
            100,
            "the future event stays excluded at the original observation time"
        );
        assert_eq!(
            total_tokens(&scan_at(start + 10.0)),
            150,
            "the unchanged file must be re-folded exactly when the future row enters"
        );
        assert_eq!(
            total_tokens(&scan_at(start + 86_400.0)),
            50,
            "the unchanged file must be re-folded when the older row leaves the window"
        );

        let cancelled = CancelToken::new();
        cancelled.cancel();
        assert_eq!(
            scanner.scan_result(None, true, 2, start, &pricing, &cancelled),
            CodexRouterScanResult::Incomplete
        );

        assert_eq!(
            total_tokens(&scan_at(start)),
            100,
            "clock rollback must not reuse a forward result"
        );
        std::fs::write(&ledger, router_jsonl(start - 5.0, 90, 20)).unwrap();
        assert_eq!(total_tokens(&scan_at(start)), 110);
    }

    #[test]
    fn dated_reserve_aliases_price_with_the_release_day_model() {
        assert_eq!(auto_review_fallback("2026-11-24T00:00:00Z"), "gpt-6-luna");
        assert_eq!(auto_review_fallback("2025-01-01T00:00:00Z"), "gpt-5");
        assert_eq!(
            pricing_fallback_model("anthropic/openai/gpt-reserve", 1_800_000_000.0),
            Some("gpt-6-luna".into())
        );
        assert_eq!(pricing_fallback_model("gpt-6-luna", 1_800_000_000.0), None);
    }

    #[test]
    fn pricing_cache_day_uses_the_utc_date() {
        assert_eq!(pricing_cache_day(0.0), "1970-01-01");
        assert_eq!(pricing_cache_day(86_400.0), "1970-01-02");
        assert_eq!(pricing_cache_day(1_800_000_000.0), "2027-01-15");
    }
}

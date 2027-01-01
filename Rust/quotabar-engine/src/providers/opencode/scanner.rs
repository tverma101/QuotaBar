//! OpenCode local SQLite usage plus the hosted gateway folds
//! (`Providers/OpenCode/OpenCodeUsageScanner`).
//!
//! Costs OpenCode records for its own Go/Zen gateways are authoritative and summed directly. Turns
//! served by other local agents (Claude Code, Codex, Hermes, Muse) never land in `opencode*.db`; they
//! are folded in with measured tokens and imputed dollars so the spend tiles and Go windows describe
//! the same account usage the provider card does.

use super::mapper::{compute_windows, GoWindows};
use super::native_fold::{database_revision, DatabaseRevision, FoldCheckpoint, NativeFold};
use crate::accounting::{
    day_key, DailyUsageAccumulator, DayZone, LogUsageScan, RowOptions, UsageHistoryWindow,
};
use crate::context::CancelToken;
use crate::host;
use crate::model::ModelUsageEntry;
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::qlog;
use crate::scan::ScanStore;
use crate::sqlite;
use chrono::TimeZone;
use serde::Deserialize;
use serde_json::Value;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

pub const HOSTED_PROVIDER_IDS: [&str; 2] = ["opencode-go", "opencode"];
pub const GO_PROVIDER_ID: &str = "opencode-go";

#[derive(Clone, Debug, PartialEq)]
pub struct OpenCodeScan {
    pub log_scan: LogUsageScan,
    pub go_windows: Option<GoWindows>,
    pub includes_estimated_cost: bool,
    pub partial_days: BTreeSet<String>,
}

#[derive(Clone, Default)]
pub struct FoldSources {
    pub claude_roots: Vec<PathBuf>,
    pub codex_homes: Vec<PathBuf>,
    pub hermes_state_db: Option<PathBuf>,
    pub muse_roots: Vec<PathBuf>,
    pub router_ledger_paths: Vec<PathBuf>,
    /// Presence mirrors the Swift oracle: account cards mean positively attributed rows for disabled
    /// identities are excluded; no cards keeps legacy unscoped rows additive.
    pub enabled_codex_identity_keys: Option<BTreeSet<String>>,
    pub codex_home_identity_keys: HashMap<String, String>,
    /// Every router/account identifier alias for every registered Codex card, used to classify rows
    /// before the enabled-account filter.
    pub codex_account_identity_keys: HashMap<String, String>,
    /// Alias map restricted to enabled cards, used for router/native source reconciliation.
    pub router_account_identity_keys: HashMap<String, String>,
    pub claude_account_configs: Vec<crate::providers::claude::ClaudeProviderConfig>,
    pub extra_providers: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ScanError {
    DatabaseUnreadable,
    Incomplete(String),
    Cancelled,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Row {
    /// Present on exact database reads; used to reconcile migrated copies across profiles.
    pub(super) id: Option<RowIdKey>,
    pub ms: f64,
    /// Local calendar day of `ms`; computed once when the row is parsed so an unchanged cached
    /// database does not reformat a day key for every row on every refresh.
    pub day: Arc<str>,
    pub cost: Option<f64>,
    pub tokens: i64,
    pub saturated: bool,
    pub model: Arc<str>,
    pub provider: Arc<str>,
}

/// The database repeats a small set of dates, model names, and provider IDs across many rows.
/// Only the rows retain these strings after the query finishes.
#[derive(Default)]
pub(super) struct RowStrings {
    dates: HashMap<Option<chrono::NaiveDate>, Arc<str>>,
    names: HashSet<Arc<str>>,
}

impl RowStrings {
    pub(super) fn day(&mut self, timestamp: f64) -> Arc<str> {
        let date = crate::accounting::DayZone::Local.local_date(timestamp);
        self.dates
            .entry(date)
            .or_insert_with(|| {
                date.map_or_else(
                    || Arc::from("0000-00-00"),
                    |date| Arc::from(crate::accounting::day::format_day(date)),
                )
            })
            .clone()
    }

    pub(super) fn name(&mut self, value: &str) -> Arc<str> {
        if let Some(shared) = self.names.get(value) {
            return shared.clone();
        }
        let shared: Arc<str> = Arc::from(value);
        self.names.insert(shared.clone());
        shared
    }
}

struct FoldState {
    since: f64,
    max_timestamp: f64,
    pricing: std::sync::Arc<ModelPricing>,
    rates: HashMap<(String, String), f64>,
    accumulator: DailyUsageAccumulator,
    go_costs: Vec<(f64, f64)>,
    estimated: bool,
    partial_days: BTreeSet<String>,
}

impl FoldState {
    fn add_gateway(
        &mut self,
        timestamp: f64,
        model: &str,
        provider: &str,
        tokens: TokenBreakdown,
        recorded_cost: Option<f64>,
        is_aggregated: bool,
        token_count_saturated: bool,
        in_progress: bool,
        incomplete_accounting: bool,
        router_total: Option<i64>,
    ) {
        if timestamp < self.since || timestamp > self.max_timestamp {
            return;
        }
        let total = router_total.unwrap_or_else(|| tokens.total_tokens());
        if total <= 0 && recorded_cost.unwrap_or(0.0) <= 0.0 {
            return;
        }
        let day = day_key(timestamp);
        if in_progress {
            self.partial_days.insert(day.clone());
        }
        if router_total.is_some() && incomplete_accounting {
            self.accumulator
                .place_in_hour(&day, timestamp, DayZone::Local, total, None, false);
            self.accumulator.record_api_estimate(&day, None, total);
            self.accumulator.add_with(
                &day,
                total,
                None,
                model,
                RowOptions {
                    cost_is_complete: false,
                    token_count_saturated,
                    ..RowOptions::default()
                },
            );
            self.accumulator.mark_cost_incomplete(&day, model, None);
            return;
        }
        let api_estimate =
            self.pricing
                .estimated_cost_dollars(model, &tokens, Some(timestamp), !is_aggregated);
        let rate = self
            .rates
            .get(&(model.to_string(), provider.to_string()))
            .copied();
        let cost = recorded_cost
            .filter(|cost| cost.is_finite() && *cost >= 0.0)
            .or_else(|| rate.map(|rate| rate * total as f64))
            .or(api_estimate);
        if incomplete_accounting || token_count_saturated {
            self.accumulator.record_api_estimate(&day, None, total);
        } else {
            self.accumulator
                .record_api_estimate(&day, api_estimate, total);
        }
        if !is_aggregated {
            let complete = !incomplete_accounting && !token_count_saturated;
            self.accumulator
                .place_in_hour(&day, timestamp, DayZone::Local, total, cost, complete);
        }
        match cost {
            Some(cost) => {
                self.accumulator.add_with(
                    &day,
                    total,
                    Some(cost),
                    model,
                    RowOptions {
                        token_count_saturated,
                        ..RowOptions::default()
                    },
                );
                self.accumulator.mark_estimated_cost(&day);
                if incomplete_accounting || token_count_saturated {
                    self.accumulator.mark_cost_incomplete(&day, model, None);
                } else if provider == GO_PROVIDER_ID {
                    self.go_costs.push((timestamp * 1000.0, cost));
                }
                self.estimated = true;
            }
            None => {
                if !incomplete_accounting && !token_count_saturated {
                    self.accumulator.add_unknown_model(&day, model);
                }
                self.accumulator.add_with(
                    &day,
                    total,
                    None,
                    model,
                    RowOptions {
                        token_count_saturated,
                        ..RowOptions::default()
                    },
                );
            }
        }
        if in_progress {
            self.accumulator
                .mark_model_cost_incomplete(&day, model, None);
        }
    }
}

const MAX_FUTURE_SECS: f64 = 5.0 * 60.0;

pub fn scan(
    database_paths: &[PathBuf],
    days_back: usize,
    now: f64,
    pricing: std::sync::Arc<ModelPricing>,
    sources: &FoldSources,
    cancel: &CancelToken,
) -> Result<Option<OpenCodeScan>, ScanError> {
    if cancel.is_cancelled() {
        return Err(ScanError::Cancelled);
    }
    let since = since_date(days_back, now);
    let maximum_timestamp = now + MAX_FUTURE_SECS;
    let maximum_timestamp_ms = maximum_timestamp * 1_000.0;
    let tile_since = tile_since_date(now);
    let extra_providers = super::sources::normalize_provider_ids(&sources.extra_providers)
        .map_err(|error| ScanError::Incomplete(format!("OpenCode history settings: {error}")))?;
    let checkpoint = (!database_paths.is_empty())
        .then(|| {
            FoldCheckpoint::new(
                database_paths,
                since,
                tile_since,
                now,
                maximum_timestamp_ms,
                &extra_providers,
            )
        })
        .flatten();
    let store = (!cfg!(test) && checkpoint.is_some()).then(ScanStore::shared);
    let cached = checkpoint
        .as_ref()
        .zip(store.as_ref())
        .and_then(|(checkpoint, store)| checkpoint.load(store));
    let native = match cached {
        Some(native) => native,
        None => {
            let (fold, cacheable) = fold_native_with_store(
                database_paths,
                since,
                tile_since,
                now,
                maximum_timestamp_ms,
                &extra_providers,
                store,
                cancel,
            )?;
            if let Some((checkpoint, store)) = checkpoint
                .zip(store)
                .filter(|_| cacheable && !cancel.is_cancelled())
            {
                checkpoint.save_if_current(
                    FoldCheckpoint::new(
                        database_paths,
                        since,
                        tile_since,
                        now,
                        maximum_timestamp_ms,
                        &extra_providers,
                    ),
                    &fold,
                    store,
                );
            }
            fold
        }
    };
    let NativeFold {
        accumulator,
        rates,
        go_costs,
        anchor_ms,
        ..
    } = native;
    let mut state = FoldState {
        since,
        max_timestamp: maximum_timestamp,
        pricing: pricing.clone(),
        rates,
        accumulator,
        go_costs,
        estimated: false,
        partial_days: BTreeSet::new(),
    };
    // Read the router ledger before native Codex folds. Complete, identity-resolved router rows own
    // their matching native day/model/account pair; incomplete rows remain only as fallback evidence
    // when that native pair is unavailable. This is the multi-account version of the Swift oracle's
    // exactly-once reconciliation.
    let router_events = collect_router_events(sources, now, cancel)?;
    let router_coverage = complete_router_coverage(&router_events, sources, &state.pricing);
    fold_claude(&mut state, sources, now, cancel)?;
    let native_coverage = fold_codex(&mut state, sources, now, cancel, &router_coverage)?;
    fold_router_events(
        &mut state,
        sources,
        router_events,
        &router_coverage,
        &native_coverage,
    );
    fold_hermes(&mut state, sources.hermes_state_db.as_deref(), cancel)?;
    fold_muse(&mut state, &sources.muse_roots, now, cancel)?;
    if cancel.is_cancelled() {
        return Err(ScanError::Cancelled);
    }
    let go_windows = (!state.go_costs.is_empty()).then(|| {
        let now_dt = chrono::Utc
            .timestamp_opt(now as i64, 0)
            .single()
            .unwrap_or_else(chrono::Utc::now);
        compute_windows(&state.go_costs, anchor_ms, now_dt)
    });
    Ok(Some(OpenCodeScan {
        log_scan: state.accumulator.build(),
        go_windows,
        includes_estimated_cost: state.estimated,
        partial_days: state.partial_days,
    }))
}

#[cfg(test)]
pub(super) fn fold_native_for_test(
    database_paths: &[PathBuf],
    since: f64,
    tile_since: f64,
    maximum_timestamp_ms: f64,
) -> NativeFold {
    fold_native(
        database_paths,
        since,
        tile_since,
        maximum_timestamp_ms,
        &[],
        &CancelToken::new(),
    )
    .expect("full native fold")
    .0
}

#[allow(dead_code)]
fn fold_native(
    database_paths: &[PathBuf],
    since: f64,
    tile_since: f64,
    maximum_timestamp_ms: f64,
    extra_providers: &[String],
    cancel: &CancelToken,
) -> Result<(NativeFold, bool), ScanError> {
    fold_native_with_store(
        database_paths,
        since,
        tile_since,
        maximum_timestamp_ms / 1_000.0 - MAX_FUTURE_SECS,
        maximum_timestamp_ms,
        extra_providers,
        None,
        cancel,
    )
}

#[allow(clippy::too_many_arguments)]
fn fold_native_with_store(
    database_paths: &[PathBuf],
    since: f64,
    tile_since: f64,
    now: f64,
    maximum_timestamp_ms: f64,
    extra_providers: &[String],
    store: Option<&ScanStore>,
    cancel: &CancelToken,
) -> Result<(NativeFold, bool), ScanError> {
    use super::incremental_db::{fold_database_incremental, IncrementalOutcome};

    let cutoff_ms = (since * 1000.0).floor() as i64;
    let mut row_sets: Vec<Arc<Vec<Row>>> = Vec::new();
    let mut combined_accumulator = DailyUsageAccumulator::new();
    let mut combined_rate_totals: HashMap<(String, String), (f64, f64)> = HashMap::new();
    let mut combined_go_costs: Vec<(f64, f64)> = Vec::new();
    let mut incremental_max_row_ms: Option<f64> = None;
    let mut anchor_ms: Option<f64> = None;
    let mut failures = Vec::new();
    let mut all_anchors_verified = true;
    for path in database_paths {
        if cancel.is_cancelled() {
            return Err(ScanError::Cancelled);
        }
        let signature = database_revision(path);
        let cached = database_cache()
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .get(path)
            .filter(|entry| {
                entry.cutoff_ms == cutoff_ms
                    && Some(entry.signature) == signature
                    && entry.extra_providers.as_slice() == extra_providers
            })
            .map(|entry| (entry.rows.clone(), entry.anchor_ms));
        if let Some((rows, cached_anchor)) = cached {
            if let Some(value) = cached_anchor.filter(|value| value.is_finite()) {
                anchor_ms = Some(anchor_ms.map_or(value, |existing| existing.min(value)));
            }
            row_sets.push(rows);
            continue;
        }
        let schema = match detect_schema(path) {
            Ok(schema) => schema,
            Err(error) => {
                failures.push(format!("{}: {error}", path.display()));
                continue;
            }
        };
        // Aggregated per-database checkpoints cannot reconcile IDs across migrated copies.
        // Keep that fast path for a single source; multiple databases use exact rows below.
        if schema.reads_v2() && store.is_some() && database_paths.len() == 1 {
            match fold_database_incremental(
                path,
                schema,
                since,
                tile_since,
                now,
                extra_providers,
                store,
                cancel,
            ) {
                IncrementalOutcome::Ready(result) => {
                    combined_accumulator.merge_accumulator(&result.accumulator);
                    for (key, (cost, tokens)) in result.rate_totals {
                        let entry = combined_rate_totals.entry(key).or_insert((0.0, 0.0));
                        entry.0 += cost;
                        entry.1 += tokens;
                    }
                    combined_go_costs.extend(result.go_costs);
                    if let Some(value) = result.anchor_ms.filter(|value| value.is_finite()) {
                        anchor_ms = Some(anchor_ms.map_or(value, |existing| existing.min(value)));
                    }
                    if let Some(ms) = result.max_row_ms {
                        incremental_max_row_ms =
                            Some(incremental_max_row_ms.map_or(ms, |cur| cur.max(ms)));
                    }
                    continue;
                }
                IncrementalOutcome::Cancelled => return Err(ScanError::Cancelled),
                IncrementalOutcome::Unreadable(error) => {
                    failures.push(format!("{}: {error}", path.display()));
                    continue;
                }
                IncrementalOutcome::Fallback(_) => {}
            }
        }
        let (parsed, anchor) = match query_native(path, schema, since, extra_providers) {
            Ok(parsed_and_anchor) => parsed_and_anchor,
            Err(error) => {
                failures.push(format!("{}: {error}", path.display()));
                continue;
            }
        };
        if cancel.is_cancelled() {
            return Err(ScanError::Cancelled);
        }
        let cacheable = anchor.is_ok();
        all_anchors_verified &= cacheable;
        let anchor = anchor.unwrap_or_else(|error| {
            let gate = format!("opencode.anchor.{}", path.display());
            host::diagnostic_gate::log_once(&gate, || {
                qlog!(
                    Warn,
                    host::plugin_tag("opencode"),
                    "anchor query failed for {}: {error} — monthly window falls back to calendar month",
                    path.display()
                );
            });
            None
        });
        if let Some(value) = anchor.filter(|value| value.is_finite()) {
            anchor_ms = Some(anchor_ms.map_or(value, |existing| existing.min(value)));
        }
        let rows = Arc::new(parsed);
        if let Some(signature) =
            signature.filter(|signature| cacheable && Some(*signature) == database_revision(path))
        {
            let mut cache = database_cache()
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            if cache.len() >= 8 && !cache.contains_key(path) {
                cache.clear();
            }
            cache.insert(
                path.clone(),
                CachedDatabase {
                    signature,
                    cutoff_ms,
                    extra_providers: extra_providers.to_vec(),
                    rows: rows.clone(),
                    anchor_ms: anchor,
                },
            );
        }
        row_sets.push(rows);
    }
    if !failures.is_empty() {
        for failure in &failures {
            qlog!(
                Warn,
                host::plugin_tag("opencode"),
                "usage query failed: {failure}"
            );
        }
        return Err(ScanError::DatabaseUnreadable);
    }
    if cancel.is_cancelled() {
        return Err(ScanError::Cancelled);
    }
    // Swift oracle (`parseRows`): a usage row dated more than five minutes ahead rejects
    // the whole native read, so the caller keeps last-good history instead of a future-day
    // bucket. The check runs here, at fold time, over rows cached unfiltered: a cached
    // future row joins once time reaches it and a clock step back rejects rows cached as
    // valid, both without re-querying SQLite on the warm path. Zero-token/zero-cost rows
    // never reach the cache (see `parse_row`), matching the oracle's bookkeeping-row pass.
    if incremental_max_row_ms.is_some_and(|ms| ms > maximum_timestamp_ms)
        || row_sets
            .iter()
            .flat_map(|rows| rows.iter())
            .any(|row| row.ms > maximum_timestamp_ms)
    {
        qlog!(
            Warn,
            host::plugin_tag("opencode"),
            "usage query failed: usage row is dated more than five minutes in the future"
        );
        return Err(ScanError::DatabaseUnreadable);
    }
    let mut prior_ids = HashSet::new();
    for rows in &row_sets {
        for row in rows.iter() {
            if let Some(id) = row.id.as_ref().filter(|id| **id != RowIdKey::Null) {
                if prior_ids.contains(id) {
                    continue;
                }
            }
            accumulate_rate_total(&mut combined_rate_totals, row, tile_since);
            if row.ms / 1000.0 < since {
                continue;
            }
            let at = row.ms / 1000.0;
            combined_accumulator.place_in_hour(
                &row.day,
                at,
                DayZone::Local,
                row.tokens,
                row.cost,
                true,
            );
            combined_accumulator.add_with(
                &row.day,
                row.tokens,
                row.cost,
                &row.model,
                RowOptions {
                    token_count_saturated: row.saturated,
                    ..RowOptions::default()
                },
            );
            if row.provider.as_ref() == GO_PROVIDER_ID {
                if let Some(cost) = row.cost {
                    combined_go_costs.push((row.ms, cost));
                }
            }
        }
        // Preserve non-unique IDs within one legacy database; reconcile only earlier copies.
        prior_ids.extend(
            rows.iter()
                .filter_map(|row| row.id.as_ref())
                .filter(|id| **id != RowIdKey::Null),
        );
    }
    let rates = finalize_rates(combined_rate_totals);
    Ok((
        NativeFold {
            accumulator: combined_accumulator,
            rates,
            go_costs: combined_go_costs,
            anchor_ms,
            maximum_timestamp_ms,
        },
        all_anchors_verified,
    ))
}

/// Start of the 30-day tile window. `since_date` counts today as its first day.
fn tile_since_date(now: f64) -> f64 {
    since_date(UsageHistoryWindow::TOTAL_DAYS, now)
}

fn since_date(days_back: usize, now: f64) -> f64 {
    let days = days_back.max(1);
    let now_date = crate::accounting::DayZone::Local.local_date(now);
    let Some(now_date) = now_date else {
        return now - days as f64 * 86_400.0;
    };
    let start = now_date - chrono::Duration::days((days - 1) as i64);
    use chrono::Datelike;
    chrono::Local
        .with_ymd_and_hms(start.year(), start.month(), start.day(), 0, 0, 0)
        .single()
        .map(|date| date.timestamp() as f64)
        .unwrap_or(now - days as f64 * 86_400.0)
}

pub(super) fn accumulate_rate_total(
    totals: &mut HashMap<(String, String), (f64, f64)>,
    row: &Row,
    tile_since: f64,
) {
    if row.ms / 1000.0 < tile_since
        || row.tokens <= 0
        || row.saturated
        || row.cost.is_none()
        || row
            .model
            .eq_ignore_ascii_case(ModelUsageEntry::UNATTRIBUTED)
    {
        return;
    }
    let model = row.model.as_ref();
    if model.starts_with("muse-")
        || matches!(
            model,
            "deepseek-v4-pro" | "deepseek/deepseek-v4-pro" | "space-bunny-free"
        )
    {
        return;
    }
    let entry = totals
        .entry((model.to_string(), row.provider.to_string()))
        .or_insert((0.0, 0.0));
    entry.0 += row.cost.unwrap_or(0.0);
    entry.1 += row.tokens as f64;
}

pub(super) fn finalize_rates(
    totals: HashMap<(String, String), (f64, f64)>,
) -> HashMap<(String, String), f64> {
    totals
        .into_iter()
        .filter_map(|(key, (cost, tokens))| {
            (tokens > 0.0 && cost.is_finite()).then(|| (key, (cost / tokens).clamp(0.0, 1e-3)))
        })
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Schema {
    Legacy,
    V2,
    Mixed,
    Unknown,
}

impl Schema {
    pub(super) fn reads_v2(self) -> bool {
        matches!(self, Schema::V2 | Schema::Mixed)
    }

    pub(super) fn reads_legacy(self) -> bool {
        matches!(self, Schema::Legacy | Schema::Mixed | Schema::Unknown)
    }

    fn effective(self) -> Schema {
        if self == Schema::Unknown {
            Schema::Legacy
        } else {
            self
        }
    }
}

fn detect_schema(path: &Path) -> Result<Schema, String> {
    let sql = "SELECT group_concat(name) FROM sqlite_master WHERE type='table' AND name IN ('message','session_message');";
    let output = sqlite::query_value(path, sql).map_err(|error| error.to_string())?;
    let names: BTreeSet<&str> = output
        .as_deref()
        .unwrap_or("")
        .split(',')
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .collect();
    Ok(
        match (names.contains("message"), names.contains("session_message")) {
            (true, true) => Schema::Mixed,
            (true, false) => Schema::Legacy,
            (false, true) => Schema::V2,
            (false, false) => Schema::Unknown,
        },
    )
}

struct CachedDatabase {
    signature: DatabaseRevision,
    cutoff_ms: i64,
    extra_providers: Vec<String>,
    rows: Arc<Vec<Row>>,
    anchor_ms: Option<f64>,
}

fn database_cache() -> &'static Mutex<HashMap<PathBuf, CachedDatabase>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, CachedDatabase>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Release the parsed-row cache for account switches and memory-pressure unloads.
pub fn clear_database_cache() {
    database_cache()
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .clear();
}

type NativeRowsAndAnchor = Result<(Vec<Row>, Result<Option<f64>, String>), String>;

/// Cold native read for one database: typed raw-row decode behind the SQL prefilter, with the
/// anchor `MIN` fused into the same statement. Any decode failure, duplicate-key guard trip, or
/// fused-query error falls back to the legacy `json_extract` rows plus anchor queries, so the
/// malformed-row surface is exactly the old one. No process-local fingerprint reuse: a fresh
/// worker always re-reads the rows this statement returns (the durable `FoldCheckpoint` in
/// `native_fold` still serves an unchanged database before this runs).
fn query_native(
    path: &Path,
    schema: Schema,
    since: f64,
    extra_providers: &[String],
) -> NativeRowsAndAnchor {
    match query_rows_raw(path, schema, since, extra_providers) {
        Ok((rows, anchor)) => Ok((rows, Ok(anchor))),
        Err(error) => {
            let gate = format!("opencode.rawfallback.{}", path.display());
            host::diagnostic_gate::log_once(&gate, || {
                qlog!(
                    Warn,
                    host::plugin_tag("opencode"),
                    "raw usage decode fell back to the JSON-extract query for {}: {error}",
                    path.display()
                );
            });
            let rows = query_rows(path, schema, since, extra_providers)?;
            Ok((rows, query_anchor(path, schema)))
        }
    }
}

/// SQL prefilter over the raw `(id, time_created, data)` rows, plus one fused anchor row
/// (`branch = -1`, `MIN(time_created)` over the unchanged anchor branches). The prefilter keeps
/// the old query's row selection: assistant rows at or after the cutoff whose coalesced provider
/// is hosted (or explicitly configured in `~/.quotabar/opencode-history.json`), with the
/// mixed-schema legacy dedupe (`NOT EXISTS` a migrated `session_message` id) retained in SQL so a
/// v2 copy retires its v1 twin regardless of the v2 copy's own type/time/provider.
fn fused_raw_sql(schema: Schema, cutoff_ms: i64, extra_providers: &[String]) -> String {
    let providers = super::sources::provider_list_sql(extra_providers);
    let mut branches = Vec::new();
    // No `json_valid` in the fused prefilter: it costs a full JSON parse per scanned row.
    // Malformed payloads make the provider `json_extract` error instead, which trips the
    // whole fused read into the legacy fallback (whose `json_valid` filters them as before).
    if schema.reads_v2() {
        branches.push(format!(
            "SELECT 0 AS branch, id, time_created, data FROM session_message \
             WHERE type = 'assistant' AND time_created >= {cutoff_ms} \
             AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) IN {providers}"
        ));
    }
    if schema.reads_legacy() {
        let dedupe = if schema == Schema::Mixed {
            "AND NOT EXISTS (SELECT 1 FROM session_message AS migrated WHERE migrated.id = message.id)"
        } else {
            ""
        };
        branches.push(format!(
            "SELECT 1 AS branch, id, time_created, data FROM message \
             WHERE json_extract(data,'$.role') = 'assistant' AND time_created >= {cutoff_ms} \
             AND COALESCE(json_extract(data,'$.providerID'), json_extract(data,'$.model.providerID')) IN {providers} \
             {dedupe}"
        ));
    }
    format!(
        "SELECT branch, id, time_created, data FROM ({}) \
         UNION ALL SELECT -1, NULL, MIN(time_created), NULL FROM ({});",
        branches.join(" UNION ALL "),
        anchor_branches_sql_within(schema, false, Some(cutoff_ms))
    )
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(super) enum RowIdKey {
    Null,
    Integer(i64),
    Real(u64),
    Text(Vec<u8>),
    Blob(Vec<u8>),
}

fn row_id_key(value: rusqlite::types::ValueRef<'_>) -> RowIdKey {
    use rusqlite::types::ValueRef;
    match value {
        ValueRef::Null => RowIdKey::Null,
        ValueRef::Integer(value) => RowIdKey::Integer(value),
        ValueRef::Real(value) => RowIdKey::Real(value.to_bits()),
        ValueRef::Text(value) => RowIdKey::Text(value.to_vec()),
        ValueRef::Blob(value) => RowIdKey::Blob(value.to_vec()),
    }
}

pub(super) fn parse_anchor_value(value: rusqlite::types::ValueRef<'_>) -> Option<f64> {
    use rusqlite::types::ValueRef;
    match value {
        ValueRef::Integer(value) => Some(value as f64),
        ValueRef::Real(value) => Some(value),
        ValueRef::Text(value) | ValueRef::Blob(value) => {
            String::from_utf8_lossy(value).trim().parse::<f64>().ok()
        }
        ValueRef::Null => None,
    }
}

fn query_rows_raw(
    path: &Path,
    schema: Schema,
    since: f64,
    extra_providers: &[String],
) -> Result<(Vec<Row>, Option<f64>), String> {
    let cutoff_ms = (since * 1000.0).floor() as i64;
    let sql = fused_raw_sql(schema, cutoff_ms, extra_providers);
    let mut rows = Vec::new();
    let mut strings = RowStrings::default();
    let mut seen_ids: HashSet<RowIdKey> = HashSet::new();
    let mut anchor_seen = false;
    let mut anchor_ms: Option<f64> = None;
    let mut trip: Option<&'static str> = None;
    sqlite::for_each_row_within(
        path,
        &sql,
        true,
        std::time::Duration::from_secs(30),
        |row| {
            use rusqlite::types::ValueRef;
            let mut fail = |reason: &'static str| {
                trip = Some(reason);
                Err(reason.to_string())
            };
            let branch = match row.get_ref(0).map_err(|error| error.to_string())? {
                ValueRef::Integer(value) => value,
                _ => return fail("raw row has an invalid branch"),
            };
            if branch == -1 {
                if anchor_seen {
                    return fail("duplicate anchor row");
                }
                anchor_seen = true;
                if let Some(value) =
                    parse_anchor_value(row.get_ref(2).map_err(|error| error.to_string())?)
                        .filter(|v| v.is_finite())
                {
                    anchor_ms = Some(anchor_ms.map_or(value, |existing| existing.min(value)));
                }
                return Ok(());
            }
            if branch != 0 && branch != 1 {
                return fail("raw row has an invalid branch");
            }
            // Duplicate-key guard: the prefilter's PK / mixed-schema dedupe means each id
            // arrives once. A repeat (schema without a unique id, NULL ids, ...) trips to the
            // legacy query, which counts rows exactly as before.
            let id = row_id_key(row.get_ref(1).map_err(|error| error.to_string())?);
            if !seen_ids.insert(id.clone()) {
                return fail("duplicate row id");
            }
            let timestamp = row.get_ref(2).map_err(|error| error.to_string())?;
            let data = row.get_ref(3).map_err(|error| error.to_string())?;
            match decode_raw_row_with_anchor(
                branch == 0,
                timestamp,
                data,
                extra_providers,
                &mut strings,
            ) {
                Ok((parsed, row_anchor)) => {
                    if branch == 0 {
                        if let Some(value) = row_anchor.filter(|v| v.is_finite()) {
                            anchor_ms =
                                Some(anchor_ms.map_or(value, |existing| existing.min(value)));
                        }
                    }
                    if let Some(mut parsed) = parsed {
                        parsed.id = Some(id);
                        rows.push(parsed);
                    }
                }
                Err(reason) => return fail(reason),
            }
            Ok(())
        },
    )
    .map_err(|_| {
        trip.map_or_else(
            || "fused raw query failed".to_string(),
            |reason| format!("raw decode tripped: {reason}"),
        )
    })?;
    if !anchor_seen {
        return Err("raw decode tripped: anchor row missing".into());
    }
    rows.shrink_to_fit();
    Ok((rows, anchor_ms))
}

/// Typed decode of one raw `data` payload, mirroring `data_sql`'s cost/token CASEs and
/// `parse_row`'s validation order (zero-token/zero-cost rows drop before model/provider
/// checks). Returns `Err` for every shape it does not reproduce exactly; the caller falls back
/// to the legacy query, which then produces the old result or error.
#[derive(Deserialize)]
struct RawMessage<'a> {
    #[serde(default)]
    cost: Option<Value>,
    #[serde(default)]
    tokens: Option<RawTokens>,
    #[serde(default)]
    model: Option<RawModel<'a>>,
    #[serde(default, rename = "modelID")]
    model_id: Option<&'a str>,
    #[serde(default, rename = "providerID")]
    provider_id: Option<&'a str>,
}

#[derive(Deserialize)]
struct RawModel<'a> {
    #[serde(default)]
    id: Option<&'a str>,
    #[serde(default, rename = "providerID")]
    provider_id: Option<&'a str>,
}

#[derive(Deserialize)]
struct RawTokens {
    #[serde(default)]
    total: Option<Value>,
    #[serde(default)]
    input: Option<Value>,
    #[serde(default)]
    output: Option<Value>,
    #[serde(default)]
    reasoning: Option<Value>,
    #[serde(default)]
    cache: Option<RawCache>,
}

#[derive(Deserialize)]
struct RawCache {
    #[serde(default)]
    read: Option<Value>,
    #[serde(default)]
    write: Option<Value>,
}

fn value_number(value: &Option<Value>) -> Option<f64> {
    value.as_ref().and_then(Value::as_f64)
}

fn required_nonneg(value: &Option<Value>) -> Result<f64, &'static str> {
    value_number(value)
        .filter(|number| *number >= 0.0)
        .ok_or("raw row token component is not a non-negative number")
}

fn optional_nonneg(value: &Option<Value>) -> Result<f64, &'static str> {
    match value {
        None => Ok(0.0),
        Some(_) => required_nonneg(value),
    }
}

pub(super) fn decode_raw_row_with_anchor(
    is_v2: bool,
    timestamp: rusqlite::types::ValueRef<'_>,
    data: rusqlite::types::ValueRef<'_>,
    extra_providers: &[String],
    strings: &mut RowStrings,
) -> Result<(Option<Row>, Option<f64>), &'static str> {
    use rusqlite::types::ValueRef;
    let ms = match timestamp {
        ValueRef::Integer(value) => value as f64,
        ValueRef::Real(value) => value,
        _ => return Err("usage row has an invalid timestamp"),
    };
    if !ms.is_finite() || ms < 0.0 {
        return Err("usage row has an invalid timestamp");
    }
    let data = match data {
        ValueRef::Text(value) | ValueRef::Blob(value) => value,
        _ => return Err("usage row data is not text"),
    };
    // Duplicate keys for any decoded field, non-object shapes for decoded sub-objects, and
    // string escapes in borrowed fields all fail here and trip the legacy fallback.
    let raw: RawMessage<'_> =
        serde_json::from_slice(data).map_err(|_| "usage row does not decode")?;
    let provider_borrowed: Option<&str> = {
        let from_model = raw.model.as_ref().and_then(|model| model.provider_id);
        let from_top = raw.provider_id;
        if is_v2 {
            from_model.or(from_top)
        } else {
            from_top.or(from_model)
        }
    };
    let go_anchor_ms = (provider_borrowed == Some(GO_PROVIDER_ID)
        && raw.cost.as_ref().is_some_and(Value::is_number))
    .then_some(ms);
    let cost_number = value_number(&raw.cost);
    let cost_absent = raw.cost.is_none();
    // `data_sql`'s token-total CASE, in order. The legacy query yields its `-1` sentinel
    // wherever this returns `Err`, and `parse_row` then rejects the row — the fallback
    // reproduces that error exactly.
    let total_number = raw
        .tokens
        .as_ref()
        .and_then(|tokens| value_number(&tokens.total));
    let raw_tokens = if let Some(total) = total_number.filter(|total| *total > 0.0) {
        total
    } else if let Some(tokens) = raw.tokens.as_ref() {
        let total_is_absent_or_zero = match &tokens.total {
            None => true,
            Some(_) => value_number(&tokens.total) == Some(0.0),
        };
        if !total_is_absent_or_zero {
            return Err("usage row has an invalid token total");
        }
        let input = required_nonneg(&tokens.input)?;
        let output = required_nonneg(&tokens.output)?;
        let reasoning = optional_nonneg(&tokens.reasoning)?;
        let (cache_read, cache_write) = match &tokens.cache {
            None => (0.0, 0.0),
            Some(cache) => (
                optional_nonneg(&cache.read)?,
                optional_nonneg(&cache.write)?,
            ),
        };
        // Same operand order as the SQL sum. The 2^53 guard keeps f64 addition exact
        // where SQLite would add integers exactly; larger components trip to the fallback.
        let sum = input + output + reasoning + cache_read + cache_write;
        if !sum.is_finite() || sum >= 9_007_199_254_740_992.0 {
            return Err("usage row token total is out of range");
        }
        sum
    } else if is_v2 && (cost_absent || cost_number == Some(0.0)) {
        0.0
    } else {
        return Err("usage row has an invalid token total");
    };
    // `data_sql`'s outer cost CASE, then `parse_row`'s finite/non-negative filter. A
    // non-numeric cost maps through the `-1` sentinel to `None` (tokens still count).
    let cost = if is_v2 && raw.tokens.is_none() && cost_absent {
        Some(0.0)
    } else if cost_absent {
        None
    } else if let Some(number) = cost_number {
        Some(number).filter(|value| value.is_finite() && *value >= 0.0)
    } else {
        None
    };
    if !raw_tokens.is_finite() || raw_tokens < 0.0 || raw_tokens.trunc() != raw_tokens {
        return Err("usage row has an invalid token total");
    }
    let saturated = raw_tokens > 1e15;
    let tokens = raw_tokens.min(1e15) as i64;
    if tokens == 0 && cost.unwrap_or(0.0) == 0.0 {
        return Ok((None, go_anchor_ms));
    }
    let model_borrowed: Option<&str> = {
        let from_model = raw.model.as_ref().and_then(|model| model.id);
        let from_top = raw.model_id;
        if is_v2 {
            from_model.or(from_top)
        } else {
            from_top.or(from_model)
        }
    };
    let model = match model_borrowed {
        None => strings.name(ModelUsageEntry::UNATTRIBUTED),
        Some(value) => {
            let trimmed = value.trim();
            if trimmed.is_empty() {
                strings.name(ModelUsageEntry::UNATTRIBUTED)
            } else {
                strings.name(trimmed)
            }
        }
    };
    let provider = match provider_borrowed {
        Some(value) if super::sources::is_tracked_provider(value, extra_providers) => {
            strings.name(value)
        }
        _ => return Err("usage row has an invalid provider"),
    };
    Ok((
        Some(Row {
            id: None,
            ms,
            day: strings.day(ms / 1000.0),
            cost,
            tokens,
            saturated,
            model,
            provider,
        }),
        go_anchor_ms,
    ))
}

fn query_rows(
    path: &Path,
    schema: Schema,
    since: f64,
    extra_providers: &[String],
) -> Result<Vec<Row>, String> {
    let cutoff_ms = (since * 1000.0).floor() as i64;
    let id_column = |table: &str| -> Result<&str, String> {
        let sql = format!("SELECT 1 FROM pragma_table_info('{table}') WHERE name = 'id' LIMIT 1;");
        sqlite::query_value(path, &sql)
            .map(|value| if value.is_some() { "id" } else { "NULL AS id" })
            .map_err(|error| error.to_string())
    };
    let sql = data_sql(
        schema.effective(),
        cutoff_ms,
        extra_providers,
        id_column("session_message")?,
        id_column("message")?,
    );
    let mut rows = Vec::new();
    let mut strings = RowStrings::default();
    sqlite::for_each_row_within(
        path,
        &sql,
        true,
        std::time::Duration::from_secs(30),
        |row| parse_row(row, &mut rows, &mut strings),
    )
    .map_err(|error| error.to_string())?;
    rows.shrink_to_fit();
    Ok(rows)
}

fn parse_row(
    row: &rusqlite::Row<'_>,
    rows: &mut Vec<Row>,
    strings: &mut RowStrings,
) -> Result<(), String> {
    use rusqlite::types::ValueRef;
    let ms = match row.get_ref(0).map_err(|error| error.to_string())? {
        ValueRef::Integer(value) => value as f64,
        ValueRef::Real(value) => value,
        _ => return Err("usage row has an invalid timestamp".into()),
    };
    if !ms.is_finite() || ms < 0.0 {
        return Err("usage row has an invalid timestamp".into());
    }
    let cost = match row.get_ref(1).map_err(|error| error.to_string())? {
        ValueRef::Integer(value) => Some(value as f64).filter(|value| *value >= 0.0),
        ValueRef::Real(value) => Some(value).filter(|value| value.is_finite() && *value >= 0.0),
        _ => None,
    };
    let raw_tokens = match row.get_ref(2).map_err(|error| error.to_string())? {
        ValueRef::Integer(value) => value as f64,
        ValueRef::Real(value) => value,
        _ => return Err("usage row has an invalid token total".into()),
    };
    if !raw_tokens.is_finite() || raw_tokens < 0.0 || raw_tokens.trunc() != raw_tokens {
        return Err("usage row has an invalid token total".into());
    }
    let saturated = raw_tokens > 1e15;
    let tokens = raw_tokens.min(1e15) as i64;
    if tokens == 0 && cost.unwrap_or(0.0) == 0.0 {
        return Ok(());
    }
    let model = match row.get_ref(3).map_err(|error| error.to_string())? {
        ValueRef::Null => strings.name(ModelUsageEntry::UNATTRIBUTED),
        ValueRef::Text(value) => {
            let value = String::from_utf8_lossy(value);
            let trimmed = value.trim();
            if trimmed.is_empty() {
                strings.name(ModelUsageEntry::UNATTRIBUTED)
            } else {
                strings.name(trimmed)
            }
        }
        _ => return Err("usage row has an invalid model".into()),
    };
    let provider = match row.get_ref(4).map_err(|error| error.to_string())? {
        ValueRef::Text(value) => strings.name(&String::from_utf8_lossy(value)),
        _ => return Err("usage row has an invalid provider".into()),
    };
    rows.push(Row {
        id: Some(row_id_key(
            row.get_ref(5).map_err(|error| error.to_string())?,
        )),
        ms,
        day: strings.day(ms / 1000.0),
        cost,
        tokens,
        saturated,
        model,
        provider,
    });
    Ok(())
}

#[cfg(test)]
fn parse_rows(text: &str) -> Result<Vec<Row>, String> {
    let Value::Array(entries) = serde_json::from_str::<serde_json::Value>(text)
        .map_err(|error| format!("usage rows are not JSON: {error}"))?
    else {
        return Err("usage rows are not an array".into());
    };
    let mut rows = Vec::with_capacity(entries.len());
    let mut strings = RowStrings::default();
    for entry in entries {
        let Value::Array(fields) = entry else {
            return Err("usage row is not an array".into());
        };
        if fields.len() < 5 {
            return Err("usage row has fewer than five fields".into());
        }
        let Some(ms) = fields[0].as_f64().filter(|value| *value >= 0.0) else {
            return Err("usage row has an invalid timestamp".into());
        };
        let Some(raw_tokens) = fields[2]
            .as_f64()
            .filter(|value| *value >= 0.0 && value.trunc() == *value)
        else {
            return Err("usage row has an invalid token total".into());
        };
        let Some(provider) = fields[4].as_str() else {
            return Err("usage row has an invalid provider".into());
        };
        let saturated = raw_tokens > 1e15;
        let tokens = raw_tokens.min(1e15) as i64;
        let cost = fields[1].as_f64().filter(|value| *value >= 0.0);
        if tokens == 0 && cost.unwrap_or(0.0) == 0.0 {
            continue;
        }
        let model = match &fields[3] {
            serde_json::Value::Null => ModelUsageEntry::UNATTRIBUTED,
            serde_json::Value::String(value) => {
                let trimmed = value.trim();
                if trimmed.is_empty() {
                    ModelUsageEntry::UNATTRIBUTED
                } else {
                    trimmed
                }
            }
            _ => return Err("usage row has an invalid model".into()),
        };
        rows.push(Row {
            id: None,
            ms,
            day: strings.day(ms / 1000.0),
            cost,
            tokens,
            saturated,
            model: strings.name(model),
            provider: strings.name(provider),
        });
    }
    Ok(rows)
}

fn anchor_branches_sql(schema: Schema) -> String {
    anchor_branches_sql_within(schema, true, None)
}

fn anchor_branches_sql_within(
    schema: Schema,
    valid_check: bool,
    v2_before_ms: Option<i64>,
) -> String {
    let valid = if valid_check {
        "AND json_valid(data) "
    } else {
        ""
    };
    let mut parts = Vec::new();
    if schema.effective().reads_v2() {
        let before_clause = v2_before_ms
            .map(|cutoff| format!("AND time_created < {cutoff} "))
            .unwrap_or_default();
        parts.push(format!(
            "SELECT time_created FROM session_message WHERE type = 'assistant' {before_clause}{valid}\
             AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) = 'opencode-go' \
             AND json_type(data,'$.cost') IN ('integer','real')"
        ));
    }
    if schema.effective().reads_legacy() {
        parts.push(format!(
            "SELECT time_created FROM message WHERE json_extract(data,'$.role') = 'assistant' {valid}\
             AND COALESCE(json_extract(data,'$.providerID'), json_extract(data,'$.model.providerID')) = 'opencode-go' \
             AND json_type(data,'$.cost') IN ('integer','real')"
        ));
    }
    parts.join(" UNION ALL ")
}

fn query_anchor(path: &Path, schema: Schema) -> Result<Option<f64>, String> {
    let branches = anchor_branches_sql(schema);
    let sql = format!("SELECT MIN(time_created) FROM ({branches});");
    let value = sqlite::query_value(path, &sql).map_err(|error| error.to_string())?;
    Ok(value.and_then(|text| text.trim().parse::<f64>().ok()))
}

fn data_sql(
    schema: Schema,
    cutoff_ms: i64,
    extra_providers: &[String],
    v2_id: &str,
    legacy_id: &str,
) -> String {
    let providers = super::sources::provider_list_sql(extra_providers);
    let token_total = r#"
        CASE
            WHEN total_type IN ('integer','real') AND total > 0 THEN total
            WHEN tokens_type = 'object'
              AND (total_type IS NULL OR total_type = 'null' OR (total_type IN ('integer','real') AND total = 0))
              AND input_type IN ('integer','real') AND input_tokens >= 0
              AND output_type IN ('integer','real') AND output_tokens >= 0
              AND (reasoning_type IS NULL OR reasoning_type = 'null' OR (reasoning_type IN ('integer','real') AND reasoning_tokens >= 0))
              AND (cache_type IS NULL OR cache_type IN ('null','object'))
              AND (cache_read_type IS NULL OR cache_read_type = 'null' OR (cache_read_type IN ('integer','real') AND cache_read_tokens >= 0))
              AND (cache_write_type IS NULL OR cache_write_type = 'null' OR (cache_write_type IN ('integer','real') AND cache_write_tokens >= 0))
            THEN COALESCE(input_tokens,0) + COALESCE(output_tokens,0) + COALESCE(reasoning_tokens,0)
               + COALESCE(cache_read_tokens,0) + COALESCE(cache_write_tokens,0)
            WHEN tokens_absent_is_zero = 1 AND (tokens_type IS NULL OR tokens_type = 'null')
              AND (cost_type IS NULL OR cost_type = 'null' OR (cost_type IN ('integer','real') AND cost = 0)) THEN 0
            ELSE -1
        END
    "#;
    let mut branches = Vec::new();
    if schema.reads_v2() {
        branches.push(format!(
            r#"
            SELECT {v2_id}, time_created,
                   json_type(data,'$.cost') AS cost_type,
                   json_extract(data,'$.cost') AS cost,
                   json_type(data,'$.tokens') AS tokens_type,
                   json_type(data,'$.tokens.total') AS total_type,
                   json_extract(data,'$.tokens.total') AS total,
                   json_type(data,'$.tokens.input') AS input_type,
                   json_extract(data,'$.tokens.input') AS input_tokens,
                   json_type(data,'$.tokens.output') AS output_type,
                   json_extract(data,'$.tokens.output') AS output_tokens,
                   json_type(data,'$.tokens.reasoning') AS reasoning_type,
                   json_extract(data,'$.tokens.reasoning') AS reasoning_tokens,
                   json_type(data,'$.tokens.cache') AS cache_type,
                   json_type(data,'$.tokens.cache.read') AS cache_read_type,
                   json_extract(data,'$.tokens.cache.read') AS cache_read_tokens,
                   json_type(data,'$.tokens.cache.write') AS cache_write_type,
                   json_extract(data,'$.tokens.cache.write') AS cache_write_tokens,
                   COALESCE(json_extract(data,'$.model.id'), json_extract(data,'$.modelID')) AS model_id,
                   COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) AS provider_id,
                   1 AS tokens_absent_is_zero
            FROM session_message
            WHERE type = 'assistant' AND time_created >= {cutoff_ms} AND json_valid(data)
              AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) IN {providers}
            "#
        ));
    }
    if schema.reads_legacy() {
        let dedupe = if schema == Schema::Mixed {
            "AND NOT EXISTS (SELECT 1 FROM session_message AS migrated WHERE migrated.id = message.id)"
        } else {
            ""
        };
        branches.push(format!(
            r#"
            SELECT {legacy_id}, time_created,
                   json_type(data,'$.cost') AS cost_type,
                   json_extract(data,'$.cost') AS cost,
                   json_type(data,'$.tokens') AS tokens_type,
                   json_type(data,'$.tokens.total') AS total_type,
                   json_extract(data,'$.tokens.total') AS total,
                   json_type(data,'$.tokens.input') AS input_type,
                   json_extract(data,'$.tokens.input') AS input_tokens,
                   json_type(data,'$.tokens.output') AS output_type,
                   json_extract(data,'$.tokens.output') AS output_tokens,
                   json_type(data,'$.tokens.reasoning') AS reasoning_type,
                   json_extract(data,'$.tokens.reasoning') AS reasoning_tokens,
                   json_type(data,'$.tokens.cache') AS cache_type,
                   json_type(data,'$.tokens.cache.read') AS cache_read_type,
                   json_extract(data,'$.tokens.cache.read') AS cache_read_tokens,
                   json_type(data,'$.tokens.cache.write') AS cache_write_type,
                   json_extract(data,'$.tokens.cache.write') AS cache_write_tokens,
                   COALESCE(json_extract(data,'$.modelID'), json_extract(data,'$.model.id')) AS model_id,
                   COALESCE(json_extract(data,'$.providerID'), json_extract(data,'$.model.providerID')) AS provider_id,
                   0 AS tokens_absent_is_zero
            FROM message
            WHERE json_extract(data,'$.role') = 'assistant' AND time_created >= {cutoff_ms} AND json_valid(data)
              AND COALESCE(json_extract(data,'$.providerID'), json_extract(data,'$.model.providerID')) IN {providers}
              {dedupe}
            "#
        ));
    }
    format!(
        "WITH source AS ({} ) SELECT time_created, \
         CASE WHEN tokens_absent_is_zero = 1 AND (tokens_type IS NULL OR tokens_type = 'null') \
                   AND (cost_type IS NULL OR cost_type = 'null') THEN 0 \
              WHEN cost_type IS NULL OR cost_type = 'null' THEN NULL \
              WHEN cost_type IN ('integer','real') AND cost >= 0 THEN cost ELSE -1 END, \
         {token_total}, model_id, provider_id, id FROM source;",
        branches.join(" UNION ALL ")
    )
}

fn fold_claude(
    state: &mut FoldState,
    sources: &FoldSources,
    now: f64,
    cancel: &CancelToken,
) -> Result<(), ScanError> {
    if sources.claude_roots.is_empty() {
        return Ok(());
    }
    // Account-scoped Claude cards carry their ownership filters into OpenCode's supplementary fold.
    // Without them a multi-account installation would fold one card's hosted Claude sessions into
    // every enabled card's OpenCode source set. The legacy unconfigured path keeps the default scan.
    let configs = if sources.claude_account_configs.is_empty() {
        vec![crate::providers::claude::ClaudeProviderConfig::from_value(
            None,
        )]
    } else {
        sources.claude_account_configs.clone()
    };
    let days = UsageHistoryWindow::lifetime_days(now, crate::accounting::DayZone::Local);
    for provider_config in configs {
        let mut log_config = crate::providers::claude::ClaudeLogConfig::live();
        log_config.account_uuid = provider_config.account_uuid.clone();
        log_config.organization_uuid = provider_config.organization_uuid.clone();
        log_config.allows_unattributed_sessions = provider_config.allows_unattributed_sessions;
        log_config.cache_identity_override = provider_config.card_id.clone();
        let scanner = crate::providers::claude::ClaudeLogScanner::new(log_config);
        let Some(entries) =
            scanner.gateway_entries(days, now, Some(sources.claude_roots.clone()), cancel)
        else {
            return Err(ScanError::Incomplete("Claude sessions".into()));
        };
        for entry in entries {
            let Some(raw_model) = entry.model.as_deref() else {
                continue;
            };
            // Strip the gateway prefix like the Codex/router folds: the calibrated-rate
            // lookup and model attribution key on the bare model native rows record.
            let (model, burns_go) = gateway_model(raw_model.trim());
            if model.is_empty() {
                continue;
            }
            let provider = if burns_go {
                GO_PROVIDER_ID
            } else {
                HOSTED_PROVIDER_IDS[1]
            };
            state.add_gateway(
                entry.timestamp,
                &model,
                provider,
                entry.tokens.clone(),
                entry.cost_usd,
                false,
                false,
                false,
                false,
                None,
            );
        }
    }
    Ok(())
}

fn canonical_path(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn canonical_key(path: &Path) -> String {
    canonical_path(path).to_string_lossy().into_owned()
}

fn unique_homes(homes: &[PathBuf]) -> Vec<PathBuf> {
    let mut seen = HashSet::new();
    homes
        .iter()
        .filter_map(|home| {
            let canonical = canonical_path(home);
            seen.insert(canonical_key(&canonical)).then_some(canonical)
        })
        .collect()
}

fn event_key(event: &crate::providers::codex::event::Event) -> String {
    format!(
        "{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}",
        event.timestamp.to_bits(),
        event.model,
        event.pricing_model.as_deref().unwrap_or(""),
        event.input,
        event.cached,
        event.output,
        event.reasoning,
        event.total,
        event.has_complete_cost_breakdown,
        event.is_fast,
        event.service_tier.as_deref().unwrap_or("")
    )
}

fn home_identity(home: &Path, sources: &FoldSources) -> Option<String> {
    sources
        .codex_home_identity_keys
        .get(&canonical_key(home))
        .cloned()
}

fn day_model_account_key(
    timestamp: f64,
    model: &str,
    identity: &str,
    pricing: &ModelPricing,
) -> String {
    format!(
        "{}\u{1f}{}\u{1f}{}",
        day_key(timestamp),
        crate::accounting::codex_cross_source_model_identity(model, pricing),
        identity.to_lowercase()
    )
}

fn fold_codex(
    state: &mut FoldState,
    sources: &FoldSources,
    now: f64,
    cancel: &CancelToken,
    router_coverage: &HashSet<String>,
) -> Result<HashSet<String>, ScanError> {
    let homes = unique_homes(&sources.codex_homes);
    if homes.is_empty() {
        return Ok(HashSet::new());
    }
    let default_home = canonical_path(&crate::paths::home().join(".codex"));
    let mut default_homes = Vec::new();
    let mut managed_homes = Vec::new();
    for home in homes {
        if canonical_key(&home) == canonical_key(&default_home) {
            default_homes.push(home);
        } else {
            managed_homes.push(home);
        }
    }
    let days = UsageHistoryWindow::lifetime_days(now, crate::accounting::DayZone::Local);
    let mut native_coverage = HashSet::new();
    let mut seen_events = HashSet::new();
    for (home, is_managed) in default_homes
        .iter()
        .map(|home| (home, false))
        .chain(managed_homes.iter().map(|home| (home, true)))
    {
        if cancel.is_cancelled() {
            return Err(ScanError::Cancelled);
        }
        let scanner = crate::providers::codex::CodexSessionScanner::new(
            crate::paths::home(),
            vec![home.clone()],
            if is_managed {
                default_homes.clone()
            } else {
                Vec::new()
            },
            None,
        );
        let Some(events) = scanner.hosted_gateway_events(days, now, cancel) else {
            return Err(ScanError::Incomplete("Codex sessions".into()));
        };
        let account_identity = home_identity(home, sources);
        for event in events {
            if !seen_events.insert(event_key(&event)) {
                continue;
            }
            let (model, burns_go) = gateway_model(event.model.trim());
            if model.is_empty() {
                continue;
            }
            if let Some(identity) = account_identity.as_deref() {
                let key = day_model_account_key(event.timestamp, &model, identity, &state.pricing);
                native_coverage.insert(key.clone());
                if router_coverage.contains(&key) {
                    continue;
                }
            }
            let tokens = TokenBreakdown {
                input: (event.input - event.cached).max(0),
                cache_write_5m: 0,
                cache_write_1h: 0,
                cache_read: event.cached.max(0),
                output: event.output,
                is_fast: event.is_fast,
            };
            let provider = if burns_go {
                GO_PROVIDER_ID
            } else {
                HOSTED_PROVIDER_IDS[1]
            };
            state.add_gateway(
                event.timestamp,
                &model,
                provider,
                tokens,
                None,
                false,
                false,
                false,
                !event.has_complete_cost_breakdown,
                None,
            );
        }
    }
    Ok(native_coverage)
}

fn gateway_model(raw_model: &str) -> (String, bool) {
    crate::providers::claude::CLAUDE_GATEWAY_PREFIXES
        .iter()
        .find_map(|prefix| {
            raw_model.strip_prefix(prefix).map(|rest| {
                (
                    rest.trim().to_string(),
                    *prefix == crate::providers::claude::CLAUDE_GATEWAY_PREFIXES[0],
                )
            })
        })
        .unwrap_or_else(|| (raw_model.to_string(), false))
}

fn router_identity(
    event: &crate::providers::codex::router::RouterEvent,
    identifiers_to_identity_keys: &HashMap<String, String>,
) -> Option<String> {
    let identifiers = [
        event.account_id.as_deref(),
        event.account_fingerprint.as_deref(),
    ]
    .into_iter()
    .flatten()
    .map(|value| value.trim().to_lowercase())
    .filter(|value| !value.is_empty())
    .collect::<Vec<_>>();
    if identifiers.is_empty() {
        return None;
    }
    let mut resolved = Vec::with_capacity(identifiers.len());
    for identifier in &identifiers {
        resolved.push(identifiers_to_identity_keys.get(identifier)?);
    }
    let first = resolved.first()?;
    resolved
        .iter()
        .all(|value| *value == *first)
        .then(|| first.to_lowercase())
}

fn collect_router_events(
    sources: &FoldSources,
    now: f64,
    cancel: &CancelToken,
) -> Result<Vec<crate::providers::codex::router::RouterEvent>, ScanError> {
    if sources.router_ledger_paths.is_empty() {
        return Ok(Vec::new());
    }
    let scanner = crate::providers::codex::router::CodexRouterScanner::new(
        crate::paths::home(),
        sources.router_ledger_paths.clone(),
        Vec::new(),
    );
    let days = UsageHistoryWindow::lifetime_days(now, crate::accounting::DayZone::Local);
    let Some(events) = scanner.opencode_events(days, now, cancel) else {
        return Err(ScanError::Incomplete("Router ledger".into()));
    };
    Ok(events
        .into_iter()
        .filter(|event| {
            let Some(enabled) = &sources.enabled_codex_identity_keys else {
                return true;
            };
            router_identity(event, &sources.codex_account_identity_keys)
                .map(|identity| enabled.contains(&identity))
                .unwrap_or(true)
        })
        .collect())
}

fn complete_router_coverage(
    events: &[crate::providers::codex::router::RouterEvent],
    sources: &FoldSources,
    pricing: &ModelPricing,
) -> HashSet<String> {
    let mut completeness: HashMap<String, bool> = HashMap::new();
    for event in events {
        if event.opencode_measured_total().unwrap_or(0) <= 0
            && event.estimated_input.unwrap_or(0) <= 0
        {
            continue;
        }
        let Some(identity) = router_identity(event, &sources.router_account_identity_keys) else {
            continue;
        };
        let (model, _) = gateway_model(event.model.trim());
        if model.is_empty() {
            continue;
        }
        let key = day_model_account_key(event.timestamp, &model, &identity, pricing);
        let complete = event.complete_cost_breakdown();
        completeness
            .entry(key)
            .and_modify(|existing| *existing &= complete)
            .or_insert(complete);
    }
    completeness
        .into_iter()
        .filter_map(|(key, complete)| complete.then_some(key))
        .collect()
}

fn fold_router_events(
    state: &mut FoldState,
    sources: &FoldSources,
    events: Vec<crate::providers::codex::router::RouterEvent>,
    router_coverage: &HashSet<String>,
    native_coverage: &HashSet<String>,
) {
    for event in events {
        let Some(total) = event.opencode_measured_total().filter(|total| *total > 0) else {
            continue;
        };
        let (model, burns_go) = gateway_model(event.model.trim());
        if model.is_empty() {
            continue;
        }
        if let Some(identity) = router_identity(&event, &sources.router_account_identity_keys) {
            let key = day_model_account_key(event.timestamp, &model, &identity, &state.pricing);
            if !router_coverage.contains(&key) && native_coverage.contains(&key) {
                continue;
            }
        }
        let input = event.input.max(0);
        let cached = event.cached.clamp(0, input);
        let tokens = TokenBreakdown {
            input: input - cached,
            cache_write_5m: 0,
            cache_write_1h: 0,
            cache_read: cached,
            output: event.output.max(0),
            is_fast: false,
        };
        let provider = if burns_go || event.provider.eq_ignore_ascii_case(GO_PROVIDER_ID) {
            GO_PROVIDER_ID
        } else {
            HOSTED_PROVIDER_IDS[1]
        };
        state.add_gateway(
            event.timestamp,
            &model,
            provider,
            tokens,
            None,
            false,
            event.token_count_saturated,
            false,
            !event.complete_cost_breakdown(),
            Some(total),
        );
    }
}

fn fold_hermes(
    state: &mut FoldState,
    path: Option<&Path>,
    cancel: &CancelToken,
) -> Result<(), ScanError> {
    let Some(path) = path else { return Ok(()) };
    if !path.exists() {
        return Err(ScanError::Incomplete("Hermes database".into()));
    }
    crate::providers::hermes::gateway::visit_gateway_usage(
        path,
        state.since,
        state.max_timestamp,
        std::time::Duration::from_secs(30),
        || cancel.is_cancelled(),
        |row| {
            state.add_gateway(
                row.timestamp,
                &row.model,
                if row.go {
                    GO_PROVIDER_ID
                } else {
                    HOSTED_PROVIDER_IDS[1]
                },
                row.tokens,
                row.recorded_cost,
                true,
                false,
                row.in_progress,
                false,
                None,
            )
        },
    )
    .map_err(|error| match error {
        crate::providers::hermes::gateway::GatewayError::Cancelled => ScanError::Cancelled,
        crate::providers::hermes::gateway::GatewayError::Unreadable => {
            ScanError::Incomplete("Hermes query".into())
        }
    })
}

fn fold_muse(
    state: &mut FoldState,
    roots: &[PathBuf],
    now: f64,
    cancel: &CancelToken,
) -> Result<(), ScanError> {
    if roots.is_empty() {
        return Ok(());
    }
    let scanner = crate::providers::muse::MuseUsageScanner::new(roots.to_vec(), None);
    let days = UsageHistoryWindow::lifetime_days(now, crate::accounting::DayZone::Local);
    let Some(entries) = scanner.parsed_entries_if_complete(days, now, cancel) else {
        return Err(ScanError::Incomplete("Muse sessions".into()));
    };
    for entry in entries {
        let model = entry
            .model
            .as_deref()
            .unwrap_or("muse-spark-1.2-contributor");
        state.add_gateway(
            entry.timestamp,
            model,
            GO_PROVIDER_ID,
            entry.tokens.clone(),
            None,
            false,
            false,
            false,
            false,
            None,
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::codex::router::RouterEvent;

    fn router_event(
        account_id: Option<&str>,
        fingerprint: Option<&str>,
        total: Option<i64>,
        estimated_input: Option<i64>,
    ) -> RouterEvent {
        RouterEvent {
            timestamp: 1_780_000_000.0,
            model: Arc::from("anthropic/opencode_go/gpt-5.5"),
            provider: Arc::from("opencode-go"),
            status: 200,
            input: 100,
            cached: 20,
            output: 50,
            reasoning: 0,
            has_input_tokens: true,
            has_output_tokens: true,
            has_response_start: true,
            total,
            estimated_input,
            account_id: account_id.map(Arc::from),
            account_fingerprint: fingerprint.map(Arc::from),
            service_tier: None,
            effort: None,
            request_id: None,
            valid_status: true,
            valid_timestamp: true,
            valid_model: true,
            valid_numbers: true,
            valid_provider: true,
            valid_service_tier: true,
            token_count_saturated: false,
        }
    }

    fn fold_state(pricing: Arc<ModelPricing>) -> FoldState {
        FoldState {
            since: 0.0,
            max_timestamp: f64::MAX,
            pricing,
            rates: HashMap::new(),
            accumulator: DailyUsageAccumulator::new(),
            go_costs: Vec::new(),
            estimated: false,
            partial_days: BTreeSet::new(),
        }
    }

    #[test]
    fn router_identity_requires_every_identifier_to_resolve_to_one_account() {
        let event = router_event(Some("acct-a"), Some("fp-a"), Some(150), None);
        let aliases = HashMap::from([
            ("acct-a".to_string(), "acct-a".to_string()),
            ("fp-a".to_string(), "acct-a".to_string()),
        ]);
        assert_eq!(router_identity(&event, &aliases).as_deref(), Some("acct-a"));

        let conflicting = HashMap::from([
            ("acct-a".to_string(), "acct-a".to_string()),
            ("fp-a".to_string(), "acct-b".to_string()),
        ]);
        assert_eq!(router_identity(&event, &conflicting), None);
        assert_eq!(router_identity(&event, &HashMap::new()), None);
    }

    #[test]
    fn incomplete_router_rows_do_not_suppress_measured_native_rows() {
        let pricing = Arc::new(ModelPricing::default());
        let mut sources = FoldSources::default();
        sources.router_account_identity_keys = HashMap::from([
            ("acct-a".to_string(), "acct-a".to_string()),
            ("fp-a".to_string(), "acct-a".to_string()),
        ]);
        let complete = router_event(Some("acct-a"), Some("fp-a"), Some(150), None);
        let coverage = complete_router_coverage(&[complete.clone()], &sources, &pricing);
        let (model, _) = gateway_model(complete.model.trim());
        let key = day_model_account_key(complete.timestamp, &model, "acct-a", &pricing);
        assert!(coverage.contains(&key));

        // A mismatched/estimated router breakdown cannot own the pair. When native measured rows are
        // available for the same day/model/account, the incomplete router row is fallback evidence
        // and is skipped instead of double-counted.
        let incomplete = router_event(Some("acct-a"), Some("fp-a"), Some(151), Some(1));
        let incomplete_coverage =
            complete_router_coverage(&[incomplete.clone()], &sources, &pricing);
        assert!(!incomplete_coverage.contains(&key));
        let native_coverage = HashSet::from([key]);
        let mut state = fold_state(pricing);
        fold_router_events(
            &mut state,
            &sources,
            vec![incomplete],
            &incomplete_coverage,
            &native_coverage,
        );
        assert!(state.accumulator.build().series.daily.is_empty());
    }

    #[test]
    fn incomplete_router_rows_remain_fallback_when_native_rows_are_missing() {
        let pricing = Arc::new(ModelPricing::default());
        let mut sources = FoldSources::default();
        sources.router_account_identity_keys = HashMap::from([
            ("acct-a".to_string(), "acct-a".to_string()),
            ("fp-a".to_string(), "acct-a".to_string()),
        ]);
        let incomplete = router_event(Some("acct-a"), Some("fp-a"), Some(151), Some(1));
        let coverage = complete_router_coverage(&[incomplete.clone()], &sources, &pricing);
        assert!(coverage.is_empty());

        let mut state = fold_state(pricing);
        fold_router_events(
            &mut state,
            &sources,
            vec![incomplete],
            &coverage,
            &HashSet::new(),
        );
        let daily = state.accumulator.build().series.daily;
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0].total_tokens, 151);
        assert_eq!(daily[0].cost_usd, None);
        assert!(!daily[0].cost_is_complete);
    }

    #[test]
    fn router_keeps_reasoning_only_lower_bound_without_pricing_estimated_input() {
        let sources = FoldSources::default();
        let mut event = router_event(None, None, Some(0), Some(1_000));
        event.input = 0;
        event.cached = 0;
        event.output = 0;
        event.reasoning = 17;
        let mut state = fold_state(Arc::new(ModelPricing::default()));
        fold_router_events(
            &mut state,
            &sources,
            vec![event],
            &HashSet::new(),
            &HashSet::new(),
        );
        let daily = state.accumulator.build().series.daily;
        assert_eq!(daily[0].total_tokens, 17);
        assert_eq!(daily[0].cost_usd, None);
        assert!(!daily[0].cost_is_complete);
    }

    #[test]
    fn explicit_opencode_go_route_contributes_to_go_windows_with_bare_model() {
        let sources = FoldSources::default();
        let mut event = router_event(None, None, Some(150), None);
        event.model = Arc::from("fixture-model");
        let mut state = fold_state(Arc::new(ModelPricing::default()));
        state
            .rates
            .insert(("fixture-model".into(), GO_PROVIDER_ID.into()), 0.01);
        let mut zen = event.clone();
        zen.provider = Arc::from("opencode-zen");
        let mut unrelated = event.clone();
        unrelated.provider = Arc::from("opencode-google");
        fold_router_events(
            &mut state,
            &sources,
            vec![event, zen, unrelated],
            &HashSet::new(),
            &HashSet::new(),
        );
        assert_eq!(state.go_costs.len(), 1);
        assert_eq!(state.go_costs[0].1, 1.5);
    }

    #[test]
    fn unresolved_router_rows_remain_additive_instead_of_suppressing_native_rows() {
        let pricing = Arc::new(ModelPricing::default());
        let sources = FoldSources::default();
        let unresolved = router_event(Some("unknown-account"), None, Some(150), None);
        let coverage = complete_router_coverage(&[unresolved.clone()], &sources, &pricing);
        assert!(coverage.is_empty());

        // Even if a native row happens to cover the same day/model pair for a known account, an
        // unresolved router row is not positive evidence about that account and must stay additive.
        let (model, _) = gateway_model(unresolved.model.trim());
        let native_coverage = HashSet::from([day_model_account_key(
            unresolved.timestamp,
            &model,
            "acct-a",
            &pricing,
        )]);
        let mut state = fold_state(pricing);
        fold_router_events(
            &mut state,
            &sources,
            vec![unresolved],
            &coverage,
            &native_coverage,
        );
        let daily = state.accumulator.build().series.daily;
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0].total_tokens, 150);
    }

    #[test]
    fn parses_rows_and_rejects_malformed_accounting() {
        let text = r#"[[1780000000000,1.5,500,"gpt-5.5","opencode"],[1780000001000,null,0,"x","opencode-go"]]"#;
        let rows = parse_rows(text).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].tokens, 500);
        assert_eq!(rows[0].cost, Some(1.5));

        assert!(parse_rows(r#"[[1,1.5,-1,"x","opencode"]]"#).is_err());
    }

    #[test]
    fn repeated_rows_share_cached_names_and_dates() {
        let rows = parse_rows(
            r#"[[1780000000000,1.5,500,"gpt-5.5","opencode"],[1780000001000,2.5,750,"gpt-5.5","opencode"],[1780172800000,3,900,"gpt-5.5","opencode-go"]]"#,
        )
        .unwrap();

        assert!(Arc::ptr_eq(&rows[0].day, &rows[1].day));
        assert!(Arc::ptr_eq(&rows[0].model, &rows[1].model));
        assert!(Arc::ptr_eq(&rows[0].provider, &rows[1].provider));
        assert_ne!(rows[0].day, rows[2].day);
        assert_ne!(rows[0].provider, rows[2].provider);
    }

    #[test]
    fn claude_gateway_fold_prices_and_attributes_by_bare_model() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("claude");
        let projects = root.join("projects");
        std::fs::create_dir_all(&projects).unwrap();
        let line =
            |id: &str, stamp: &str, model: &str, input: i64, output: i64, cache_read: i64| {
                serde_json::json!({
                    "type": "assistant",
                    "timestamp": stamp,
                    "message": {
                        "id": id,
                        "model": model,
                        "usage": {
                            "input_tokens": input,
                            "output_tokens": output,
                            "cache_read_input_tokens": cache_read
                        }
                    }
                })
                .to_string()
            };
        // Go + Zen gateway turns, plus an empty-bare-model turn that must be skipped.
        let fixture = [
            line(
                "go-1",
                "2026-12-09T21:00:00Z",
                "anthropic/opencode_go/deepseek-v4-flash",
                1_000,
                200,
                8_000,
            ),
            line(
                "zen-1",
                "2026-12-09T20:00:00Z",
                "anthropic/opencode/gpt-5.5",
                300,
                100,
                0,
            ),
            line(
                "empty-1",
                "2026-12-09T19:00:00Z",
                "anthropic/opencode_go/",
                999,
                999,
                0,
            ),
        ]
        .join("\n");
        std::fs::write(projects.join("log.jsonl"), format!("{fixture}\n")).unwrap();

        let mut sources = FoldSources::default();
        sources.claude_roots = vec![root];
        let mut state = fold_state(Arc::new(ModelPricing::default()));
        // Calibrated rates keyed by bare model, as the native database rows record them.
        state
            .rates
            .insert(("deepseek-v4-flash".into(), GO_PROVIDER_ID.into()), 0.001);
        state
            .rates
            .insert(("gpt-5.5".into(), HOSTED_PROVIDER_IDS[1].into()), 0.01);
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-09T22:00:00Z")
            .unwrap()
            .timestamp() as f64;
        fold_claude(&mut state, &sources, now, &CancelToken::new()).unwrap();

        let scan = state.accumulator.build();
        let total_tokens: i64 = scan.series.daily.iter().map(|day| day.total_tokens).sum();
        let total_cost: f64 = scan
            .series
            .daily
            .iter()
            .map(|day| day.cost_usd.unwrap_or(0.0))
            .sum();
        assert_eq!(
            total_tokens,
            9_200 + 400,
            "empty bare model contributes nothing"
        );
        assert!(
            (total_cost - (0.001 * 9_200.0 + 0.01 * 400.0)).abs() < 1e-6,
            "gateway turns priced at the calibrated bare-model rates, got {total_cost}"
        );
        let attributed: Vec<&str> = scan
            .model_usage
            .as_ref()
            .expect("model attribution")
            .daily
            .iter()
            .flat_map(|day| day.models.iter().map(|model| model.model.as_str()))
            .collect();
        assert!(attributed.contains(&"deepseek-v4-flash"), "{attributed:?}");
        assert!(attributed.contains(&"gpt-5.5"), "{attributed:?}");
        assert!(
            !attributed
                .iter()
                .any(|model| model.starts_with("anthropic/")),
            "no gateway slug leaks into model attribution: {attributed:?}"
        );
        assert_eq!(state.go_costs.len(), 1, "only the Go turn burns Go quota");
        assert!((state.go_costs[0].1 - 9.2).abs() < 1e-6);
    }

    #[test]
    fn future_native_row_fails_closed_until_time_reaches_it_without_requerying() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("opencode.db");
        let now_ms: i64 = 1_780_000_000_000;
        let future_ms = now_ms + 3_600_000;
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch(
            "CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
        )
        .unwrap();
        let insert = |id: &str, ms: i64, data: &str| {
            conn.execute(
                "INSERT INTO session_message (id, type, time_created, data) VALUES (?1, 'assistant', ?2, ?3)",
                rusqlite::params![id, ms, data],
            )
            .unwrap();
        };
        let usage = |cost: f64, tokens: i64| {
            format!(
                r#"{{"role":"assistant","cost":{cost},"tokens":{{"total":{tokens}}},"model":{{"id":"glm-5.2","providerID":"opencode-go"}}}}"#
            )
        };
        insert("valid", now_ms, &usage(2.0, 1_000));
        insert("future", future_ms, &usage(1.0, 500));
        // Zero-token/zero-cost bookkeeping rows are dropped before the bound check (Swift
        // oracle), so this far-future row must not block the fold on its own.
        insert(
            "bookkeeping",
            now_ms + 7_200_000,
            r#"{"role":"assistant","cost":0,"tokens":{"input":0,"output":0,"total":0},"model":{"id":"glm-5.2","providerID":"opencode-go"}}"#,
        );
        drop(conn);

        let since = now_ms as f64 / 1_000.0 - 86_400.0;
        let bound_now = (now_ms + 300_000) as f64;
        let fold = |maximum_timestamp_ms: f64| {
            fold_native(
                std::slice::from_ref(&path),
                since,
                since,
                maximum_timestamp_ms,
                &[],
                &CancelToken::new(),
            )
        };

        // The future usage row rejects the whole native read (last-good semantics),
        // while its rows are retained unfiltered in the in-memory cache.
        assert!(
            matches!(fold(bound_now), Err(ScanError::DatabaseUnreadable)),
            "future row must fail the native read closed"
        );

        // The rejected fold retains its rows unfiltered in the in-memory cache (the
        // revision includes ctime, so no file sabotage can prove reuse — assert the
        // cache contents directly). The fold below then serves from that cache entry:
        // signature + cutoff match short-circuits before any SQL runs.
        {
            let cache = database_cache()
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let cached = cache
                .get(&path)
                .expect("rows retained unfiltered despite the rejected fold");
            assert_eq!(
                cached.rows.len(),
                2,
                "valid + future usage rows; the bookkeeping row dropped at parse"
            );
            assert!(cached.rows.iter().any(|row| row.ms == future_ms as f64));
        }
        let (native_fold, _) =
            fold(future_ms as f64).expect("cached future row becomes valid as time advances");
        let total_tokens: i64 = native_fold
            .accumulator
            .build()
            .series
            .daily
            .iter()
            .map(|day| day.total_tokens)
            .sum();
        assert_eq!(total_tokens, 1_500);
        assert_eq!(native_fold.go_costs.len(), 2);
        assert_eq!(native_fold.maximum_timestamp_ms, future_ms as f64);

        // A clock step back makes the same cached row future again: fail closed.
        assert!(
            matches!(fold(bound_now), Err(ScanError::DatabaseUnreadable)),
            "clock step back must reject the now-future cached row"
        );
    }

    fn sorted_debug(rows: &[Row]) -> Vec<String> {
        let mut debug: Vec<String> = rows.iter().map(|row| format!("{row:?}")).collect();
        debug.sort();
        debug
    }

    fn legacy_rows_and_anchor(
        path: &Path,
        schema: Schema,
        since: f64,
    ) -> Result<(Vec<Row>, Option<f64>), String> {
        Ok((
            query_rows(path, schema, since, &[])?,
            query_anchor(path, schema)?,
        ))
    }

    fn native_rows_and_anchor(
        path: &Path,
        schema: Schema,
        since: f64,
    ) -> Result<(Vec<Row>, Option<f64>), String> {
        let (rows, anchor) = query_native(path, schema, since, &[])?;
        Ok((rows, anchor?))
    }

    fn assert_parity(path: &Path, schema: Schema, since: f64) {
        let (raw_rows, raw_anchor) = query_rows_raw(path, schema, since, &[])
            .unwrap_or_else(|error| panic!("raw path should not trip here: {error}"));
        let (legacy_rows, legacy_anchor) = legacy_rows_and_anchor(path, schema, since).unwrap();
        assert_eq!(sorted_debug(&raw_rows), sorted_debug(&legacy_rows));
        assert_eq!(raw_anchor, legacy_anchor);
        let (native_rows, native_anchor) = native_rows_and_anchor(path, schema, since).unwrap();
        assert_eq!(sorted_debug(&native_rows), sorted_debug(&legacy_rows));
        assert_eq!(native_anchor, legacy_anchor);
    }

    fn v2_fixture_db(dir: &Path, name: &str, rows: &[(&str, i64, &str)]) -> PathBuf {
        let path = dir.join(name);
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch(
            "CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
        )
        .unwrap();
        for (id, ms, data) in rows {
            conn.execute(
                "INSERT INTO session_message VALUES (?1, 'assistant', ?2, ?3)",
                rusqlite::params![id, ms, data],
            )
            .unwrap();
        }
        drop(conn);
        path
    }

    #[test]
    fn raw_decode_matches_legacy_query_on_a_mixed_schema_fixture() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("opencode.db");
        let now_ms: i64 = 1_780_000_000_000;
        let since = now_ms as f64 / 1_000.0 - 172_800.0;
        let anchor_ms = now_ms - 10 * 86_400_000;
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch(
            "CREATE TABLE message (id TEXT PRIMARY KEY, time_created INTEGER, data TEXT);
             CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
        )
        .unwrap();
        let v2 = |id: &str, ms: i64, data: &str| {
            conn.execute(
                "INSERT INTO session_message VALUES (?1, 'assistant', ?2, ?3)",
                rusqlite::params![id, ms, data],
            )
            .unwrap();
        };
        let v1 = |id: &str, ms: i64, data: &str| {
            conn.execute(
                "INSERT INTO message VALUES (?1, ?2, ?3)",
                rusqlite::params![id, ms, data],
            )
            .unwrap();
        };
        v2(
            "total",
            now_ms,
            r#"{"cost":1.5,"tokens":{"total":500},"model":{"id":"gpt-5.5","providerID":"opencode-go"}}"#,
        );
        v2(
            "components",
            now_ms + 1,
            r#"{"cost":0.25,"tokens":{"total":0,"input":100,"output":50,"reasoning":10,"cache":{"read":20,"write":5}},"model":{"id":"m2","providerID":"opencode"}}"#,
        );
        v2(
            "string-cost",
            now_ms + 2,
            r#"{"cost":"free","tokens":{"total":70},"model":{"id":"m3","providerID":"opencode-go"}}"#,
        );
        v2(
            "negative-cost",
            now_ms + 3,
            r#"{"cost":-2,"tokens":{"total":30},"model":{"id":"m4","providerID":"opencode"}}"#,
        );
        v2(
            "modelid-fallback",
            now_ms + 4,
            r#"{"cost":1,"tokens":{"total":10},"modelID":"legacy-model","providerID":"opencode-go"}"#,
        );
        v2(
            "model-null-id",
            now_ms + 5,
            r#"{"cost":1,"tokens":{"total":11},"model":{"id":null,"providerID":"opencode"},"modelID":"fallback-model"}"#,
        );
        v2(
            "unattributed",
            now_ms + 6,
            r#"{"tokens":{"total":13},"providerID":"opencode-go"}"#,
        );
        v2(
            "zero-absent",
            now_ms + 7,
            r#"{"model":{"id":"m","providerID":"opencode-go"}}"#,
        );
        v2(
            "zero-cost0",
            now_ms + 8,
            r#"{"cost":0,"model":{"id":"m","providerID":"opencode-go"}}"#,
        );
        v2(
            "other-provider",
            now_ms + 9,
            r#"{"cost":1,"tokens":{"total":999},"model":{"id":"m","providerID":"anthropic"}}"#,
        );
        conn.execute(
            "INSERT INTO session_message VALUES ('user-type', 'user', ?1, ?2)",
            rusqlite::params![
                now_ms + 10,
                r#"{"cost":1,"tokens":{"total":888},"model":{"id":"m","providerID":"opencode-go"}}"#
            ],
        )
        .unwrap();
        v2(
            "anchor-go",
            anchor_ms,
            r#"{"cost":3,"tokens":{"total":40},"model":{"id":"m","providerID":"opencode-go"}}"#,
        );
        v2(
            "anchor-string-cost",
            anchor_ms - 1_000,
            r#"{"cost":"x","tokens":{"total":40},"model":{"id":"m","providerID":"opencode-go"}}"#,
        );
        v2(
            "anchor-zen",
            anchor_ms - 2_000,
            r#"{"cost":1,"tokens":{"total":40},"model":{"id":"m","providerID":"opencode"}}"#,
        );
        v1(
            "v1-row",
            now_ms + 11,
            r#"{"role":"assistant","cost":2,"tokens":{"total":200},"modelID":"v1-model","providerID":"opencode-go"}"#,
        );
        // Same id as the v2 "total" row: migrated away, so the legacy copy never counts.
        v1(
            "total",
            now_ms + 12,
            r#"{"role":"assistant","cost":9,"tokens":{"total":555},"modelID":"dup","providerID":"opencode-go"}"#,
        );
        v1(
            "v1-anchor",
            anchor_ms - 5_000,
            r#"{"role":"assistant","cost":1,"tokens":{"total":1},"modelID":"m","providerID":"opencode-go"}"#,
        );
        v1(
            "v1-other",
            now_ms + 13,
            r#"{"role":"assistant","cost":1,"tokens":{"total":777},"modelID":"m","providerID":"anthropic"}"#,
        );
        v1(
            "v1-user",
            now_ms + 14,
            r#"{"role":"user","cost":1,"tokens":{"total":666},"modelID":"m","providerID":"opencode-go"}"#,
        );
        drop(conn);

        let schema = detect_schema(&path).unwrap();
        assert_eq!(schema, Schema::Mixed);
        assert_parity(&path, schema, since);

        let (rows, anchor) = native_rows_and_anchor(&path, schema, since).unwrap();
        assert_eq!(
            rows.len(),
            8,
            "seven hosted rows plus unattributed: {rows:?}"
        );
        assert_eq!(
            rows.iter().map(|row| row.tokens).sum::<i64>(),
            500 + 185 + 70 + 30 + 10 + 11 + 13 + 200
        );
        assert_eq!(
            rows.iter().filter(|row| row.cost.is_none()).count(),
            3,
            "string, negative, and absent costs count tokens at unknown cost"
        );
        assert_eq!(anchor, Some((anchor_ms - 5_000) as f64));

        let (fold, _) = fold_native(
            std::slice::from_ref(&path),
            since,
            since,
            now_ms as f64 + 300_000.0,
            &[],
            &CancelToken::new(),
        )
        .unwrap();
        assert_eq!(fold.anchor_ms, Some((anchor_ms - 5_000) as f64));
        assert_eq!(
            fold.accumulator
                .build()
                .series
                .daily
                .iter()
                .map(|day| day.total_tokens)
                .sum::<i64>(),
            1_019
        );
    }

    #[test]
    fn raw_decode_fallback_preserves_legacy_malformed_and_escape_behavior() {
        let dir = tempfile::tempdir().unwrap();
        let now_ms: i64 = 1_780_000_000_000;
        let since = now_ms as f64 / 1_000.0 - 86_400.0;
        let valid =
            r#"{"cost":1,"tokens":{"total":100},"model":{"id":"m","providerID":"opencode-go"}}"#;

        // Fractional token total: raw trips, legacy query rejects the whole read.
        let path = v2_fixture_db(
            dir.path(),
            "fractional.db",
            &[
                ("valid", now_ms, valid),
                (
                    "bad",
                    now_ms + 1,
                    r#"{"cost":1,"tokens":{"total":1.5},"model":{"id":"m","providerID":"opencode-go"}}"#,
                ),
            ],
        );
        assert!(query_rows_raw(&path, Schema::V2, since, &[]).is_err());
        assert!(matches!(
            fold_native(
                std::slice::from_ref(&path),
                since,
                since,
                now_ms as f64 + 300_000.0,
                &[],
                &CancelToken::new(),
            ),
            Err(ScanError::DatabaseUnreadable)
        ));

        // Numeric model id with real usage: legacy rejects; with zero usage it is dropped
        // before the model check, so the fallback succeeds with only the valid row.
        let bad_model =
            r#"{"cost":1,"tokens":{"total":10},"model":{"id":42,"providerID":"opencode-go"}}"#;
        let path = v2_fixture_db(dir.path(), "bad-model.db", &[("bad", now_ms, bad_model)]);
        assert!(native_rows_and_anchor(&path, Schema::V2, since).is_err());
        let zero_bad_model = r#"{"cost":0,"tokens":{"total":0,"input":0,"output":0},"model":{"id":42,"providerID":"opencode-go"}}"#;
        let path = v2_fixture_db(
            dir.path(),
            "zero-bad-model.db",
            &[
                ("valid", now_ms, valid),
                ("zero", now_ms + 1, zero_bad_model),
            ],
        );
        let (rows, _) = native_rows_and_anchor(&path, Schema::V2, since).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].tokens, 100);

        // Non-object tokens and negative totals are malformed for the legacy query too.
        for (name, data) in [
            (
                "tokens-string.db",
                r#"{"cost":1,"tokens":"lots","model":{"id":"m","providerID":"opencode-go"}}"#,
            ),
            (
                "negative-total.db",
                r#"{"cost":1,"tokens":{"total":-5},"model":{"id":"m","providerID":"opencode-go"}}"#,
            ),
        ] {
            let path = v2_fixture_db(dir.path(), name, &[("bad", now_ms, data)]);
            assert!(
                native_rows_and_anchor(&path, Schema::V2, since).is_err(),
                "{name} must stay malformed through the fallback"
            );
        }

        // Escaped provider text and duplicate JSON keys diverge between SQLite's JSON parser
        // and serde's typed decode; both must land on the legacy result exactly.
        for (name, data) in [
            (
                "escaped.db",
                // JSON escape for "g": SQLite decodes it, borrowed serde strings reject it.
                r#"{"cost":1,"tokens":{"total":100},"model":{"id":"m","providerID":"opencode-\u0067o"}}"#,
            ),
            (
                "duplicate-key.db",
                r#"{"cost":0,"cost":2,"tokens":{"total":100},"model":{"id":"m","providerID":"opencode-go"}}"#,
            ),
        ] {
            let path = v2_fixture_db(dir.path(), name, &[("row", now_ms, data)]);
            let (rows, _) = native_rows_and_anchor(&path, Schema::V2, since).unwrap();
            let (legacy, _) = legacy_rows_and_anchor(&path, Schema::V2, since).unwrap();
            assert_eq!(sorted_debug(&rows), sorted_debug(&legacy), "{name}");
            assert_eq!(rows[0].tokens, 100, "{name}");
        }

        // Malformed JSON payloads are filtered by the legacy `json_valid`; the fused
        // prefilter has no `json_valid`, so the provider extract errors and the whole read
        // falls back — same rows out.
        let path = v2_fixture_db(
            dir.path(),
            "broken-json.db",
            &[
                ("valid", now_ms, valid),
                ("broken", now_ms + 1, "{not json"),
            ],
        );
        let (rows, _) = native_rows_and_anchor(&path, Schema::V2, since).unwrap();
        let (legacy, _) = legacy_rows_and_anchor(&path, Schema::V2, since).unwrap();
        assert_eq!(sorted_debug(&rows), sorted_debug(&legacy));
        assert_eq!(rows.len(), 1);
    }

    #[test]
    fn duplicate_row_id_and_missing_id_column_trip_to_the_legacy_query() {
        let dir = tempfile::tempdir().unwrap();
        let now_ms: i64 = 1_780_000_000_000;
        let since = now_ms as f64 / 1_000.0 - 86_400.0;
        let usage = |tokens: i64| {
            format!(
                r#"{{"cost":1,"tokens":{{"total":{tokens}}},"model":{{"id":"m","providerID":"opencode-go"}}}}"#
            )
        };

        // No unique id: duplicate keys trip the guard and the legacy query counts both rows.
        let path = dir.path().join("dup.db");
        {
            let conn = rusqlite::Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE session_message (id TEXT, type TEXT, time_created INTEGER, data TEXT);",
            )
            .unwrap();
            for tokens in [10, 20] {
                conn.execute(
                    "INSERT INTO session_message VALUES ('same', 'assistant', ?1, ?2)",
                    rusqlite::params![now_ms, usage(tokens)],
                )
                .unwrap();
            }
        }
        assert!(query_rows_raw(&path, Schema::V2, since, &[]).is_err());
        let (rows, _) = native_rows_and_anchor(&path, Schema::V2, since).unwrap();
        assert_eq!(rows.iter().map(|row| row.tokens).sum::<i64>(), 30);

        // No id column at all: the fused statement cannot run, the legacy one never needed it.
        let path = dir.path().join("noid.db");
        {
            let conn = rusqlite::Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE session_message (type TEXT, time_created INTEGER, data TEXT);",
            )
            .unwrap();
            conn.execute(
                "INSERT INTO session_message VALUES ('assistant', ?1, ?2)",
                rusqlite::params![now_ms, usage(10)],
            )
            .unwrap();
        }
        assert!(query_rows_raw(&path, Schema::V2, since, &[]).is_err());
        let (rows, _) = native_rows_and_anchor(&path, Schema::V2, since).unwrap();
        assert_eq!(rows.len(), 1);

        // Text timestamps are invalid rows for the legacy parse and must stay errors.
        let path = dir.path().join("text-ts.db");
        {
            let conn = rusqlite::Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created, data TEXT);",
            )
            .unwrap();
            conn.execute(
                "INSERT INTO session_message VALUES ('row', 'assistant', ?1, ?2)",
                rusqlite::params!["1780000000000", usage(10)],
            )
            .unwrap();
        }
        assert!(native_rows_and_anchor(&path, Schema::V2, since).is_err());
    }

    #[test]
    fn fused_anchor_is_none_without_a_numeric_go_cost_row() {
        let dir = tempfile::tempdir().unwrap();
        let now_ms: i64 = 1_780_000_000_000;
        let since = now_ms as f64 / 1_000.0 - 86_400.0;
        let path = v2_fixture_db(
            dir.path(),
            "no-anchor.db",
            &[
                (
                    "zen",
                    now_ms,
                    r#"{"cost":1,"tokens":{"total":10},"model":{"id":"m","providerID":"opencode"}}"#,
                ),
                (
                    "go-string-cost",
                    now_ms + 1,
                    r#"{"cost":"x","tokens":{"total":10},"model":{"id":"m","providerID":"opencode-go"}}"#,
                ),
            ],
        );
        assert_parity(&path, Schema::V2, since);
        let (_, anchor) = native_rows_and_anchor(&path, Schema::V2, since).unwrap();
        assert_eq!(anchor, None);
    }

    #[test]
    fn tile_since_covers_the_oldest_of_the_thirty_tile_days() {
        // 2026-06-15T12:00:00Z in whatever zone the test host uses; the window start must land
        // on the local day 29 days before local today (30 calendar days including today).
        let now = 1_781_524_800.0;
        let today = crate::accounting::DayZone::Local
            .local_date(now)
            .expect("local date");
        let oldest = today - chrono::Duration::days(UsageHistoryWindow::PREVIOUS_DAYS as i64);
        assert_eq!(
            crate::accounting::DayZone::Local.local_date(tile_since_date(now)),
            Some(oldest)
        );
    }

    #[test]
    fn extra_providers_count_in_spend_without_touching_go_caps_or_unrelated_providers() {
        let dir = tempfile::tempdir().unwrap();
        let now_ms: i64 = 1_780_000_000_000;
        let since = now_ms as f64 / 1_000.0 - 86_400.0;
        let path = v2_fixture_db(
            dir.path(),
            "subq.db",
            &[
                (
                    "subq_paid",
                    now_ms,
                    r#"{"cost":1.25,"tokens":{"input":1000,"output":250,"reasoning":50,"cache":{"read":400,"write":0}},"model":{"id":"subq-savant-1.4","providerID":"subq"}}"#,
                ),
                (
                    "zen_free",
                    now_ms + 1,
                    r#"{"cost":0,"tokens":{"input":500,"output":100},"model":{"id":"subq-savant-1.4-free","providerID":"opencode"}}"#,
                ),
                (
                    "anthropic_byo",
                    now_ms + 2,
                    r#"{"cost":9.0,"tokens":{"total":999},"model":{"id":"claude-opus-4-7","providerID":"anthropic"}}"#,
                ),
            ],
        );

        let (default_fold, _) = fold_native(
            std::slice::from_ref(&path),
            since,
            since,
            now_ms as f64 + 300_000.0,
            &[],
            &CancelToken::new(),
        )
        .unwrap();
        assert_eq!(
            default_fold
                .accumulator
                .build()
                .series
                .daily
                .iter()
                .map(|day| day.total_tokens)
                .sum::<i64>(),
            600
        );
        assert!(default_fold.go_costs.is_empty());

        let extra = vec!["subq".to_string()];
        let (raw_rows, raw_anchor) = query_rows_raw(&path, Schema::V2, since, &extra).unwrap();
        let legacy_rows = query_rows(&path, Schema::V2, since, &extra).unwrap();
        assert_eq!(sorted_debug(&raw_rows), sorted_debug(&legacy_rows));
        assert_eq!(raw_anchor, None);

        let (extra_fold, _) = fold_native(
            std::slice::from_ref(&path),
            since,
            since,
            now_ms as f64 + 300_000.0,
            &extra,
            &CancelToken::new(),
        )
        .unwrap();
        let built = extra_fold.accumulator.build();
        assert_eq!(
            built
                .series
                .daily
                .iter()
                .map(|day| day.total_tokens)
                .sum::<i64>(),
            2_300
        );
        let total_cost: f64 = built
            .series
            .daily
            .iter()
            .filter_map(|day| day.cost_usd)
            .sum();
        assert!((total_cost - 1.25).abs() < 1e-9);
        assert!(extra_fold.go_costs.is_empty());
        assert_eq!(extra_fold.anchor_ms, None);
    }

    #[test]
    fn extra_providers_cover_legacy_schema_rows() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("opencode.db");
        let now_ms: i64 = 1_780_000_000_000;
        let since = now_ms as f64 / 1_000.0 - 86_400.0;
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch(
            "CREATE TABLE message (id TEXT PRIMARY KEY, time_created INTEGER, data TEXT);",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO message VALUES ('subq_legacy', ?1, ?2)",
            rusqlite::params![
                now_ms,
                r#"{"role":"assistant","modelID":"subq-savant-1.4","providerID":"subq","cost":0.75,"tokens":{"total":300}}"#
            ],
        )
        .unwrap();
        drop(conn);

        let (default_rows, _) = query_rows_raw(&path, Schema::Legacy, since, &[]).unwrap();
        assert!(default_rows.is_empty());

        let extra = vec!["subq".to_string()];
        let (raw_rows, raw_anchor) = query_rows_raw(&path, Schema::Legacy, since, &extra).unwrap();
        let legacy_rows = query_rows(&path, Schema::Legacy, since, &extra).unwrap();
        assert_eq!(sorted_debug(&raw_rows), sorted_debug(&legacy_rows));
        assert_eq!(raw_rows.len(), 1);
        assert_eq!(raw_rows[0].tokens, 300);
        assert_eq!(raw_rows[0].cost, Some(0.75));
        assert_eq!(raw_rows[0].provider.as_ref(), "subq");
        assert_eq!(raw_anchor, None);

        let (fold, _) = fold_native(
            std::slice::from_ref(&path),
            since,
            since,
            now_ms as f64 + 300_000.0,
            &extra,
            &CancelToken::new(),
        )
        .unwrap();
        assert!(fold.go_costs.is_empty());
        let tokens: i64 = fold
            .accumulator
            .build()
            .series
            .daily
            .iter()
            .map(|day| day.total_tokens)
            .sum();
        assert_eq!(tokens, 300);
    }

    #[test]
    fn incremental_store_path_persists_and_rejects_future_rows() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("opencode.db");
        let store = ScanStore::at(dir.path().join("scan-cache.sqlite"));
        let now_ms: i64 = 1_780_000_000_000;
        let now = now_ms as f64 / 1_000.0;
        let since = now - 86_400.0;
        let cutoff_ms = (since * 1_000.0).floor() as i64;
        let maximum_ms = (now + 300.0) * 1_000.0;
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE session_message (
                 id TEXT PRIMARY KEY,
                 type TEXT NOT NULL,
                 time_created INTEGER NOT NULL,
                 time_updated INTEGER NOT NULL,
                 data TEXT NOT NULL
             );",
        )
        .unwrap();
        let insert = |conn: &rusqlite::Connection, id: &str, created_ms: i64, tokens: i64| {
            conn.execute(
                "INSERT INTO session_message (id, type, time_created, time_updated, data) \
                 VALUES (?1, 'assistant', ?2, ?3, ?4)",
                rusqlite::params![
                    id,
                    created_ms,
                    created_ms + 10,
                    format!(
                        r#"{{"model":{{"id":"gpt-5.5","providerID":"opencode"}},"tokens":{{"total":{tokens}}},"cost":0.01}}"#
                    )
                ],
            )
            .unwrap();
        };
        insert(&conn, "a", cutoff_ms + 1_000, 100);
        drop(conn);

        let cancel = CancelToken::new();
        let fold = || {
            fold_native_with_store(
                std::slice::from_ref(&path),
                since,
                since,
                now,
                maximum_ms,
                &[],
                Some(&store),
                &cancel,
            )
        };
        let (first, cacheable) = fold().unwrap();
        assert!(cacheable);
        let (second, cacheable) = fold().unwrap();
        assert!(cacheable);
        assert_eq!(first.accumulator.build(), second.accumulator.build());
        assert_eq!(first.rates, second.rates);
        assert_eq!(first.anchor_ms, second.anchor_ms);

        let conn = rusqlite::Connection::open(&path).unwrap();
        insert(&conn, "future", now_ms + 3_600_000, 100);
        drop(conn);
        assert!(matches!(fold().err(), Some(ScanError::DatabaseUnreadable)));
    }
}

#[cfg(test)]
#[path = "reconciliation_tests.rs"]
mod reconciliation_tests;

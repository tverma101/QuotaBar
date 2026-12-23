//! Grok CLI session-ledger scanner (ports OpenUsage 0.7.10 GrokLogUsageScanner).
//! Coordinator `updates.jsonl` under `$GROK_HOME/sessions` or `~/.grok/sessions`.

use crate::claude_usage_scanner::parse_iso_timestamp;
use crate::log_usage_types::{
    DailyUsageRow, LogScanStatus, ModelDayUsage, TokenBreakdown, cap_log_files_by_mtime,
    expand_tilde, host_query_response, local_day_key_from_offset, since_from_compact,
    warn_unreadable_usage_file, usage_scan_file_token,
    usage_scan_result_key, ScanResultCache, UsageFileCache, USAGE_FILE_CACHE_MAX_FILES,
};
use crate::model_pricing::{ModelPricing, default_pricing};
use chrono::{DateTime, Utc};
use quotabar_engine::scan::Revision;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};
use std::time::SystemTime;

/// Cap before i32 conversion. Swift uses 1e12; DailyUsageRow tokens are i32.
const MAXIMUM_PLAUSIBLE_TOKENS: i32 = 1_000_000_000;
const COST_TICKS_PER_USD: f64 = 10_000_000_000.0;


static FILE_CACHE: Mutex<Option<UsageFileCache<Entry>>> = Mutex::new(None);
static SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);

/// Coordinator decisions keyed by summary revision, mirroring the engine Grok
/// scanner (`providers/grok/logs.rs`). A repeat scan stats each summary and
/// reuses the decision while the revision is unchanged, instead of re-reading
/// and re-parsing every summary before the scan-result cache is consulted.
static SUMMARY_CACHE: Mutex<Option<HashMap<PathBuf, (Revision, bool)>>> = Mutex::new(None);
const SUMMARY_CACHE_CAP: usize = 4096;

#[cfg(test)]
thread_local! {
    static SUMMARY_PARSES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

#[derive(Clone)]
struct Entry {
    event_id: Option<String>,
    timestamp: DateTime<Utc>,
    model: String,
    tokens: TokenBreakdown,
    carried_cost: Option<f64>,
}

struct DiscoveredFile {
    path: PathBuf,
    size: u64,
    mtime: SystemTime,
}

pub fn query_daily_since(
    since_compact: &str,
    home_path: Option<&str>,
) -> (LogScanStatus, Vec<DailyUsageRow>) {
    let since = parse_since(since_compact);
    let rows = scan_since(since, home_path, default_pricing()).unwrap_or_default();
    if rows.is_empty() {
        (LogScanStatus::NoData, vec![])
    } else {
        (LogScanStatus::Ok, rows)
    }
}

pub fn query_daily_host_json(opts_json: &str) -> String {
    let v: serde_json::Value = serde_json::from_str(opts_json).unwrap_or(serde_json::json!({}));
    let since = v.get("since").and_then(|s| s.as_str()).unwrap_or("");
    let home_path = v.get("homePath").and_then(|s| s.as_str());
    let (status, daily) = query_daily_since(since, home_path);
    host_query_response(status, daily)
}

/// The queried `YYYYMMDD` is a local calendar date (plugins format it from
/// their local today), so its cutoff is that date's local midnight. Missing
/// or impossible dates fall back to a bounded 30-day-back local window.
fn parse_since(since: &str) -> DateTime<Utc> {
    since_from_compact(since, 30)
}

#[cfg(test)]
fn scan(
    days_back: i32,
    home_path: Option<&str>,
    pricing: &ModelPricing,
) -> Option<Vec<DailyUsageRow>> {
    scan_since(crate::log_usage_types::since_local_midnight(days_back), home_path, pricing)
}

fn scan_since(
    since: DateTime<Utc>,
    home_path: Option<&str>,
    pricing: &ModelPricing,
) -> Option<Vec<DailyUsageRow>> {
    let files = session_files(&grok_home(home_path), since);
    if files.is_empty() {
        return None;
    }
    let result_key = usage_scan_result_key(
        since,
        pricing.revision(),
        files.iter().filter(|file| !file_mtime_before(&file.mtime, since)).map(|file| {
            usage_scan_file_token(&file.path, file.size, file.mtime)
        }),
    );
    if let Some(rows) = ScanResultCache::lookup(&SCAN_RESULT_CACHE, &result_key) {
        return Some(rows);
    }
    let mut cached_entry_files = Vec::new();
    if let Ok(mut guard) = FILE_CACHE.lock() {
        let cache = guard.get_or_insert_with(|| {
            UsageFileCache::with_heap_bytes(|entry| {
                entry.model.capacity()
                    + entry.event_id.as_ref().map_or(0, String::capacity)
            })
        });
        let mut scanned_paths = HashSet::new();
        for file in &files {
            scanned_paths.insert(file.path.to_string_lossy().to_string());
            let file_entries = cache.get_or_parse(&file.path, file.size, file.mtime, || {
                parse_file(&file.path)
            });
            cached_entry_files.push(file_entries);
        }
        cache.finish_scan(
            &scanned_paths,
            |mtime| !file_mtime_before(mtime, since),
            USAGE_FILE_CACHE_MAX_FILES,
        );
    }
    let entries = cached_entry_files
        .iter()
        .flat_map(|entries| entries.iter().filter(|entry| entry.timestamp >= since));
    let rows = aggregate(dedup(entries), pricing);
    ScanResultCache::store(&SCAN_RESULT_CACHE, result_key, &rows);
    Some(rows)
}

fn grok_home(home_path: Option<&str>) -> PathBuf {
    let raw = home_path
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string)
        .or_else(|| std::env::var("GROK_HOME").ok());
    if let Some(raw) = raw.filter(|s| !s.trim().is_empty()) {
        return expand_tilde(raw.trim());
    }
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".grok")
}

fn session_files(home: &Path, since: DateTime<Utc>) -> Vec<DiscoveredFile> {
    let mut files = Vec::new();
    collect_updates(&home.join("sessions"), &mut files);
    files.retain(|file| !file_mtime_before(&file.mtime, since) && is_coordinator_session(&file.path));
    cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);
    files.sort_by(|a, b| a.path.cmp(&b.path));
    files
}

fn collect_updates(dir: &Path, out: &mut Vec<DiscoveredFile>) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    for entry in rd.flatten() {
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() {
            collect_updates(&entry.path(), out);
        } else if kind.is_file() && entry.file_name() == "updates.jsonl" {
            if let Ok(meta) = entry.metadata() {
                out.push(DiscoveredFile {
                    path: entry.path(),
                    size: meta.len(),
                    mtime: meta.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                });
            }
        }
    }
}

fn is_coordinator_session(updates: &Path) -> bool {
    let summary = updates.with_file_name("summary.json");
    let revision = match Revision::read(&summary) {
        Ok(revision) => revision,
        // Legacy layout has no summary to exclude this session. Evict any stale
        // decision so a summary added later is always read before it can exclude.
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            evict_summary(&summary);
            return true;
        }
        Err(_) => {
            warn_unreadable_usage_file(&summary);
            evict_summary(&summary);
            return false;
        }
    };
    {
        let cache = summary_cache_guard();
        if let Some(include) = cache
            .as_ref()
            .and_then(|cache| cache.get(&summary))
            .filter(|(cached_revision, _)| *cached_revision == revision)
            .map(|(_, include)| *include)
        {
            return include;
        }
    }
    #[cfg(test)]
    SUMMARY_PARSES.with(|count| count.set(count.get() + 1));
    let include = match fs::read_to_string(&summary) {
        Ok(body) => parse_summary_body(&summary, &body),
        // Raced with a removal after the stat above: legacy layout again.
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return true,
        // Read errors are never cached, so the next scan retries instead of
        // reusing a stale inclusion for a summary it can no longer read.
        Err(_) => {
            warn_unreadable_usage_file(&summary);
            evict_summary(&summary);
            return false;
        }
    };
    let mut guard = summary_cache_guard();
    let cache = guard.get_or_insert_with(HashMap::new);
    if cache.len() >= SUMMARY_CACHE_CAP {
        cache.clear();
    }
    cache.insert(summary, (revision, include));
    include
}

fn summary_cache_guard() -> MutexGuard<'static, Option<HashMap<PathBuf, (Revision, bool)>>> {
    SUMMARY_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn evict_summary(summary: &Path) {
    let mut guard = summary_cache_guard();
    if let Some(cache) = guard.as_mut() {
        cache.remove(summary);
    }
}

fn parse_summary_body(summary: &Path, body: &str) -> bool {
    if let Ok(Value::Object(summary_fields)) = serde_json::from_str::<Value>(body) {
        match summary_fields.get("session_kind") {
            None => return true,
            Some(Value::String(kind)) => {
                return !kind.trim().to_ascii_lowercase().starts_with("subagent");
            }
            _ => {}
        }
    }
    warn_unreadable_usage_file(&summary);
    false
}

fn file_mtime_before(mtime: &SystemTime, since: DateTime<Utc>) -> bool {
    let Ok(duration) = mtime.duration_since(SystemTime::UNIX_EPOCH) else {
        return false;
    };
    let Some(file_dt) = DateTime::<Utc>::from_timestamp(duration.as_secs() as i64, 0) else {
        return false;
    };
    file_dt < since
}

fn parse_file(path: &Path) -> Vec<Entry> {
    let reader = match fs::File::open(path) {
        Ok(file) => Some(BufReader::new(file)),
        Err(_) => {
            warn_unreadable_usage_file(path);
            None
        }
    };
    reader
        .into_iter()
        .flat_map(|reader| reader.split(b'\n').map_while(Result::ok))
        .filter_map(|line| {
            let text = std::str::from_utf8(&line).ok()?;
            if !text.contains("turn_completed") {
                return None;
            }
            serde_json::from_str::<Value>(text).ok()
        })
        .flat_map(|value| parse_completed_turn(&value))
        .collect()
}

fn parse_completed_turn(object: &Value) -> Vec<Entry> {
    let params = object.get("params");
    let update = params
        .and_then(|p| p.get("update"))
        .or_else(|| object.get("update"));
    let Some(update) = update else { return vec![] };
    if update.get("sessionUpdate").and_then(|s| s.as_str()) != Some("turn_completed") {
        return vec![];
    }
    let Some(usage) = update.get("usage") else {
        return vec![];
    };
    let Some(model_usage) = usage.get("modelUsage").and_then(|m| m.as_object()) else {
        return vec![];
    };
    let Some(timestamp) = timestamp_in(object, params) else {
        return vec![];
    };
    let event_id = params
        .and_then(|p| p.get("_meta"))
        .or_else(|| object.get("_meta"))
        .and_then(|m| m.get("eventId"))
        .and_then(|e| e.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let top_level_ticks = json_number(usage.get("costUsdTicks"));
    let model_count = model_usage.len();
    let mut entries = Vec::new();
    for (raw_model, raw_usage) in model_usage {
        let model = raw_model.trim();
        let Some(values) = raw_usage.as_object() else {
            continue;
        };
        let Some(input_value) = json_number(values.get("inputTokens")) else {
            continue;
        };
        if model.is_empty() || input_value < 0.0 {
            continue;
        }
        let input = bounded_token_count(Some(input_value));
        let cache_read =
            bounded_token_count(json_number(values.get("cachedReadTokens"))).min(input);
        let cache_write = bounded_token_count(json_number(values.get("cacheCreationTokens")))
            .min(input.saturating_sub(cache_read));
        let output = bounded_token_count(json_number(values.get("outputTokens")));
        let ticks = json_number(values.get("costUsdTicks"))
            .or_else(|| (model_count == 1).then_some(top_level_ticks).flatten());
        entries.push(Entry {
            event_id: event_id.clone(),
            timestamp,
            model: model.to_string(),
            tokens: TokenBreakdown {
                input: input.saturating_sub(cache_read).saturating_sub(cache_write),
                cache_write5m: cache_write,
                cache_write1h: 0,
                cache_read,
                output,
                is_fast: false,
            },
            carried_cost: ticks.and_then(|t| (t >= 0.0).then_some(t / COST_TICKS_PER_USD)),
        });
    }
    entries
}

fn bounded_token_count(value: Option<f64>) -> i32 {
    match value {
        Some(n) if n > f64::from(MAXIMUM_PLAUSIBLE_TOKENS) => MAXIMUM_PLAUSIBLE_TOKENS,
        Some(n) if n > 0.0 => n as i32,
        _ => 0,
    }
}

fn json_number(v: Option<&Value>) -> Option<f64> {
    let v = v?;
    v.as_f64()
        .or_else(|| v.as_i64().map(|i| i as f64))
        .or_else(|| v.as_u64().map(|i| i as f64))
        .or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))
}

fn timestamp_in(object: &Value, params: Option<&Value>) -> Option<DateTime<Utc>> {
    for meta in [params.and_then(|p| p.get("_meta")), object.get("_meta")] {
        if let Some(ms) =
            json_number(meta.and_then(|m| m.get("agentTimestampMs"))).filter(|n| *n > 0.0)
        {
            let nanos = (ms * 1_000_000.0) as i64;
            return Some(DateTime::<Utc>::from_timestamp_nanos(nanos));
        }
    }
    match object.get("timestamp") {
        Some(Value::Number(_)) => DateTime::<Utc>::from_timestamp(
            json_number(object.get("timestamp")).filter(|n| *n > 0.0)? as i64,
            0,
        ),
        Some(Value::String(s)) => parse_iso_timestamp(s.trim()),
        _ => None,
    }
}

fn dedup<'a>(entries: impl Iterator<Item = &'a Entry>) -> impl Iterator<Item = &'a Entry> {
    let mut seen = HashSet::new();
    entries.filter(move |e| match &e.event_id {
        Some(id) => seen.insert((id.as_str(), e.model.as_str())),
        None => true,
    })
}

struct DayAcc {
    tokens: i32,
    cost: Option<f64>,
    input: i32,
    output: i32,
    cache_create: i32,
    cache_read: i32,
    models: BTreeMap<String, (i32, Option<f64>)>,
}

fn aggregate<'a>(
    entries: impl Iterator<Item = &'a Entry>,
    pricing: &ModelPricing,
) -> Vec<DailyUsageRow> {
    let mut days: BTreeMap<String, DayAcc> = BTreeMap::new();
    for entry in entries {
        let cost = entry
            .carried_cost
            .or_else(|| pricing.estimated_cost_dollars_at(&entry.model, &entry.tokens, entry.timestamp));

        let total = entry.tokens.total_tokens();
        let acc = days
            .entry(local_day_key_from_offset(&entry.timestamp))
            .or_insert(DayAcc {
                tokens: 0,
                cost: None,
                input: 0,
                output: 0,
                cache_create: 0,
                cache_read: 0,
                models: BTreeMap::new(),
            });
        acc.tokens = acc.tokens.saturating_add(total);
        acc.input = acc.input.saturating_add(entry.tokens.input);
        acc.output = acc.output.saturating_add(entry.tokens.output);
        acc.cache_create = acc.cache_create.saturating_add(entry.tokens.cache_write5m);
        acc.cache_read = acc.cache_read.saturating_add(entry.tokens.cache_read);
        let m = acc.models.entry(entry.model.clone()).or_insert((0, None));
        m.0 = m.0.saturating_add(total);
        if let Some(cost) = cost {
            *acc.cost.get_or_insert(0.0) += cost;
            *m.1.get_or_insert(0.0) += cost;
        }
    }
    days.into_iter()
        .rev()
        .map(|(date, acc)| DailyUsageRow {
            date,
            input_tokens: acc.input,
            output_tokens: acc.output,
            cache_creation_tokens: acc.cache_create,
            cache_read_tokens: acc.cache_read,
            total_tokens: acc.tokens,
            total_cost: acc.cost,
            cost_usd: acc.cost,
            models: acc
                .models
                .into_iter()
                .map(|(name, (tokens, cost))| {
                    (
                        name,
                        ModelDayUsage {
                            input_tokens: 0,
                            output_tokens: tokens,
                            cache_creation_tokens: 0,
                            cache_read_tokens: 0,
                            total_tokens: tokens,
                            total_cost: cost,
                        },
                    )
                })
                .collect(),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn turn(
        model: &str,
        input: f64,
        cached: f64,
        output: f64,
        ticks: f64,
        event_id: Option<&str>,
    ) -> Value {
        let mut model_vals = serde_json::json!({
            "inputTokens": input, "cachedReadTokens": cached, "cacheCreationTokens": 0,
            "outputTokens": output, "reasoningTokens": 20_000, "costUsdTicks": ticks,
        });
        if input > 1e18 {
            model_vals["cacheCreationTokens"] = serde_json::json!(input);
        }
        let mut params = serde_json::json!({
            "update": { "sessionUpdate": "turn_completed", "usage": {
                "costUsdTicks": ticks, "modelUsage": { model: model_vals },
            }},
        });
        if let Some(id) = event_id {
            params["_meta"] = serde_json::json!({ "eventId": id });
        }
        serde_json::json!({ "timestamp": "2026-06-10T10:00:00.000Z", "params": params })
    }

    #[test]
    fn parses_completed_turn_without_double_counting_reasoning() {
        let e = &parse_completed_turn(&turn(
            "grok-4.6-build",
            1_000_000.0,
            700_000.0,
            50_000.0,
            2_357_158_800.0,
            Some("turn-1"),
        ))[0];
        assert_eq!(e.tokens.input, 300_000);
        assert_eq!(e.tokens.cache_read, 700_000);
        assert_eq!(e.tokens.output, 50_000);
        assert_eq!(e.tokens.total_tokens(), 1_050_000);
        assert!((e.carried_cost.unwrap() - 0.23571588).abs() < 1e-8);
    }

    #[test]
    fn clamps_implausible_token_counts() {
        let e = &parse_completed_turn(&turn("grok-4.6-build", 1e20, 1e20, 1e20, 0.0, None))[0];
        assert_eq!(e.tokens.cache_read, MAXIMUM_PLAUSIBLE_TOKENS);
        assert_eq!(e.tokens.output, MAXIMUM_PLAUSIBLE_TOKENS);
        assert_eq!(e.tokens.input, 0);
        assert_eq!(e.tokens.cache_write5m, 0);
    }

    #[test]
    fn dedups_by_event_id_and_model() {
        let a = turn("grok-build", 1000.0, 0.0, 0.0, 0.0, Some("dup"));
        let b = turn("grok-other", 200.0, 0.0, 0.0, 0.0, Some("dup"));
        let first = parse_completed_turn(&a);
        let second = parse_completed_turn(&b);
        assert_eq!(dedup(first.iter().chain(first.iter())).count(), 1);
        assert_eq!(dedup(first.iter().chain(second.iter())).count(), 2);
    }

    #[test]
    fn unpriced_models_keep_their_tokens_without_inventing_a_cost() {
        let value = serde_json::json!({
            "timestamp": "2026-06-10T10:00:00.000Z",
            "params": { "update": {
                "sessionUpdate": "turn_completed",
                "usage": { "modelUsage": { "unknown-grok-fixture-model": { "inputTokens": 100 } } }
            } }
        });
        let entries = parse_completed_turn(&value);
        let rows = aggregate(entries.iter(), default_pricing());
        assert_eq!(rows[0].total_tokens, 100);
        assert_eq!(rows[0].total_cost, None);
        assert_eq!(rows[0].models["unknown-grok-fixture-model"].total_cost, None);
    }

    #[test]
    fn subagent_ledgers_do_not_take_slots_from_older_coordinators() {
        let tmp = tempfile::TempDir::new().unwrap();
        let sessions = tmp.path().join("sessions");
        let coordinator = sessions.join("coordinator");
        fs::create_dir_all(&coordinator).unwrap();
        let ledger = coordinator.join("updates.jsonl");
        fs::File::create(&ledger)
            .unwrap()
            .set_modified(SystemTime::now() - std::time::Duration::from_secs(60))
            .unwrap();
        fs::write(coordinator.join("summary.json"), r#"{"session_kind":"coordinator"}"#).unwrap();
        for i in 0..crate::log_usage_types::LOG_SCAN_MAX_FILES {
            let subagent = sessions.join(format!("subagent-{i}"));
            fs::create_dir_all(&subagent).unwrap();
            fs::write(subagent.join("updates.jsonl"), "").unwrap();
            fs::write(
                subagent.join("summary.json"),
                r#"{"session_kind":"subagent"}"#,
            )
            .unwrap();
        }

        let files = session_files(tmp.path(), Utc::now() - chrono::Duration::hours(1));
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].path, ledger);
    }

    #[test]
    fn counts_coordinator_and_legacy_ledgers_without_subagent_duplicates() {
        let tmp = tempfile::TempDir::new().unwrap();
        let sessions = tmp.path().join("sessions");
        let ts = Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
        let line = format!(
            r#"{{"timestamp":"{ts}","params":{{"update":{{"sessionUpdate":"turn_completed","usage":{{"modelUsage":{{"grok-build":{{"inputTokens":100,"outputTokens":0,"costUsdTicks":1000000000}}}}}}}}}}}}"#
        );
        for (name, summary) in [
            ("coord", Some(r#"{"session_kind":"coordinator"}"#)),
            ("sub", Some(r#"{"session_kind":"subagent"}"#)),
            ("fork", Some(r#"{"session_kind":"subagent_fork"}"#)),
            ("legacy", None),
            ("bad", Some("{invalid")),
        ] {
            let dir = sessions.join(name);
            fs::create_dir_all(&dir).unwrap();
            fs::write(dir.join("updates.jsonl"), format!("{line}\n")).unwrap();
            if let Some(s) = summary {
                fs::write(dir.join("summary.json"), s).unwrap();
            }
        }
        let rows = scan(1, Some(&tmp.path().to_string_lossy()), default_pricing()).unwrap();
        assert_eq!(
            rows[0].total_tokens, 200,
            "coordinator and legacy only"
        );
    }

    #[test]
    fn coordinator_decision_reuses_unchanged_summary_and_revalidates_changes() {
        fn parses() -> usize {
            SUMMARY_PARSES.with(|count| count.get())
        }
        SUMMARY_PARSES.with(|count| count.set(0));

        let tmp = tempfile::TempDir::new().unwrap();
        let session = tmp.path().join("sessions").join("coord");
        fs::create_dir_all(&session).unwrap();
        let updates = session.join("updates.jsonl");
        fs::write(&updates, "").unwrap();
        let summary = session.join("summary.json");

        fs::write(&summary, r#"{"session_kind":"coordinator"}"#).unwrap();
        assert!(is_coordinator_session(&updates));
        assert_eq!(parses(), 1);
        assert!(is_coordinator_session(&updates));
        assert_eq!(parses(), 1, "unchanged summary must not be re-read");

        fs::write(&summary, r#"{"session_kind":"subagent"}"#).unwrap();
        assert!(!is_coordinator_session(&updates));
        assert_eq!(parses(), 2, "changed summary must be re-read");
        assert!(!is_coordinator_session(&updates));
        assert_eq!(parses(), 2);

        fs::write(&summary, r#"{"session_kind":"coordinator","x":1}"#).unwrap();
        assert!(is_coordinator_session(&updates));
        assert_eq!(parses(), 3);

        fs::write(&summary, "{invalid").unwrap();
        assert!(!is_coordinator_session(&updates));
        assert_eq!(parses(), 4, "malformed summary must exclude");
        assert!(!is_coordinator_session(&updates));
        assert_eq!(parses(), 4);

        fs::remove_file(&summary).unwrap();
        assert!(is_coordinator_session(&updates), "legacy ledger includes");
        assert_eq!(parses(), 4, "removal must not reuse the excluded decision");
        assert!(is_coordinator_session(&updates));
        assert_eq!(parses(), 4);

        fs::write(&summary, r#"{"session_kind":"subagent"}"#).unwrap();
        assert!(!is_coordinator_session(&updates), "added summary must exclude");
        assert_eq!(parses(), 5);

        // A read error excludes and is not cached: every call retries the read
        // rather than reusing the previous decision for this path.
        fs::remove_file(&summary).unwrap();
        fs::create_dir(&summary).unwrap();
        assert!(!is_coordinator_session(&updates));
        assert_eq!(parses(), 6);
        assert!(!is_coordinator_session(&updates));
        assert_eq!(parses(), 7);

        fs::remove_dir(&summary).unwrap();
        fs::write(&summary, r#"{"session_kind":"coordinator"}"#).unwrap();
        assert!(is_coordinator_session(&updates));
        assert_eq!(parses(), 8);
        assert!(is_coordinator_session(&updates));
        assert_eq!(parses(), 8);
    }

    #[test]
    fn queried_local_since_opens_at_local_midnight_and_never_widens() {
        // Whichever zone the machine is in, the queried local date opens at
        // its own local midnight — asserted by converting back to Local.
        let parsed = parse_since("20260730").with_timezone(&chrono::Local);
        assert_eq!(parsed.format("%Y-%m-%d %H:%M").to_string(), "2026-07-30 00:00");
        let today = chrono::Local::now().date_naive();
        for invalid in ["", "20261301"] {
            let fallback = parse_since(invalid).with_timezone(&chrono::Local);
            assert_eq!(fallback.date_naive(), today - chrono::Duration::days(30), "{invalid}");
            assert_eq!(fallback.format("%H:%M").to_string(), "00:00", "{invalid}");
        }
    }

    #[test]
    fn query_daily_since_honors_the_queried_local_date_at_its_midnight() {
        let tmp = tempfile::TempDir::new().unwrap();
        let session = tmp.path().join("sessions").join("coord");
        fs::create_dir_all(&session).unwrap();
        let today = chrono::Local::now().date_naive();
        let window_open = today - chrono::Duration::days(29);
        let day_before = window_open - chrono::Duration::days(1);
        let line = |date: chrono::NaiveDate, hour: u32, input: i32, output: i32| {
            let at = crate::log_usage_types::local_midnight_on(date)
                + chrono::Duration::hours(i64::from(hour));
            let ts = at.to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
            serde_json::json!({
                "timestamp": ts,
                "params": { "update": { "sessionUpdate": "turn_completed", "usage": {
                    "modelUsage": { "grok-build": {
                        "inputTokens": input, "outputTokens": output, "costUsdTicks": 0
                    } }
                } } }
            })
            .to_string()
        };
        fs::write(
            session.join("updates.jsonl"),
            [
                line(day_before, 12, 1000, 0),
                line(window_open, 0, 100, 10),
                line(today, 1, 20, 1),
            ]
            .join("\n"),
        )
        .unwrap();

        let since = window_open.format("%Y%m%d").to_string();
        let (status, rows) = query_daily_since(&since, Some(&tmp.path().to_string_lossy()));
        assert_eq!(status, LogScanStatus::Ok);
        let dates: Vec<&str> = rows.iter().map(|row| row.date.as_str()).collect();
        assert_eq!(
            dates,
            [
                today.format("%Y-%m-%d").to_string(),
                window_open.format("%Y-%m-%d").to_string()
            ]
        );
        assert_eq!(
            rows.iter().map(|row| row.total_tokens).sum::<i32>(),
            131,
            "opening midnight counts, the day before does not"
        );
    }
}

//! Grok CLI session-ledger scanner (ports OpenUsage 0.7.10 GrokLogUsageScanner).
//! Coordinator `updates.jsonl` under `$GROK_HOME/sessions` or `~/.grok/sessions`.

use crate::claude_usage_scanner::parse_iso_timestamp;
use crate::log_usage_types::{
    DailyUsageRow, LogScanStatus, ModelDayUsage, TokenBreakdown, cap_log_files_by_mtime,
    contains_bytes, expand_tilde, host_query_response, local_day_key_from_offset, log_scan_start,
    warn_unreadable_usage_file, usage_scan_file_token, usage_scan_result_key, ScanResultCache, UsageFileCache, USAGE_FILE_CACHE_MAX_FILES,
};
use crate::model_pricing::{ModelPricing, default_pricing};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

/// Bound input fields before pricing an individual turn.
const MAXIMUM_PLAUSIBLE_TOKENS: i32 = 1_000_000_000;
const COST_TICKS_PER_USD: f64 = 10_000_000_000.0;


static FILE_CACHE: Mutex<Option<UsageFileCache<Entry>>> = Mutex::new(None);
static SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);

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
    let since = log_scan_start(since_compact);
    match scan(since, home_path, default_pricing()) {
        Ok(rows) if rows.is_empty() => (LogScanStatus::NoData, rows),
        Ok(rows) => (LogScanStatus::Ok, rows),
        Err(()) => (LogScanStatus::Incomplete, vec![]),
    }
}

pub fn query_daily_host_json(opts_json: &str) -> String {
    let v: serde_json::Value = serde_json::from_str(opts_json).unwrap_or(serde_json::json!({}));
    let since = v.get("since").and_then(|s| s.as_str()).unwrap_or("");
    let home_path = v.get("homePath").and_then(|s| s.as_str());
    let (status, daily) = query_daily_since(since, home_path);
    host_query_response(status, daily)
}

fn scan(
    since: DateTime<Utc>,
    home_path: Option<&str>,
    pricing: &ModelPricing,
) -> Result<Vec<DailyUsageRow>, ()> {
    let files = session_files(&grok_home(home_path), since)?;
    if files.is_empty() {
        return Ok(vec![]);
    }
    let result_key = usage_scan_result_key(
        since,
        pricing.revision(),
        files.iter().filter(|file| !file_mtime_before(&file.mtime, since)).map(|file| {
            usage_scan_file_token(&file.path, file.size, file.mtime)
        }),
    );
    if let Some(rows) = ScanResultCache::lookup(&SCAN_RESULT_CACHE, &result_key) {
        return Ok(rows);
    }
    let mut cached_entry_files = Vec::new();
    {
        let mut guard = FILE_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let cache = guard.get_or_insert_with(|| {
            UsageFileCache::with_heap_bytes(|entry| {
                entry.model.capacity()
                    + entry.event_id.as_ref().map_or(0, String::capacity)
            })
        });
        let mut scanned_paths = HashSet::new();
        for file in &files {
            scanned_paths.insert(file.path.to_string_lossy().to_string());
            let file_entries = cache.try_get_or_parse(&file.path, file.size, file.mtime, || {
                parse_file(&file.path).map_err(|err| {
                    warn_unreadable_usage_file(&file.path);
                    log::debug!("Grok ledger scan incomplete: {}", err.kind());
                })
            })?;
            cached_entry_files.push(file_entries);
        }
        cache.finish_scan(
            &scanned_paths,
            |mtime| !file_mtime_before(mtime, since),
            USAGE_FILE_CACHE_MAX_FILES,
        );
    }
    let max_timestamp = Utc::now() + chrono::Duration::seconds(
        quotabar_engine::scan::FUTURE_TOLERANCE_SECONDS as i64,
    );
    let mut found_future_turn = false;
    let entries = cached_entry_files
        .iter()
        .flat_map(|entries| entries.iter().filter(|entry| entry.timestamp >= since))
        .filter(|entry| {
            let future = entry.timestamp > max_timestamp;
            found_future_turn |= future;
            !future
        });
    let rows = aggregate(dedup(entries), pricing);
    if found_future_turn {
        log::warn!("Grok CLI history contains a completed turn more than five minutes ahead of the clock");
        return Err(());
    }
    ScanResultCache::store(&SCAN_RESULT_CACHE, result_key, &rows);
    Ok(rows)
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

fn session_files(home: &Path, since: DateTime<Utc>) -> Result<Vec<DiscoveredFile>, ()> {
    let root = home.join("sessions");
    let entries = match fs::read_dir(&root) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(vec![]),
        Err(_) => {
            warn_unreadable_usage_file(&root);
            return Err(());
        }
    };
    let mut candidates = Vec::new();
    collect_updates(entries, &mut candidates).inspect_err(|_| warn_unreadable_usage_file(&root))
        .map_err(|_| ())?;
    let mut files = Vec::new();
    for file in candidates {
        if !file_mtime_before(&file.mtime, since) && is_coordinator_session(&file.path)? {
            files.push(file);
        }
    }
    cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(files)
}

fn collect_updates(entries: fs::ReadDir, out: &mut Vec<DiscoveredFile>) -> std::io::Result<()> {
    for entry in entries {
        let entry = entry?;
        let kind = entry.file_type()?;
        if kind.is_dir() {
            collect_updates(fs::read_dir(entry.path())?, out)?;
        } else if kind.is_file() && entry.file_name() == "updates.jsonl" {
            let meta = entry.metadata()?;
            out.push(DiscoveredFile {
                path: entry.path(),
                size: meta.len(),
                mtime: meta.modified()?,
            });
        }
    }
    Ok(())
}

fn is_coordinator_session(updates: &Path) -> Result<bool, ()> {
    let summary = updates.with_file_name("summary.json");
    let body = match fs::read_to_string(&summary) {
        Ok(body) => body,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(true),
        Err(_) => {
            warn_unreadable_usage_file(&summary);
            return Err(());
        }
    };
    if let Ok(Value::Object(summary_fields)) = serde_json::from_str::<Value>(&body) {
        match summary_fields.get("session_kind") {
            None => return Ok(true),
            Some(Value::String(kind)) => {
                return Ok(!kind.trim().to_ascii_lowercase().starts_with("subagent"));
            }
            _ => {}
        }
    }
    warn_unreadable_usage_file(&summary);
    Err(())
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

fn parse_file(path: &Path) -> std::io::Result<Vec<Entry>> {
    let mut reader = BufReader::new(fs::File::open(path)?);
    let mut entries = Vec::new();
    let mut line = Vec::new();
    while reader.read_until(b'\n', &mut line)? != 0 {
        if contains_bytes(&line, b"turn_completed") {
            let value: Value = serde_json::from_slice(&line).map_err(|_| {
                std::io::Error::new(std::io::ErrorKind::InvalidData, "malformed Grok completed turn")
            })?;
            let parsed = parse_completed_turn(&value).ok_or_else(|| {
                std::io::Error::new(std::io::ErrorKind::InvalidData, "unreadable Grok accounting fields")
            })?;
            entries.extend(parsed);
        }
        line.clear();
    }
    Ok(entries)
}

fn parse_completed_turn(object: &Value) -> Option<Vec<Entry>> {
    let params = object.get("params");
    let update = params
        .and_then(|p| p.get("update"))
        .or_else(|| object.get("update"));
    let Some(update) = update else { return Some(vec![]) };
    if update.get("sessionUpdate").and_then(|s| s.as_str()) != Some("turn_completed") {
        return Some(vec![]);
    }
    let Some(usage) = update.get("usage").filter(|v| !v.is_null()) else {
        return Some(vec![]);
    };
    let usage = usage.as_object()?;
    let Some(model_usage) = usage.get("modelUsage").filter(|v| !v.is_null()) else {
        return Some(vec![]);
    };
    let model_usage = model_usage.as_object()?;
    if model_usage.is_empty() {
        return Some(vec![]);
    }
    let timestamp = timestamp_in(object, params)?;
    let event_id = params
        .and_then(|p| p.get("_meta"))
        .or_else(|| object.get("_meta"))
        .and_then(|m| m.get("eventId"))
        .and_then(|e| e.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let top_level_ticks = cost_ticks(usage.get("costUsdTicks"))?;
    let model_count = model_usage.len();
    let mut entries = Vec::new();
    for (raw_model, raw_usage) in model_usage {
        let model = raw_model.trim();
        if model.is_empty() {
            return None;
        }
        let values = raw_usage.as_object()?;
        let input = bounded_token_count(values.get("inputTokens"), None)?;
        let cache_read =
            bounded_token_count(values.get("cachedReadTokens"), Some(0.0))?.min(input);
        let cache_write = bounded_token_count(values.get("cacheCreationTokens"), Some(0.0))?
            .min(input.saturating_sub(cache_read));
        let output = bounded_token_count(values.get("outputTokens"), Some(0.0))?;
        let ticks = cost_ticks(values.get("costUsdTicks"))?
            .or(if model_count == 1 { top_level_ticks } else { None });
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
            carried_cost: ticks.map(|t| t / COST_TICKS_PER_USD),
        });
    }
    Some(entries)
}

fn bounded_token_count(value: Option<&Value>, default: Option<f64>) -> Option<i32> {
    let number = match value.filter(|v| !v.is_null()) {
        Some(v) => json_number(Some(v)),
        None => default,
    }?;
    (number >= 0.0 && number.fract() == 0.0)
        .then(|| number.min(f64::from(MAXIMUM_PLAUSIBLE_TOKENS)) as i32)
}

fn cost_ticks(value: Option<&Value>) -> Option<Option<f64>> {
    match value.filter(|v| !v.is_null()) {
        Some(v) => json_number(Some(v)).filter(|n| *n >= 0.0).map(Some),
        None => Some(None),
    }
}

fn json_number(v: Option<&Value>) -> Option<f64> {
    let v = v?;
    v.as_f64()
        .or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))
        .filter(|n| n.is_finite())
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
    tokens: i64,
    cost: Option<f64>,
    input: i64,
    output: i64,
    cache_create: i64,
    cache_read: i64,
    models: BTreeMap<String, (i64, Option<f64>)>,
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

        let total = i64::from(entry.tokens.total_tokens());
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
        acc.input = acc.input.saturating_add(i64::from(entry.tokens.input));
        acc.output = acc.output.saturating_add(i64::from(entry.tokens.output));
        acc.cache_create = acc.cache_create.saturating_add(i64::from(entry.tokens.cache_write5m));
        acc.cache_read = acc.cache_read.saturating_add(i64::from(entry.tokens.cache_read));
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
    use crate::log_usage_types::local_day_start;
    use chrono::{Days, Local, NaiveDate};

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
        )).unwrap()[0];
        assert_eq!(e.tokens.input, 300_000);
        assert_eq!(e.tokens.cache_read, 700_000);
        assert_eq!(e.tokens.output, 50_000);
        assert_eq!(e.tokens.total_tokens(), 1_050_000);
        assert!((e.carried_cost.unwrap() - 0.23571588).abs() < 1e-8);
    }

    #[test]
    fn clamps_implausible_token_counts() {
        let e = &parse_completed_turn(&turn("grok-4.6-build", 1e20, 1e20, 1e20, 0.0, None)).unwrap()[0];
        assert_eq!(e.tokens.cache_read, MAXIMUM_PLAUSIBLE_TOKENS);
        assert_eq!(e.tokens.output, MAXIMUM_PLAUSIBLE_TOKENS);
        assert_eq!(e.tokens.input, 0);
        assert_eq!(e.tokens.cache_write5m, 0);
    }

    #[test]
    fn dedups_by_event_id_and_model() {
        let a = turn("grok-build", 1000.0, 0.0, 0.0, 0.0, Some("dup"));
        let b = turn("grok-other", 200.0, 0.0, 0.0, 0.0, Some("dup"));
        let first = parse_completed_turn(&a).unwrap();
        let second = parse_completed_turn(&b).unwrap();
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
        let entries = parse_completed_turn(&value).unwrap();
        let rows = aggregate(entries.iter(), default_pricing());
        assert_eq!(rows[0].total_tokens, 100);
        assert_eq!(rows[0].total_cost, None);
        assert_eq!(rows[0].models["unknown-grok-fixture-model"].total_cost, None);
    }

    #[test]
    fn daily_and_model_totals_keep_more_than_two_billion_tokens() {
        let entries: Vec<_> = (0..3)
            .flat_map(|_| parse_completed_turn(&turn("grok-4.6-build", 800_000_000.0, 0.0, 1.0, 0.0, None)).unwrap())
            .collect();
        let rows = aggregate(entries.iter(), default_pricing());
        assert_eq!(rows[0].total_tokens, 2_400_000_003);
        assert_eq!(rows[0].input_tokens, 2_400_000_000);
        assert_eq!(rows[0].models["grok-4.6-build"].total_tokens, 2_400_000_003);
    }

    #[test]
    fn malformed_completed_record_holds_the_fold_until_repaired() {
        let tmp = tempfile::TempDir::new().unwrap();
        let session = tmp.path().join("sessions/conversation");
        fs::create_dir_all(&session).unwrap();
        let path = session.join("updates.jsonl");
        let first = turn("grok-4.6-build", 100.0, 0.0, 10.0, 0.0, Some("one"));
        let second = turn("grok-4.6-build", 200.0, 0.0, 20.0, 0.0, Some("two"));
        let opts = serde_json::json!({"since": "20260609", "homePath": tmp.path()}).to_string();
        let query = || serde_json::from_str::<Value>(&query_daily_host_json(&opts)).unwrap();

        fs::write(&path, format!("{first}\n{{\"sessionUpdate\":\"turn_completed\"\n{second}\n")).unwrap();
        let partial = query();
        assert_eq!(partial["status"], "incomplete");
        assert_eq!(partial["data"]["daily"], serde_json::json!([]));

        fs::write(&path, format!("{first}\n{second}\n")).unwrap();
        let repaired = query();
        assert_eq!(repaired["status"], "ok");
        assert_eq!(repaired["data"]["daily"][0]["totalTokens"], 330);
    }

    #[test]
    fn completed_record_with_unreadable_accounting_holds_the_previous_fold() {
        let tmp = tempfile::TempDir::new().unwrap();
        let session = tmp.path().join("sessions/conversation");
        fs::create_dir_all(&session).unwrap();
        let path = session.join("updates.jsonl");
        let first = turn("grok-4.6-build", 100.0, 0.0, 10.0, 0.0, Some("one"));
        let second = turn("grok-4.6-build", 200.0, 0.0, 20.0, 0.0, Some("two"));
        let mut unreadable = second.clone();
        unreadable["params"]["update"]["usage"]["modelUsage"]["grok-4.6-build"]["outputTokens"] =
            serde_json::json!("pending");
        let opts = serde_json::json!({"since": "20260609", "homePath": tmp.path()}).to_string();
        let query = || serde_json::from_str::<Value>(&query_daily_host_json(&opts)).unwrap();

        fs::write(&path, format!("{first}\n{unreadable}\n")).unwrap();
        assert_eq!(query()["status"], "incomplete");
        fs::write(&path, format!("{first}\n{second}\n")).unwrap();
        assert_eq!(query()["data"]["daily"][0]["totalTokens"], 330);
    }

    #[test]
    fn future_dated_turn_waits_for_a_corrected_clock() {
        let tmp = tempfile::TempDir::new().unwrap();
        let session = tmp.path().join("sessions/conversation");
        fs::create_dir_all(&session).unwrap();
        let path = session.join("updates.jsonl");
        let opts = serde_json::json!({"since": "20260601", "homePath": tmp.path()}).to_string();
        let query = || serde_json::from_str::<Value>(&query_daily_host_json(&opts)).unwrap();
        let mut row = turn("grok-build", 100.0, 0.0, 10.0, 0.0, Some("skewed-clock"));
        row["timestamp"] = serde_json::json!((Utc::now() + chrono::Duration::minutes(10)).to_rfc3339());
        fs::write(&path, row.to_string()).unwrap();
        assert_eq!(query()["status"], "incomplete");

        row["timestamp"] = serde_json::json!((Utc::now() - chrono::Duration::minutes(1)).to_rfc3339());
        fs::write(&path, row.to_string()).unwrap();
        assert_eq!(query()["data"]["daily"][0]["totalTokens"], 110);
    }

    #[test]
    fn unreadable_session_root_is_incomplete_and_missing_root_is_empty() {
        let tmp = tempfile::TempDir::new().unwrap();
        let opts = serde_json::json!({"since": "20260601", "homePath": tmp.path()}).to_string();
        let query = || serde_json::from_str::<Value>(&query_daily_host_json(&opts)).unwrap();
        assert_eq!(query()["status"], "no_data");

        fs::write(tmp.path().join("sessions"), b"replacement left by a sync conflict").unwrap();
        assert_eq!(query()["status"], "incomplete");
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

        let files = session_files(tmp.path(), Utc::now() - chrono::Duration::hours(1)).unwrap();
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
        let first_day = Local::now().date_naive() - Days::new(1);
        let scan = || scan(local_day_start(first_day), Some(&tmp.path().to_string_lossy()), default_pricing());
        assert!(scan().is_err(), "a partial summary must not publish an undercounted day");
        fs::write(sessions.join("bad/summary.json"), r#"{"session_kind":"coordinator"}"#).unwrap();
        let rows = scan().unwrap();
        assert_eq!(
            rows[0].total_tokens, 300,
            "both coordinators and the legacy ledger, without subagents"
        );
    }

    #[test]
    fn requested_day_excludes_the_previous_local_evening() {
        let tmp = tempfile::TempDir::new().unwrap();
        let session = tmp.path().join("sessions/coordinator");
        fs::create_dir_all(&session).unwrap();
        let requested = NaiveDate::from_ymd_opt(2026, 7, 16).unwrap();
        let row = |day: NaiveDate, hour, tokens| {
            let timestamp = day.and_hms_opt(hour, 30, 0).unwrap()
                .and_local_timezone(Local).earliest().unwrap().to_rfc3339();
            let mut value = turn("grok-build", tokens, 0.0, 0.0, 1.0, None);
            value["timestamp"] = serde_json::json!(timestamp);
            value.to_string()
        };
        fs::write(session.join("updates.jsonl"), format!("{}\n{}\n",
            row(requested - Days::new(1), 23, 100.0), row(requested, 0, 200.0))).unwrap();

        let (_, rows) = query_daily_since("20260716", Some(&tmp.path().to_string_lossy()));
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].date, "2026-07-16");
        assert_eq!(rows[0].total_tokens, 200);
    }
}

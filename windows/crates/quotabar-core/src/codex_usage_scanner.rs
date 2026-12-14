//! Native Codex CLI session log scanner (ports upstream CodexLogUsageScanner).

use crate::claude_usage_scanner;
use crate::codex_pricing::{self, CodexCostInput};
use crate::log_usage_types::{
    DailyUsageRow, LogScanStatus, ModelDayUsage, cap_log_files_by_mtime,
    expand_tilde, host_query_response, local_day_key_from_offset, merge_daily_rows,
    log_scan_start, warn_unreadable_usage_file, UsageFileCache, USAGE_FILE_CACHE_MAX_FILES,
    ScanResultCache, contains_bytes, usage_scan_file_token, usage_scan_result_key,
};
use crate::model_pricing::{ModelPricing, default_pricing};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::io::{self, BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

static FILE_CACHE: Mutex<Option<UsageFileCache<CodexEvent>>> = Mutex::new(None);
static SCAN_RESULT_CACHE: Mutex<Option<ScanResultCache>> = Mutex::new(None);


#[derive(Clone)]
struct CodexEvent {
    timestamp: DateTime<Utc>,
    model: String,
    /// Dated Codex model used only to price `codex-auto-review` rows (#1085).
    pricing_model: Option<String>,
    input: i32,
    cached: i32,
    output: i32,
    reasoning: i32,
    total: i32,
    is_fast: bool,
    is_ultrafast: bool,
}

struct DiscoveredFile {
    path: PathBuf,
    size: u64,
    mtime: SystemTime,
}

pub fn query_daily_since(since_compact: &str, home_path: Option<&str>) -> (LogScanStatus, Vec<DailyUsageRow>) {
    let since = log_scan_start(since_compact);
    let pricing = default_pricing();
    let native = match scan_homes(&codex_homes(home_path), since, pricing) {
        Ok(rows) => rows,
        Err(_) => return (LogScanStatus::Incomplete, vec![]),
    };
    let pi = crate::pi_usage_scanner::query_daily_for_card("codex", since_compact);
    scan_status(merge_daily_rows(native, pi))
}

fn scan_status(rows: Vec<DailyUsageRow>) -> (LogScanStatus, Vec<DailyUsageRow>) {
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
    if v.get("isolatedHome").and_then(|flag| flag.as_bool()) == Some(true) {
        let daily = home_path.filter(|path| !path.trim().is_empty()).map(|path| {
            scan_homes(&[expand_tilde(path)], log_scan_start(since), default_pricing())
        }).unwrap_or_else(|| Ok(vec![]));
        let (status, daily) = match daily {
            Ok(rows) => scan_status(rows),
            Err(_) => (LogScanStatus::Incomplete, vec![]),
        };
        return host_query_response(status, daily);
    }
    let (status, daily) = query_daily_since(since, home_path);
    host_query_response(status, daily)
}

fn scan_homes(homes: &[PathBuf], since: DateTime<Utc>, pricing: &ModelPricing) -> io::Result<Vec<DailyUsageRow>> {
    let files = session_files(homes);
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
    let mut cached_event_files = Vec::new();
    {
        let mut guard = FILE_CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let cache = guard.get_or_insert_with(|| {
            UsageFileCache::with_heap_bytes(|entry| {
                entry.model.capacity()
                    + entry.pricing_model.as_ref().map_or(0, String::capacity)
            })
        });
        let mut scanned_paths = HashSet::new();
        for file in &files {
            if file_mtime_before(&file.mtime, since) {
                continue;
            }
            scanned_paths.insert(file.path.to_string_lossy().to_string());
            let file_events = cache.try_get_or_parse(&file.path, file.size, file.mtime, || {
                parse_file(&file.path).inspect_err(|_| warn_unreadable_usage_file(&file.path))
            })?;
            cached_event_files.push(file_events);
        }
        cache.finish_scan(
            &scanned_paths,
            |mtime| !file_mtime_before(mtime, since),
            USAGE_FILE_CACHE_MAX_FILES,
        );
    }
    let events = cached_event_files
        .iter()
        .flat_map(|events| events.iter().filter(|event| event.timestamp >= since));
    let rows = aggregate(dedup_events(events), since, pricing);
    ScanResultCache::store(&SCAN_RESULT_CACHE, result_key, &rows);
    Ok(rows)
}


fn codex_homes(home_path: Option<&str>) -> Vec<PathBuf> {
    let raw = home_path
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string)
        .or_else(|| std::env::var("CODEX_HOME").ok());
    if let Some(raw) = raw.filter(|s| !s.trim().is_empty()) {
        return raw
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(expand_tilde)
            .collect();
    }
    dirs::home_dir()
        .map(|h| vec![h.join(".codex")])
        .unwrap_or_default()
}

fn session_files(homes: &[PathBuf]) -> Vec<DiscoveredFile> {
    let default_home = dirs::home_dir().map(|home| home.join(".codex"));
    session_files_with_default(homes, default_home.as_deref())
}

fn session_files_with_default(homes: &[PathBuf], default_home: Option<&Path>) -> Vec<DiscoveredFile> {
    let default_home = default_home.and_then(|home| fs::canonicalize(home).ok());
    let mut homes: Vec<_> = homes.iter()
        .map(|home| fs::canonicalize(home).unwrap_or_else(|_| home.clone()))
        .collect();
    homes.sort_by_key(|home| Some(home) != default_home.as_ref());
    let mut files = Vec::new();
    let mut seen_relative: HashSet<(String, String)> = HashSet::new();
    let mut seen_dirs = HashSet::new();
    let mut seen_rollouts = HashSet::new();
    let mut seen_files = HashSet::new();
    for home_resolved in homes {
        let mut home_files = Vec::new();
        for sub in ["sessions", "archived_sessions"] {
            let dir = home_resolved.join(sub);
            let dir = fs::canonicalize(&dir).unwrap_or(dir);
            if !dir.is_dir() || !seen_dirs.insert(dir.clone()) {
                continue;
            }
            let home_key = home_resolved.to_string_lossy().to_string();
            collect_session_files(&dir, &dir, &home_key, sub, &mut home_files, &mut seen_relative);
        }
        if !home_resolved.join("sessions").is_dir() && !home_resolved.join("archived_sessions").is_dir()
            && seen_dirs.insert(home_resolved.clone())
        {
            let home_key = home_resolved.to_string_lossy().to_string();
            collect_session_files(
                &home_resolved,
                &home_resolved,
                &home_key,
                "",
                &mut home_files,
                &mut seen_relative,
            );
        }
        for file in home_files {
            let filename = file.path.file_name().unwrap_or_default().to_string_lossy();
            let name = filename.strip_suffix(".zst").unwrap_or(&filename);
            let is_rollout = name.starts_with("rollout-");
            if is_rollout && seen_rollouts.contains(name) {
                continue;
            }
            if let Ok(identity) = same_file::Handle::from_path(&file.path) {
                if !seen_files.insert(identity) {
                    continue;
                }
            }
            if is_rollout {
                seen_rollouts.insert(name.to_owned());
            }
            files.push(file);
        }
    }
    cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);
    files.sort_by(|a, b| a.path.cmp(&b.path));
    files
}

fn collect_session_files(
    root: &Path,
    dir: &Path,
    home_key: &str,
    source: &str,
    out: &mut Vec<DiscoveredFile>,
    seen: &mut HashSet<(String, String)>,
) {
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<_> = rd.flatten().collect();
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        let path = entry.path();
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            collect_session_files(root, &path, home_key, source, out, seen);
        } else if path.extension().is_some_and(|e| e == "jsonl")
            || path.file_name().is_some_and(|name| name.as_encoded_bytes().ends_with(b".jsonl.zst"))
        {
            // Dedup by home + path relative to resolved sessions root (symlink-safe).
            let rel = path
                .strip_prefix(root)
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_else(|_| path.to_string_lossy().to_string());
            let logical_path = rel.strip_suffix(".zst").unwrap_or(&rel);
            let key = (home_key.to_string(), logical_path.to_owned());
            if source == "archived_sessions" && seen.contains(&key) {
                continue;
            }
            if !seen.insert(key) {
                continue;
            }
            if let Ok(meta) = entry.metadata() {
                out.push(DiscoveredFile {
                    path,
                    size: meta.len(),
                    mtime: meta.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                });
            }
        }
    }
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

#[derive(Clone, Default)]
struct RawUsage {
    input: i32,
    cached: i32,
    output: i32,
    reasoning: i32,
    total: i32,
}

impl RawUsage {
    fn from_json(json: &serde_json::Map<String, Value>) -> Self {
        fn int(json: &serde_json::Map<String, Value>, keys: &[&str]) -> i32 {
            for key in keys {
                if let Some(v) = json.get(*key) {
                    return crate::log_usage_types::bounded_token_json(Some(v));
                }
            }
            0
        }
        let input = int(json, &["input_tokens", "prompt_tokens", "input"]);
        let cached = int(json, &["cached_input_tokens", "cache_read_input_tokens", "cached_tokens"]);
        let output = int(json, &["output_tokens", "completion_tokens", "output"]);
        let reasoning = int(json, &["reasoning_output_tokens", "reasoning_tokens"]);
        let reported = int(json, &["total_tokens"]);
        let recomputed = input + output + reasoning;
        let total = if reported > 0 || recomputed == 0 {
            reported
        } else {
            recomputed
        };
        Self {
            input,
            cached,
            output,
            reasoning,
            total,
        }
    }

    fn equal_counts(&self, other: &RawUsage) -> bool {
        self.input == other.input
            && self.cached == other.cached
            && self.output == other.output
            && self.reasoning == other.reasoning
            && self.total == other.total
    }

    fn subtracting(&self, previous: Option<&RawUsage>) -> RawUsage {
        let p = previous.cloned().unwrap_or_default();
        RawUsage {
            input: (self.input - p.input).max(0),
            cached: (self.cached - p.cached).max(0),
            output: (self.output - p.output).max(0),
            reasoning: (self.reasoning - p.reasoning).max(0),
            total: (self.total - p.total).max(0),
        }
    }
}

/// Child-session replay gate (upstream OpenUsage 0.7.6 #1001).
#[derive(Clone, Copy)]
enum ChildReplayGate {
    UntilStartedAt(i64),
    UntilSelfTimedTaskStarted,
}

impl ChildReplayGate {
    fn is_cleared(self, started_at: f64, line_timestamp: Option<&str>) -> bool {
        match self {
            ChildReplayGate::UntilStartedAt(gate) => started_at >= gate as f64,
            ChildReplayGate::UntilSelfTimedTaskStarted => {
                let Some(raw) = line_timestamp.map(str::trim).filter(|s| !s.is_empty()) else {
                    return false;
                };
                let Some(line_dt) = claude_usage_scanner::parse_iso_timestamp(raw) else {
                    return false;
                };
                started_at >= line_dt.timestamp() as f64
            }
        }
    }
}

fn has_non_null_value(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::String(s)) => !s.trim().is_empty(),
        Some(_) => true,
    }
}

fn is_child_session_meta(payload: &serde_json::Map<String, Value>) -> bool {
    if has_non_null_value(payload.get("forked_from_id")) {
        return true;
    }
    if has_non_null_value(payload.get("parent_thread_id")) {
        return true;
    }
    if payload.get("thread_source").and_then(|t| t.as_str()) == Some("subagent") {
        return true;
    }
    if let Some(source) = payload.get("source").and_then(|s| s.as_object()) {
        if has_non_null_value(source.get("subagent")) {
            return true;
        }
    }
    false
}

fn service_tier_in_payload(payload: &serde_json::Map<String, Value>) -> Option<String> {
    let settings = payload.get("thread_settings").and_then(|s| s.as_object());
    for value in [
        settings.and_then(|s| s.get("service_tier")),
        payload.get("service_tier"),
    ] {
        if let Some(text) = value.and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            return Some(text.to_string());
        }
    }
    None
}

fn parse_file(path: &Path) -> io::Result<Vec<CodexEvent>> {
    // Match event names rather than exact compact JSON so whitespace changes in the
    // producer cannot make every line invisible to the scanner.
    let turn_marker = br#""turn_context""#;
    let token_marker = br#""token_count""#;
    let session_meta_marker = br#""session_meta""#;
    let task_started_marker = br#""task_started""#;
    let thread_settings_marker = br#""thread_settings_applied""#;

    let mut events = Vec::new();
    let mut previous_totals: Option<RawUsage> = None;
    let mut current_model: Option<String> = None;
    let mut current_tier_is_fast = false;
    let mut current_tier_is_ultrafast = false;
    let mut saw_session_meta = false;
    let mut replay_gate: Option<ChildReplayGate> = None;

    let mut parse_line = |line: &[u8]| -> io::Result<()> {
        let is_turn = contains_bytes(line, turn_marker);
        let is_session_meta = !saw_session_meta && contains_bytes(line, session_meta_marker);
        let is_task_started = replay_gate.is_some() && contains_bytes(line, task_started_marker);
        let is_thread_settings = contains_bytes(line, thread_settings_marker);
        if !is_turn
            && !is_session_meta
            && !is_task_started
            && !is_thread_settings
            && !contains_bytes(line, token_marker)
        {
            return Ok(());
        }
        let v = serde_json::from_slice::<Value>(line)
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
        let Some(obj) = v.as_object() else {
            return Ok(());
        };
        let typ = obj.get("type").and_then(|t| t.as_str()).unwrap_or("");
        let payload = obj.get("payload").and_then(|p| p.as_object());

        if typ == "turn_context" {
            if let Some(p) = payload {
                if let Some(model) = model_name_in_map(p) {
                    current_model = Some(model);
                }
            }
            return Ok(());
        }
        if typ == "session_meta" && !saw_session_meta {
            saw_session_meta = true;
            if let Some(p) = payload {
                if is_child_session_meta(p) {
                    if let Some(timestamp_raw) = obj.get("timestamp").and_then(|t| t.as_str()) {
                        if let Some(created) =
                            claude_usage_scanner::parse_iso_timestamp(timestamp_raw.trim())
                        {
                            replay_gate = Some(ChildReplayGate::UntilStartedAt(created.timestamp()));
                        } else {
                            replay_gate = Some(ChildReplayGate::UntilSelfTimedTaskStarted);
                        }
                    } else {
                        replay_gate = Some(ChildReplayGate::UntilSelfTimedTaskStarted);
                    }
                }
            }
            return Ok(());
        }
        if is_thread_settings
            && typ == "event_msg"
            && payload
                .and_then(|p| p.get("type"))
                .and_then(|t| t.as_str())
                == Some("thread_settings_applied")
        {
            if let Some(p) = payload {
                if let Some(tier) = service_tier_in_payload(p) {
                    current_tier_is_ultrafast = tier == "ultrafast";
                    current_tier_is_fast = !current_tier_is_ultrafast
                        && (tier == "fast" || tier == "priority");
                }
            }
            return Ok(());
        }
        if typ != "event_msg" {
            return Ok(());
        }
        let Some(p) = payload else {
            return Ok(());
        };
        let payload_type = p.get("type").and_then(|t| t.as_str()).unwrap_or("");
        if payload_type == "task_started" {
            if let Some(gate) = replay_gate {
                if let Some(started_at) = p
                    .get("started_at")
                    .and_then(|n| n.as_f64().or_else(|| n.as_i64().map(|i| i as f64)))
                {
                    let line_ts = obj.get("timestamp").and_then(|t| t.as_str());
                    if gate.is_cleared(started_at, line_ts) {
                        replay_gate = None;
                    }
                }
            }
            return Ok(());
        }
        if payload_type != "token_count" {
            return Ok(());
        }
        let Some(timestamp_raw) = obj.get("timestamp").and_then(|t| t.as_str()) else {
            return Ok(());
        };
        let Some(timestamp) = claude_usage_scanner::parse_iso_timestamp(timestamp_raw.trim()) else {
            return Ok(());
        };
        let info = p.get("info").and_then(|i| i.as_object());
        let totals = info
            .and_then(|i| i.get("total_token_usage"))
            .and_then(|u| u.as_object())
            .map(RawUsage::from_json);

        if replay_gate.is_some() {
            if let Some(t) = totals {
                previous_totals = Some(t);
            }
            return Ok(());
        }

        if let (Some(t), Some(prev)) = (&totals, &previous_totals) {
            if t.equal_counts(prev) {
                return Ok(());
            }
        }

        let usage = if let Some(info) = info {
            if let Some(last) = info.get("last_token_usage").and_then(|u| u.as_object()) {
                RawUsage::from_json(last)
            } else if let Some(ref t) = totals {
                t.subtracting(previous_totals.as_ref())
            } else {
                return Ok(());
            }
        } else {
            return Ok(());
        };
        if let Some(ref t) = totals {
            previous_totals = Some(t.clone());
        }
        if usage.input <= 0 && usage.cached <= 0 && usage.output <= 0 && usage.reasoning <= 0 {
            return Ok(());
        }
        let parsed_model = model_name_in_map(p).or_else(|| info.and_then(model_name_in_map));
        let model = resolve_model(parsed_model, &mut current_model);
        let pricing_model = if model == AUTO_REVIEW_MODEL {
            if timestamp.timestamp() >= AUTO_REVIEW_FREE_SINCE_UNIX {
                None
            } else {
                Some(auto_review_fallback(&event_day_key(&timestamp)))
            }
        } else if model == RESERVE_MODEL {
            Some(RESERVE_PRICING_MODEL.to_string())
        } else {
            None
        };
        let cached = usage.cached.min(usage.input);
        events.push(CodexEvent {
            timestamp,
            model,
            pricing_model,
            input: usage.input,
            cached,
            output: usage.output,
            reasoning: usage.reasoning,
            total: usage.total,
            is_fast: current_tier_is_fast,
            is_ultrafast: current_tier_is_ultrafast,
        });
        Ok(())
    };

    if path.extension().is_some_and(|extension| extension == "zst") {
        let mut failure = None;
        quotabar_engine::scan::reader::read_zstd_lines(path, |line| match parse_line(line) {
            Ok(()) => true,
            Err(error) => {
                failure = Some(error);
                false
            }
        })?;
        if let Some(error) = failure {
            return Err(error);
        }
    } else {
        let mut reader = BufReader::new(fs::File::open(path)?);
        let mut buffer = Vec::new();
        while reader.read_until(b'\n', &mut buffer)? != 0 {
            parse_line(&buffer)?;
            buffer.clear();
        }
    }
    Ok(events)
}

fn model_name_in_map(json: &serde_json::Map<String, Value>) -> Option<String> {
    for key in ["model", "model_name"] {
        if let Some(text) = json.get(key).and_then(|v| v.as_str()) {
            let t = text.trim();
            if !t.is_empty() {
                return Some(t.to_string());
            }
        }
    }
    json.get("metadata")
        .and_then(|m| m.get("model"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn resolve_model(parsed: Option<String>, current_model: &mut Option<String>) -> String {
    if let Some(parsed) = parsed {
        *current_model = Some(parsed.clone());
        return parsed;
    }
    current_model.clone().unwrap_or_else(|| {
        let fallback = "gpt-5".to_string();
        *current_model = Some(fallback.clone());
        fallback
    })
}

pub const AUTO_REVIEW_MODEL: &str = "codex-auto-review";
/// Guardian auto-review stopped billing API tokens on 2026-10-06T00:00:00Z (#1362).
pub const AUTO_REVIEW_FREE_SINCE_UNIX: i64 = 1_791_244_800;
const RESERVE_MODEL: &str = "gpt-reserve";
const RESERVE_PRICING_MODEL: &str = "gpt-5.6-luna";

/// `codex-auto-review` release timeline (newest first). A line dated on/after a
/// release prices as that Codex model; the usage slug stays `codex-auto-review`.
const AUTO_REVIEW_FALLBACKS: &[(&str, &str)] = &[
    ("2026-07-09", "gpt-5.6-luna"),
    ("2026-04-23", "gpt-5.5"),
    ("2026-03-05", "gpt-5.4"),
    ("2026-02-05", "gpt-5.3-codex"),
    ("2025-12-11", "gpt-5.2-codex"),
    ("2025-11-13", "gpt-5.1-codex"),
    ("2025-09-15", "gpt-5-codex"),
    ("2025-08-07", "gpt-5"),
];

pub(crate) fn event_day_key(ts: &DateTime<Utc>) -> String {
    ts.format("%Y-%m-%d").to_string()
}

pub(crate) fn auto_review_fallback(date: &str) -> String {
    if date.len() != 10 || !date.as_bytes().iter().enumerate().all(|(i, b)| {
        if i == 4 || i == 7 {
            *b == b'-'
        } else {
            b.is_ascii_digit()
        }
    }) {
        return "gpt-5".to_string();
    }
    AUTO_REVIEW_FALLBACKS
        .iter()
        .find(|(released, _)| date >= *released)
        .map(|(_, model)| (*model).to_string())
        .unwrap_or_else(|| "gpt-5".to_string())
}

fn dedup_events<'a>(events: impl IntoIterator<Item = &'a CodexEvent>) -> Vec<&'a CodexEvent> {
    let mut seen: HashSet<(i128, &str, Option<&str>, i32, i32, i32, i32)> = HashSet::new();
    let mut out = Vec::new();
    for e in events {
        let key = (
            i128::from(e.timestamp.timestamp()) * 1_000_000_000
                + i128::from(e.timestamp.timestamp_subsec_nanos()),
            e.model.as_str(),
            e.pricing_model.as_deref(),
            e.input,
            e.cached,
            e.output,
            e.reasoning,
        );
        if seen.insert(key) {
            out.push(e);
        }
    }
    out
}

fn aggregate<'a>(events: impl IntoIterator<Item = &'a CodexEvent>, since: DateTime<Utc>, pricing: &ModelPricing) -> Vec<DailyUsageRow> {
    let mut tokens_by_day: BTreeMap<String, i64> = BTreeMap::new();
    let mut cost_by_day: BTreeMap<String, f64> = BTreeMap::new();
    let mut models_by_day: BTreeMap<String, BTreeMap<String, (i64, Option<f64>)>> = BTreeMap::new();
    let mut input_by_day: BTreeMap<String, i64> = BTreeMap::new();
    let mut output_by_day: BTreeMap<String, i64> = BTreeMap::new();

    for event in events {
        if event.timestamp < since {
            continue;
        }
        let day = local_day_key_from_offset(&event.timestamp);
        let cost = if event.model == AUTO_REVIEW_MODEL && event.pricing_model.is_none() {
            Some(0.0)
        } else {
            let pricing_model = event.pricing_model.as_deref().unwrap_or(&event.model);
            codex_pricing::estimated_cost_dollars_at(
                pricing,
                &CodexCostInput {
                    model: pricing_model,
                    input: event.input,
                    cached: event.cached,
                    output: event.output,
                    reasoning: event.reasoning,
                    is_fast: event.is_fast,
                    is_ultrafast: event.is_ultrafast,
                },
                Some(event.timestamp.with_timezone(&Utc)),
            )
        };
        let total = if event.total > 0 {
            i64::from(event.total)
        } else {
            i64::from((event.input - event.cached).max(0))
                + i64::from(event.cached) + i64::from(event.output) + i64::from(event.reasoning)
        };
        *tokens_by_day.entry(day.clone()).or_default() += total;
        if let Some(cost) = cost {
            *cost_by_day.entry(day.clone()).or_default() += cost;
        }
        *input_by_day.entry(day.clone()).or_default() += i64::from(event.input);
        *output_by_day.entry(day.clone()).or_default() += i64::from(event.output) + i64::from(event.reasoning);
        let slot = models_by_day.entry(day.clone()).or_default();
        let e = slot.entry(event.model.clone()).or_default();
        e.0 += total;
        if let Some(cost) = cost {
            *e.1.get_or_insert(0.0) += cost;
        }
    }

    tokens_by_day
        .keys()
        .rev()
        .cloned()
        .map(|day| {
            let total_cost = cost_by_day.get(&day).copied();
            let models: BTreeMap<String, ModelDayUsage> = models_by_day
                .get(&day)
                .map(|m| {
                    m.iter()
                        .map(|(name, (tokens, cost))| {
                            (
                                name.clone(),
                                ModelDayUsage {
                                    input_tokens: 0,
                                    output_tokens: *tokens,
                                    cache_creation_tokens: 0,
                                    cache_read_tokens: 0,
                                    total_tokens: *tokens,
                                    total_cost: *cost,
                                },
                            )
                        })
                        .collect()
                })
                .unwrap_or_default();
            DailyUsageRow {
                date: day.clone(),
                input_tokens: *input_by_day.get(&day).unwrap_or(&0),
                output_tokens: *output_by_day.get(&day).unwrap_or(&0),
                cache_creation_tokens: 0,
                cache_read_tokens: 0,
                total_tokens: *tokens_by_day.get(&day).unwrap_or(&0),
                total_cost,
                cost_usd: total_cost,
                models,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::log_usage_types::since_local_midnight;
    use serde_json::json;

    #[test]
    fn isolated_history_starts_on_the_requested_local_day() {
        use chrono::{Days, Local, NaiveDate};
        let root = tempfile::tempdir().unwrap();
        let sessions = root.path().join("sessions");
        fs::create_dir_all(&sessions).unwrap();
        let day = Local::now().date_naive() - Days::new(2);
        let row = |day: NaiveDate, hour, tokens| {
            let timestamp = day.and_hms_opt(hour, 30, 0).unwrap()
                .and_local_timezone(Local).earliest().unwrap().to_rfc3339();
            json!({"timestamp": timestamp, "type": "event_msg", "payload": {
                "type": "token_count", "info": {"last_token_usage": {"input_tokens": tokens}}
            }})
        };
        let previous = row(day - Days::new(1), 23, 500);
        let first = row(day, 0, 100);
        let context = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
        fs::write(sessions.join("example.jsonl"), format!("{context}\n{previous}\n{first}\n")).unwrap();
        let opts = json!({"since": day.format("%Y%m%d").to_string(), "homePath": root.path(), "isolatedHome": true});

        let result: Value = serde_json::from_str(&query_daily_host_json(&opts.to_string())).unwrap();
        let daily = result["data"]["daily"].as_array().unwrap();
        assert_eq!(daily.len(), 1);
        assert_eq!(daily[0]["date"], day.to_string());
        assert_eq!(daily[0]["totalTokens"], 100);
    }

    #[test]
    fn partial_accounting_record_does_not_publish_a_smaller_day() {
        let root = tempfile::tempdir().unwrap();
        let sessions = root.path().join("sessions");
        fs::create_dir_all(&sessions).unwrap();
        let log = sessions.join("rollout.jsonl");
        let record = |timestamp: DateTime<Utc>, tokens| json!({
            "timestamp": timestamp, "type": "event_msg", "payload": {
                "type": "token_count", "info": {"last_token_usage": {"input_tokens": tokens}}
            }
        });
        let now = Utc::now() - chrono::Duration::minutes(5);
        let first = record(now, 100);
        let second = record(now + chrono::Duration::seconds(1), 200);
        let options = json!({
            "since": "20260601", "homePath": root.path(), "isolatedHome": true
        }).to_string();
        let query = || serde_json::from_str::<Value>(&query_daily_host_json(&options)).unwrap();

        fs::write(&log, format!("{first}\n{}", second.to_string().trim_end_matches('}'))).unwrap();
        assert_eq!(query()["status"], "incomplete");
        fs::write(&log, format!("{first}\n{second}")).unwrap();
        assert_eq!(query()["data"]["daily"][0]["totalTokens"], 300);
    }

    #[test]
    fn compressed_rollout_keeps_its_tokens_after_archiving() {
        use base64::Engine;
        let root = tempfile::tempdir().unwrap();
        let archived = root.path().join("archived_sessions");
        let sessions = root.path().join("sessions");
        fs::create_dir_all(&archived).unwrap();
        fs::create_dir_all(&sessions).unwrap();
        let archive = archived.join("rollout-fixture.jsonl.zst");
        // The single JSONL record below was encoded with zstd, with no final newline.
        let bytes = base64::engine::general_purpose::STANDARD.decode(concat!(
            "KLUv/QRYpQMAsscYGoC3OqQbq97uDmIbMoqcZUjLqPttFNTCzBgBMcZoTj/2kgnQu9dWOtTzse6hdosc6",
            "llhpZf3emyAFhtYQz1hGZJse/nhFOrFB76eW9IvF2RqphomUBjiGMI4ea5vatuxSn0YBAA3uYcz/32OIQRCRQHiJA7a",
        )).unwrap();
        fs::write(&archive, &bytes).unwrap();
        let scan = || scan_homes(&[root.path().to_path_buf()], log_scan_start("20261201"), default_pricing());
        let archived_rows = scan().unwrap();
        assert_eq!(archived_rows.iter().map(|row| row.total_tokens).sum::<i64>(), 821);

        let live = sessions.join("rollout-fixture.jsonl");
        fs::write(&live, r#"{"timestamp":"2026-12-13T16:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":800,"output_tokens":21}}}}"#).unwrap();
        assert_eq!(session_files(&[root.path().to_path_buf()]).len(), 1);
        assert_eq!(scan().unwrap()[0].total_tokens, 821);
    }

    #[test]
    fn unpriced_codex_models_still_contribute_to_daily_tokens() {
        let timestamp = Utc::now();
        let entry = CodexEvent {
            timestamp,
            model: "codex-fixture-unpriced".to_owned(),
            pricing_model: None,
            input: 100,
            cached: 20,
            output: 5,
            reasoning: 0,
            total: 105,
            is_fast: false,
            is_ultrafast: false,
        };
        let rows = aggregate([&entry], timestamp, default_pricing());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, 105);
        assert_eq!(rows[0].total_cost, None);
        assert_eq!(rows[0].models["codex-fixture-unpriced"].total_cost, None);
    }

    #[test]
    fn whitespace_formatted_event_lines_are_scanned() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("whitespace.jsonl");
        let timestamp = Utc::now().to_rfc3339();
        fs::write(
            &path,
            format!(
                "{{ \"type\" : \"turn_context\", \"payload\" : {{ \"model\" : \"gpt-5\" }} }}\n\
                 {{ \"timestamp\" : \"{timestamp}\", \"type\" : \"event_msg\", \"payload\" : {{ \"type\" : \"token_count\", \"info\" : {{ \"last_token_usage\" : {{ \"input_tokens\" : 10, \"output_tokens\" : 4 }} }} }} }}\n"
            ),
        )
        .unwrap();
        let events = parse_file(&path).unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].input, 10);
        assert_eq!(events[0].output, 4);
    }

    #[test]
    fn child_session_meta_null_parents_are_root() {
        let payload = json!({
            "forked_from_id": null,
            "parent_thread_id": null,
            "thread_source": "cli"
        });
        let obj = payload.as_object().unwrap();
        assert!(!is_child_session_meta(obj));
    }

    #[test]
    fn child_session_meta_detects_subagent_and_fork() {
        let fork = json!({"forked_from_id": "abc"}).as_object().cloned().unwrap();
        assert!(is_child_session_meta(&fork));
        let sub = json!({"thread_source": "subagent"}).as_object().cloned().unwrap();
        assert!(is_child_session_meta(&sub));
        let nested = json!({"source": {"subagent": "worker"}})
            .as_object()
            .cloned()
            .unwrap();
        assert!(is_child_session_meta(&nested));
    }

    #[test]
    fn equal_counts_detects_stale_snapshot() {
        let a = RawUsage {
            input: 10,
            cached: 2,
            output: 3,
            reasoning: 1,
            total: 16,
        };
        let b = a.clone();
        assert!(a.equal_counts(&b));
        let mut c = a.clone();
        c.output = 4;
        assert!(!a.equal_counts(&c));
    }

    #[test]
    fn session_files_include_sessions_and_skip_archived_dupes() {
        let root = std::env::temp_dir().join(format!(
            "quotabar-codex-sessions-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        let sessions = root.join("sessions");
        let archived = root.join("archived_sessions");
        fs::create_dir_all(&sessions).unwrap();
        fs::create_dir_all(&archived).unwrap();
        fs::write(sessions.join("a.jsonl"), "{}\n").unwrap();
        fs::write(archived.join("a.jsonl"), "{}\n").unwrap();
        fs::write(archived.join("b.jsonl"), "{}\n").unwrap();

        let files = session_files(&[root.clone()]);
        let names: HashSet<_> = files
            .iter()
            .map(|f| f.path.file_name().unwrap().to_string_lossy().to_string())
            .collect();
        assert!(names.contains("a.jsonl"));
        assert!(names.contains("b.jsonl"));
        assert_eq!(files.len(), 2, "archived duplicate of sessions/a.jsonl skipped");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn multi_home_readout_prefers_default_rollouts_and_counts_distinct_archives() {
        let root = tempfile::tempdir().unwrap();
        let default = root.path().join(".codex");
        let managed = root.path().join("managed");
        for dir in [default.join("sessions"), managed.join("sessions"), managed.join("archived_sessions")] {
            fs::create_dir_all(dir).unwrap();
        }
        let timestamp = Utc::now().to_rfc3339();
        let log = |path: PathBuf, model: &str, input: i32| {
            let turn = json!({"type": "turn_context", "payload": {"model": model}});
            let event = json!({
                "timestamp": timestamp, "type": "event_msg",
                "payload": {"type": "token_count", "info": {
                    "last_token_usage": {"input_tokens": input, "output_tokens": 10}
                }}
            });
            fs::write(path, format!("{turn}\n{event}\n")).unwrap();
        };
        let canonical = default.join("sessions/rollout-shared.jsonl");
        log(canonical.clone(), "gpt-5", 100);
        log(managed.join("sessions/rollout-shared.jsonl"), "gpt-5", 1_000);
        fs::hard_link(&canonical, managed.join("sessions/hardlink.jsonl")).unwrap();
        log(managed.join("archived_sessions/rollout-own.jsonl"), "gpt-5-mini", 200);
        let alias = default.join(".");
        let files = session_files_with_default(&[managed.clone(), alias, default.clone()], Some(&default));
        assert_eq!(files.len(), 2);
        assert!(files.iter().any(|file| file.path == fs::canonicalize(&canonical).unwrap()));
        let parsed: Vec<_> = files.iter().flat_map(|file| parse_file(&file.path).unwrap()).collect();
        let rows = aggregate(
            dedup_events(parsed.iter()),
            since_local_midnight(1),
            default_pricing(),
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 300);
        assert_eq!(rows[0].output_tokens, 20);
        assert_eq!(rows[0].total_tokens, 320);
        assert!((rows[0].total_cost.unwrap() - 0.000295).abs() < 1e-9);
        assert_eq!(rows[0].models["gpt-5"].total_tokens, 110);
        assert_eq!(rows[0].models["gpt-5-mini"].total_tokens, 210);
        let isolated = scan_homes(&[default], since_local_midnight(1), default_pricing()).unwrap();
        assert_eq!(isolated[0].total_tokens, 110);
        assert!(!isolated[0].models.contains_key("gpt-5-mini"));
    }

    #[test]
    fn auto_review_keeps_slug_and_uses_dated_pricing_model() {
        let mut current = None;
        assert_eq!(
            resolve_model(Some("codex-auto-review".into()), &mut current),
            "codex-auto-review"
        );
        assert_eq!(auto_review_fallback("2026-07-09"), "gpt-5.6-luna");
        assert_eq!(auto_review_fallback("2026-04-23"), "gpt-5.5");
        assert_eq!(auto_review_fallback("2026-02-05"), "gpt-5.3-codex");
        assert_eq!(auto_review_fallback("2025-08-01"), "gpt-5");
        assert_eq!(auto_review_fallback("bogus"), "gpt-5");

        let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
        let rows = aggregate(
            &[CodexEvent {
                timestamp: ts,
                model: AUTO_REVIEW_MODEL.into(),
                pricing_model: Some("gpt-5.5".into()),
                input: 1000,
                cached: 0,
                output: 100,
                reasoning: 0,
                total: 1100,
                is_fast: false,
                is_ultrafast: false,
            }],
            ts,
            &ModelPricing::from_bundled(),
        );
        assert_eq!(rows.len(), 1);
        assert!(rows[0].models.contains_key("codex-auto-review"));
        assert!(!rows[0].models.contains_key("gpt-5.5"));
        assert!(rows[0].total_cost.unwrap_or(0.0) > 0.0);

        let free_ts = DateTime::<Utc>::from_timestamp(AUTO_REVIEW_FREE_SINCE_UNIX, 0).expect("free_ts");
        let free_rows = aggregate(
            &[CodexEvent {
                timestamp: free_ts,
                model: AUTO_REVIEW_MODEL.into(),
                pricing_model: None,
                input: 1000,
                cached: 0,
                output: 100,
                reasoning: 0,
                total: 1100,
                is_fast: false,
                is_ultrafast: false,
            }],
            free_ts,
            &ModelPricing::from_bundled(),
        );
        assert_eq!(free_rows.len(), 1);
        assert_eq!(free_rows[0].total_tokens, 1100);
        assert_eq!(free_rows[0].total_cost, Some(0.0));
        assert_eq!(
            free_rows[0].models.get("codex-auto-review").and_then(|m| m.total_cost),
            Some(0.0)
        );
    }

    #[test]
    fn reserve_keeps_slug_and_prices_at_luna() {
        let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
        let rows = aggregate(
            &[CodexEvent {
                timestamp: ts,
                model: RESERVE_MODEL.into(),
                pricing_model: Some(RESERVE_PRICING_MODEL.into()),
                input: 1000,
                cached: 0,
                output: 100,
                reasoning: 0,
                total: 1100,
                is_fast: false,
                is_ultrafast: false,
            }],
            ts,
            &ModelPricing::from_bundled(),
        );
        assert_eq!(rows.len(), 1);
        assert!(rows[0].models.contains_key("gpt-reserve"));
        assert!(!rows[0].models.contains_key("gpt-5.6-luna"));
        assert!(rows[0].total_cost.unwrap_or(0.0) > 0.0);
    }
}

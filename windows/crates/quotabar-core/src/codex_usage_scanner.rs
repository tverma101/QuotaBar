//! Native Codex CLI session log scanner (ports upstream CodexLogUsageScanner).

use crate::claude_usage_scanner;
use crate::codex_pricing::{self, CodexCostInput};
use crate::log_usage_types::{
    DailyUsageRow, LogScanStatus, ModelDayUsage, cap_log_files_by_mtime,
    expand_tilde, for_each_line, host_query_response, local_day_key_from_offset, merge_daily_rows,
    since_from_compact, warn_unreadable_usage_file, UsageFileCache,
    USAGE_FILE_CACHE_MAX_FILES, ScanResultCache, contains_bytes, usage_file_fingerprint,
    usage_scan_file_token_with_fingerprint, usage_scan_result_key,
};
use crate::model_pricing::{ModelPricing, default_pricing};
use chrono::{DateTime, Utc};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::fs;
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
    let since = parse_since(since_compact);
    let pricing = default_pricing();
    let native = scan_since(since, home_path, pricing).unwrap_or_default();
    let pi = crate::pi_usage_scanner::query_daily_for_card("codex", since_compact);
    let rows = merge_daily_rows(native, pi);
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
        let daily = home_path.filter(|path| !path.trim().is_empty()).and_then(|path| {
            scan_homes_since(&[expand_tilde(path)], parse_since(since), default_pricing())
        }).unwrap_or_default();
        let status = if daily.is_empty() { LogScanStatus::NoData } else { LogScanStatus::Ok };
        return host_query_response(status, daily);
    }
    let (status, daily) = query_daily_since(since, home_path);
    host_query_response(status, daily)
}

/// The queried `YYYYMMDD` is a local calendar date (plugins format it from
/// their local today), so its cutoff is that date's local midnight. Missing
/// or impossible dates fall back to a bounded 30-day-back local window.
fn parse_since(since: &str) -> DateTime<Utc> {
    since_from_compact(since, 30)
}

fn scan_since(since: DateTime<Utc>, home_path: Option<&str>, pricing: &ModelPricing) -> Option<Vec<DailyUsageRow>> {
    scan_homes_since(&codex_homes(home_path), since, pricing)
}

#[cfg(test)]
fn scan_homes(homes: &[PathBuf], days_back: i32, pricing: &ModelPricing) -> Option<Vec<DailyUsageRow>> {
    scan_homes_since(homes, crate::log_usage_types::since_local_midnight(days_back), pricing)
}

fn scan_homes_since(homes: &[PathBuf], since: DateTime<Utc>, pricing: &ModelPricing) -> Option<Vec<DailyUsageRow>> {
    let files = session_files(homes);
    if files.is_empty() {
        return None;
    }
    let fingerprinted: Vec<_> = files
        .iter()
        .filter(|file| !file_mtime_before(&file.mtime, since))
        .map(|file| (file, usage_file_fingerprint(&file.path, file.size)))
        .collect();
    let result_key = usage_scan_result_key(
        since,
        pricing.revision(),
        fingerprinted.iter().map(|(file, fingerprint)| {
            usage_scan_file_token_with_fingerprint(&file.path, file.size, file.mtime, *fingerprint)
        }),
    );
    if let Some(rows) = ScanResultCache::lookup(&SCAN_RESULT_CACHE, &result_key) {
        return Some(rows);
    }
    let mut cached_event_files = Vec::new();
    if let Ok(mut guard) = FILE_CACHE.lock() {
        let cache = guard.get_or_insert_with(|| {
            UsageFileCache::with_heap_bytes(|entry| {
                entry.model.capacity()
                    + entry.pricing_model.as_ref().map_or(0, String::capacity)
            })
        });
        let mut scanned_paths = HashSet::new();
        for (file, fingerprint) in &fingerprinted {
            scanned_paths.insert(file.path.to_string_lossy().to_string());
            let file_events = cache.get_or_parse_with_fingerprint(
                &file.path,
                file.size,
                file.mtime,
                *fingerprint,
                || parse_file(&file.path),
            );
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
    Some(rows)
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
        // No `sessions/` or `archived_sessions/` directory means this home holds no
        // rollouts (router homes carry auth + plugins only). Walking the whole home
        // would churn unrelated trees on every scan and could attribute stray JSONL
        // outside the session dirs to Codex spend; Swift discovery skips such homes.
        for file in home_files {
            let name = file.path.file_name().unwrap_or_default().to_string_lossy();
            let base_name = rollout_base_name(&name);
            let is_rollout = base_name.starts_with("rollout-");
            if is_rollout && seen_rollouts.contains(base_name) {
                continue;
            }
            if let Ok(identity) = same_file::Handle::from_path(&file.path) {
                if !seen_files.insert(identity) {
                    continue;
                }
            }
            if is_rollout {
                seen_rollouts.insert(base_name.to_string());
            }
            files.push(file);
        }
    }
    cap_log_files_by_mtime(&mut files, |f| f.mtime, |f| f.size);
    files.sort_by(|a, b| a.path.cmp(&b.path));
    files
}

/// Codex compresses finished rollouts to `.jsonl.zst`; the compressed form is the same
/// rollout as the plain `.jsonl` name, so dedup keys use the stripped base name.
fn rollout_base_name(name: &str) -> &str {
    name.strip_suffix(".jsonl.zst")
        .or_else(|| name.strip_suffix(".jsonl"))
        .unwrap_or(name)
}

fn is_zstd_log(path: &Path) -> bool {
    path.file_name()
        .is_some_and(|name| name.to_string_lossy().ends_with(".jsonl.zst"))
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
        } else if path.extension().is_some_and(|e| e == "jsonl") || is_zstd_log(&path) {
            // Dedup by home + path relative to resolved sessions root (symlink-safe).
            // A `.jsonl.zst` archive keys like its plain `.jsonl` twin, so a compressed
            // copy never shadows or duplicates the same rollout in sessions/archived.
            let rel = path
                .strip_prefix(root)
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_else(|_| path.to_string_lossy().to_string());
            let rel = rel.strip_suffix(".zst").unwrap_or(&rel).to_string();
            let key = (home_key.to_string(), rel);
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
        // Codex reports reasoning tokens as a subset of output tokens.
        let recomputed = input.saturating_add(output);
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
            input: self.input.saturating_sub(p.input).max(0),
            cached: self.cached.saturating_sub(p.cached).max(0),
            output: self.output.saturating_sub(p.output).max(0),
            reasoning: self.reasoning.saturating_sub(p.reasoning).max(0),
            total: self.total.saturating_sub(p.total).max(0),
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

fn parse_file(path: &Path) -> Vec<CodexEvent> {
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

    // One line fold for both producers: plain files stream through `for_each_line` and
    // finished `.jsonl.zst` archives through the shared engine reader, so neither buffers
    // a whole rollout (the largest plain file otherwise sets peak memory).
    let mut process_line = |line: &[u8]| {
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
            return;
        }
        let Ok(v) = serde_json::from_slice::<Value>(line) else {
            return;
        };
        let Some(obj) = v.as_object() else {
            return;
        };
        let typ = obj.get("type").and_then(|t| t.as_str()).unwrap_or("");
        let payload = obj.get("payload").and_then(|p| p.as_object());

        if typ == "turn_context" {
            if let Some(p) = payload {
                if let Some(model) = model_name_in_map(p) {
                    current_model = Some(model);
                }
            }
            return;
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
            return;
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
            return;
        }
        if typ != "event_msg" {
            return;
        }
        let Some(p) = payload else {
            return;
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
            return;
        }
        if payload_type != "token_count" {
            return;
        }
        let Some(timestamp_raw) = obj.get("timestamp").and_then(|t| t.as_str()) else {
            return;
        };
        let Some(timestamp) = claude_usage_scanner::parse_iso_timestamp(timestamp_raw.trim()) else {
            return;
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
            return;
        }

        if let (Some(t), Some(prev)) = (&totals, &previous_totals) {
            if t.equal_counts(prev) {
                return;
            }
        }

        let usage = if let Some(info) = info {
            if let Some(last) = info.get("last_token_usage").and_then(|u| u.as_object()) {
                RawUsage::from_json(last)
            } else if let Some(ref t) = totals {
                t.subtracting(previous_totals.as_ref())
            } else {
                return;
            }
        } else {
            return;
        };
        if let Some(ref t) = totals {
            previous_totals = Some(t.clone());
        }
        if usage.input <= 0 && usage.cached <= 0 && usage.output <= 0 && usage.reasoning <= 0 {
            return;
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
    };

    if is_zstd_log(path) {
        // Finished archives are immutable and parse atomically: a corrupt archive is
        // skipped whole (and logged once per path) rather than counted partially.
        let read = quotabar_engine::scan::reader::read_zstd_lines(path, |line| {
            process_line(line);
            true
        });
        if read.is_err() {
            warn_unreadable_usage_file(path);
            return vec![];
        }
    } else {
        let file = match fs::File::open(path) {
            Ok(file) => file,
            Err(_) => {
                warn_unreadable_usage_file(path);
                return vec![];
            }
        };
        // Lines arrive with their newline (JSON parsers ignore it) and a final
        // unterminated line is still delivered, matching the old in-memory split.
        let read = for_each_line(std::io::BufReader::with_capacity(64 * 1024, file), |line| {
            process_line(line)
        });
        if read.is_err() {
            warn_unreadable_usage_file(path);
            return vec![];
        }
    }
    events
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
    current_model.clone().unwrap_or_else(|| "Unattributed".to_string())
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
    let mut days: BTreeMap<String, DailyUsageRow> = BTreeMap::new();
    for event in events {
        if event.timestamp < since {
            continue;
        }
        let day = local_day_key_from_offset(&event.timestamp);
        // A model without a known price still used tokens; only its cost is unknown.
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
                    is_fast: event.is_fast,
                    is_ultrafast: event.is_ultrafast,
                },
                Some(event.timestamp.with_timezone(&Utc)),
            )
        };
        let row = days.entry(day).or_insert_with_key(|date| DailyUsageRow {
            date: date.clone(),
            ..Default::default()
        });
        let input = i64::from(event.input);
        // Reasoning tokens are already part of the output count.
        let output = i64::from(event.output);
        row.record(&event.model, ModelDayUsage {
            input_tokens: input,
            output_tokens: output,
            cache_read_tokens: i64::from(event.cached),
            total_tokens: if event.total > 0 { i64::from(event.total) } else { input + output },
            total_cost: cost,
            ..Default::default()
        });
    }
    days.into_values().rev().collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn unpriced_and_unnamed_turns_keep_their_tokens_without_guessing_a_model() {
        let now = Utc::now();
        let turn = |model: &str| CodexEvent {
            timestamp: now, model: model.into(), pricing_model: None,
            input: 800, cached: 200, output: 30, reasoning: 0, total: 830,
            is_fast: false, is_ultrafast: false,
        };
        let unnamed = resolve_model(None, &mut None);
        assert_eq!(unnamed, "Unattributed");
        let unpriced = [turn("future-test-model"), turn(&unnamed)];
        let pricing = ModelPricing::from_bundled();
        let rows = aggregate(&unpriced, now, &pricing);
        assert_eq!(rows[0].total_tokens, 1_660);
        assert_eq!(rows[0].total_cost, None);
        assert_eq!(rows[0].models["future-test-model"].total_cost, None);
        let priced = turn("gpt-5");
        let combined = aggregate(unpriced.iter().chain([&priced]), now, &pricing);
        assert_eq!(combined[0].total_tokens, 2_490);
        assert!(combined[0].total_cost.unwrap() > 0.0);
        assert_eq!(combined[0].total_cost, combined[0].models["gpt-5"].total_cost);
    }

    #[test]
    fn daily_and_model_totals_cross_the_signed_32_bit_boundary() {
        let now = Utc::now();
        let turn = CodexEvent {
            timestamp: now, model: "gpt-5".into(), pricing_model: None,
            input: 1_400_000, cached: 100, output: 600_000, reasoning: 0, total: 2_000_000,
            is_fast: false, is_ultrafast: false,
        };
        let rows = aggregate(std::iter::repeat_n(&turn, 2_000), now, default_pricing());
        assert_eq!(rows[0].input_tokens, 2_800_000_000);
        assert_eq!(rows[0].total_tokens, 4_000_000_000);
        assert_eq!(rows[0].models["gpt-5"].total_tokens, 4_000_000_000);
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
        let events = parse_file(&path);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].input, 10);
        assert_eq!(events[0].output, 4);
    }

    #[test]
    fn reasoning_is_included_in_output_usage_and_cost() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("reasoning.jsonl");
        let timestamp = Utc::now();
        let context = json!({"type": "turn_context", "payload": {"model": "gpt-5.6-sol"}});
        let usage = json!({"type": "event_msg", "timestamp": timestamp, "payload": {
            "type": "token_count", "info": {"last_token_usage": {
                "input_tokens": 100_000, "output_tokens": 100_000, "reasoning_output_tokens": 50_000
            }}
        }});
        fs::write(&path, format!("{context}\n{usage}\n")).unwrap();

        let events = parse_file(&path);
        let rows = aggregate(&events, timestamp, &ModelPricing::from_bundled());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].output_tokens, 100_000);
        assert_eq!(rows[0].total_tokens, 200_000);
        assert!((rows[0].total_cost.unwrap() - 3.5).abs() < 0.01);
    }

    #[test]
    fn a_model_without_a_price_keeps_its_tokens() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("unpriced.jsonl");
        let timestamp = Utc::now();
        let context = json!({"type": "turn_context", "payload": {"model": "synthetic-unknown-model"}});
        let usage = json!({"type": "event_msg", "timestamp": timestamp, "payload": {
            "type": "token_count", "info": {"last_token_usage": {"input_tokens": 100, "output_tokens": 20}}
        }});
        fs::write(&path, format!("{context}\n{usage}\n")).unwrap();

        let rows = aggregate(&parse_file(&path), timestamp, &ModelPricing::from_bundled());
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, 120);
        assert_eq!(rows[0].total_cost, None);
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
        let parsed: Vec<_> = files.iter().flat_map(|file| parse_file(&file.path)).collect();
        let rows = aggregate(
            dedup_events(parsed.iter()),
            crate::log_usage_types::since_local_midnight(1),
            default_pricing(),
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 300);
        assert_eq!(rows[0].output_tokens, 20);
        assert_eq!(rows[0].total_tokens, 320);
        assert!((rows[0].total_cost.unwrap() - 0.000295).abs() < 1e-9);
        assert_eq!(rows[0].models["gpt-5"].total_tokens, 110);
        assert_eq!(rows[0].models["gpt-5-mini"].total_tokens, 210);
        let isolated = scan_homes(&[default], 1, default_pricing()).unwrap();
        assert_eq!(isolated[0].total_tokens, 110);
        assert!(!isolated[0].models.contains_key("gpt-5-mini"));
    }

    // `zstd -19` fixtures for a turn_context (gpt-5) + token_count body at
    // 2026-01-01T00:00:00Z with last_token_usage input/output 10/4, 999/9, and 20/6.
    const ZSTD_IN10_OUT4: &[u8] = &[
        0x28, 0xb5, 0x2f, 0xfd, 0x24, 0xcf, 0x45, 0x04, 0x00, 0xc2, 0x08, 0x1b, 0x18, 0x70, 0xad, 0x0e,
        0x38, 0x88, 0x56, 0x41, 0x64, 0x8b, 0x18, 0x5d, 0x82, 0xdf, 0x58, 0x55, 0xd8, 0x97, 0x13, 0xa4,
        0x58, 0xaa, 0xbe, 0x2e, 0xb0, 0x40, 0xad, 0xb5, 0x12, 0x3d, 0xe1, 0xd5, 0x12, 0xf6, 0x72, 0xc6,
        0xd7, 0x9c, 0xee, 0x99, 0x69, 0x72, 0xb2, 0x96, 0xed, 0x39, 0xdd, 0xc3, 0xe5, 0x35, 0x57, 0xef,
        0x37, 0xd9, 0x81, 0x8c, 0x74, 0xac, 0x1f, 0x47, 0xac, 0x8e, 0xec, 0x5a, 0x87, 0xb0, 0x02, 0x63,
        0x58, 0xc3, 0xf7, 0xd1, 0xb5, 0x96, 0xec, 0x9a, 0x3e, 0x05, 0x6a, 0x7d, 0x11, 0x74, 0x64, 0xbe,
        0x7f, 0x58, 0x81, 0xee, 0x74, 0xaf, 0x34, 0xf8, 0x4c, 0x2d, 0x5e, 0xbd, 0x25, 0xee, 0x07, 0x13,
        0xf6, 0xa0, 0xd9, 0xdf, 0x73, 0x9c, 0xfa, 0x34, 0x09, 0x00, 0x36, 0x39, 0x82, 0x33, 0xff, 0x3e,
        0x13, 0x72, 0x0c, 0x8e, 0x23, 0x61, 0x2f, 0x94, 0x47, 0xc3, 0x6f, 0x00, 0x81, 0x12, 0x01, 0x67,
        0x06, 0xdc, 0x42, 0xd1, 0xb9,
    ];
    const ZSTD_IN999_OUT9: &[u8] = &[
        0x28, 0xb5, 0x2f, 0xfd, 0x24, 0xd0, 0x45, 0x04, 0x00, 0xc2, 0x08, 0x1b, 0x18, 0x70, 0xad, 0x0e,
        0x38, 0x88, 0x56, 0x41, 0x64, 0x8b, 0x18, 0x5d, 0x82, 0x3d, 0x5c, 0x55, 0x18, 0x07, 0x09, 0x23,
        0xef, 0x4b, 0x3f, 0x77, 0x59, 0x40, 0xad, 0xb5, 0xf6, 0x84, 0x57, 0x8c, 0xb1, 0xbd, 0x9c, 0xf1,
        0x35, 0xa7, 0x7b, 0x66, 0x9a, 0x9c, 0x48, 0xcb, 0xf6, 0x9c, 0xee, 0xe1, 0xf2, 0x9a, 0xab, 0xf7,
        0x9b, 0xec, 0x40, 0x46, 0x3a, 0xa4, 0x1f, 0x47, 0xac, 0x7e, 0xec, 0x5a, 0x86, 0xb0, 0x82, 0x62,
        0x58, 0xc3, 0xf7, 0xd1, 0xb5, 0x96, 0xec, 0x9a, 0x3e, 0x05, 0x6a, 0x3d, 0x11, 0x74, 0x64, 0xbe,
        0x7f, 0x58, 0x81, 0xee, 0x74, 0xaf, 0x34, 0xf8, 0x4c, 0x2d, 0x5e, 0xbd, 0x25, 0xee, 0x07, 0x13,
        0xe4, 0x41, 0xb3, 0xbf, 0xe7, 0x38, 0xf5, 0x69, 0x09, 0x00, 0x37, 0x8f, 0x87, 0x33, 0xff, 0x3e,
        0x13, 0x72, 0x0c, 0x8e, 0x23, 0x61, 0x2f, 0x94, 0x47, 0xc3, 0x6f, 0x00, 0x81, 0x12, 0x01, 0x67,
        0x06, 0x24, 0x6a, 0x40, 0x31,
    ];
    const ZSTD_IN20_OUT6: &[u8] = &[
        0x28, 0xb5, 0x2f, 0xfd, 0x24, 0xcf, 0x45, 0x04, 0x00, 0xc2, 0x08, 0x1b, 0x18, 0x80, 0x6d, 0x0e,
        0x30, 0x16, 0x91, 0x7a, 0xc8, 0x6a, 0xd1, 0x21, 0xa8, 0xf1, 0x60, 0xa0, 0x04, 0xcd, 0xf6, 0x71,
        0x0b, 0x36, 0xa8, 0xbc, 0x30, 0xc0, 0x9c, 0x73, 0x16, 0x1d, 0xdd, 0xd5, 0x1a, 0xf4, 0x30, 0x3e,
        0x6e, 0x2e, 0xf5, 0xcb, 0x30, 0x18, 0x91, 0x86, 0xec, 0xb9, 0xd4, 0xbb, 0x85, 0x9b, 0xab, 0x37,
        0xc7, 0x75, 0x1c, 0x03, 0x1b, 0xd2, 0xbc, 0xd1, 0xaa, 0x1f, 0xba, 0x96, 0x21, 0xac, 0xa0, 0x18,
        0xd6, 0x70, 0xfd, 0x6b, 0xac, 0xe1, 0xb6, 0xa6, 0x2f, 0x81, 0x39, 0x4f, 0x04, 0xfd, 0x98, 0xeb,
        0x9f, 0x55, 0x5c, 0xbb, 0xd4, 0x2b, 0xcc, 0x3d, 0x13, 0x7b, 0x57, 0x6f, 0x69, 0x9b, 0x5d, 0x82,
        0x30, 0x14, 0xfb, 0xfa, 0x7d, 0x53, 0x5f, 0x06, 0x09, 0x00, 0x36, 0x39, 0x82, 0x33, 0xff, 0x3e,
        0x13, 0x72, 0x0c, 0x8e, 0x23, 0x61, 0x2f, 0x94, 0x47, 0xc3, 0x6f, 0x00, 0x81, 0x12, 0x01, 0x67,
        0x06, 0x11, 0x09, 0x62, 0xe3,
    ];

    #[test]
    fn zstd_finished_rollouts_count_once_across_plain_archived_and_current() {
        let root = tempfile::tempdir().unwrap();
        let sessions = root.path().join("sessions");
        let archived = root.path().join("archived_sessions");
        fs::create_dir_all(&sessions).unwrap();
        fs::create_dir_all(&archived).unwrap();
        let plain_log = |input: i32, output: i32| {
            let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
            let event = json!({
                "timestamp": "2026-01-01T00:00:00Z", "type": "event_msg",
                "payload": {"type": "token_count", "info": {
                    "last_token_usage": {"input_tokens": input, "output_tokens": output}
                }}
            });
            format!("{turn}\n{event}\n")
        };
        // Current rollout only as a compressed archive; its plain archived twin must not count.
        fs::write(sessions.join("rollout-current.jsonl.zst"), ZSTD_IN10_OUT4).unwrap();
        fs::write(archived.join("rollout-current.jsonl"), plain_log(999, 9)).unwrap();
        // Plain current rollout with a compressed twin beside it: the plain file wins.
        fs::write(sessions.join("rollout-pair.jsonl"), plain_log(100, 5)).unwrap();
        fs::write(sessions.join("rollout-pair.jsonl.zst"), ZSTD_IN999_OUT9).unwrap();
        // Archived-only compressed rollout still counts.
        fs::write(archived.join("rollout-archived.jsonl.zst"), ZSTD_IN20_OUT6).unwrap();

        let files = session_files(&[root.path().to_path_buf()]);
        let names: HashSet<_> = files
            .iter()
            .map(|f| f.path.file_name().unwrap().to_string_lossy().to_string())
            .collect();
        assert_eq!(
            names,
            HashSet::from([
                "rollout-archived.jsonl.zst".to_string(),
                "rollout-current.jsonl.zst".to_string(),
                "rollout-pair.jsonl".to_string(),
            ])
        );
        // Wide window so the fixed 2026-01-01 fixture timestamps stay in range.
        let rows = scan_homes(&[root.path().to_path_buf()], 36_500, default_pricing()).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].input_tokens, 10 + 100 + 20);
        assert_eq!(rows[0].output_tokens, 4 + 5 + 6);
        assert_eq!(rows[0].total_tokens, 145);
    }

    #[test]
    fn corrupt_zstd_rollout_is_skipped_without_panicking() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("rollout-broken.jsonl.zst");
        fs::write(&path, b"this is not zstd").unwrap();
        assert!(parse_file(&path).is_empty());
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

    #[test]
    fn unpriced_models_keep_their_tokens_without_inventing_a_cost() {
        let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
        let pricing = ModelPricing::from_bundled();
        let unpriced = CodexEvent {
            timestamp: ts,
            model: "mystery-model-9".into(),
            pricing_model: None,
            input: 100,
            cached: 20,
            output: 50,
            reasoning: 0,
            total: 150,
            is_fast: false,
            is_ultrafast: false,
        };
        let priced = CodexEvent {
            timestamp: ts,
            model: "gpt-5.5".into(),
            pricing_model: None,
            input: 1000,
            cached: 0,
            output: 100,
            reasoning: 0,
            total: 1100,
            is_fast: false,
            is_ultrafast: false,
        };
        let rows = aggregate(&[unpriced.clone(), priced], ts, &pricing);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, 1250);
        assert_eq!(rows[0].input_tokens, 1100);
        assert_eq!(rows[0].output_tokens, 150);
        assert!(rows[0].total_cost.unwrap_or(0.0) > 0.0);
        assert_eq!(rows[0].models["mystery-model-9"].total_tokens, 150);
        assert_eq!(rows[0].models["mystery-model-9"].total_cost, None);
        assert_eq!(rows[0].models["gpt-5.5"].total_tokens, 1100);
        assert!(rows[0].models["gpt-5.5"].total_cost.is_some());

        let only = aggregate(&[unpriced], ts, &pricing);
        assert_eq!(only.len(), 1);
        assert_eq!(only[0].total_tokens, 150);
        assert_eq!(only[0].total_cost, None);
    }

    #[test]
    fn very_large_token_totals_add_without_panicking() {
        let ts = DateTime::<Utc>::from_timestamp(1_774_947_200, 0).expect("ts");
        let usage = json!({
            "input_tokens": i32::MAX,
            "output_tokens": i32::MAX,
            "reasoning_output_tokens": i32::MAX
        });
        let raw = RawUsage::from_json(usage.as_object().unwrap());
        assert_eq!(raw.total, i32::MAX);
        let event = CodexEvent {
            timestamp: ts,
            model: "gpt-5.5".into(),
            pricing_model: None,
            input: i32::MAX,
            cached: 0,
            output: 1,
            reasoning: 1,
            total: i32::MAX,
            is_fast: false,
            is_ultrafast: false,
        };
        let rows = aggregate(&[event.clone(), event], ts, &ModelPricing::from_bundled());
        let doubled = 2 * i64::from(i32::MAX);
        assert_eq!(rows[0].total_tokens, doubled);
        assert_eq!(rows[0].input_tokens, doubled);
        assert_eq!(rows[0].output_tokens, 2);
        assert_eq!(rows[0].models["gpt-5.5"].total_tokens, doubled);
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
    fn host_query_honors_the_queried_local_date_at_its_midnight() {
        let root = tempfile::tempdir().unwrap();
        let sessions = root.path().join("sessions");
        fs::create_dir_all(&sessions).unwrap();
        let today = chrono::Local::now().date_naive();
        let window_open = today - chrono::Duration::days(29);
        let day_before = window_open - chrono::Duration::days(1);
        let line = |date: chrono::NaiveDate, hour: u32, input: i32, output: i32| {
            let at = crate::log_usage_types::local_midnight_on(date)
                + chrono::Duration::hours(i64::from(hour));
            let ts = at.to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
            let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
            let event = json!({
                "timestamp": ts, "type": "event_msg",
                "payload": {"type": "token_count", "info": {
                    "last_token_usage": {"input_tokens": input, "output_tokens": output}
                }}
            });
            format!("{turn}\n{event}")
        };
        fs::write(
            sessions.join("rollout-window.jsonl"),
            [
                line(day_before, 12, 1000, 0),
                line(window_open, 0, 10, 4),
                line(today, 1, 20, 6),
            ]
            .join("\n"),
        )
        .unwrap();

        let opts = json!({
            "since": window_open.format("%Y%m%d").to_string(),
            "homePath": root.path().to_string_lossy(),
            "isolatedHome": true,
        })
        .to_string();
        let response: Value = serde_json::from_str(&query_daily_host_json(&opts)).unwrap();
        assert_eq!(response["status"], "ok");
        let daily = response["data"]["daily"].as_array().unwrap();
        let dates: Vec<&str> = daily.iter().filter_map(|row| row["date"].as_str()).collect();
        assert_eq!(
            dates,
            [
                today.format("%Y-%m-%d").to_string(),
                window_open.format("%Y-%m-%d").to_string()
            ]
        );
        let total: i32 = daily.iter().filter_map(|row| row["totalTokens"].as_i64()).sum::<i64>() as i32;
        assert_eq!(total, 40, "opening midnight counts, the day before does not");
    }

    #[test]
    fn plain_rollout_streams_long_crlf_and_unterminated_lines() {
        use std::io::Write;
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("rollout-large.jsonl");
        let event = |ts: &str, input: i32, output: i32| {
            json!({
                "timestamp": ts, "type": "event_msg",
                "payload": {"type": "token_count", "info": {
                    "last_token_usage": {"input_tokens": input, "output_tokens": output}
                }}
            })
            .to_string()
        };
        let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
        let mut w = std::io::BufWriter::new(fs::File::create(&path).unwrap());
        writeln!(w, "{turn}").unwrap();
        writeln!(w, "{}", event("2026-01-01T00:00:00Z", 10, 4)).unwrap();
        // One irrelevant line far larger than any read buffer, then ordinary filler.
        let filler = json!({"type": "response_item", "payload": {"text": "x".repeat(256 * 1024)}});
        writeln!(w, "{filler}").unwrap();
        for _ in 0..64 {
            writeln!(
                w,
                "{{\"type\":\"response_item\",\"payload\":{{\"text\":\"y\"}}}}"
            )
            .unwrap();
        }
        write!(w, "{}\r\n", event("2026-01-01T00:00:01Z", 20, 6)).unwrap();
        // Final unterminated line still counts, as the old in-memory split delivered it.
        write!(w, "{}", event("2026-01-01T00:00:02Z", 30, 7)).unwrap();
        w.flush().unwrap();
        drop(w);

        let events = parse_file(&path);
        assert_eq!(events.len(), 3);
        assert_eq!((events[0].input, events[0].output), (10, 4));
        assert_eq!((events[1].input, events[1].output), (20, 6));
        assert_eq!((events[2].input, events[2].output), (30, 7));
    }

    #[test]
    fn home_without_session_dirs_yields_no_files() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("codex-home");
        let plugins = home.join("plugins/cache");
        fs::create_dir_all(&plugins).unwrap();
        let ts = Utc::now().to_rfc3339();
        let turn = json!({"type": "turn_context", "payload": {"model": "gpt-5"}});
        let event = json!({
            "timestamp": ts, "type": "event_msg",
            "payload": {"type": "token_count", "info": {
                "last_token_usage": {"input_tokens": 100, "output_tokens": 1}
            }}
        });
        let log = format!("{turn}\n{event}\n");
        // Token-shaped JSONL outside sessions/archived_sessions is not Codex history:
        // router-style homes (auth + plugins, no session dirs) must not be walked,
        // and a stray file named `sessions` is not a session source either.
        fs::write(home.join("rollout-stray.jsonl"), &log).unwrap();
        fs::write(plugins.join("state.jsonl"), &log).unwrap();
        fs::write(home.join("sessions"), b"not a directory").unwrap();
        assert!(session_files(&[home.clone()]).is_empty());
        assert!(scan_homes(&[home.clone()], 1, default_pricing()).is_none());

        // An archived-only home still scans.
        let archived = home.join("archived_sessions");
        fs::create_dir_all(&archived).unwrap();
        fs::write(archived.join("rollout-a.jsonl"), &log).unwrap();
        let files = session_files(&[home]);
        assert_eq!(files.len(), 1);
        assert_eq!(
            files[0].path.file_name().unwrap().to_string_lossy(),
            "rollout-a.jsonl"
        );
    }
}

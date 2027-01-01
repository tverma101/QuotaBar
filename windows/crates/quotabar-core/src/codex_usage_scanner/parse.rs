//! Native Codex rollout parsing, retaining shared tier updates per event.

use super::*;
use crate::claude_usage_scanner;
use crate::log_usage_types::{contains_bytes, for_each_line, warn_unreadable_usage_file};
use quotabar_engine::providers::codex::service_tier::service_tier_update;

#[derive(Clone, Default)]
pub(super) struct RawUsage {
    pub(super) input: i32,
    pub(super) cached: i32,
    pub(super) output: i32,
    pub(super) reasoning: i32,
    pub(super) total: i32,
}

impl RawUsage {
    pub(super) fn from_json(json: &serde_json::Map<String, Value>) -> Self {
        fn int(json: &serde_json::Map<String, Value>, keys: &[&str]) -> i32 {
            for key in keys {
                if let Some(v) = json.get(*key) {
                    return crate::log_usage_types::bounded_token_json(Some(v));
                }
            }
            0
        }
        let input = int(json, &["input_tokens", "prompt_tokens", "input"]);
        let cached = int(
            json,
            &[
                "cached_input_tokens",
                "cache_read_input_tokens",
                "cached_tokens",
            ],
        );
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

    pub(super) fn equal_counts(&self, other: &RawUsage) -> bool {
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

pub(super) fn is_child_session_meta(payload: &serde_json::Map<String, Value>) -> bool {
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

pub(super) fn parse_file(path: &Path) -> Vec<CodexEvent> {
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
    let mut current_service_tier = None;
    let mut current_service_tier_is_valid = true;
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
                            replay_gate =
                                Some(ChildReplayGate::UntilStartedAt(created.timestamp()));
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
            && payload.and_then(|p| p.get("type")).and_then(|t| t.as_str())
                == Some("thread_settings_applied")
        {
            if let Some(p) = payload {
                if let Some(update) = service_tier_update(p) {
                    current_service_tier_is_valid = update.is_valid;
                    current_service_tier = if update.is_valid { update.tier } else { None };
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
        let Some(timestamp) = claude_usage_scanner::parse_iso_timestamp(timestamp_raw.trim())
        else {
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
            service_tier: current_service_tier.clone(),
            service_tier_is_valid: current_service_tier_is_valid,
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

pub(super) fn resolve_model(parsed: Option<String>, current_model: &mut Option<String>) -> String {
    if let Some(parsed) = parsed {
        *current_model = Some(parsed.clone());
        return parsed;
    }
    current_model
        .clone()
        .unwrap_or_else(|| "Unattributed".to_string())
}

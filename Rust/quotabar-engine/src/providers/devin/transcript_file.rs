//! Reads the measured model calls in a Devin ATIF transcript export.

use super::sessions::DevinSessionEntry;
use crate::model::ModelUsageEntry;
use crate::pricing::TokenBreakdown;
use crate::time;
use serde_json::Value;
use std::path::Path;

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
                    request_id: None,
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
                request_id: None,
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

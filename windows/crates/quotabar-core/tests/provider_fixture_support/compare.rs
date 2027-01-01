//! Readable, redacted JSON diffs and semantic normalization for legacy oracles.

use serde_json::{Map, Value, json};
use std::collections::BTreeSet;
use std::path::Path;

use super::manifest::FixtureCase;

pub fn redact_string(text: &str, secrets: &[String]) -> String {
    let mut out = text.to_string();
    for secret in secrets {
        if !secret.is_empty() {
            out = out.replace(secret, "<redacted>");
        }
    }
    out
}

pub fn redact_value(value: &Value, secrets: &[String]) -> Value {
    match value {
        Value::Object(object) => {
            let mut clean = Map::new();
            for (key, child) in object {
                let lowered = key.to_ascii_lowercase();
                let sensitive = [
                    "token",
                    "secret",
                    "password",
                    "apikey",
                    "authorization",
                    "cookie",
                ]
                .iter()
                .any(|part| lowered.contains(part));
                clean.insert(
                    key.clone(),
                    if sensitive {
                        json!("<redacted>")
                    } else {
                        redact_value(child, secrets)
                    },
                );
            }
            Value::Object(clean)
        }
        Value::Array(items) => Value::Array(
            items
                .iter()
                .map(|item| redact_value(item, secrets))
                .collect(),
        ),
        Value::String(text) => Value::String(redact_string(text, secrets)),
        other => other.clone(),
    }
}

fn short(value: &Value) -> String {
    let text = value.to_string();
    if text.chars().count() > 180 {
        format!("{}...", text.chars().take(177).collect::<String>())
    } else {
        text
    }
}

fn collect_diff(
    expected: &Value,
    actual: &Value,
    path: &str,
    out: &mut Vec<(String, Value, Value)>,
) {
    match (expected, actual) {
        (Value::Object(expected_map), Value::Object(actual_map)) => {
            let keys: BTreeSet<&String> = expected_map.keys().chain(actual_map.keys()).collect();
            for key in keys {
                let child = format!("{path}/{key}");
                match (expected_map.get(key), actual_map.get(key)) {
                    (Some(left), Some(right)) => collect_diff(left, right, &child, out),
                    (Some(left), None) => out.push((child, left.clone(), json!("<missing>"))),
                    (None, Some(right)) => out.push((child, json!("<missing>"), right.clone())),
                    (None, None) => {}
                }
            }
        }
        (Value::Array(left), Value::Array(right)) => {
            for index in 0..left.len().max(right.len()) {
                let child = format!("{path}/{index}");
                match (left.get(index), right.get(index)) {
                    (Some(a), Some(b)) => collect_diff(a, b, &child, out),
                    (Some(a), None) => out.push((child, a.clone(), json!("<missing>"))),
                    (None, Some(b)) => out.push((child, json!("<missing>"), b.clone())),
                    (None, None) => {}
                }
            }
        }
        (left, right) if left != right => out.push((path.to_string(), left.clone(), right.clone())),
        _ => {}
    }
}

fn sensitive_path(path: &str) -> bool {
    let key = path.rsplit('/').next().unwrap_or("").to_ascii_lowercase();
    [
        "token",
        "secret",
        "password",
        "apikey",
        "authorization",
        "cookie",
    ]
    .iter()
    .any(|part| key.contains(part))
}

pub fn describe_differences(
    expected: &Value,
    actual: &Value,
    secrets: &[String],
) -> Option<String> {
    let mut raw = Vec::new();
    collect_diff(expected, actual, "", &mut raw);
    if raw.is_empty() {
        return None;
    }
    let total = raw.len();
    let mut lines = Vec::new();
    for (path, left, right) in raw.into_iter().take(40) {
        let (left, right) = if sensitive_path(&path) {
            (json!("<redacted>"), json!("<redacted>"))
        } else {
            (redact_value(&left, secrets), redact_value(&right, secrets))
        };
        lines.push(format!(
            "  {}: expected {} | actual {}",
            if path.is_empty() { "<root>" } else { &path },
            short(&left),
            short(&right)
        ));
    }
    if total > 40 {
        lines.push(format!("  ... and {} more differences", total - 40));
    }
    Some(format!("{total} difference(s):\n{}", lines.join("\n")))
}

pub fn error_text(output: &Value) -> Option<&str> {
    output
        .get("lines")
        .and_then(Value::as_array)
        .and_then(|lines| lines.first())
        .filter(|line| line.get("label").and_then(Value::as_str) == Some("Error"))
        .and_then(|line| line.get("text").and_then(Value::as_str))
}

fn round_float(value: f64, places: f64) -> f64 {
    (value * places).round() / places
}

fn normalized_percent(value: &Value) -> Value {
    value
        .as_f64()
        .map(|percent| json!(round_float(percent, 10.0)))
        .unwrap_or(Value::Null)
}

fn normalized_cost(value: Option<&Value>) -> Value {
    value
        .and_then(Value::as_f64)
        .map(|cost| json!(round_float(cost, 1_000_000.0)))
        .unwrap_or(Value::Null)
}

fn normalized_day_label(label: &str) -> String {
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    if let Some((month, day)) = label.split_once(' ') {
        if let Some(index) = MONTHS.iter().position(|name| *name == month) {
            if let Ok(day) = day.parse::<u32>() {
                return format!("{:02}-{:02}", index + 1, day);
            }
        }
    }
    if let Some((month, day)) = label.split_once('/') {
        if let (Ok(month), Ok(day)) = (month.parse::<u32>(), day.parse::<u32>()) {
            return format!("{month:02}-{day:02}");
        }
    }
    label.to_string()
}

fn cost_from_label(label: &str) -> Value {
    let Some(start) = label.find('$') else {
        return Value::Null;
    };
    let digits: String = label[start + 1..]
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == '.')
        .collect();
    digits
        .parse::<f64>()
        .map(|cost| json!(round_float(cost, 1_000_000.0)))
        .unwrap_or(Value::Null)
}

fn normalized_line(line: &Value) -> Value {
    match line.get("type").and_then(Value::as_str).unwrap_or("") {
        "text" => {
            let models: Vec<Value> = line
                .get("modelBreakdown")
                .and_then(Value::as_array)
                .map(|rows| {
                    rows.iter()
                        .map(|row| {
                            json!({
                                "model": row.get("model").and_then(Value::as_str).unwrap_or(""),
                                "tokens": row.get("tokens").and_then(Value::as_f64).unwrap_or(0.0),
                                "costUsd": normalized_cost(row.get("costUsd")),
                                "percent": normalized_percent(row.get("percent").unwrap_or(&Value::Null)),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            json!({
                "type": "text",
                "label": line.get("label").cloned().unwrap_or(Value::Null),
                "value": line.get("value").cloned().unwrap_or(Value::Null),
                "models": models,
            })
        }
        "badge" => json!({
            "type": "badge",
            "label": line.get("label").cloned().unwrap_or(Value::Null),
            "text": line.get("text").cloned().unwrap_or(Value::Null),
        }),
        "progress" => json!({
            "type": "progress",
            "label": line.get("label").cloned().unwrap_or(Value::Null),
            "used": line.get("used").and_then(Value::as_f64).unwrap_or(0.0),
            "limit": line.get("limit").and_then(Value::as_f64).unwrap_or(0.0),
            "format": line.get("format").cloned().unwrap_or(Value::Null),
            "resetsAt": line.get("resetsAt").cloned().unwrap_or(Value::Null),
            "periodDurationMs": line.get("periodDurationMs").cloned().unwrap_or(Value::Null),
        }),
        "barChart" => {
            let points: Vec<Value> = line
                .get("points")
                .and_then(Value::as_array)
                .map(|points| {
                    points
                        .iter()
                        .filter(|point| {
                            point.get("value").and_then(Value::as_f64).unwrap_or(0.0) != 0.0
                        })
                        .map(|point| {
                            let label = point.get("label").and_then(Value::as_str).unwrap_or("");
                            let value_label = point
                                .get("valueLabel")
                                .and_then(Value::as_str)
                                .unwrap_or("");
                            json!({
                                "day": normalized_day_label(label),
                                "value": point.get("value").and_then(Value::as_f64).unwrap_or(0.0),
                                "costUsd": cost_from_label(value_label),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            json!({
                "type": "barChart",
                "label": line.get("label").cloned().unwrap_or(Value::Null),
                "points": points,
            })
        }
        _ => line.clone(),
    }
}

/// Reduces output to values both shells must agree on: labels, text, model token/cost rows,
/// non-zero daily totals, and error text. Formatting, zero-day padding, and rounding stay out.
pub fn normalize_semantic(output: &Value) -> Value {
    let lines: Vec<Value> = output
        .get("lines")
        .and_then(Value::as_array)
        .map(|lines| lines.iter().map(normalized_line).collect())
        .unwrap_or_default();
    json!({
        "providerId": output.get("providerId").cloned().unwrap_or(Value::Null),
        "displayName": output.get("displayName").cloned().unwrap_or(Value::Null),
        "plan": output.get("plan").cloned().unwrap_or(Value::Null),
        "warning": output.get("warning").cloned().unwrap_or(Value::Null),
        "lines": lines,
    })
}

pub fn redaction_terms(home: &Path) -> Vec<String> {
    let mut terms = vec![home.to_string_lossy().into_owned()];
    if let Ok(canonical) = home.canonicalize() {
        let canonical = canonical.to_string_lossy().into_owned();
        if !terms.contains(&canonical) {
            terms.push(canonical);
        }
    }
    terms
}

pub fn compare_case(case: &FixtureCase, actual: &Value, home: &Path) -> Result<(), String> {
    let terms = redaction_terms(home);
    if let Some(report) = describe_differences(&case.expected, actual, &terms) {
        return Err(format!("golden mismatch for {}:\n{report}", case.id));
    }
    Ok(())
}

pub fn check_legacy_oracle(case: &FixtureCase) -> Result<(), String> {
    let Some(legacy) = &case.legacy_expected else {
        return Ok(());
    };
    let engine = normalize_semantic(&case.expected);
    let legacy = normalize_semantic(legacy);
    if let Some(report) = describe_differences(&engine, &legacy, &[]) {
        return Err(format!(
            "legacy semantic mismatch for {}; explain or fix it in legacy-diff.json:\n{report}",
            case.id
        ));
    }
    Ok(())
}

//! Shared rules for persisted daily usage history (Windows SQLite adapter and fixture goldens).
//!
//! Storage stays platform-owned; day-key normalization, retention boundaries, model breakdown
//! validation, legacy Antigravity de-duplication, and history-identity validation live here so
//! every host produces the same canonical facts.

use chrono::{DateTime, NaiveDate, NaiveDateTime};
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const ANTIGRAVITY_LEGACY_OVERLAP_SOURCE: &str = "antigravity_legacy_overlap";

/// One persisted daily row, independent of the database engine that stores it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryDailyRow {
    pub instance_id: String,
    pub day_key: String,
    pub display_name: String,
    pub total_tokens: Option<i64>,
    pub input_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
    pub cost_usd: Option<f64>,
    pub source: String,
    pub ingested_at_ms: i64,
    #[serde(default)]
    pub cost_incomplete: bool,
}

/// One stored daily observation before or after merging a new scan.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryDailyObservation {
    pub display_name: String,
    pub total_tokens: Option<i64>,
    pub input_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
    pub cost_usd: Option<f64>,
    pub source: String,
    pub ingested_at_ms: i64,
    pub models_json: Option<String>,
    #[serde(default)]
    pub cost_incomplete: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct MergedDailyObservation {
    pub row: HistoryDailyObservation,
    pub changed: bool,
}

const CURSOR_BILLING_SOURCES: &[&str] = &["cursor_billing", "cursor_billing_csv", "cursor_events"];

fn same_optional_i64(a: Option<i64>, b: Option<i64>) -> bool {
    a == b
}

fn same_optional_f64(a: Option<f64>, b: Option<f64>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => a == b || (a.is_nan() && b.is_nan()),
        (None, None) => true,
        _ => false,
    }
}

/// Merge a new daily scan into a stored row. Only more complete or larger local measurements replace
/// stored values; missing metadata never erases a measured breakdown; a billing source describes the
/// cost that survives. Returns `changed = false` when the incoming scan adds nothing.
pub fn merge_daily_observation(
    existing: Option<&HistoryDailyObservation>,
    incoming: &HistoryDailyObservation,
) -> MergedDailyObservation {
    let Some(existing) = existing else {
        return MergedDailyObservation {
            row: incoming.clone(),
            changed: true,
        };
    };
    let nonnull = |row: &HistoryDailyObservation| {
        usize::from(row.total_tokens.is_some())
            + usize::from(row.input_tokens.is_some())
            + usize::from(row.output_tokens.is_some())
    };
    let billing = CURSOR_BILLING_SOURCES.contains(&incoming.source.as_str());
    let incoming_larger = matches!(
        (incoming.total_tokens, existing.total_tokens),
        (Some(new), Some(old)) if new > old
    );
    let replaces = (nonnull(incoming) >= nonnull(existing)
        && (billing || incoming.total_tokens.unwrap_or(0) >= existing.total_tokens.unwrap_or(0)))
        || incoming_larger;
    let total_changed = incoming.total_tokens.is_some()
        && !same_optional_i64(incoming.total_tokens, existing.total_tokens);
    let value_i64 = |new: Option<i64>, old: Option<i64>| {
        if replaces {
            new.or(old)
        } else {
            old.or(new)
        }
    };
    let split_i64 = |new: Option<i64>, old: Option<i64>| {
        if replaces && total_changed {
            new
        } else {
            value_i64(new, old)
        }
    };
    let value_f64 = |new: Option<f64>, old: Option<f64>| {
        if replaces {
            new.or(old)
        } else {
            old.or(new)
        }
    };
    let display_name = if replaces
        && usize::from(incoming.cost_usd.is_some()) >= usize::from(existing.cost_usd.is_some())
    {
        incoming.display_name.clone()
    } else {
        existing.display_name.clone()
    };
    let total_tokens = value_i64(incoming.total_tokens, existing.total_tokens);
    let input_tokens = split_i64(incoming.input_tokens, existing.input_tokens);
    let output_tokens = split_i64(incoming.output_tokens, existing.output_tokens);
    let cost_usd = value_f64(incoming.cost_usd, existing.cost_usd);
    let source = if incoming.cost_usd.is_some() && (existing.cost_usd.is_none() || replaces) {
        incoming.source.clone()
    } else if existing.cost_usd.is_some() {
        existing.source.clone()
    } else if replaces {
        incoming.source.clone()
    } else {
        existing.source.clone()
    };
    let same_measurement = same_optional_i64(incoming.total_tokens, existing.total_tokens)
        && incoming.source == existing.source
        && (incoming.cost_usd.is_none() || same_optional_f64(incoming.cost_usd, existing.cost_usd));
    let keep_existing_models = same_measurement && incoming.cost_usd.is_none();
    let models_json = if !replaces || keep_existing_models {
        existing.models_json.clone()
    } else if incoming.models_json.is_some() {
        incoming.models_json.clone()
    } else if same_measurement {
        existing.models_json.clone()
    } else {
        None
    };
    let cost_incomplete = if keep_existing_models || (same_measurement && incoming.models_json.is_none()) {
        existing.cost_incomplete
    } else if replaces && incoming.cost_usd.is_some() {
        incoming.cost_incomplete
    } else if replaces
        && incoming.total_tokens.is_some()
        && existing.total_tokens.is_some()
        && incoming.total_tokens > existing.total_tokens
    {
        true
    } else if !replaces && existing.cost_usd.is_none() && incoming.cost_usd.is_some() {
        true
    } else {
        existing.cost_incomplete
    };
    let guarded = !CURSOR_BILLING_SOURCES.contains(&existing.source.as_str())
        || incoming.source != "cursor_transcripts";
    let changed = guarded
        && (display_name != existing.display_name
            || !same_optional_i64(total_tokens, existing.total_tokens)
            || !same_optional_i64(input_tokens, existing.input_tokens)
            || !same_optional_i64(output_tokens, existing.output_tokens)
            || !same_optional_f64(cost_usd, existing.cost_usd)
            || source != existing.source
            || models_json != existing.models_json
            || cost_incomplete != existing.cost_incomplete);
    if !changed {
        return MergedDailyObservation {
            row: existing.clone(),
            changed: false,
        };
    }
    MergedDailyObservation {
        row: HistoryDailyObservation {
            display_name,
            total_tokens,
            input_tokens,
            output_tokens,
            cost_usd,
            source,
            ingested_at_ms: incoming.ingested_at_ms,
            models_json,
            cost_incomplete,
        },
        changed: true,
    }
}

/// One validated per-model row from a daily usage payload.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryModel {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    pub total_tokens: i64,
    pub cost_usd: Option<f64>,
    pub cost_incomplete: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelBreakdownError {
    InvalidTokenCount,
    InconsistentTotal,
}

/// Normalize a persisted daily date. Only complete calendar dates (or a full timestamp whose
/// leading calendar date is valid) are accepted; malformed text never invents a day.
pub fn normalize_history_day_key(raw: &str) -> Option<String> {
    let s = raw.trim();
    for format in ["%Y-%m-%d", "%Y%m%d", "%Y/%m/%d"] {
        if let Ok(date) = NaiveDate::parse_from_str(s, format) {
            if date.format(format).to_string() == s {
                return Some(date.format("%Y-%m-%d").to_string());
            }
        }
    }
    let prefix = s.get(..10)?;
    let date = NaiveDate::parse_from_str(prefix, "%Y-%m-%d").ok()?;
    if date.format("%Y-%m-%d").to_string() != prefix {
        return None;
    }
    let valid_timestamp = DateTime::parse_from_rfc3339(s)
        .is_ok_and(|timestamp| timestamp.date_naive() == date)
        || ["%Y-%m-%dT%H:%M:%S%.f", "%Y-%m-%d %H:%M:%S%.f"]
            .iter()
            .any(|format| {
                NaiveDateTime::parse_from_str(s, format)
                    .is_ok_and(|timestamp| timestamp.date() == date)
            });
    valid_timestamp.then(|| prefix.to_string())
}

/// Local-calendar retention cutoff (`days == 0` keeps everything).
pub fn retention_day_cutoff(days: u32, today: NaiveDate) -> Option<String> {
    (days > 0).then(|| {
        let day = today - chrono::Duration::days(i64::from(days));
        day.format("%Y-%m-%d").to_string()
    })
}

/// Validate a plugin's per-model breakdown. Any invalid token count or total inconsistency drops
/// the whole breakdown; an unsafe model name skips only that model.
pub fn validate_model_breakdown(
    raw: &Value,
    total: Option<i64>,
) -> Result<Vec<HistoryModel>, ModelBreakdownError> {
    let (Some(entries), Some(mut remaining)) = (raw.as_object(), total) else {
        return Ok(Vec::new());
    };
    let mut models = Vec::with_capacity(entries.len());
    for (id, usage) in entries {
        let Some(tokens) = usage.get("totalTokens").and_then(Value::as_i64) else {
            return Err(ModelBreakdownError::InvalidTokenCount);
        };
        if tokens < 0 || tokens > remaining {
            return Err(ModelBreakdownError::InconsistentTotal);
        }
        remaining -= tokens;
        let name = id.trim();
        if name.is_empty() || name.len() > 512 || name.chars().any(char::is_control) {
            continue;
        }
        let cost_usd = ["costUsd", "costUSD", "totalCost"]
            .iter()
            .filter_map(|key| usage.get(key).and_then(Value::as_f64))
            .find(|value| value.is_finite() && *value >= 0.0);
        if tokens > 0 || cost_usd.is_some() {
            models.push(HistoryModel {
                name: name.to_string(),
                display_name: None,
                total_tokens: tokens,
                cost_usd,
                cost_incomplete: usage.get("costIncomplete") == Some(&Value::Bool(true))
                    || (tokens > 0 && cost_usd.is_none()),
            });
        }
    }
    Ok(models)
}

/// Validate the canonical account-identity key attached to a history instance after a probe.
pub fn normalize_history_identity(family: &str, key: &str) -> Option<String> {
    let key = key.trim();
    let valid_part = |part: &str| {
        !part.is_empty()
            && part.len() <= 128
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
    };
    let valid = match family {
        "claude" => match key.split_once('|') {
            Some((account, org)) => valid_part(account) && valid_part(org),
            None => valid_part(key),
        },
        "codex" => valid_part(key),
        _ => false,
    };
    valid.then(|| key.to_ascii_lowercase())
}

/// Whether a stored row belongs to the machine-local Antigravity scan family whose legacy cards
/// historically overlapped the same roots.
pub fn is_antigravity_local(instance_id: &str, source: &str) -> bool {
    matches!(instance_id, "antigravity" | "antigravity-cli")
        || (source == "local_logs"
            && (instance_id.starts_with("antigravity-cli:")
                || instance_id.starts_with("antigravity:")))
}

/// Canonical projection of stored daily rows: keep original observations intact, but for each day
/// choose one coherent Antigravity observation instead of summing overlapping aggregates. A
/// disagreement marks the day `antigravity_legacy_overlap` and keeps the largest observation.
/// Rows are returned ordered `day_key DESC, instance_id ASC`.
pub fn canonicalize_history_rows(rows: &[HistoryDailyRow]) -> Vec<HistoryDailyRow> {
    let mut local: Vec<&HistoryDailyRow> = rows
        .iter()
        .filter(|row| is_antigravity_local(&row.instance_id, &row.source))
        .collect();
    local.sort_by(|a, b| {
        compare_optional_desc(a.total_tokens, b.total_tokens)
            .then_with(|| b.ingested_at_ms.cmp(&a.ingested_at_ms))
            .then_with(|| a.instance_id.cmp(&b.instance_id))
    });

    let mut by_day: std::collections::BTreeMap<&str, Vec<&HistoryDailyRow>> =
        std::collections::BTreeMap::new();
    for row in local {
        by_day.entry(row.day_key.as_str()).or_default().push(row);
    }
    let local_days: std::collections::HashMap<&str, HistoryDailyRow> = by_day
        .into_iter()
        .map(|(day, group)| {
            let chosen = group[0];
            let differs = group.iter().skip(1).any(|row| {
                row.total_tokens != chosen.total_tokens
                    || row.input_tokens != chosen.input_tokens
                    || row.output_tokens != chosen.output_tokens
                    || !cost_equal(row.cost_usd, chosen.cost_usd)
                    || row.source != chosen.source
            });
            let projected = HistoryDailyRow {
                instance_id: "antigravity".to_string(),
                day_key: day.to_string(),
                display_name: "Antigravity".to_string(),
                total_tokens: chosen.total_tokens,
                input_tokens: chosen.input_tokens,
                output_tokens: chosen.output_tokens,
                cost_usd: chosen.cost_usd,
                source: if differs {
                    ANTIGRAVITY_LEGACY_OVERLAP_SOURCE.to_string()
                } else {
                    chosen.source.clone()
                },
                ingested_at_ms: chosen.ingested_at_ms,
                cost_incomplete: chosen.cost_incomplete,
            };
            (day, projected)
        })
        .collect();

    let mut out = Vec::with_capacity(rows.len());
    let mut seen_local_days = std::collections::HashSet::new();
    for row in rows {
        if !is_antigravity_local(&row.instance_id, &row.source) {
            out.push(row.clone());
            continue;
        }
        let day = row.day_key.as_str();
        if seen_local_days.insert(day) {
            if let Some(projected) = local_days.get(day) {
                out.push(projected.clone());
            }
        }
    }
    out.sort_by(|a, b| {
        b.day_key
            .cmp(&a.day_key)
            .then_with(|| a.instance_id.cmp(&b.instance_id))
    });
    out
}

fn compare_optional_desc(a: Option<i64>, b: Option<i64>) -> std::cmp::Ordering {
    match (a, b) {
        (Some(a), Some(b)) => b.cmp(&a),
        (Some(_), None) => std::cmp::Ordering::Less,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (None, None) => std::cmp::Ordering::Equal,
    }
}

fn cost_equal(a: Option<f64>, b: Option<f64>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => a == b || (a.is_nan() && b.is_nan()),
        (None, None) => true,
        _ => false,
    }
}

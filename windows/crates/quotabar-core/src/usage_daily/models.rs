use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Only retain the fields the desktop uses, never a plugin's raw receipt.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DailyModel {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    pub total_tokens: i64,
    pub cost_usd: Option<f64>,
    pub cost_incomplete: bool,
}

pub(super) fn validated(raw: &Value, total: Option<i64>) -> Vec<DailyModel> {
    let (Some(entries), Some(mut remaining)) = (raw.as_object(), total) else {
        return Vec::new();
    };
    let mut models = Vec::with_capacity(entries.len());
    for (id, usage) in entries {
        let Some(tokens) = usage.get("totalTokens").and_then(Value::as_i64) else {
            log::warn!("Ignoring a model breakdown with an invalid token count");
            return Vec::new();
        };
        if tokens < 0 || tokens > remaining {
            log::warn!("Ignoring a model breakdown inconsistent with the daily count");
            return Vec::new();
        }
        remaining -= tokens;
        let name = id.trim();
        if name.is_empty() || name.len() > 512 || name.chars().any(char::is_control) {
            log::warn!("Ignoring an invalid model name in daily usage");
            continue;
        }
        let cost_usd = ["costUsd", "costUSD", "totalCost"]
            .iter()
            .filter_map(|key| usage.get(key).and_then(Value::as_f64))
            .find(|value| value.is_finite() && *value >= 0.0);
        if tokens > 0 || cost_usd.is_some() {
            models.push(DailyModel {
                name: name.to_string(),
                display_name: None,
                total_tokens: tokens,
                cost_usd,
                cost_incomplete: usage.get("costIncomplete") == Some(&Value::Bool(true))
                    || (tokens > 0 && cost_usd.is_none()),
            });
        }
    }
    models
}

pub(super) fn decode(json: Option<&str>) -> Vec<DailyModel> {
    let Some(json) = json else { return Vec::new() };
    serde_json::from_str(json).unwrap_or_else(|error| {
        log::warn!("Couldn't read saved model details, keeping the daily total: {error}");
        Vec::new()
    })
}

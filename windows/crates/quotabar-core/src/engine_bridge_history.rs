//! Daily history payload conversion for the Windows engine bridge.

use quotabar_engine::model::ProviderUsageHistory;
use serde_json::{Map, Value, json};
use std::collections::HashMap;

/// Convert the engine's daily history into plugin `host.usageDaily.ingest` payloads. Cursor days
/// with recorded billing cost stay `cursor_billing_csv`; estimated-only days are `cursor_events`.
#[cfg(test)]
pub(super) fn usage_history_payload(
    history: &ProviderUsageHistory,
    display_name: &str,
    provider_id: &str,
) -> Option<String> {
    usage_history_payloads(history, display_name, provider_id)
        .into_iter()
        .next()
}

pub(super) fn usage_history_payloads(
    history: &ProviderUsageHistory,
    display_name: &str,
    provider_id: &str,
) -> Vec<String> {
    if history.series.daily.is_empty() {
        return Vec::new();
    }
    let models_by_day = history_models_by_day(history);
    if provider_id == "cursor" {
        let mut groups: std::collections::BTreeMap<&'static str, Vec<Value>> =
            std::collections::BTreeMap::new();
        for day in history.series.daily.iter().filter(|day| day.total_tokens >= 0) {
            let reported = day
                .reported_cost
                .as_ref()
                .filter(|cost| cost.dollars.is_finite() && cost.dollars >= 0.0);
            let (source, cost_usd) = match reported {
                Some(cost) => ("cursor_billing_csv", Some(cost.dollars)),
                None => ("cursor_events", day.cost_usd),
            };
            groups.entry(source).or_default().push(history_day_row(
                day,
                cost_usd,
                models_by_day.get(day.date.as_str()),
            ));
        }
        groups
            .into_iter()
            .filter_map(|(source, daily)| history_payload_json(display_name, source, daily))
            .collect()
    } else {
        let daily = history
            .series
            .daily
            .iter()
            .filter(|day| day.total_tokens >= 0)
            .map(|day| {
                history_day_row(day, day.cost_usd, models_by_day.get(day.date.as_str()))
            })
            .collect();
        history_payload_json(display_name, "local_logs", daily)
            .into_iter()
            .collect()
    }
}

pub(super) fn usage_history_payloads_for_source(
    history: &ProviderUsageHistory,
    display_name: &str,
    source: &str,
) -> Vec<String> {
    if history.series.daily.is_empty() {
        return Vec::new();
    }
    let models_by_day = history_models_by_day(history);
    let daily = history
        .series
        .daily
        .iter()
        .filter(|day| day.total_tokens >= 0)
        .map(|day| history_day_row(day, day.cost_usd, models_by_day.get(day.date.as_str())))
        .collect();
    history_payload_json(display_name, source, daily)
        .into_iter()
        .collect()
}

fn history_models_by_day(
    history: &ProviderUsageHistory,
) -> HashMap<&str, Map<String, Value>> {
    let mut models_by_day: HashMap<&str, Map<String, Value>> = HashMap::new();
    if let Some(series) = &history.model_usage {
        for day in &series.daily {
            let mut models = Map::new();
            for entry in &day.models {
                if entry.total_tokens < 0 {
                    continue;
                }
                let cost = entry.cost_usd.filter(|value| value.is_finite() && *value >= 0.0);
                if entry.total_tokens == 0 && cost.is_none() {
                    continue;
                }
                models.insert(
                    entry.model.clone(),
                    json!({
                        "totalTokens": entry.total_tokens,
                        "costUsd": cost,
                        "costIncomplete": entry.has_incomplete_cost(),
                    }),
                );
            }
            if !models.is_empty() {
                models_by_day.insert(day.date.as_str(), models);
            }
        }
    }
    models_by_day
}

fn history_day_row(
    day: &quotabar_engine::model::DailyUsageEntry,
    cost_usd: Option<f64>,
    models: Option<&Map<String, Value>>,
) -> Value {
    let mut row = Map::new();
    row.insert("date".into(), json!(day.date));
    row.insert("totalTokens".into(), json!(day.total_tokens));
    if let Some(cost) = cost_usd.filter(|value| value.is_finite() && *value >= 0.0) {
        row.insert("costUsd".into(), json!(cost));
    }
    if let Some(models) = models {
        row.insert("models".into(), Value::Object(models.clone()));
    }
    row.insert(
        "costIncomplete".into(),
        json!(!day.cost_is_complete || day.has_unexplained_incomplete_cost == Some(true)),
    );
    Value::Object(row)
}

fn history_payload_json(display_name: &str, source: &str, daily: Vec<Value>) -> Option<String> {
    (!daily.is_empty()).then(|| {
        json!({
            "displayName": display_name,
            "source": source,
            "daily": daily,
        })
        .to_string()
    })
}

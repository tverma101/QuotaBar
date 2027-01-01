//! Hermes has total-only history. Keep the measured daily qualifications when crossing
//! into Windows persistence; plugin output alone has no daily-history field.

use quotabar_engine::model::ProviderSnapshot;
use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Daily<'a> {
    date: &'a str,
    total_tokens: i64,
    cost_usd: Option<f64>,
    cost_incomplete: bool,
    token_count_saturated: bool,
    is_partial: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Payload<'a> {
    display_name: &'a str,
    source: &'static str,
    daily: Vec<Daily<'a>>,
}

pub(super) fn hermes_payload(
    snapshot: &ProviderSnapshot,
    display_name: &str,
) -> serde_json::Result<Option<String>> {
    if snapshot.error_category.is_some() || snapshot.carries_prior_history == Some(true) {
        return Ok(None);
    }
    // Fallback history is machine-wide and must never be filed under a selected account.
    let Some(history) = &snapshot.usage_history else {
        return Ok(None);
    };
    if history.series.daily.is_empty() {
        return Ok(None);
    }
    let daily = history
        .series
        .daily
        .iter()
        .map(|day| Daily {
            date: &day.date,
            total_tokens: day.total_tokens,
            cost_usd: day.cost_usd,
            cost_incomplete: !day.cost_is_complete,
            token_count_saturated: day.token_count_saturated,
            is_partial: history
                .partial_days
                .as_ref()
                .is_some_and(|days| days.contains(&day.date)),
        })
        .collect();
    serde_json::to_string(&Payload {
        display_name,
        source: "local_logs",
        daily,
    })
    .map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;
    use quotabar_engine::model::{
        DailyUsageEntry, ErrorCategory, ProviderInfo, ProviderUsageHistory,
    };
    use serde_json::{Value, json};

    fn snapshot() -> ProviderSnapshot {
        let info = ProviderInfo {
            id: "hermes".into(),
            display_name: "Hermes".into(),
        };
        let mut history = ProviderUsageHistory::default();
        history.series.daily.push(DailyUsageEntry {
            date: "2026-07-15".into(),
            total_tokens: 100,
            cost_usd: Some(0.0),
            cost_is_complete: false,
            token_count_saturated: true,
            has_unexplained_incomplete_cost: None,
            reported_cost: None,
            hours: None,
        });
        history.partial_days = Some(["2026-07-15".into()].into());
        ProviderSnapshot::new(&info, None, vec![], 0.0).with_usage_history(Some(history))
    }

    #[test]
    fn daily_cost_coverage_partial_days_and_saturation_cross_the_boundary() {
        let snapshot = snapshot();
        let raw = hermes_payload(&snapshot, "Hermes").unwrap().unwrap();
        let payload: Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(
            payload,
            json!({
                "displayName":"Hermes","source":"local_logs","daily":[{
                    "date":"2026-07-15","totalTokens":100,"costUsd":0.0,"costIncomplete":true,
                    "tokenCountSaturated":true,"isPartial":true
                }]
            })
        );
    }

    #[test]
    fn errors_cancellation_carried_and_fallback_history_are_not_queued() {
        for category in [ErrorCategory::Cancelled, ErrorCategory::Decoding] {
            let mut snapshot = snapshot();
            snapshot.error_category = Some(category);
            assert!(hermes_payload(&snapshot, "Hermes").unwrap().is_none());
        }
        let mut snapshot = snapshot();
        snapshot.carries_prior_history = Some(true);
        assert!(hermes_payload(&snapshot, "Hermes").unwrap().is_none());
        snapshot.carries_prior_history = None;
        snapshot.local_fallback_history = snapshot.usage_history.take();
        assert!(hermes_payload(&snapshot, "Hermes").unwrap().is_none());
        snapshot.usage_history = Some(ProviderUsageHistory::default());
        assert!(hermes_payload(&snapshot, "Hermes").unwrap().is_none());
    }
}

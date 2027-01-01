use super::*;
use super::engine_bridge_history::usage_history_payload;
use super::engine_bridge_output::{metric_line, value_text};
use crate::plugin_engine::runtime::MetricLine;
use quotabar_engine::model::{
    self, MetricChartPoint, MetricKind, MetricValue, ModelUsageBreakdown, ModelUsageEntry,
    ProviderInfo, ProviderUsageHistory,
};
use serde_json::{Value, json};

fn converted(line: model::MetricLine) -> Value {
    serde_json::to_value(metric_line(line)).unwrap()
}

fn info() -> ProviderInfo {
    ProviderInfo { id: "hermes".into(), display_name: "Hermes".into() }
}

fn hermes() -> LoadedPlugin {
    crate::plugin_engine::engine_providers::get("hermes").unwrap()
}

#[test]
fn only_listed_providers_that_are_asked_for_use_the_engine() {
    assert!(selects("hermes", "hermes"));
    assert!(selects(" cursor , hermes ", "hermes:work"));
    assert!(selects("cursor", "cursor"));
    assert!(selects("opencode", "opencode-go"));
    assert!(!selects("", "hermes"));
    assert!(!selects("cursor", "hermes"));
    assert!(!selects("amp", "amp"));
    for id in PROVIDERS {
        assert!(Engine::global().provider(engine_provider_id(id)).is_some(), "{id}");
        assert_eq!(ids_mapping(id), engine_provider_id(id));
    }
}

fn ids_mapping(id: &str) -> &str {
    if id == "opencode-go" { "opencode" } else { id }
}

#[test]
fn text_and_badges_keep_their_fields() {
    assert_eq!(
        converted(model::MetricLine::Text {
            label: "Plan".into(),
            value: "Pro".into(),
            color_hex: Some("#22C55E".into()),
            subtitle: Some("Since May".into()),
        }),
        json!({
            "type": "text", "label": "Plan", "value": "Pro", "color": "#22C55E", "subtitle": "Since May",
            "modelBreakdown": null, "statusDot": null, "expiryTooltip": null,
        })
    );
    assert_eq!(
        converted(model::MetricLine::Badge {
            label: "Status".into(),
            text: "Connected".into(),
            color_hex: None,
            subtitle: Some("Local".into()),
        }),
        json!({ "type": "badge", "label": "Status", "text": "Connected", "color": null, "subtitle": "Local" })
    );
}

#[test]
fn meters_keep_their_unit_and_reset_time() {
    use model::ProgressFormat as Engine;
    for (format, expected) in [
        (Engine::Percent, json!({ "kind": "percent" })),
        (Engine::Dollars, json!({ "kind": "dollars" })),
        (Engine::Currency("EUR".into()), json!({ "kind": "count", "suffix": "EUR" })),
        (Engine::Count("credits".into()), json!({ "kind": "count", "suffix": "credits" })),
    ] {
        assert_eq!(
            converted(model::MetricLine::Progress {
                label: "Weekly".into(),
                used: 12.5,
                limit: 100.0,
                format,
                resets_at: Some(1_784_115_000.25),
                period_duration_ms: Some(604_800_000),
                color_hex: Some("#000000".into()),
                detail: Some("not shown".into()),
            }),
            json!({
                "type": "progress", "label": "Weekly", "used": 12.5, "limit": 100.0, "format": expected,
                "resetsAt": "2026-07-15T11:30:00.250Z", "periodDurationMs": 604_800_000, "color": "#000000",
            })
        );
    }
}

#[test]
fn values_say_when_an_amount_is_an_estimate_or_too_low() {
    let dollars = MetricValue::new(3.5, MetricKind::Dollars);
    let tokens = MetricValue::new(12_900.0, MetricKind::Count).with_label("tokens");
    let euros = MetricValue { currency_code: Some("EUR".into()), ..dollars.clone() };
    for (value, expected) in [
        (dollars.clone(), "$3.50"),
        (dollars.clone().with_estimated(true), "~$3.50"),
        (euros, "3.50 EUR"),
        (tokens.clone(), "12.9K tokens"),
        (MetricValue { is_partial: Some(true), ..tokens.clone() }, "~12.9K tokens"),
        (MetricValue { is_lower_bound: Some(true), estimated: true, ..dollars }, "≥$3.50"),
        (MetricValue { token_count_saturated: Some(true), ..tokens }, "≥12.9K tokens"),
        (MetricValue::new(42.0, MetricKind::Percent), "42%"),
    ] {
        assert_eq!(value_text(&value), expected);
    }
}

#[test]
fn spend_rows_keep_exact_amounts_models_and_expiries() {
    let entry = |model: &str, total_tokens, cost_usd| ModelUsageEntry {
        model: model.into(),
        total_tokens,
        cost_usd,
        variants: None,
        cost_is_complete: None,
        token_count_saturated: None,
    };
    let line = converted(model::MetricLine::Values {
        label: "Today".into(),
        values: vec![
            MetricValue::new(0.42, MetricKind::Dollars).with_estimated(true),
            MetricValue::new(9_301.0, MetricKind::Count).with_label("tokens"),
        ],
        color_hex: None,
        expiries_at: vec![1_784_115_000.0],
        unknown_models: vec!["unpriced".into()],
        model_breakdown: Some(ModelUsageBreakdown {
            total_tokens: 9_301,
            token_count_saturated: None,
            total_cost_usd: Some(0.42),
            models: vec![entry("priced", 9_000, Some(0.42)), entry("unpriced", 301, None)],
            source_note: None,
        }),
    });
    assert_eq!(line["value"], "~$0.42 · 9.3K tokens");
    assert_eq!(line["usage"], json!({ "tokens": 9_301, "costUsd": 0.42 }));
    assert_eq!(line["resetCreditExpiries"], json!(["2026-07-15T11:30:00.000Z"]));
    assert_eq!(
        line["modelBreakdown"],
        json!([
            { "model": "priced", "tokens": 9_000, "costUsd": 0.42, "percent": 96.8 },
            { "model": "unpriced", "tokens": 301, "costUsd": null, "costIncomplete": true, "percent": 3.2 },
        ])
    );

    let balance = converted(model::MetricLine::values("Balance", vec![MetricValue::new(5.0, MetricKind::Dollars)]));
    assert!(balance.get("usage").is_none());
    let unpriced = MetricValue::new(10.0, MetricKind::Count).with_label("tokens");
    assert_eq!(
        converted(model::MetricLine::values("Today", vec![unpriced]))["usage"],
        json!({ "tokens": 10, "costUsd": null, "costIncomplete": true })
    );
}

#[test]
fn charts_show_the_cost_beside_the_tokens() {
    let point = |cost_usd, cost_is_lower_bound| MetricChartPoint {
        value: 600.0,
        label: "Jul 14".into(),
        value_label: Some("600 tokens".into()),
        cost_usd,
        cost_is_lower_bound,
    };
    let line = converted(model::MetricLine::Chart {
        label: "Usage Trend".into(),
        points: vec![point(None, None), point(Some(0.0), None), point(Some(1.5), None), point(Some(1.5), Some(true))],
        note: Some("Local".into()),
    });
    assert_eq!((&line["type"], &line["note"]), (&json!("barChart"), &json!("Local")));
    let labels: Vec<_> = line["points"].as_array().unwrap().iter().map(|point| &point["valueLabel"]).collect();
    assert_eq!(labels, ["600 tokens", "600 tokens", "$1.50 · 600 tokens", "≥$1.50 · 600 tokens"]);
}

#[test]
fn the_plan_and_both_warnings_survive() {
    let mut snapshot = ProviderSnapshot::new(&info(), Some("Pro".into()), vec![], 0.0);
    snapshot.warning = Some("Limits are old.".into());
    snapshot.history_warning = Some("History is partial.".into());
    let output = plugin_output(snapshot, "hermes", "Hermes (Work)", "icon.svg");
    assert_eq!(output.plan.as_deref(), Some("Pro"));
    assert_eq!(output.warning.as_deref(), Some("Limits are old. History is partial."));
    assert_eq!(output.display_name, "Hermes (Work)");
    assert_eq!(output.icon_url, "icon.svg");

    let failed = ProviderSnapshot::error(&info(), "Sign in again.", ErrorCategory::AuthExpired, 0.0);
    let output = plugin_output(failed, "hermes", "Hermes", "icon.svg");
    assert_eq!(crate::limits_export::probe_error_message(&output), Some("Sign in again."));
}

#[test]
fn public_antigravity_output_hides_live_quota_meters() {
    let antigravity = ProviderInfo { id: "antigravity".into(), display_name: "Antigravity".into() };
    let mut snapshot = ProviderSnapshot::new(
        &antigravity,
        Some("Google AI Pro".into()),
        vec![
            model::MetricLine::Progress {
                label: "Session".into(),
                used: 25.0,
                limit: 100.0,
                format: model::ProgressFormat::Percent,
                resets_at: None,
                period_duration_ms: None,
                color_hex: None,
                detail: None,
            },
            model::MetricLine::Text { label: "Today".into(), value: "$0.12".into(), color_hex: None, subtitle: None },
        ],
        0.0,
    );
    snapshot.warning = Some("Antigravity limits are old.".into());
    snapshot.history_warning = Some("History is partial.".into());
    let output = plugin_output(snapshot, "antigravity", "Antigravity", "icon.svg");
    assert_eq!(output.plan, None);
    assert_eq!(output.warning.as_deref(), Some("History is partial."));
    assert_eq!(output.lines.len(), 1);
    assert!(matches!(&output.lines[0], MetricLine::Text { label, .. } if label == "Today"));
    assert_eq!(engine_scope("antigravity"), Scope::PanelAccounting);
    assert_eq!(engine_scope("hermes"), Scope::Full);
}

#[test]
fn a_cancelled_refresh_returns_no_partial_result() {
    assert!(!cancel("hermes:cancel-test"));
    let request = InFlight::start("hermes:cancel-test");
    assert!(cancel("hermes:cancel-test"));
    let snapshot = Engine::global().refresh("hermes", RefreshContext::new(Scope::Full), Some(request.id)).unwrap();
    assert_eq!(snapshot.error_category, Some(ErrorCategory::Cancelled));
    assert!(snapshot.usage_history.is_none());
    drop(request);
    assert!(!cancel("hermes:cancel-test"));
}

#[test]
fn a_refresh_that_runs_out_of_time_says_so() {
    let output = probe(&hermes(), Path::new("."), "test", "hermes", "Hermes", Duration::ZERO, None, None).output;
    assert_eq!(crate::limits_export::probe_error_message(&output), Some("probe timed out after 0s"));
}

#[test]
fn daily_history_becomes_a_usage_daily_ingest_payload() {
    use quotabar_engine::model::{DailyModelUsageEntry, DailyUsageEntry, DailyUsageSeries, ModelUsageEntry, ModelUsageSeries};
    let history = ProviderUsageHistory {
        series: DailyUsageSeries {
            daily: vec![DailyUsageEntry {
                date: "2026-07-15".into(),
                total_tokens: 300,
                cost_usd: Some(1.25),
                cost_is_complete: true,
                has_unexplained_incomplete_cost: None,
                token_count_saturated: false,
                reported_cost: None,
                hours: None,
            }],
        },
        model_usage: Some(ModelUsageSeries {
            daily: vec![DailyModelUsageEntry {
                date: "2026-07-15".into(),
                models: vec![ModelUsageEntry {
                    model: "claude-sonnet".into(),
                    total_tokens: 200,
                    cost_usd: Some(1.25),
                    variants: None,
                    cost_is_complete: Some(true),
                    token_count_saturated: None,
                }],
            }],
        }),
        ..Default::default()
    };
    let payload: Value =
        serde_json::from_str(&usage_history_payload(&history, "Claude", "claude").unwrap())
            .unwrap();
    assert_eq!(payload["displayName"], "Claude");
    assert_eq!(payload["source"], "local_logs");
    assert_eq!(payload["daily"][0]["date"], "2026-07-15");
    assert_eq!(payload["daily"][0]["totalTokens"], 300);
    assert_eq!(payload["daily"][0]["costUsd"], 1.25);
    assert_eq!(payload["daily"][0]["costIncomplete"], false);
    assert_eq!(payload["daily"][0]["models"]["claude-sonnet"]["totalTokens"], 200);
    assert_eq!(payload["daily"][0]["models"]["claude-sonnet"]["costIncomplete"], false);

    let cursor: Value =
        serde_json::from_str(&usage_history_payload(&history, "Cursor", "cursor").unwrap())
            .unwrap();
    assert_eq!(cursor["source"], "cursor_events");
    assert_eq!(cursor["daily"][0]["costUsd"], 1.25);

    let mut billed = history.clone();
    billed.series.daily[0].reported_cost = Some(quotabar_engine::model::ReportedUsageCost {
        dollars: 0.42,
        covered_tokens: 300,
    });
    let cursor_billed: Value =
        serde_json::from_str(&usage_history_payload(&billed, "Cursor", "cursor").unwrap())
            .unwrap();
    assert_eq!(cursor_billed["source"], "cursor_billing_csv");
    assert_eq!(cursor_billed["daily"][0]["costUsd"], 0.42);

    let local_payloads =
        usage_history_payloads_for_source(&history, "Cursor", "cursor_transcripts");
    assert_eq!(local_payloads.len(), 1);
    let local: Value = serde_json::from_str(&local_payloads[0]).unwrap();
    assert_eq!(local["source"], "cursor_transcripts");

    let mut incomplete = history.clone();
    incomplete.series.daily[0].cost_is_complete = false;
    let payload: Value =
        serde_json::from_str(&usage_history_payload(&incomplete, "Claude", "claude").unwrap())
            .unwrap();
    assert_eq!(payload["daily"][0]["costIncomplete"], true);
    incomplete.series.daily[0].cost_is_complete = true;
    incomplete.series.daily[0].has_unexplained_incomplete_cost = Some(true);
    let payload: Value =
        serde_json::from_str(&usage_history_payload(&incomplete, "Claude", "claude").unwrap())
            .unwrap();
    assert_eq!(payload["daily"][0]["costIncomplete"], true);
}

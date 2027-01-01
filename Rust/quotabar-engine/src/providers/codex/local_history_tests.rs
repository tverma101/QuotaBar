use super::*;
use crate::context::Scope;
use serde_json::json;
use std::fs;

#[test]
fn local_history_combines_native_homes_with_estimates_without_subscription_auth() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let http = http::mock::MockClient::new(Vec::new());
    let provider = CodexProvider::new(http.clone(), home.to_owned());
    let mut roots = Vec::new();
    for name in ["a", "b"] {
        let root = home.join(name);
        fs::create_dir_all(root.join("sessions")).unwrap();
        // These credentials must never be parsed or offered to the subscription API.
        fs::write(root.join("auth.json"), "not subscription credentials").unwrap();
        let rows = [
            json!({"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}),
            json!({"type":"event_msg","timestamp":if name == "a" {"2027-01-01T12:00:00Z"} else {"2027-01-01T12:00:01Z"},"payload":{
                "type":"token_count","info":{"last_token_usage":{
                    "input_tokens":100,"cached_input_tokens":40,"output_tokens":10,"total_tokens":110
                }}
            }}),
        ];
        fs::write(
            root.join("sessions").join(format!("{name}.jsonl")),
            rows.iter()
                .map(|row| format!("{row}\n"))
                .collect::<String>(),
        )
        .unwrap();
        roots.push(root.to_string_lossy().into_owned());
    }
    roots.push(roots[0].clone());
    let config = CodexConfig::from_value(Some(&json!({
        "cardID":"codex@1234abcd", "historyOnly":true, "logHomes":roots
    })));
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = crate::time::parse_iso8601("2027-01-01T13:00:00Z").unwrap();
    for (scope, estimates) in [
        (Scope::Full, true),
        (Scope::LocalAccounting, false),
        (Scope::PanelAccounting, true),
    ] {
        ctx.scope = scope;
        let config = CodexConfig {
            estimate_costs: estimates,
            ..config.clone()
        };
        let snapshot = provider.refresh_with_config(&ctx, config.clone());
        assert!(snapshot.warning.is_none());
        assert!(snapshot.plan.is_none());
        assert!(snapshot.error_category.is_none());
        let dollars: Vec<_> = snapshot
            .lines
            .iter()
            .flat_map(|line| match line {
                MetricLine::Values { values, .. } => values
                    .iter()
                    .filter(|v| v.kind == crate::model::MetricKind::Dollars)
                    .collect(),
                _ => Vec::new(),
            })
            .collect();
        assert_eq!(!dollars.is_empty(), estimates);
        assert!(dollars
            .iter()
            .all(|value| value.estimated && value.number > 0.0));
        let history = snapshot.usage_history.unwrap();
        assert_eq!(
            history
                .series
                .daily
                .iter()
                .map(|day| day.total_tokens)
                .sum::<i64>(),
            220
        );
        assert!(history
            .series
            .daily
            .iter()
            .all(|day| day.cost_usd.is_some() == estimates));
        assert_eq!(history.api_estimate_by_day.is_some(), estimates);
        assert_eq!(!history.estimated_cost_days.unwrap().is_empty(), estimates);
        assert_eq!(
            history.model_usage.unwrap().daily[0].models[0].total_tokens,
            220
        );
    }
    for scope in [Scope::MenuBar, Scope::PanelMeters] {
        ctx.scope = scope;
        let snapshot = provider.refresh_with_config(&ctx, config.clone());
        assert!(snapshot.lines.is_empty());
        assert!(snapshot.usage_history.is_none());
    }
    assert!(http.requests.lock().unwrap().is_empty());
}

#[test]
fn empty_local_source_list_never_reads_default_subscription_history() {
    let temp = tempfile::tempdir().unwrap();
    let sessions = temp.path().join(".codex/sessions");
    fs::create_dir_all(&sessions).unwrap();
    fs::write(sessions.join("bad.jsonl"), "invalid subscription history").unwrap();
    let provider = CodexProvider::new(
        http::mock::MockClient::new(Vec::new()),
        temp.path().to_owned(),
    );
    let config = CodexConfig::from_value(Some(&json!({"historyOnly":true,"logHomes":[]})));
    let snapshot = provider.refresh_with_config(&RefreshContext::new(Scope::Full), config);
    assert!(snapshot.usage_history.unwrap().series.daily.is_empty());
    assert!(snapshot.error_category.is_none());
}

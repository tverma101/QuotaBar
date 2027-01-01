//! Reuse the engine corpus to check Windows history qualifications and friendly error output.

use super::*;
use quotabar_engine::model::ErrorCategory;
use quotabar_engine::providers::hermes::{self, fixture_support as fixtures};
use serde_json::json;

#[test]
fn shared_adversarial_hermes_fixtures_keep_windows_history_and_errors() {
    let expected = fixtures::expected();
    let cases = fixtures::cases();
    assert_eq!(cases.iter().filter(|c| c.posix_tz.is_none()).count(), 9);
    for case in cases.iter().filter(|c| c.posix_tz.is_none()) {
        fixtures::replay(case, |step, snapshot| {
            let golden = &expected[&step.expected];
            let payload = history::hermes_payload(snapshot, "Hermes").unwrap();
            let output = plugin_output(snapshot.clone(), "hermes", "Hermes", "fixture-icon");
            assert_eq!(output.provider_id, "hermes");
            assert_eq!(output.display_name, "Hermes");
            assert_eq!(output.icon_url, "fixture-icon");
            if let Some(category) = snapshot.error_category {
                assert!(payload.is_none(), "errors must not persist old history");
                let message = match category {
                    ErrorCategory::CredentialAccess => hermes::DATABASE_UNREADABLE_MSG,
                    ErrorCategory::NotLoggedIn => hermes::NOT_DETECTED_MSG,
                    ErrorCategory::Cancelled => "Refresh cancelled.",
                    other => panic!("unexpected fixture category: {other:?}"),
                };
                match output.lines.as_slice() {
                    [MetricLine::Badge { label, text, .. }] => {
                        assert_eq!(label, "Error");
                        assert_eq!(text, message);
                    }
                    other => panic!("expected a friendly error, got {other:?}"),
                }
                return;
            }
            let days = golden["daily"].as_array().unwrap();
            if days.is_empty() {
                assert!(payload.is_none());
                return;
            }
            let actual: serde_json::Value = serde_json::from_str(&payload.unwrap()).unwrap();
            let daily: Vec<_> = days
                .iter()
                .map(|d| {
                    json!({
                        "date": d["date"], "totalTokens": d["tokens"], "costUsd": d["costUSD"],
                        "costIncomplete": !d["complete"].as_bool().unwrap(),
                        "tokenCountSaturated": false, "isPartial": d["partial"],
                    })
                })
                .collect();
            assert_eq!(
                actual,
                json!({"displayName": "Hermes", "source": "local_logs", "daily": daily}),
                "{}: {}",
                case.name,
                step.expected
            );
        });
    }
}

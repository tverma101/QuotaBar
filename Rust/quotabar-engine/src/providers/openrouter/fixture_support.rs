//! Shared synthetic fixtures. Compiled only for tests and downstream test support.

use super::{auth, OpenRouterProvider, CREDITS_URL, KEY_URL};
use crate::context::{AccountCredentials, RefreshContext, Scope};
use crate::http::{mock::MockClient, Request, Response};
use crate::model::ProviderSnapshot;
use crate::providers::ProviderRuntime;
use serde::Deserialize;
use serde_json::{json, Value};

pub const FIXTURE_KEY: &str = "fixture-openrouter-key";
pub const NOW: f64 = 1_784_115_000.0;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Case {
    pub name: String,
    pub credits: Endpoint,
    pub key: Endpoint,
    pub expected: Value,
    pub presentation: Value,
    pub legacy_presentation: Option<Value>,
    pub legacy_difference: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Endpoint {
    pub status: u16,
    pub body_text: String,
}

pub fn cases() -> Vec<Case> {
    macro_rules! case {
        ($name:literal) => {
            include_str!(concat!(
                "../../../../../fixtures/providers/openrouter/",
                $name,
                ".json"
            ))
        };
    }
    [
        case!("paid-account"),
        case!("reported-zeroes"),
        case!("missing-amounts"),
        case!("forbidden-credits"),
        case!("failed-key"),
        case!("invalid-key"),
        case!("malformed-json"),
        case!("wrong-data-shape"),
        case!("server-failure"),
        case!("rate-limit"),
        case!("numeric-strings"),
        case!("negative-amounts"),
        case!("overspent-and-overremaining"),
        case!("numeric-plan"),
        case!("plan-without-measurements"),
    ]
    .into_iter()
    .map(|text| {
        let case: Case = serde_json::from_str(text).expect("valid OpenRouter fixture");
        assert_eq!(
            case.legacy_presentation.is_some(),
            case.legacy_difference.is_some(),
            "legacy differences need an explanation: {}",
            case.name
        );
        if let Some(legacy) = &case.legacy_presentation {
            assert_ne!(
                legacy, &case.presentation,
                "{} has no legacy difference",
                case.name
            );
            assert!(!case.legacy_difference.as_ref().unwrap().trim().is_empty());
        }
        case
    })
    .collect()
}

/// Replay two endpoints twice through one provider. No production HTTP client or paths are used.
pub fn replay(case: &Case) -> Vec<ProviderSnapshot> {
    let responses = (0..2)
        .flat_map(|_| [&case.credits, &case.key])
        .map(|endpoint| {
            Ok(Response {
                status: endpoint.status,
                headers: Vec::new(),
                body: endpoint.body_text.as_bytes().to_vec(),
            })
        })
        .collect();
    let client = MockClient::new(responses);
    let mut spec = auth::spec_with_paths(Vec::new());
    spec.env_names = &[];
    let provider = OpenRouterProvider::new(spec, client.clone());
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = NOW;
    ctx.account_credentials = Some(AccountCredentials::OpenRouterApiKey(FIXTURE_KEY.into()));
    let results = (0..2).map(|_| provider.refresh(&ctx)).collect();
    let requests = client.requests.lock().unwrap();
    assert_eq!(requests.len(), 4, "{} request count", case.name);
    for (index, request) in requests.iter().enumerate() {
        assert_request(request, index);
    }
    results
}

fn assert_request(request: &Request, index: usize) {
    assert_eq!(
        request.url,
        if index % 2 == 0 { CREDITS_URL } else { KEY_URL }
    );
    assert_eq!(request.method, "GET");
    assert!(request.body.is_none());
    assert_eq!(request.timeout, std::time::Duration::from_secs(15));
    assert!(request.headers.iter().any(|(name, value)| {
        name == "Authorization" && value == &format!("Bearer {FIXTURE_KEY}")
    }));
}

pub fn facts(snapshot: &ProviderSnapshot) -> Value {
    assert_eq!(snapshot.provider_id, "openrouter");
    assert_eq!(snapshot.display_name, "OpenRouter");
    assert_eq!(snapshot.refreshed_at, NOW);
    assert!(snapshot.usage_history.is_none());
    assert!(snapshot.local_fallback_history.is_none());
    assert!(snapshot.warning.is_none());
    assert!(snapshot.history_warning.is_none());
    json!({
        "plan": snapshot.plan,
        "errorCategory": snapshot.error_category,
        "lines": snapshot.lines,
    })
}

/// Keep comparison failures useful without exposing credential-shaped fields or local paths.
pub fn difference(actual: &Value, expected: &Value) -> Option<String> {
    (actual != expected).then(|| {
        let safe = |value: &Value| {
            let text = serde_json::to_string_pretty(value).unwrap();
            crate::redact::redact_log_message(&crate::redact::redact_body(&text))
        };
        format!("expected:\n{}\nactual:\n{}", safe(expected), safe(actual))
    })
}

pub fn assert_matches(name: &str, stage: &str, actual: &Value, expected: &Value) {
    if let Some(diff) = difference(actual, expected) {
        panic!("fixture differs: {name} ({stage})\n{diff}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_openrouter_fixtures_match_checked_facts_twice() {
        let cases = cases();
        assert_eq!(cases.len(), 15);
        for case in cases {
            for snapshot in replay(&case) {
                assert_matches(
                    &case.name,
                    "engine facts",
                    &facts(&snapshot),
                    &case.expected,
                );
            }
        }
    }

    #[test]
    #[should_panic(expected = "fixture differs: paid-account")]
    fn divergent_measurement_fails_the_fixture_gate() {
        let case = cases().remove(0);
        let mut wrong = case.expected.clone();
        wrong["lines"][0]["used"] = json!(999.0);
        assert_matches(&case.name, "negative control", &wrong, &case.expected);
    }

    #[test]
    fn fixture_differences_redact_sensitive_fields_and_local_paths() {
        let actual = json!({
            "access_token": "fixture-only-sensitive-token",
            "file": "/Users/fixture-person/private/account.json",
            "used": 999.0
        });
        let diff = difference(&actual, &json!({"used": 1.0})).unwrap();
        assert!(diff.contains("999.0"));
        assert!(diff.contains("1.0"));
        assert!(!diff.contains("fixture-only-sensitive-token"));
        assert!(!diff.contains("fixture-person"));
        assert!(difference(&actual, &actual).is_none());
    }
}

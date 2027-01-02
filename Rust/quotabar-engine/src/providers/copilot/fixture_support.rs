//! Synthetic Copilot fixtures shared with the retained Windows plugin comparison.

use super::auth::CopilotAuthStore;
use super::client::{USAGE_URL, USER_ORGS_URL};
use super::org::{OrgBillingState, OrgStateStore};
use super::CopilotProvider;
use crate::context::{AccountCredentials, RefreshContext, Scope};
use crate::http::{mock::MockClient, Request, Response};
use crate::model::ProviderSnapshot;
use crate::providers::ProviderRuntime;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub const NOW: f64 = 1_784_115_000.0;
pub const KEYS: [&str; 2] = ["fixture-copilot-base-token", "fixture-copilot-extra-token"];
const SECRET: &str = "fixture-response-secret";

#[derive(Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Case {
    pub name: String,
    pub responses: Vec<FixtureResponse>,
    pub legacy_responses: Option<Vec<FixtureResponse>>,
    pub expected: Value,
    pub presentation: Value,
    pub legacy_presentation: Option<Value>,
    pub legacy_difference: Option<String>,
}

#[derive(Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FixtureResponse {
    pub url: String,
    pub status: u16,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    pub body_text: String,
}

impl Case {
    pub fn legacy_responses(&self) -> &[FixtureResponse] {
        self.legacy_responses
            .as_deref()
            .unwrap_or(self.responses.as_slice())
    }
}

pub fn cases() -> Vec<Case> {
    let cases: Vec<Case> = serde_json::from_str(include_str!(
        "../../../../../fixtures/providers/copilot/cases.json"
    ))
    .expect("valid Copilot fixtures");
    let mut seen = HashSet::new();
    for case in &cases {
        assert!(
            seen.insert(case.name.as_str()),
            "duplicate fixture name {}",
            case.name
        );
        assert!(!case.responses.is_empty(), "{} needs responses", case.name);
        let differs = case.legacy_presentation.is_some() || case.legacy_responses.is_some();
        assert_eq!(
            differs,
            case.legacy_difference.is_some(),
            "{} needs an explained difference",
            case.name
        );
        if let Some(reason) = &case.legacy_difference {
            assert!(!reason.trim().is_empty());
        }
        if let Some(legacy) = &case.legacy_presentation {
            assert_ne!(legacy, &case.presentation);
        }
        if let Some(legacy) = &case.legacy_responses {
            assert_ne!(legacy, &case.responses);
        }
    }
    cases
}

#[derive(Default)]
struct MemoryOrgStore {
    state: Mutex<OrgBillingState>,
}

impl OrgStateStore for MemoryOrgStore {
    fn load(&self) -> OrgBillingState {
        self.state.lock().unwrap().clone()
    }
    fn save(&self, state: &OrgBillingState) {
        *self.state.lock().unwrap() = state.clone();
    }
}

/// Run both saved identities twice through fresh providers, stores and HTTP mocks.
pub fn replay(case: &Case) -> Vec<ProviderSnapshot> {
    let mut results = Vec::new();
    for key in KEYS.iter() {
        for _run in 0..2 {
            let responses = case
                .responses
                .iter()
                .map(|fixture| {
                    Ok(Response {
                        status: fixture.status,
                        headers: fixture
                            .headers
                            .iter()
                            .map(|(name, value)| (name.clone(), value.clone()))
                            .collect(),
                        body: fixture.body_text.as_bytes().to_vec(),
                    })
                })
                .collect();
            let client = MockClient::new(responses);
            let store = CopilotAuthStore {
                editor_paths: Vec::new(),
                gh_hosts_paths: Vec::new(),
                require_gh_account: false,
                windows_discovery: false,
                state_path: None,
            };
            let org_store = Arc::new(MemoryOrgStore::default());
            let provider = CopilotProvider::new(store, client.clone(), org_store);
            let mut ctx = RefreshContext::new(Scope::Full);
            ctx.now = NOW;
            ctx.account_credentials = Some(AccountCredentials::CopilotToken((*key).into()));
            results.push(provider.refresh(&ctx));
            let requests = client.requests.lock().unwrap();
            assert_eq!(
                requests.len(),
                case.responses.len(),
                "{} request count: snapshot plan={:?} error={:?} lines={:?} urls={:?}",
                case.name,
                results.last().unwrap().plan,
                results.last().unwrap().error_category,
                results.last().unwrap().lines,
                requests.iter().map(|r| r.url.as_str()).collect::<Vec<_>>()
            );
            for (request, expected) in requests.iter().zip(&case.responses) {
                assert_request(request, expected, key);
            }
            assert!(
                client.responses.lock().unwrap().is_empty(),
                "{} unused responses",
                case.name
            );
        }
    }
    results
}

fn assert_request(request: &Request, expected: &FixtureResponse, key: &str) {
    assert_eq!(request.url, expected.url);
    assert_eq!(request.method, "GET");
    assert!(request.body.is_none());
    let usage = request.url == USAGE_URL;
    let org = request.url.starts_with("https://api.github.com/user/orgs")
        || request.url.starts_with("https://api.github.com/orgs/");
    assert!(usage || org, "unexpected endpoint {}", request.url);
    assert_eq!(
        request.timeout,
        Duration::from_secs(if usage { 10 } else { 15 })
    );
    let mut wanted = vec![
        ("Authorization", format!("token {key}")),
        (
            "Accept",
            if usage {
                "application/json".to_string()
            } else {
                "application/vnd.github+json".to_string()
            },
        ),
    ];
    if usage {
        wanted.extend([
            ("Editor-Version", "vscode/1.96.2".into()),
            ("Editor-Plugin-Version", "copilot-chat/0.26.7".into()),
            ("User-Agent", "GitHubCopilotChat/0.26.7".into()),
            ("X-Github-Api-Version", "2025-04-01".into()),
        ]);
    } else {
        wanted.extend([
            ("User-Agent", "QuotaBar".into()),
            ("X-GitHub-Api-Version", "2022-11-28".into()),
        ]);
    }
    for (name, value) in wanted {
        assert!(
            request
                .headers
                .iter()
                .any(|(header, actual)| header.eq_ignore_ascii_case(name) && actual == &value),
            "{} missing {name}: {value}; got {:?}",
            expected.url,
            request.headers
        );
    }
}

pub fn facts(snapshot: &ProviderSnapshot) -> Value {
    assert_eq!(snapshot.provider_id, "copilot");
    assert_eq!(snapshot.display_name, "Copilot");
    assert_eq!(snapshot.refreshed_at, NOW);
    assert!(snapshot.usage_history.is_none());
    assert!(snapshot.local_fallback_history.is_none());
    assert!(snapshot.history_refreshed_at.is_none());
    assert!(snapshot.warning.is_none());
    assert!(snapshot.history_warning.is_none());
    let encoded = serde_json::to_string(snapshot).unwrap();
    for secret in KEYS.into_iter().chain([SECRET]) {
        assert!(!encoded.contains(secret));
    }
    json!({
        "plan": snapshot.plan,
        "errorCategory": snapshot.error_category,
        "lines": snapshot.lines,
    })
}

pub fn assert_matches(name: &str, stage: &str, actual: &Value, expected: &Value) {
    let safe = |value: &Value| {
        crate::redact::redact_log_message(&crate::redact::redact_body(
            &serde_json::to_string_pretty(value).unwrap(),
        ))
    };
    assert!(
        actual == expected,
        "fixture differs: {name} ({stage})\nexpected: {}\nactual: {}",
        safe(expected),
        safe(actual)
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_copilot_fixtures_match_checked_facts_twice_per_account() {
        let cases = cases();
        assert_eq!(cases.len(), 23);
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
    #[should_panic(expected = "fixture differs: paid-plan")]
    fn divergent_measurement_fails_the_fixture_gate() {
        let case = cases().remove(0);
        let mut wrong = case.expected.clone();
        wrong["lines"][0]["used"] = json!(99.0);
        assert_matches(&case.name, "negative control", &wrong, &case.expected);
    }
}

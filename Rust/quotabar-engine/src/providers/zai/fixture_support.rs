//! Synthetic quota fixtures shared with the retained Windows plugin comparison.

use super::{auth, zcode::ZCodeUsageScanner, ZAIProvider, QUOTA_URL, SUBSCRIPTION_URL};
use crate::context::{AccountCredentials, RefreshContext, Scope};
use crate::http::{mock::MockClient, Request, Response};
use crate::model::ProviderSnapshot;
use crate::pricing::{PricingStore, StoreConfig};
use crate::providers::ProviderRuntime;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};

pub const NOW: f64 = 1_784_115_000.0;
pub const KEYS: [&str; 2] = ["fixture-zai-base-key", "fixture-zai-extra-key"];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Case {
    pub name: String,
    pub quota: Endpoint,
    pub subscription: Endpoint,
    pub expect_subscription: bool,
    pub legacy_expect_subscription: Option<bool>,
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

impl Case {
    pub fn endpoints(&self, legacy: bool) -> Vec<&Endpoint> {
        let subscription = if legacy {
            self.legacy_expect_subscription
                .unwrap_or(self.expect_subscription)
        } else {
            self.expect_subscription
        };
        std::iter::once(&self.quota)
            .chain(subscription.then_some(&self.subscription))
            .collect()
    }
}

pub fn cases() -> Vec<Case> {
    let cases: Vec<Case> = serde_json::from_str(include_str!(
        "../../../../../fixtures/providers/zai/cases.json"
    ))
    .expect("valid Z.ai fixtures");
    let mut seen = HashSet::new();
    for case in &cases {
        assert!(
            seen.insert(case.name.as_str()),
            "duplicate fixture name {}",
            case.name
        );
        let differs =
            case.legacy_presentation.is_some() || case.legacy_expect_subscription.is_some();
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
        if let Some(legacy) = case.legacy_expect_subscription {
            assert_ne!(legacy, case.expect_subscription);
        }
    }
    cases
}

/// Run both saved identities twice through the real provider with a fixed manual-refresh clock.
pub fn replay(case: &Case) -> Vec<ProviderSnapshot> {
    let dir = tempfile::tempdir().unwrap();
    let responses = (0..4)
        .flat_map(|_| case.endpoints(false))
        .map(|endpoint| {
            Ok(Response {
                status: endpoint.status,
                headers: vec![],
                body: endpoint.body_text.as_bytes().to_vec(),
            })
        })
        .collect();
    let client = MockClient::new(responses);
    let mut spec = auth::spec_with_paths(vec![]);
    spec.env_names = &[];
    let scanner = ZCodeUsageScanner::new(
        dir.path().join("missing.sqlite"),
        dir.path().join("missing-leveldb"),
    )
    .with_cache_dir(dir.path().join("scanner-cache"));
    let pricing = PricingStore::new(StoreConfig {
        http: Arc::new(crate::http::mock::FnClient::new(|_| {
            panic!("unexpected fixture pricing request")
        })),
        cache_dir: Some(dir.path().join("pricing")),
        now: Arc::new(|| NOW),
        source_urls: HashMap::new(),
        bundled: Arc::new(|_| None),
    });
    let provider =
        ZAIProvider::new(spec, client.clone(), scanner).with_fixture_pricing_store(pricing);
    let mut results = vec![];
    for (account, key) in KEYS.iter().enumerate() {
        let mut ctx = RefreshContext::new(Scope::Full);
        ctx.now = NOW;
        ctx.is_manual = true;
        ctx.skip_model_catalog_refresh = true;
        ctx.account_credentials = Some(AccountCredentials::ZaiApiKey {
            key: (*key).into(),
            include_machine_history: account == 0,
        });
        results.extend((0..2).map(|_| provider.refresh(&ctx)));
    }
    let requests = client.requests.lock().unwrap();
    let count = case.endpoints(false).len();
    assert_eq!(requests.len(), 4 * count, "{} request count", case.name);
    for (index, request) in requests.iter().enumerate() {
        assert_request(request, index % count, KEYS[index / (2 * count)]);
    }
    assert!(!dir.path().join("missing.sqlite").exists());
    assert!(!dir.path().join("pricing").exists());
    results
}

fn assert_request(request: &Request, endpoint: usize, key: &str) {
    assert_eq!(
        request.url,
        if endpoint == 0 {
            QUOTA_URL
        } else {
            SUBSCRIPTION_URL
        }
    );
    assert_eq!(request.method, "GET");
    assert!(request.body.is_none());
    assert_eq!(request.timeout, std::time::Duration::from_secs(15));
    for (name, value) in [
        ("Authorization", format!("Bearer {key}")),
        ("Accept", "application/json".into()),
    ] {
        assert!(request
            .headers
            .iter()
            .any(|(n, v)| n == name && v == &value));
    }
}

pub fn facts(snapshot: &ProviderSnapshot) -> Value {
    assert_eq!(snapshot.provider_id, "zai");
    assert_eq!(snapshot.display_name, "Z.ai");
    assert_eq!(snapshot.refreshed_at, NOW);
    assert!(snapshot.usage_history.is_none());
    assert!(snapshot.local_fallback_history.is_none());
    assert!(snapshot.history_refreshed_at.is_none());
    assert!(snapshot.warning.is_none());
    assert!(snapshot.history_warning.is_none());
    let encoded = serde_json::to_string(snapshot).unwrap();
    for secret in KEYS.into_iter().chain(["fixture-response-secret"]) {
        assert!(!encoded.contains(secret));
    }
    json!({
        "plan": snapshot.plan,
        "errorCategory": snapshot.error_category,
        "clearsPriorQuota": snapshot.clears_prior_menu_bar_quota_state,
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
    fn shared_zai_quota_fixtures_match_checked_facts_twice_per_account() {
        let cases = cases();
        assert_eq!(cases.len(), 41);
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
    #[should_panic(expected = "fixture differs: enveloped-numeric-strings")]
    fn divergent_measurement_fails_the_fixture_gate() {
        let case = cases().remove(0);
        let mut wrong = case.expected.clone();
        wrong["lines"][0]["used"] = json!(12.51);
        assert_matches(&case.name, "negative control", &wrong, &case.expected);
    }
}

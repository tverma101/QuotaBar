//! Selected-account credentials must never borrow machine auth or another account's history.

use super::*;
use crate::context::Scope;
use crate::host::{self, Host, LogLevel, SecureReadOutcome, SecureReadRequest};
use crate::http::{mock::FnClient, Response};
use crate::pricing::StoreConfig;
use serde_json::json;
use std::collections::HashMap;

const NOW: f64 = 1_794_160_000.0;
const SCOPES: [Scope; 5] = [
    Scope::Full,
    Scope::MenuBar,
    Scope::PanelMeters,
    Scope::LocalAccounting,
    Scope::PanelAccounting,
];

struct NoDiscovery;

impl Host for NoDiscovery {
    fn log(&self, _: LogLevel, _: &str, message: &str) {
        assert!(!message.contains("fixture-key"));
    }
    fn log_level(&self) -> LogLevel {
        LogLevel::Debug
    }
    fn env_var(&self, _: &str) -> Option<String> {
        panic!("unexpected credential discovery")
    }
    fn secure_read(&self, _: &SecureReadRequest) -> SecureReadOutcome {
        panic!("unexpected credential read")
    }
    fn secure_write(&self, _: &host::SecureWriteRequest) -> host::SecureWriteOutcome {
        panic!("unexpected credential write")
    }
    fn secure_delete(&self, _: &host::SecureDeleteRequest) -> host::SecureDeleteOutcome {
        panic!("unexpected credential deletion")
    }
}

fn context(key: &str, include_machine_history: bool, scope: Scope) -> RefreshContext {
    let mut context = RefreshContext::new(scope);
    context.now = NOW;
    context.account_credentials = Some(AccountCredentials::ZaiApiKey {
        key: key.into(),
        include_machine_history,
    });
    context
}

fn ok(body: serde_json::Value) -> Result<Response, HttpError> {
    Ok(Response {
        status: 200,
        headers: vec![],
        body: serde_json::to_vec(&body).unwrap(),
    })
}

fn successful_http() -> Arc<FnClient> {
    Arc::new(FnClient::new(|request| {
        assert!(request
            .headers
            .iter()
            .any(|(name, value)| name == "Authorization" && value == "Bearer saved-fixture-key"));
        match request.url.as_str() {
            QUOTA_URL => ok(
                json!({"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":25}]}}),
            ),
            SUBSCRIPTION_URL => ok(json!({"data":[{"productName":"Selected Plan"}]})),
            _ => panic!("unexpected endpoint"),
        }
    }))
}

fn provider(dir: &std::path::Path, http: Arc<dyn HttpClient>) -> ZAIProvider {
    // Valid machine history is a positive control for the exclusion assertions below.
    let db = dir.join("history.sqlite");
    crate::sqlite::execute(&db,
        "CREATE TABLE model_usage (input_tokens INTEGER, output_tokens INTEGER, provider_id TEXT, started_at INTEGER);
         INSERT INTO model_usage VALUES (100, 20, 'account:zai-start-plan', 1794160000000);"
    ).unwrap();
    let leveldb = dir.join("leveldb");
    std::fs::create_dir(&leveldb).unwrap();
    let payload = "zcode:usage-entitlement:subscription-v2:account:zai-start-plan:[\"hash\",{}]:auth:1\u{0001}{\"cachedAt\":1794163892440,\"snapshot\":{\"quota\":{\"level\":\"Start\",\"limits\":[{\"planId\":\"zcode-v3-start-plan-1106-wk\",\"period\":\"one_time\",\"unit\":500000000,\"usage\":100000000,\"remaining\":400000000,\"nextResetTime\":1794186000000}]}}}";
    std::fs::write(leveldb.join("000001.log"), payload).unwrap();
    let scanner = ZCodeUsageScanner::new(db, leveldb).with_cache_dir(dir.join("scanner-cache"));
    // Discovery would fail on this directory rather than reaching a real credential file.
    let mut provider = ZAIProvider::new(
        auth::spec_with_paths(vec![dir.to_path_buf()]),
        http,
        scanner,
    );
    provider.pricing_store = Some(PricingStore::new(StoreConfig {
        http: Arc::new(FnClient::new(|_| panic!("unexpected pricing request"))),
        cache_dir: Some(dir.join("pricing")),
        now: Arc::new(|| NOW),
        source_urls: HashMap::new(),
        bundled: Arc::new(|_| None),
    }));
    provider
}

fn assert_no_machine_data(snapshot: &ProviderSnapshot) {
    assert!(snapshot.usage_history.is_none());
    assert!(snapshot.local_fallback_history.is_none());
    assert!(snapshot.history_warning.is_none());
    assert!(snapshot.history_refreshed_at.is_none());
    for label in ["Today", "This Week", "Weekend Build"] {
        assert!(!snapshot.lines.iter().any(|line| line.label() == label));
    }
    assert_ne!(snapshot.plan.as_deref(), Some("Start Plan"));
}

#[test]
fn extra_account_never_reads_or_caches_machine_history_in_any_scope() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        let dir = tempfile::tempdir().unwrap();
        let http = successful_http();
        let provider = provider(dir.path(), http.clone());
        for scope in SCOPES {
            let context = context(" saved-fixture-key ", false, scope);
            assert!(context.config.is_none());
            assert!(!format!("{context:?}").contains("fixture-key"));
            let snapshot = provider.refresh(&context);
            assert!(!snapshot.is_error());
            assert_no_machine_data(&snapshot);
            if scope.suppresses_live_quota() {
                assert!(snapshot.lines.is_empty());
            } else {
                assert_eq!(snapshot.plan.as_deref(), Some("Selected Plan"));
            }
            assert!(!serde_json::to_string(&snapshot)
                .unwrap()
                .contains("fixture-key"));
        }
        assert_eq!(http.requests.lock().unwrap().len(), 4);
        assert!(!dir.path().join("scanner-cache").exists());
        assert!(!dir.path().join("pricing").exists());
        // The same runtime and sources still supply the base card's history and promotion.
        let base = provider.refresh(&context("saved-fixture-key", true, Scope::Full));
        assert_eq!(
            base.usage_history.unwrap().series.daily[0].total_tokens,
            120
        );
        assert!(base
            .lines
            .iter()
            .any(|line| line.label() == "Weekend Build"));
        // A warm machine cache must not become another account's history either.
        let extra = provider.refresh(&context("saved-fixture-key", false, Scope::Full));
        assert_no_machine_data(&extra);
    });
}

#[test]
fn invalid_saved_keys_never_fall_back_to_machine_auth_history_or_plan() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        for status in [401, 403, 429, 500] {
            let dir = tempfile::tempdir().unwrap();
            let local = dir.path().join("key.json");
            let raw = r#"{"apiKey":"local-fixture-key"}"#;
            std::fs::write(&local, raw).unwrap();
            let http = Arc::new(FnClient::new(move |request| {
                assert_eq!(request.url, QUOTA_URL);
                assert!(request
                    .headers
                    .iter()
                    .any(|(name, value)| name == "Authorization"
                        && value == "Bearer invalid-fixture-key"));
                Ok(Response {
                    status,
                    headers: vec![],
                    body: b"fixture-response-secret".to_vec(),
                })
            }));
            let mut provider = provider(dir.path(), http.clone());
            provider.spec = Some(auth::spec_with_paths(vec![local.clone()]));
            let snapshot = provider.refresh(&context("invalid-fixture-key", false, Scope::Full));
            assert_eq!(
                snapshot.error_category,
                Some(if status == 401 || status == 403 {
                    ErrorCategory::AuthInvalid
                } else {
                    ErrorCategory::http(status)
                })
            );
            assert_no_machine_data(&snapshot);
            assert_eq!(http.requests.lock().unwrap().len(), 1);
            let encoded = serde_json::to_string(&snapshot).unwrap();
            assert!(
                !encoded.contains("fixture-key") && !encoded.contains("fixture-response-secret")
            );
            assert_eq!(std::fs::read_to_string(local).unwrap(), raw);
        }
    });
}

#[test]
fn base_saved_key_keeps_local_history_and_an_actionable_quota_failure() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        let dir = tempfile::tempdir().unwrap();
        let http = Arc::new(FnClient::new(|_| {
            Ok(Response {
                status: 401,
                headers: vec![],
                body: vec![],
            })
        }));
        let provider = provider(dir.path(), http.clone());
        let snapshot = provider.refresh(&context("invalid-fixture-key", true, Scope::Full));
        assert_eq!(snapshot.warning.as_deref(), Some(auth::INVALID_KEY_ERROR));
        assert_eq!(snapshot.quota_refreshed_at, Some(time::DISTANT_PAST));
        assert_eq!(
            snapshot.usage_history.unwrap().series.daily[0].total_tokens,
            120
        );
        assert_eq!(http.requests.lock().unwrap().len(), 1);
    });
}

#[test]
fn extra_account_network_no_plan_and_decoding_failures_never_attach_local_data() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        let cases = [
            (None, ErrorCategory::Network),
            (
                Some(r#"{"success":false,"msg":"No coding plan"}"#),
                ErrorCategory::NotAvailable,
            ),
            (Some("malformed"), ErrorCategory::Decoding),
        ];
        for (body, category) in cases {
            let dir = tempfile::tempdir().unwrap();
            let http = Arc::new(FnClient::new(move |_| match body {
                None => Err(HttpError::Transport("fixture-response-secret".into())),
                Some(body) => Ok(Response {
                    status: 200,
                    headers: vec![],
                    body: body.as_bytes().to_vec(),
                }),
            }));
            let provider = provider(dir.path(), http);
            let snapshot = provider.refresh(&context("saved-fixture-key", false, Scope::Full));
            assert_eq!(snapshot.error_category, Some(category));
            assert_no_machine_data(&snapshot);
            assert!(!serde_json::to_string(&snapshot)
                .unwrap()
                .contains("fixture-response-secret"));
            assert!(!dir.path().join("scanner-cache").exists());
        }
    });
}

#[test]
fn empty_keys_wrong_family_and_cancellation_cannot_discover_or_scan() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        let dir = tempfile::tempdir().unwrap();
        let provider = provider(
            dir.path(),
            Arc::new(FnClient::new(|_| panic!("unexpected request"))),
        );
        for scope in SCOPES {
            for include_history in [false, true] {
                let mut context = context("  ", include_history, scope);
                assert_eq!(
                    provider.refresh(&context).error_category,
                    Some(ErrorCategory::NotLoggedIn)
                );
                context.account_credentials = Some(AccountCredentials::OpenRouterApiKey(
                    "wrong-fixture-key".into(),
                ));
                assert_eq!(
                    provider.refresh(&context).error_category,
                    Some(ErrorCategory::NotLoggedIn)
                );
                context.cancel.cancel();
                assert_eq!(
                    provider.refresh(&context).error_category,
                    Some(ErrorCategory::Cancelled)
                );
            }
        }
        assert!(!dir.path().join("scanner-cache").exists());
        assert!(!dir.path().join("pricing").exists());
    });
}

#[test]
fn subscription_cache_never_supplies_another_keys_plan() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        let dir = tempfile::tempdir().unwrap();
        let http = Arc::new(FnClient::new(|request| {
            if request.url == QUOTA_URL {
                return ok(json!({"data":{"limits":[]}}));
            }
            assert_eq!(request.url, SUBSCRIPTION_URL);
            let key = request
                .headers
                .iter()
                .find(|(name, _)| name == "Authorization")
                .unwrap()
                .1
                .as_str();
            match key {
                "Bearer first-fixture-key" => ok(json!({"data":[{"productName":"First Plan"}]})),
                "Bearer second-fixture-key" => ok(json!({"data":[{"productName":"Second Plan"}]})),
                "Bearer failed-fixture-key" => Err(HttpError::Transport("offline".into())),
                _ => panic!("unexpected key"),
            }
        }));
        let provider = provider(dir.path(), http.clone());
        for (key, plan) in [
            ("first-fixture-key", Some("First Plan")),
            ("first-fixture-key", Some("First Plan")),
            ("second-fixture-key", Some("Second Plan")),
            ("failed-fixture-key", None),
        ] {
            let snapshot = provider.refresh(&context(key, false, Scope::Full));
            assert_eq!(snapshot.plan.as_deref(), plan);
            assert_no_machine_data(&snapshot);
        }
        assert_eq!(http.requests.lock().unwrap().len(), 7);
    });
}

#[test]
fn cancellation_after_quota_never_fetches_plan_or_local_history() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        let dir = tempfile::tempdir().unwrap();
        let context = context("saved-fixture-key", false, Scope::Full);
        let cancel = context.cancel.clone();
        let http = Arc::new(FnClient::new(move |_| {
            cancel.cancel();
            ok(json!({"data":{"limits":[]}}))
        }));
        let provider = provider(dir.path(), http.clone());
        let snapshot = provider.refresh(&context);
        assert_eq!(snapshot.error_category, Some(ErrorCategory::Cancelled));
        assert_eq!(http.requests.lock().unwrap().len(), 1);
        assert_no_machine_data(&snapshot);
        assert!(!dir.path().join("scanner-cache").exists());
    });
}

#[test]
fn malformed_quota_never_requests_subscription_or_populates_local_caches() {
    host::with_test_host(Arc::new(NoDiscovery), || {
        for body in [
            "malformed",
            "[]",
            r#"{"data":{"limits":true}}"#,
            r#"{"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":false}]}}"#,
        ] {
            let dir = tempfile::tempdir().unwrap();
            let http = Arc::new(FnClient::new(move |request| {
                assert_eq!(
                    request.url, QUOTA_URL,
                    "unusable quota requested a subscription"
                );
                Ok(Response {
                    status: 200,
                    headers: vec![],
                    body: body.as_bytes().to_vec(),
                })
            }));
            let provider = provider(dir.path(), http.clone());
            let snapshot = provider.refresh(&context("saved-fixture-key", false, Scope::Full));
            assert_eq!(snapshot.error_category, Some(ErrorCategory::Decoding));
            assert_eq!(http.requests.lock().unwrap().len(), 1);
            assert_no_machine_data(&snapshot);
            assert!(!dir.path().join("scanner-cache").exists());
            assert!(!dir.path().join("pricing").exists());
        }
    });
}

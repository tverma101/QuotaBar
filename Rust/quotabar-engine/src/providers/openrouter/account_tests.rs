use super::*;
use crate::context::Scope;
use crate::host::{
    self, Host, LogLevel, SecureDeleteOutcome, SecureDeleteRequest, SecureReadOutcome,
    SecureReadRequest, SecureWriteOutcome, SecureWriteRequest,
};
use crate::http::{mock::FnClient, Response};
use crate::Engine;
use serde_json::json;

struct NoLocalCredentials;

impl Host for NoLocalCredentials {
    fn log(&self, _: LogLevel, _: &str, message: &str) {
        assert!(!message.contains("fixture-key"));
    }
    fn log_level(&self) -> LogLevel {
        LogLevel::Debug
    }
    fn env_var(&self, _: &str) -> Option<String> {
        panic!("must not discover environment credentials")
    }
    fn secure_read(&self, _: &SecureReadRequest) -> SecureReadOutcome {
        panic!("must not read machine credentials")
    }
    fn secure_write(&self, _: &SecureWriteRequest) -> SecureWriteOutcome {
        panic!("must not save machine credentials")
    }
    fn secure_delete(&self, _: &SecureDeleteRequest) -> SecureDeleteOutcome {
        panic!("must not clear machine credentials")
    }
}

fn response(status: u16) -> Result<Response, HttpError> {
    Ok(Response {
        status,
        headers: vec![],
        body: serde_json::to_vec(
            &json!({"data":{"total_credits":10,"total_usage":1,"usage_daily":1}}),
        )
        .unwrap(),
    })
}

fn bound_context(key: &str) -> RefreshContext {
    let mut context = RefreshContext::new(Scope::Full);
    context.account_credentials = Some(AccountCredentials::OpenRouterApiKey(key.into()));
    context
}

#[test]
fn saved_key_bypasses_local_discovery_and_has_no_credential_side_effects() {
    host::with_test_host(Arc::new(NoLocalCredentials), || {
        let dir = tempfile::tempdir().unwrap();
        // A directory fails config reads if discovery is accidentally used.
        let provider = OpenRouterProvider::new(
            auth::spec_with_paths(vec![dir.path().to_path_buf()]),
            Arc::new(FnClient::new(|request| {
                assert!(request
                    .headers
                    .iter()
                    .any(|(name, value)| name == "Authorization"
                        && value == "Bearer saved-fixture-key"));
                response(200)
            })),
        );
        let context = bound_context(" saved-fixture-key ");
        let debug = format!("{context:?}");
        assert!(debug.contains("[REDACTED]"));
        assert!(!debug.contains("fixture-key"));
        let engine = Engine::new(vec![Arc::new(provider)]);
        let snapshot = engine.refresh(ID, context, Some(501)).unwrap();
        assert!(!snapshot.is_error());
        assert!(!serde_json::to_string(&snapshot)
            .unwrap()
            .contains("fixture-key"));
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
    });
}

#[test]
fn invalid_saved_key_never_retries_with_a_valid_local_key() {
    host::with_test_host(Arc::new(NoLocalCredentials), || {
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("key.json");
        let text = r#"{"apiKey":"local-fixture-key"}"#;
        std::fs::write(&config, text).unwrap();
        let http = Arc::new(FnClient::new(|request| {
            assert!(request
                .headers
                .iter()
                .any(|(name, value)| name == "Authorization"
                    && value == "Bearer invalid-fixture-key"));
            response(401)
        }));
        let provider =
            OpenRouterProvider::new(auth::spec_with_paths(vec![config.clone()]), http.clone());
        let snapshot = provider.refresh(&bound_context("invalid-fixture-key"));
        assert_eq!(snapshot.error_category, Some(ErrorCategory::AuthInvalid));
        assert_eq!(http.requests.lock().unwrap().len(), 2);
        assert_eq!(std::fs::read_to_string(config).unwrap(), text);
    });
}

#[test]
fn empty_explicit_key_and_cancellation_never_discover_or_request() {
    host::with_test_host(Arc::new(NoLocalCredentials), || {
        let dir = tempfile::tempdir().unwrap();
        let provider = OpenRouterProvider::new(
            auth::spec_with_paths(vec![dir.path().to_path_buf()]),
            Arc::new(FnClient::new(|_| panic!("must not request"))),
        );
        assert_eq!(
            provider.refresh(&bound_context("  ")).error_category,
            Some(ErrorCategory::NotLoggedIn)
        );
        let cancelled = bound_context("saved-fixture-key");
        cancelled.cancel.cancel();
        assert_eq!(
            provider.refresh(&cancelled).error_category,
            Some(ErrorCategory::Cancelled)
        );
        let unbound = RefreshContext::new(Scope::Full);
        unbound.cancel.cancel();
        assert_eq!(
            provider.refresh(&unbound).error_category,
            Some(ErrorCategory::Cancelled)
        );
        let mut wrong_family = bound_context("unused");
        wrong_family.account_credentials = Some(AccountCredentials::ZaiApiKey {
            key: "wrong-fixture-key".into(),
            include_machine_history: false,
        });
        assert_eq!(
            provider.refresh(&wrong_family).error_category,
            Some(ErrorCategory::NotLoggedIn)
        );
    });
}

#[test]
fn cancellation_after_first_endpoint_prevents_the_second_request() {
    host::with_test_host(Arc::new(NoLocalCredentials), || {
        let dir = tempfile::tempdir().unwrap();
        let context = bound_context("saved-fixture-key");
        let cancel = context.cancel.clone();
        let http = Arc::new(FnClient::new(move |_| {
            cancel.cancel();
            response(200)
        }));
        let provider = OpenRouterProvider::new(
            auth::spec_with_paths(vec![dir.path().to_path_buf()]),
            http.clone(),
        );
        assert_eq!(
            provider.refresh(&context).error_category,
            Some(ErrorCategory::Cancelled)
        );
        assert_eq!(http.requests.lock().unwrap().len(), 1);
    });
}

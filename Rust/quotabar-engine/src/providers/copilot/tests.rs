use super::auth::{
    yaml_value, CopilotAuthError, CopilotAuthStore, CopilotCandidate, CopilotTokenSource,
    CREDENTIALS_UNREADABLE_MSG, GH_KEYCHAIN_SERVICE, INVALID_CREDENTIALS_MSG, NOT_LOGGED_IN_MSG,
    RATE_LIMITED_MSG, SAVED_TOKEN_INVALID_MSG, SAVED_TOKEN_MISSING_MSG, TOKEN_INVALID_MSG,
};
use super::org::{org_logins, FileOrgStateStore, OrgBillingState, OrgStateStore};
use super::*;
use crate::context::{AccountCredentials, RefreshContext, Scope, ACCOUNT_SETUP_CHANGED_ERROR};
use crate::host::{
    self, Host, SecureDeleteOutcome, SecureDeleteRequest, SecureReadOutcome, SecureReadRequest,
    SecureWriteOutcome, SecureWriteRequest,
};
use crate::http::{mock::FnClient as MockClient, HttpError, Request, Response};
use crate::model::{MetricKind, MetricLine};
use serde_json::json;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

struct TestKeychainHost {
    response: Arc<dyn Fn(&SecureReadRequest) -> SecureReadOutcome + Send + Sync>,
    reads: Mutex<usize>,
}

impl TestKeychainHost {
    fn new(f: impl Fn(&SecureReadRequest) -> SecureReadOutcome + Send + Sync + 'static) -> Self {
        TestKeychainHost {
            response: Arc::new(f),
            reads: Mutex::new(0),
        }
    }
    fn read_count(&self) -> usize {
        *self.reads.lock().unwrap()
    }
}

impl Host for TestKeychainHost {
    fn env_var(&self, _name: &str) -> Option<String> {
        None
    }
    fn log_level(&self) -> host::LogLevel {
        host::LogLevel::Error
    }
    fn log(&self, _level: host::LogLevel, _tag: &str, _message: &str) {}
    fn secure_read(&self, request: &SecureReadRequest) -> SecureReadOutcome {
        *self.reads.lock().unwrap() += 1;
        (self.response)(request)
    }
    fn secure_write(&self, _request: &SecureWriteRequest) -> SecureWriteOutcome {
        SecureWriteOutcome::Written
    }
    fn secure_delete(&self, _request: &SecureDeleteRequest) -> SecureDeleteOutcome {
        SecureDeleteOutcome::Deleted
    }
    fn secure_exists(&self, _service: &str) -> Option<bool> {
        None
    }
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

fn paid_body() -> Vec<u8> {
    serde_json::to_vec(&json!({
        "copilot_plan": "pro",
        "quota_reset_date": "2026-08-01T00:00:00Z",
        "quota_snapshots": {
            "premium_interactions": { "entitlement": 300, "remaining": 123, "percent_remaining": 41.0, "unlimited": false, "overage_permitted": false },
            "chat": { "entitlement": -1, "remaining": -1, "unlimited": true },
            "completions": { "entitlement": -1, "remaining": -1, "unlimited": true }
        }
    }))
    .unwrap()
}

fn org_managed_body(credits_used: Option<f64>) -> Vec<u8> {
    let mut prem = json!({ "entitlement": 0, "remaining": 0, "overage_permitted": true });
    if let Some(used) = credits_used {
        prem["credits_used"] = json!(used);
    }
    serde_json::to_vec(&json!({
        "copilot_plan": "business",
        "token_based_billing": true,
        "quota_snapshots": { "premium_interactions": prem }
    }))
    .unwrap()
}

fn org_summary_body() -> Vec<u8> {
    serde_json::to_vec(&json!({
        "organization": "acme",
        "usageItems": [
            { "product": "copilot", "unitType": "ai-credits", "grossQuantity": 298.698546, "netAmount": 0.0 },
            { "product": "actions", "unitType": "minutes", "grossQuantity": 500.0, "netAmount": 12.0 }
        ]
    }))
    .unwrap()
}

fn ok_resp(body: Vec<u8>) -> Result<Response, HttpError> {
    Ok(Response {
        status: 200,
        headers: Vec::new(),
        body,
    })
}

#[test]
fn editor_config_picks_github_dot_com_and_yaml_parses_user() {
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    let hosts = dir.path().join("hosts.json");
    let gh = dir.path().join("hosts.yml");

    // Enterprise-only editor config returns None without failing.
    std::fs::write(
        &apps,
        r#"{ "ghe.corp.example:Iv1.x": { "oauth_token": "gho_ent" } }"#,
    )
    .unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps.clone(), hosts.clone()],
        gh_hosts_paths: vec![gh.clone()],
        require_gh_account: false,
        windows_discovery: false,
        state_path: None,
    };
    let host_none = Arc::new(TestKeychainHost::new(|_| SecureReadOutcome::NotFound));
    host::with_test_host(host_none, || {
        assert_eq!(store.load_token(None).unwrap(), None);
    });

    // Multi-host picks github.com.
    std::fs::write(&apps, r#"{ "ghe.corp.example:Iv1.x": { "oauth_token": "gho_ent" }, "github.com:Iv1.y": { "oauth_token": "gho_dotcom" } }"#).unwrap();
    assert_eq!(
        store.load_token(None).unwrap().as_deref(),
        Some("gho_dotcom")
    );

    // Malformed editor file falls back if gh hosts.yml has token, else returns InvalidCredentials.
    std::fs::write(&apps, r#"{ "github.com": { "oauth_token": 7 } }"#).unwrap();
    assert_eq!(
        store.load_token(None),
        Err(CopilotAuthError::InvalidCredentials)
    );

    std::fs::write(&gh, "ghe.corp.example:\n    oauth_token: gho_ent\ngithub.com:\n    users:\n        octocat:\n    user: octocat\n    oauth_token: gho_cli\n").unwrap();
    assert_eq!(
        yaml_value(&std::fs::read_to_string(&gh).unwrap(), "user", "github.com").as_deref(),
        Some("octocat")
    );
    assert_eq!(store.load_token(None).unwrap().as_deref(), Some("gho_cli"));
}

#[test]
fn keychain_permission_refusal_and_service_only_guards() {
    let dir = tempfile::tempdir().unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![dir.path().join("apps.json"), dir.path().join("hosts.json")],
        gh_hosts_paths: vec![dir.path().join("hosts.yml")],
        require_gh_account: false,
        windows_discovery: false,
        state_path: None,
    };
    let h = Arc::new(TestKeychainHost::new(|req| {
        assert_eq!(req.service, GH_KEYCHAIN_SERVICE);
        SecureReadOutcome::InteractionRequired
    }));
    host::with_test_host(h.clone(), || {
        let p = CopilotProvider::new(
            store.clone(),
            Arc::new(MockClient::new(|_| unreachable!())),
            Arc::new(MemoryOrgStore::default()),
        );
        assert!(p.has_local_credentials());
        let snap = p.refresh(&RefreshContext::new(Scope::Full));
        assert_eq!(snap.error_category, Some(ErrorCategory::CredentialAccess));
    });
    // Single refusal must not re-try secondary keychain items.
    assert_eq!(h.read_count(), 2); // 1 for has_local_credentials + 1 for refresh

    // Present unreadable gh hosts.yml must NOT do a service-only keychain lookup.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(&store.gh_hosts_paths[0], "github.com:\n  user: octo\n").unwrap();
        std::fs::set_permissions(
            &store.gh_hosts_paths[0],
            std::fs::Permissions::from_mode(0o000),
        )
        .unwrap();
        let h2 = Arc::new(TestKeychainHost::new(|_| {
            panic!("must not query service-only keychain when hosts.yml is unreadable")
        }));
        host::with_test_host(h2, || {
            let err = store.load_token(None).unwrap_err();
            assert_eq!(err, CopilotAuthError::CredentialsUnreadable);
            assert_eq!(err.message(), CREDENTIALS_UNREADABLE_MSG);
            assert_eq!(
                CopilotAuthError::InvalidCredentials.message(),
                INVALID_CREDENTIALS_MSG
            );
        });
        std::fs::set_permissions(
            &store.gh_hosts_paths[0],
            std::fs::Permissions::from_mode(0o644),
        )
        .unwrap();
    }
}

#[test]
fn maps_paid_and_org_managed_seats_and_paginates_org_discovery() {
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    std::fs::write(
        &apps,
        r#"{ "github.com": { "oauth_token": "gho_editor" } }"#,
    )
    .unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps, dir.path().join("h.json")],
        gh_hosts_paths: vec![dir.path().join("gh.yml")],
        require_gh_account: false,
        windows_discovery: false,
        state_path: None,
    };

    // 401 -> authExpired, 403 -> http4xx
    let p401 = CopilotProvider::new(
        store.clone(),
        Arc::new(MockClient::new(|_| {
            Ok(Response {
                status: 401,
                headers: Vec::new(),
                body: Vec::new(),
            })
        })),
        Arc::new(MemoryOrgStore::default()),
    );
    let s401 = p401.refresh(&RefreshContext::new(Scope::Full));
    assert_eq!(s401.error_category, Some(ErrorCategory::AuthExpired));
    assert!(
        matches!(s401.lines.first(), Some(MetricLine::Badge { text, .. }) if text == TOKEN_INVALID_MSG)
    );

    // Paid plan
    let p_paid = CopilotProvider::new(
        store.clone(),
        Arc::new(MockClient::new(|req: &Request| {
            assert_eq!(
                req.headers
                    .iter()
                    .find(|(k, _)| k == "Authorization")
                    .map(|(_, v)| v.as_str()),
                Some("token gho_editor")
            );
            ok_resp(paid_body())
        })),
        Arc::new(MemoryOrgStore::default()),
    );
    let s_paid = p_paid.refresh(&RefreshContext::new(Scope::Full));
    assert_eq!(s_paid.plan.as_deref(), Some("Pro"));
    assert_eq!(s_paid.lines.len(), 1);

    // Org discovery with pagination + personal credits preserved
    let requests = Arc::new(Mutex::new(Vec::<String>::new()));
    let reqs_c = requests.clone();
    let org_store = Arc::new(MemoryOrgStore::default());
    let client = Arc::new(MockClient::new(move |req: &Request| {
        reqs_c.lock().unwrap().push(req.url.clone());
        if req.url == client::USAGE_URL {
            ok_resp(org_managed_body(Some(2111.0)))
        } else if req.url == client::USER_ORGS_URL {
            Ok(Response {
                status: 200,
                headers: vec![(
                    "Link".into(),
                    r#"<https://api.github.com/user/orgs?per_page=100&page=2>; rel="next""#.into(),
                )],
                body: serde_json::to_vec(&json!([{"login": "member-0"}])).unwrap(),
            })
        } else if req.url.contains("page=2") {
            ok_resp(serde_json::to_vec(&json!([{"login": "acme"}])).unwrap())
        } else if req.url.contains("/orgs/member-0/") {
            Ok(Response {
                status: 404,
                headers: Vec::new(),
                body: Vec::new(),
            })
        } else {
            ok_resp(org_summary_body())
        }
    }));
    let p_org = CopilotProvider::new(store.clone(), client.clone(), org_store.clone());
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = 1_800_000_000.0;
    let s_org = p_org.refresh(&ctx);
    assert_eq!(s_org.plan.as_deref(), Some("Business"));
    assert!(s_org.lines.iter().any(|l| l.label() == "Credits"));
    assert!(s_org.lines.iter().any(|l| l.label() == "Org Credits"));
    assert!(s_org.lines.iter().any(|l| l.label() == "Org Spend"));
    assert_eq!(org_store.load().billing_org.as_deref(), Some("acme"));

    // Cached org skips /user/orgs
    requests.lock().unwrap().clear();
    let _ = p_org.refresh(&ctx);
    assert!(!requests
        .lock()
        .unwrap()
        .iter()
        .any(|u| u.contains("/user/orgs")));

    // Rate-limit header sets cooldown
    let rl_store = Arc::new(MemoryOrgStore::default());
    let rl_client = Arc::new(MockClient::new(|req| {
        if req.url == client::USAGE_URL {
            ok_resp(org_managed_body(None))
        } else {
            Ok(Response {
                status: 429,
                headers: vec![("Retry-After".into(), "120".into())],
                body: Vec::new(),
            })
        }
    }));
    let p_rl = CopilotProvider::new(store, rl_client, rl_store.clone());
    let _ = p_rl.refresh(&ctx);
    assert!(rl_store.load().rate_limit_retry_after.unwrap() >= ctx.now + 119.0);
    let _ = (
        NOT_LOGGED_IN_MSG,
        HashMap::<String, String>::new(),
        MetricKind::Count,
        org_logins(b"[]"),
    );
}

#[test]
fn user_endpoint_403_rate_limit_is_not_reported_as_access_denied() {
    // GitHub answers secondary rate limits with 403 + Retry-After, not only
    // 429. The org path already treats those as rate limits; the user usage
    // endpoint must not tell the user their Copilot license forbids access.
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    std::fs::write(
        &apps,
        r#"{ "github.com": { "oauth_token": "gho_editor" } }"#,
    )
    .unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps, dir.path().join("h.json")],
        gh_hosts_paths: vec![dir.path().join("gh.yml")],
        require_gh_account: false,
        windows_discovery: false,
        state_path: None,
    };
    let p = CopilotProvider::new(
        store.clone(),
        Arc::new(MockClient::new(|_| {
            Ok(Response {
                status: 403,
                headers: vec![("Retry-After".into(), "60".into())],
                body: br#"{"message":"You have exceeded a secondary rate limit"}"#.to_vec(),
            })
        })),
        Arc::new(MemoryOrgStore::default()),
    );
    let snap = p.refresh(&RefreshContext::new(Scope::Full));
    assert_eq!(
        snap.error_category,
        Some(ErrorCategory::RateLimited),
        "403 rate limit must surface as rate limited, got {:?} / {:?}",
        snap.error_category,
        snap.lines.first()
    );
    assert!(!matches!(
        snap.lines.first(),
        Some(MetricLine::Badge { text, .. }) if text == ACCESS_DENIED_MSG
    ));
}

#[test]
fn org_lines_omit_when_quantities_missing() {
    // Usage items are present but their quantity fields are absent: the rows must be
    // omitted (unknown), not rendered as zero org credits / spend.
    let body = serde_json::to_vec(&json!({
        "organization": "acme",
        "usageItems": [
            { "product": "copilot", "unitType": "ai-credits" },
            { "product": "actions", "unitType": "minutes", "grossQuantity": 10.0, "netAmount": 1.0 }
        ]
    }))
    .unwrap();
    assert!(
        super::mapper::org_usage_lines(&body).is_none(),
        "missing grossQuantity/netAmount must not claim zero org usage"
    );
}

#[test]
fn overage_row_omitted_when_count_missing() {
    // Overage is permitted but the count field is absent: omit Extra Usage instead of
    // claiming zero extra interactions.
    let body = json!({
        "copilot_plan": "individual",
        "quota_snapshots": {
            "premium_interactions": {
                "entitlement": 300.0, "remaining": 123.0, "percent_remaining": 41.0,
                "unlimited": false, "overage_permitted": true
            }
        }
    });
    let mapped = super::mapper::map_user_object(body.as_object().unwrap()).unwrap();
    assert!(mapped.lines.iter().any(|l| l.label() == "Credits"));
    assert!(
        !mapped.lines.iter().any(|l| l.label() == "Extra Usage"),
        "missing overage_count must not claim zero extra usage: {:?}",
        mapped.lines
    );
}

#[test]
fn explicit_saved_token_is_exclusive_trimmed_and_redacted() {
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    std::fs::write(&apps, r#"{"github.com":{"oauth_token":"gho_editor"}}"#).unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    let seen = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen_c = seen.clone();
    let client = Arc::new(MockClient::new(move |req: &Request| {
        let auth = req
            .headers
            .iter()
            .find(|(k, _)| k == "Authorization")
            .map(|(_, v)| v.clone())
            .unwrap_or_default();
        seen_c.lock().unwrap().push(auth);
        ok_resp(paid_body())
    }));
    let provider = CopilotProvider::new(store.clone(), client, Arc::new(MemoryOrgStore::default()));

    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.account_credentials = Some(AccountCredentials::CopilotToken("  gho_saved  ".into()));
    let debug = format!("{:?}", ctx.account_credentials);
    assert!(debug.contains("[REDACTED]"));
    assert!(!debug.contains("gho_saved"));
    let snapshot = provider.refresh(&ctx);
    assert_eq!(snapshot.plan.as_deref(), Some("Pro"));
    assert_eq!(*seen.lock().unwrap(), vec!["token gho_saved".to_string()]);

    let mut wrong = RefreshContext::new(Scope::Full);
    wrong.account_credentials = Some(AccountCredentials::OpenRouterApiKey("sk-test".into()));
    let snapshot = provider.refresh(&wrong);
    assert_eq!(snapshot.error_category, Some(ErrorCategory::NotLoggedIn));
    assert!(
        matches!(snapshot.lines.first(), Some(MetricLine::Badge { text, .. }) if text == ACCOUNT_SETUP_CHANGED_ERROR)
    );
    assert_eq!(seen.lock().unwrap().len(), 1);

    let mut blank = RefreshContext::new(Scope::Full);
    blank.account_credentials = Some(AccountCredentials::CopilotToken("   ".into()));
    let snapshot = provider.refresh(&blank);
    assert_eq!(snapshot.error_category, Some(ErrorCategory::NotLoggedIn));
    assert!(
        matches!(snapshot.lines.first(), Some(MetricLine::Badge { text, .. }) if text == SAVED_TOKEN_MISSING_MSG)
    );
    assert_eq!(seen.lock().unwrap().len(), 1);
}

#[test]
fn explicit_saved_token_maps_rejections_without_fallback() {
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    std::fs::write(&apps, r#"{"github.com":{"oauth_token":"gho_editor"}}"#).unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    for (status, headers, body, expected_msg, expected_cat) in [
        (
            401u16,
            Vec::<(&str, &str)>::new(),
            Vec::<u8>::new(),
            SAVED_TOKEN_INVALID_MSG,
            ErrorCategory::AuthInvalid,
        ),
        (
            403u16,
            Vec::<(&str, &str)>::new(),
            Vec::<u8>::new(),
            SAVED_TOKEN_INVALID_MSG,
            ErrorCategory::AuthInvalid,
        ),
        (
            403u16,
            vec![("Retry-After", "60")],
            br#"{"message":"You have exceeded a secondary rate limit"}"#.to_vec(),
            RATE_LIMITED_MSG,
            ErrorCategory::RateLimited,
        ),
    ] {
        let headers: Vec<(String, String)> = headers
            .into_iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        let calls = Arc::new(Mutex::new(0usize));
        let calls_c = calls.clone();
        let client = Arc::new(MockClient::new(move |_| {
            *calls_c.lock().unwrap() += 1;
            Ok(Response {
                status,
                headers: headers.clone(),
                body: body.clone(),
            })
        }));
        let provider =
            CopilotProvider::new(store.clone(), client, Arc::new(MemoryOrgStore::default()));
        let mut ctx = RefreshContext::new(Scope::Full);
        ctx.account_credentials = Some(AccountCredentials::CopilotToken("gho_saved".into()));
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, Some(expected_cat));
        assert!(
            matches!(snapshot.lines.first(), Some(MetricLine::Badge { text, .. }) if text == expected_msg)
        );
        assert_eq!(*calls.lock().unwrap(), 1);
    }
}

#[test]
fn windows_discovery_retries_rejected_tokens_in_plugin_order() {
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    std::fs::write(
        &apps,
        r#"{"github.com":{"oauth_token":"gho_editor"},"github.com:Iv1.y":{"oauth_token":"gho_editor2"}}"#,
    )
    .unwrap();
    let gh = dir.path().join("gh_hosts.yml");
    std::fs::write(
        &gh,
        "github.com:\n  user: octocat\n  oauth_token: gho_ghconfig\n",
    )
    .unwrap();
    let state = dir.path().join("auth.json");
    std::fs::write(&state, r#"{"token":"gho_state"}"#).unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps, dir.path().join("hosts.json")],
        gh_hosts_paths: vec![gh],
        require_gh_account: false,
        windows_discovery: true,
        state_path: Some(state),
    };
    let keychain_reads = Arc::new(Mutex::new(Vec::<String>::new()));
    let reads_c = keychain_reads.clone();
    let keychain = Arc::new(TestKeychainHost::new(move |req| {
        reads_c.lock().unwrap().push(req.service.clone());
        match req.service.as_str() {
            "QuotaBar-copilot" => SecureReadOutcome::Found {
                value: r#"{"token":"gho_cache"}"#.into(),
            },
            "gh:github.com" => {
                assert_eq!(
                    req.account,
                    crate::host::SecureAccount::Named("octocat".into())
                );
                SecureReadOutcome::Found {
                    value: "gho_keychain".into(),
                }
            }
            _ => SecureReadOutcome::NotFound,
        }
    }));
    let requests = Arc::new(Mutex::new(Vec::<String>::new()));
    let requests_c = requests.clone();
    let client = Arc::new(MockClient::new(move |req: &Request| {
        let auth = req
            .headers
            .iter()
            .find(|(k, _)| k == "Authorization")
            .map(|(_, v)| v.clone())
            .unwrap_or_default();
        requests_c.lock().unwrap().push(auth.clone());
        if auth == "token gho_keychain" {
            ok_resp(paid_body())
        } else {
            Ok(Response {
                status: 401,
                headers: Vec::new(),
                body: Vec::new(),
            })
        }
    }));
    let provider = CopilotProvider::new(store.clone(), client, Arc::new(MemoryOrgStore::default()));
    host::with_test_host(keychain, || {
        let snapshot = provider.refresh(&RefreshContext::new(Scope::Full));
        assert_eq!(snapshot.plan.as_deref(), Some("Pro"));
    });
    assert_eq!(
        *requests.lock().unwrap(),
        vec![
            "token gho_editor".to_string(),
            "token gho_editor2".to_string(),
            "token gho_ghconfig".to_string(),
            "token gho_cache".to_string(),
            "token gho_keychain".to_string(),
        ]
    );
    assert_eq!(
        *keychain_reads.lock().unwrap(),
        vec![
            "QuotaBar-copilot".to_string(),
            GH_KEYCHAIN_SERVICE.to_string()
        ]
    );

    // Every candidate rejected: state-file fallback is reached, then token-invalid wins.
    let requests2 = Arc::new(Mutex::new(Vec::<String>::new()));
    let requests2_c = requests2.clone();
    let reject_all = Arc::new(MockClient::new(move |req: &Request| {
        let auth = req
            .headers
            .iter()
            .find(|(k, _)| k == "Authorization")
            .map(|(_, v)| v.clone())
            .unwrap_or_default();
        requests2_c.lock().unwrap().push(auth);
        Ok(Response {
            status: 401,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let provider2 = CopilotProvider::new(store, reject_all, Arc::new(MemoryOrgStore::default()));
    let keychain2 = Arc::new(TestKeychainHost::new(|req| match req.service.as_str() {
        "QuotaBar-copilot" => SecureReadOutcome::Found {
            value: r#"{"token":"gho_cache"}"#.into(),
        },
        "gh:github.com" => SecureReadOutcome::Found {
            value: "gho_keychain".into(),
        },
        _ => SecureReadOutcome::NotFound,
    }));
    host::with_test_host(keychain2, || {
        let snapshot = provider2.refresh(&RefreshContext::new(Scope::Full));
        assert_eq!(snapshot.error_category, Some(ErrorCategory::AuthExpired));
        assert!(
            matches!(snapshot.lines.first(), Some(MetricLine::Badge { text, .. }) if text == TOKEN_INVALID_MSG)
        );
    });
    assert_eq!(
        *requests2.lock().unwrap(),
        vec![
            "token gho_editor".to_string(),
            "token gho_editor2".to_string(),
            "token gho_ghconfig".to_string(),
            "token gho_cache".to_string(),
            "token gho_keychain".to_string(),
            "token gho_state".to_string(),
        ]
    );
}

#[test]
fn windows_discovery_reads_legacy_cache_and_state_fallback() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("auth.json");
    std::fs::write(&state, r#"{"token":"gho_state"}"#).unwrap();
    let legacy_store = CopilotAuthStore {
        editor_paths: vec![dir.path().join("apps.json")],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: true,
        windows_discovery: true,
        state_path: None,
    };
    let services = Arc::new(Mutex::new(Vec::<String>::new()));
    let services_c = services.clone();
    let legacy_host = Arc::new(TestKeychainHost::new(move |req| {
        services_c.lock().unwrap().push(req.service.clone());
        match req.service.as_str() {
            "OpenUsage-copilot" => SecureReadOutcome::Found {
                value: r#"{"token":"gho_legacy"}"#.into(),
            },
            _ => SecureReadOutcome::NotFound,
        }
    }));
    host::with_test_host(legacy_host, || {
        let discovery = legacy_store.discover_windows(None);
        assert_eq!(
            discovery.candidates,
            vec![CopilotCandidate {
                token: "gho_legacy".into(),
                source: CopilotTokenSource::QuotaBarKeychain,
            }]
        );
        assert_eq!(discovery.error, None);
    });
    assert_eq!(
        *services.lock().unwrap(),
        vec![
            "QuotaBar-copilot".to_string(),
            "OpenUsage-copilot".to_string()
        ]
    );

    let state_store = CopilotAuthStore {
        editor_paths: vec![dir.path().join("apps.json")],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: true,
        windows_discovery: true,
        state_path: Some(state),
    };
    let services2 = Arc::new(Mutex::new(Vec::<String>::new()));
    let services2_c = services2.clone();
    let empty_host = Arc::new(TestKeychainHost::new(move |req| {
        services2_c.lock().unwrap().push(req.service.clone());
        SecureReadOutcome::NotFound
    }));
    host::with_test_host(empty_host, || {
        let discovery = state_store.discover_windows(None);
        assert_eq!(
            discovery.candidates,
            vec![CopilotCandidate {
                token: "gho_state".into(),
                source: CopilotTokenSource::StateFile,
            }]
        );
        let client = Arc::new(MockClient::new(|req: &Request| {
            assert_eq!(
                req.headers
                    .iter()
                    .find(|(k, _)| k == "Authorization")
                    .map(|(_, v)| v.as_str()),
                Some("token gho_state")
            );
            ok_resp(paid_body())
        }));
        let provider =
            CopilotProvider::new(state_store, client, Arc::new(MemoryOrgStore::default()));
        let snapshot = provider.refresh(&RefreshContext::new(Scope::Full));
        assert_eq!(snapshot.plan.as_deref(), Some("Pro"));
    });
    assert_eq!(
        *services2.lock().unwrap(),
        vec![
            "QuotaBar-copilot".to_string(),
            "OpenUsage-copilot".to_string(),
            "QuotaBar-copilot".to_string(),
            "OpenUsage-copilot".to_string(),
        ]
    );
}

#[test]
fn windows_has_local_credentials_accepts_cache_and_state_only() {
    let dir = tempfile::tempdir().unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![dir.path().join("apps.json")],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    let cache_host = Arc::new(TestKeychainHost::new(|req| match req.service.as_str() {
        "QuotaBar-copilot" => SecureReadOutcome::Found {
            value: r#"{"token":"gho_cache_only"}"#.into(),
        },
        _ => SecureReadOutcome::NotFound,
    }));
    host::with_test_host(cache_host, || {
        let provider = CopilotProvider::new(
            store.clone(),
            Arc::new(MockClient::new(|_| unreachable!())),
            Arc::new(MemoryOrgStore::default()),
        );
        assert!(provider.has_local_credentials());
    });

    let state = dir.path().join("auth.json");
    std::fs::write(&state, r#"{"token":"gho_state_only"}"#).unwrap();
    let mut state_store = store;
    state_store.state_path = Some(state);
    let empty_host = Arc::new(TestKeychainHost::new(|_| SecureReadOutcome::NotFound));
    host::with_test_host(empty_host, || {
        let provider = CopilotProvider::new(
            state_store,
            Arc::new(MockClient::new(|_| unreachable!())),
            Arc::new(MemoryOrgStore::default()),
        );
        assert!(provider.has_local_credentials());
    });

    let empty_store = CopilotAuthStore {
        editor_paths: vec![dir.path().join("apps.json")],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    let empty_host = Arc::new(TestKeychainHost::new(|_| SecureReadOutcome::NotFound));
    host::with_test_host(empty_host, || {
        let provider = CopilotProvider::new(
            empty_store,
            Arc::new(MockClient::new(|_| unreachable!())),
            Arc::new(MemoryOrgStore::default()),
        );
        assert!(!provider.has_local_credentials());
    });
}

#[test]
fn windows_discovery_cancelled_read_with_candidates_returns_cancelled_snapshot() {
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    std::fs::write(&apps, r#"{"github.com":{"oauth_token":"gho_editor"}}"#).unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    let keychain = Arc::new(TestKeychainHost::new(|req| match req.service.as_str() {
        "gh:github.com" => SecureReadOutcome::Cancelled,
        _ => SecureReadOutcome::NotFound,
    }));
    let provider = CopilotProvider::new(
        store,
        Arc::new(MockClient::new(|_| {
            panic!("cancelled discovery must not send requests")
        })),
        Arc::new(MemoryOrgStore::default()),
    );
    host::with_test_host(keychain, || {
        let discovery = provider.auth.as_ref().unwrap().discover_windows(None);
        assert_eq!(
            discovery.candidates,
            vec![CopilotCandidate {
                token: "gho_editor".into(),
                source: CopilotTokenSource::Editor,
            }]
        );
        assert_eq!(discovery.error, Some(CopilotAuthError::Cancelled));
        let snapshot = provider.refresh(&RefreshContext::new(Scope::Full));
        assert_eq!(snapshot.error_category, Some(ErrorCategory::Cancelled));
    });
}

#[cfg(unix)]
#[test]
fn windows_discovery_unreadable_gh_hosts_skips_gh_keychain() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let gh = dir.path().join("gh_hosts.yml");
    std::fs::write(&gh, "github.com:\n  user: octo\n").unwrap();
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o000)).unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![dir.path().join("apps.json")],
        gh_hosts_paths: vec![gh.clone()],
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    let keychain = Arc::new(TestKeychainHost::new(|req| {
        if req.service == GH_KEYCHAIN_SERVICE {
            panic!("must not query gh keychain when windows discovery cannot read hosts.yml");
        }
        SecureReadOutcome::NotFound
    }));
    host::with_test_host(keychain, || {
        let discovery = store.discover_windows(None);
        assert!(discovery.candidates.is_empty());
        assert_eq!(
            discovery.error,
            Some(CopilotAuthError::CredentialsUnreadable)
        );
        let provider = CopilotProvider::new(
            store.clone(),
            Arc::new(MockClient::new(|_| unreachable!())),
            Arc::new(MemoryOrgStore::default()),
        );
        assert!(provider.has_local_credentials());
    });
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o644)).unwrap();
}

#[test]
fn windows_discovery_skips_duplicate_tokens() {
    let dir = tempfile::tempdir().unwrap();
    let apps = dir.path().join("apps.json");
    std::fs::write(&apps, r#"{"github.com":{"oauth_token":"gho_dup"}}"#).unwrap();
    let store = CopilotAuthStore {
        editor_paths: vec![apps],
        gh_hosts_paths: vec![dir.path().join("gh_hosts.yml")],
        require_gh_account: false,
        windows_discovery: true,
        state_path: None,
    };
    let keychain = Arc::new(TestKeychainHost::new(|req| match req.service.as_str() {
        "QuotaBar-copilot" => SecureReadOutcome::Found {
            value: r#"{"token":"gho_dup"}"#.into(),
        },
        "gh:github.com" => SecureReadOutcome::Found {
            value: "gho_unique".into(),
        },
        _ => SecureReadOutcome::NotFound,
    }));
    let requests = Arc::new(Mutex::new(Vec::<String>::new()));
    let requests_c = requests.clone();
    let client = Arc::new(MockClient::new(move |req: &Request| {
        let auth = req
            .headers
            .iter()
            .find(|(k, _)| k == "Authorization")
            .map(|(_, v)| v.clone())
            .unwrap_or_default();
        requests_c.lock().unwrap().push(auth.clone());
        if auth == "token gho_unique" {
            ok_resp(paid_body())
        } else {
            Ok(Response {
                status: 401,
                headers: Vec::new(),
                body: Vec::new(),
            })
        }
    }));
    let provider = CopilotProvider::new(store, client, Arc::new(MemoryOrgStore::default()));
    host::with_test_host(keychain, || {
        let snapshot = provider.refresh(&RefreshContext::new(Scope::Full));
        assert_eq!(snapshot.plan.as_deref(), Some("Pro"));
    });
    assert_eq!(
        *requests.lock().unwrap(),
        vec!["token gho_dup".to_string(), "token gho_unique".to_string()]
    );
}

#[test]
fn file_org_state_is_scoped_per_credential() {
    let dir = tempfile::tempdir().unwrap();
    let base = FileOrgStateStore::at(dir.path().join("org_state.json"));
    let a = base.for_credential("gho_token_a").unwrap();
    let b = base.for_credential("gho_token_b").unwrap();
    let state = OrgBillingState {
        billing_org: Some("acme".into()),
        probe_retry_after: Some(123.0),
        rate_limit_retry_after: Some(456.0),
    };
    a.save(&state);
    assert_eq!(a.load(), state);
    assert!(b.load().billing_org.is_none());
    assert!(b.load().probe_retry_after.is_none());
    assert!(b.load().rate_limit_retry_after.is_none());
    let state_b = OrgBillingState {
        billing_org: Some("beta".into()),
        ..OrgBillingState::default()
    };
    b.save(&state_b);
    assert_eq!(a.load(), state);
    assert_eq!(b.load().billing_org.as_deref(), Some("beta"));
    let names: Vec<String> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(names.len(), 2);
    for name in &names {
        assert!(!name.contains("gho_token_a"));
        assert!(!name.contains("gho_token_b"));
        assert!(name.starts_with("org_state-"));
        assert!(name.ends_with(".json"));
    }
    let reloaded = FileOrgStateStore::at(dir.path().join("org_state.json"))
        .for_credential("gho_token_a")
        .unwrap();
    assert_eq!(reloaded.load().billing_org.as_deref(), Some("acme"));
}

#[test]
fn explicit_accounts_keep_org_billing_state_separate() {
    let dir = tempfile::tempdir().unwrap();
    let auth_store = CopilotAuthStore {
        editor_paths: Vec::new(),
        gh_hosts_paths: Vec::new(),
        require_gh_account: false,
        windows_discovery: false,
        state_path: None,
    };
    let log = Arc::new(Mutex::new(Vec::<(String, String)>::new()));
    let log_c = log.clone();
    let client = Arc::new(MockClient::new(move |req: &Request| {
        let auth = req
            .headers
            .iter()
            .find(|(k, _)| k == "Authorization")
            .map(|(_, v)| v.clone())
            .unwrap_or_default();
        log_c.lock().unwrap().push((auth.clone(), req.url.clone()));
        if req.url == client::USAGE_URL {
            return ok_resp(org_managed_body(None));
        }
        if req.url == client::USER_ORGS_URL {
            let body = if auth == "token gho_a" {
                json!([{ "login": "acme" }])
            } else {
                json!([{ "login": "beta" }])
            };
            return ok_resp(serde_json::to_vec(&body).unwrap());
        }
        if req.url.contains("/orgs/acme/") {
            return ok_resp(
                serde_json::to_vec(&json!({
                    "organization": "acme",
                    "usageItems": [{
                        "product": "copilot", "unitType": "ai-credits",
                        "grossQuantity": 100.0, "netAmount": 0.0
                    }]
                }))
                .unwrap(),
            );
        }
        if req.url.contains("/orgs/beta/") {
            return ok_resp(
                serde_json::to_vec(&json!({
                    "organization": "beta",
                    "usageItems": [{
                        "product": "copilot", "unitType": "ai-credits",
                        "grossQuantity": 5.0, "netAmount": 0.0
                    }]
                }))
                .unwrap(),
            );
        }
        ok_resp(b"[]".to_vec())
    }));
    let org_base = Arc::new(FileOrgStateStore::at(dir.path().join("org_state.json")));
    let provider = CopilotProvider::new(auth_store, client, org_base.clone());
    let mut ctx_a = RefreshContext::new(Scope::Full);
    ctx_a.now = 1_800_000_000.0;
    ctx_a.account_credentials = Some(AccountCredentials::CopilotToken("gho_a".into()));
    let snap_a = provider.refresh(&ctx_a);
    assert!(snap_a
        .lines
        .iter()
        .any(|line| line.label() == "Org Credits"));
    assert_eq!(
        org_base
            .for_credential("gho_a")
            .unwrap()
            .load()
            .billing_org
            .as_deref(),
        Some("acme")
    );
    assert!(org_base
        .for_credential("gho_b")
        .unwrap()
        .load()
        .billing_org
        .is_none());
    log.lock().unwrap().clear();
    let mut ctx_b = RefreshContext::new(Scope::Full);
    ctx_b.now = 1_800_000_001.0;
    ctx_b.account_credentials = Some(AccountCredentials::CopilotToken("gho_b".into()));
    let snap_b = provider.refresh(&ctx_b);
    assert!(snap_b
        .lines
        .iter()
        .any(|line| line.label() == "Org Credits"));
    let entries = log.lock().unwrap().clone();
    assert!(entries
        .iter()
        .any(|(auth, url)| auth == "token gho_b" && url == client::USER_ORGS_URL));
    assert!(entries
        .iter()
        .any(|(auth, url)| auth == "token gho_b" && url.contains("/orgs/beta/")));
    assert!(!entries.iter().any(|(_, url)| url.contains("/orgs/acme/")));
}

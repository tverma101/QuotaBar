//! Unit and integration tests for Cursor auth, mappers, enterprise fallback, and provider refresh.

use super::auth::{
    cache_identity_key, CursorAuthError, CursorAuthSource, CursorAuthState, CursorAuthStore,
    KeychainBackend, MemorySqlite, SqlBackend, ACCESS_TOKEN_KEY, KEYCHAIN_ACCESS_SERVICE,
    KEYCHAIN_REFRESH_SERVICE, MEMBERSHIP_TYPE_KEY, REFRESH_TOKEN_KEY,
};
use super::client::{
    CREDITS_URL, EXPORT_CSV_URL, GROK_BOT_USAGE_URL, PLAN_URL, REFRESH_URL, REST_USAGE_URL,
    STRIPE_URL, USAGE_SUMMARY_URL, USAGE_URL,
};
use super::mapper::{
    map_grok_bot_usage, map_request_based_usage, map_usage, preferred_membership,
    routing_plan_name, should_use_request_based_fallback, BILLING_PERIOD_MS,
};
use super::summary;
use super::CursorProvider;
use crate::context::{RefreshContext, Scope};
use crate::host::{diagnostic_gate, SecureAccount};
use crate::http::{mock::FnClient, HttpError, Response};
use crate::model::{ErrorCategory, MetricKind, MetricLine, MetricValue, ProgressFormat};
use crate::parse::WEEK_MS;
use crate::providers::ProviderRuntime;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

const NOW: f64 = 1_800_000_000.0;

fn base64url_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    let mut i = 0;
    while i < input.len() {
        let b0 = input[i];
        let b1 = if i + 1 < input.len() { input[i + 1] } else { 0 };
        let b2 = if i + 2 < input.len() { input[i + 2] } else { 0 };
        out.push(TABLE[(b0 >> 2) as usize] as char);
        out.push(TABLE[(((b0 & 0x03) << 4) | (b1 >> 4)) as usize] as char);
        if i + 1 < input.len() {
            out.push(TABLE[(((b1 & 0x0F) << 2) | (b2 >> 6)) as usize] as char);
        }
        if i + 2 < input.len() {
            out.push(TABLE[(b2 & 0x3F) as usize] as char);
        }
        i += 3;
    }
    out
}

fn make_jwt(sub: Option<&str>, exp: Option<i64>) -> String {
    let hdr = base64url_encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let mut payload = serde_json::Map::new();
    if let Some(s) = sub {
        payload.insert("sub".into(), json!(s));
    }
    if let Some(e) = exp {
        payload.insert("exp".into(), json!(e));
    }
    let body = base64url_encode(&serde_json::to_vec(&payload).unwrap());
    format!("{hdr}.{body}.sig")
}

#[derive(Default)]
struct FakeKeychain {
    default_values: Mutex<HashMap<String, String>>,
    current_user_values: Mutex<HashMap<String, String>>,
    interaction_required: bool,
    calls: Mutex<Vec<bool>>,
}

impl KeychainBackend for FakeKeychain {
    fn read_item(
        &self,
        service: &str,
        account: SecureAccount,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        let allow_interaction = ctx.is_some_and(|c| c.is_manual);
        self.calls
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(allow_interaction);
        if self.interaction_required {
            return Err(CursorAuthError::CredentialPermissionRequired);
        }
        let map = match account {
            SecureAccount::CurrentUser => self
                .current_user_values
                .lock()
                .unwrap_or_else(|e| e.into_inner()),
            SecureAccount::Any | SecureAccount::Named(_) => self
                .default_values
                .lock()
                .unwrap_or_else(|e| e.into_inner()),
        };
        Ok(map.get(service).cloned())
    }

    fn write_current_user(&self, service: &str, value: &str) -> Result<(), String> {
        self.current_user_values
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(service.into(), value.into());
        Ok(())
    }

    fn item_exists(&self, service: &str) -> Option<bool> {
        let cu = self
            .current_user_values
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key(service);
        let df = self
            .default_values
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key(service);
        Some(cu || df)
    }
}

fn json_ok(val: Value) -> Result<Response, HttpError> {
    Ok(Response {
        status: 200,
        headers: Vec::new(),
        body: serde_json::to_vec(&val).unwrap(),
    })
}

fn ctx(now: f64) -> RefreshContext {
    let mut c = RefreshContext::new(Scope::Full);
    c.now = now;
    c
}

#[test]
fn auth_store_priority_persistence_rotation_and_blocked_keychain() {
    let sqlite_tok = make_jwt(Some("google-oauth2|sqlite-user"), None);
    let kc_tok = make_jwt(Some("auth0|keychain-user"), None);
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([
        (ACCESS_TOKEN_KEY.into(), sqlite_tok.clone()),
        (REFRESH_TOKEN_KEY.into(), "sqlite-refresh".into()),
        (MEMBERSHIP_TYPE_KEY.into(), "free".into()),
    ])));
    let kc = Arc::new(FakeKeychain::default());
    kc.default_values
        .lock()
        .unwrap()
        .insert(KEYCHAIN_ACCESS_SERVICE.into(), kc_tok.clone());
    kc.default_values
        .lock()
        .unwrap()
        .insert(KEYCHAIN_REFRESH_SERVICE.into(), "kc-refresh".into());
    let store = CursorAuthStore::with_backends(sqlite.clone(), kc.clone());
    let state = store.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(state.source, CursorAuthSource::Keychain);
    assert_eq!(state.access_token, kc_tok);

    let cu_tok = make_jwt(Some("auth0|rotated-user"), None);
    let kc2 = Arc::new(FakeKeychain::default());
    kc2.default_values.lock().unwrap().insert(
        KEYCHAIN_ACCESS_SERVICE.into(),
        make_jwt(Some("auth0|legacy"), None),
    );
    kc2.current_user_values
        .lock()
        .unwrap()
        .insert(KEYCHAIN_ACCESS_SERVICE.into(), cu_tok.clone());
    let empty_sql = Arc::new(MemorySqlite::new(HashMap::new()));
    let store2 = CursorAuthStore::with_backends(empty_sql, kc2.clone());
    assert_eq!(
        store2
            .load_auth_state(None, NOW, false)
            .unwrap()
            .unwrap()
            .access_token,
        cu_tok
    );

    let kc_blocked = Arc::new(FakeKeychain {
        interaction_required: true,
        ..Default::default()
    });
    let good_sql = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        make_jwt(Some("u1"), None),
    )])));
    let store3 = CursorAuthStore::with_backends(good_sql, kc_blocked.clone());
    assert_eq!(
        store3
            .load_auth_state(None, NOW, false)
            .unwrap()
            .unwrap()
            .source,
        CursorAuthSource::Sqlite
    );
    assert!(kc_blocked.calls.lock().unwrap().is_empty());

    let expired_sql = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        make_jwt(Some("u1"), Some(0)),
    )])));
    let store4 = CursorAuthStore::with_backends(expired_sql, kc_blocked.clone());
    assert_eq!(
        store4.load_auth_state(Some(&ctx(NOW)), NOW, false),
        Err(CursorAuthError::CredentialPermissionRequired)
    );
    assert_eq!(*kc_blocked.calls.lock().unwrap(), vec![false]);

    let unreadable = Arc::new(MemorySqlite {
        fail_reads: true,
        ..MemorySqlite::new(HashMap::new())
    });
    let store5 =
        CursorAuthStore::with_backends(unreadable.clone(), Arc::new(FakeKeychain::default()));
    assert_eq!(
        store5.load_auth_state(None, NOW, false),
        Err(CursorAuthError::CredentialsUnreadable)
    );
    let store6 = CursorAuthStore::with_backends(unreadable, kc2);
    assert_eq!(
        store6
            .load_auth_state(None, NOW, false)
            .unwrap()
            .unwrap()
            .access_token,
        cu_tok
    );

    let switch_sql = Arc::new(MemorySqlite::new(HashMap::from([
        (
            ACCESS_TOKEN_KEY.into(),
            make_jwt(Some("google-oauth2|sql"), Some(0)),
        ),
        (REFRESH_TOKEN_KEY.into(), "sql-r".into()),
        (MEMBERSHIP_TYPE_KEY.into(), "free".into()),
    ])));
    let switch_kc = Arc::new(FakeKeychain::default());
    let store7 = CursorAuthStore::with_backends(switch_sql.clone(), switch_kc.clone());
    let orig = store7.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(orig.source, CursorAuthSource::Sqlite);
    switch_kc.current_user_values.lock().unwrap().insert(
        KEYCHAIN_ACCESS_SERVICE.into(),
        make_jwt(Some("auth0|new"), None),
    );
    assert_eq!(
        store7.save_access_token("late-tok", &orig, NOW),
        Err(CursorAuthError::SessionExpired)
    );
    assert!(switch_sql.written_values.lock().unwrap().is_empty());

    assert!(cache_identity_key(&CursorAuthState {
        access_token: cu_tok,
        refresh_token: None,
        membership_type: None,
        source: CursorAuthSource::Keychain,
    })
    .unwrap()
    .starts_with("cursor-"));
}

#[test]
fn usage_summary_team_and_grok_bot_mappers() {
    let mapped = summary::map(
        Some(json!({
            "billingCycleStart": "2026-07-01T00:00:00.000Z",
            "billingCycleEnd": "2026-08-01T00:00:00.000Z",
            "membershipType": "enterprise",
            "individualUsage": {
                "plan": { "enabled": true, "limit": 0, "autoPercentUsed": 0, "apiPercentUsed": 6.25, "totalPercentUsed": 6.25 },
                "onDemand": { "enabled": true, "used": 0, "limit": 25000, "remaining": 25000 }
            }
        }).as_object().unwrap()),
        Some(json!({ "gpt-4": { "numRequests": 37, "maxRequestUsage": 750 }, "startOfMonth": "2026-07-01T00:00:00.000Z" }).as_object().unwrap()),
        Some("Enterprise"),
        "unavailable",
    ).unwrap();
    assert_eq!(mapped.plan.as_deref(), Some("Enterprise"));
    assert!(matches!(
        mapped.lines.iter().find(|l| l.label() == "Total usage"),
        Some(MetricLine::Progress {
            used: 37.0,
            limit: 750.0,
            format: ProgressFormat::Count(_),
            ..
        })
    ));
    assert!(matches!(
        mapped.lines.iter().find(|l| l.label() == "On-demand"),
        Some(MetricLine::Progress {
            used: 0.0,
            limit: 250.0,
            format: ProgressFormat::Dollars,
            ..
        })
    ));

    let team_mapped = map_usage(
        json!({
            "enabled": true,
            "billingCycleStart": 1_770_000_000_000i64,
            "billingCycleEnd": 1_772_592_000_000i64,
            "planUsage": { "limit": 40_000, "totalSpend": 10_000, "bonusSpend": 2_500 }
        })
        .as_object()
        .unwrap(),
        Some("Team"),
        None,
        0.0,
    )
    .unwrap();
    assert!(!team_mapped.lines.iter().any(|l| l.label() == "Bonus spend"));
    assert!(matches!(
        team_mapped
            .lines
            .iter()
            .find(|l| l.label() == "Total usage"),
        Some(MetricLine::Progress {
            used: 100.0,
            limit: 400.0,
            format: ProgressFormat::Dollars,
            ..
        })
    ));

    let bool_spend = map_usage(
        json!({ "enabled": true, "planUsage": { "limit": 40_000, "remaining": 32_000, "totalSpend": true } }).as_object().unwrap(),
        Some("Team"), None, 0.0,
    ).unwrap();
    assert!(matches!(
        bool_spend.lines.iter().find(|l| l.label() == "Total usage"),
        Some(MetricLine::Progress {
            used: 80.0,
            limit: 400.0,
            ..
        })
    ));

    let huge = map_usage(
        json!({ "enabled": true, "billingCycleStart": 1_770_000_000_000i64, "billingCycleEnd": 1e30, "planUsage": { "limit": 40_000, "totalPercentUsed": 10 } }).as_object().unwrap(),
        Some("Pro"), None, 0.0,
    ).unwrap();
    assert!(
        matches!(huge.lines.iter().find(|l| l.label() == "Total usage"), Some(MetricLine::Progress { resets_at: None, period_duration_ms: Some(ms), .. }) if *ms == BILLING_PERIOD_MS)
    );

    let credits_mapped = map_usage(
        json!({
            "enabled": true,
            "planUsage": { "limit": 40_000, "remaining": 32_000, "totalPercentUsed": 20, "autoPercentUsed": 12.5, "apiPercentUsed": 7.5 },
            "spendLimitUsage": { "individualLimit": 5_000, "individualRemaining": 4_500, "individualUsed": 0, "totalSpend": 1_200 }
        }).as_object().unwrap(),
        Some("pro plan"),
        Some(json!({ "hasCreditGrants": true, "totalCents": "1000000", "usedCents": "264729" }).as_object().unwrap()),
        991_544.0,
    ).unwrap();
    assert!(
        matches!(credits_mapped.lines.iter().find(|l| l.label() == "Credits"), Some(MetricLine::Values { values, .. }) if (values[0].number - 17268.15).abs() < 1e-3)
    );
    assert!(matches!(
        credits_mapped
            .lines
            .iter()
            .find(|l| l.label() == "On-demand"),
        Some(MetricLine::Progress {
            used: 12.0,
            limit: 50.0,
            ..
        })
    ));

    assert_eq!(
        preferred_membership(Some("pro"), Some("enterprise")).as_deref(),
        Some("enterprise")
    );
    assert_eq!(
        preferred_membership(Some("enterprise"), Some("team")).as_deref(),
        Some("enterprise")
    );
    assert_eq!(routing_plan_name(None, Some("pro")), None);
    assert!(
        !should_use_request_based_fallback(
            json!({"enabled": true, "planUsage": {"totalPercentUsed": 20}})
                .as_object()
                .unwrap(),
            Some("Team"),
            false
        )
        .0
    );
    assert!(
        should_use_request_based_fallback(
            json!({"enabled": true, "planUsage": {}, "spendLimitUsage": {"limitType": "team"}})
                .as_object()
                .unwrap(),
            None,
            false
        )
        .0
    );
    assert!(
        matches!(map_grok_bot_usage(json!({"usagePercent": 37.5, "hasNonZeroIncludedLimit": true}).as_object().unwrap()), Some(MetricLine::Progress { period_duration_ms: Some(w), .. }) if w == WEEK_MS)
    );
    assert!(map_grok_bot_usage(
        json!({"usagePercent": 42, "usesPooledEnterpriseAllowance": true})
            .as_object()
            .unwrap()
    )
    .is_none());
    assert!(map_request_based_usage(
        json!({"gpt-4": {"maxRequestUsage": 0}})
            .as_object()
            .unwrap(),
        Some("Enterprise"),
        "err"
    )
    .is_err());
}

#[test]
fn provider_refresh_live_enterprise_rotation_and_cancellation() {
    diagnostic_gate::clear_prefix("auth.cursor.");
    let access_tok = make_jwt(Some("google-oauth2|user_abc123"), None);
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([
        (ACCESS_TOKEN_KEY.into(), access_tok.clone()),
        (MEMBERSHIP_TYPE_KEY.into(), "pro".into()),
    ])));
    let http = Arc::new(FnClient::new(move |req| {
        if req.url == USAGE_URL {
            return json_ok(json!({
                "enabled": true, "billingCycleEnd": 1_772_592_000_000i64,
                "planUsage": { "limit": 2000, "totalSpend": 400, "totalPercentUsed": 20, "autoPercentUsed": 12.5, "apiPercentUsed": 7.5 },
                "spendLimitUsage": { "limitType": "team", "pooledLimit": 0 }
            }));
        }
        if req.url == PLAN_URL {
            return json_ok(json!({"planInfo": {"planName": "Pro"}}));
        }
        if req.url == GROK_BOT_USAGE_URL {
            return json_ok(json!({"usagePercent": 37.5, "hasNonZeroIncludedLimit": true}));
        }
        if req.url == CREDITS_URL {
            return json_ok(json!({"hasCreditGrants": false}));
        }
        if req.url == STRIPE_URL {
            assert_eq!(
                req.headers.iter().find(|(k, _)| k == "Cookie").unwrap().1,
                format!("WorkosCursorSessionToken=user_abc123%3A%3A{access_tok}")
            );
            return json_ok(json!({"customerBalance": "-50000"}));
        }
        if req.url == USAGE_SUMMARY_URL {
            return json_ok(
                json!({"membershipType": "enterprise", "individualUsage": {"onDemand": {"enabled": true, "used": 500, "limit": 100000, "remaining": 99500}}}),
            );
        }
        if req.url.starts_with(EXPORT_CSV_URL) {
            let csv = format!(
                "Date,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Cost\n{},composer-1,No,0,1000,0,100,Included\n",
                crate::time::format_iso8601(NOW)
            );
            return Ok(Response {
                status: 200,
                headers: Vec::new(),
                body: csv.into_bytes(),
            });
        }
        Ok(Response {
            status: 404,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));

    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite, Arc::new(FakeKeychain::default())),
        http,
    );
    let c = ctx(NOW);
    let snap = provider.refresh(&c);
    assert_eq!(snap.plan.as_deref(), Some("Enterprise"));
    assert!(c
        .observed_identity_key()
        .as_deref()
        .unwrap()
        .starts_with("cursor-"));
    assert!(
        matches!(snap.lines.iter().find(|l| l.label() == "Credits"), Some(MetricLine::Values { values, .. }) if values[0].number == 500.0)
    );
    assert!(snap.lines.iter().any(|l| l.label() == "Grok Bot usage"));
    assert!(snap.lines.iter().any(|l| l.label() == "Usage Trend"));

    let old_tok = make_jwt(Some("auth0|old"), Some(0));
    let rot_sql = Arc::new(MemorySqlite::new(HashMap::from([
        (ACCESS_TOKEN_KEY.into(), old_tok),
        (REFRESH_TOKEN_KEY.into(), "old-refresh".into()),
    ])));
    let rot_ctx = ctx(NOW);
    let rot_ctx_c = rot_ctx.clone();
    let rot_http = Arc::new(FnClient::new(move |req| {
        assert_eq!(req.url, REFRESH_URL);
        rot_ctx_c.cancel.cancel();
        json_ok(json!({"access_token": "rotated-access"}))
    }));
    let rot_prov = CursorProvider::new(
        CursorAuthStore::with_backends(rot_sql.clone(), Arc::new(FakeKeychain::default())),
        rot_http,
    );
    assert_eq!(
        rot_prov.refresh(&rot_ctx).error_category,
        Some(ErrorCategory::Cancelled)
    );
    assert_eq!(
        rot_sql
            .written_values
            .lock()
            .unwrap()
            .get(ACCESS_TOKEN_KEY)
            .map(String::as_str),
        Some("rotated-access")
    );

    let personal_sql = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        make_jwt(Some("google-oauth2|p"), None),
    )])));
    let seen_urls = Arc::new(Mutex::new(Vec::new()));
    let seen_c = Arc::clone(&seen_urls);
    let p_http = Arc::new(FnClient::new(move |req| {
        seen_c.lock().unwrap().push(req.url.clone());
        if req.url == USAGE_URL {
            json_ok(
                json!({"enabled": true, "planUsage": {"limit": 40000, "remaining": 32000, "totalPercentUsed": 20}}),
            )
        } else if req.url == PLAN_URL {
            json_ok(json!({"planInfo": {"planName": "Pro"}}))
        } else {
            Ok(Response {
                status: 404,
                headers: Vec::new(),
                body: Vec::new(),
            })
        }
    }));
    let p_prov = CursorProvider::new(
        CursorAuthStore::with_backends(personal_sql, Arc::new(FakeKeychain::default())),
        p_http,
    );
    assert_eq!(
        p_prov
            .refresh(&RefreshContext::new(Scope::MenuBar))
            .plan
            .as_deref(),
        Some("Pro")
    );
    assert!(!seen_urls
        .lock()
        .unwrap()
        .iter()
        .any(|u| u == USAGE_SUMMARY_URL));

    let _ = (REST_USAGE_URL, MetricValue::new(0.0, MetricKind::Dollars));
}

#[test]
fn refresh_only_sqlite_state_rotates_and_fetches_quota() {
    let new_jwt = make_jwt(Some("google-oauth2|refresh-user"), Some(1_900_000_000));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        REFRESH_TOKEN_KEY.into(),
        "refresh-token".into(),
    )])));
    let store = CursorAuthStore::with_backends(sqlite.clone(), Arc::new(FakeKeychain::default()));
    assert!(store.has_local_credentials());

    let seen = Arc::new(Mutex::new(Vec::new()));
    let seen_c = Arc::clone(&seen);
    let jwt_c = new_jwt.clone();
    let http = Arc::new(FnClient::new(move |req| {
        seen_c.lock().unwrap().push(req.url.clone());
        if req.url == REFRESH_URL {
            return json_ok(json!({"access_token": jwt_c}));
        }
        if req.url == USAGE_URL {
            let auth = req
                .headers
                .iter()
                .find(|(k, _)| k == "Authorization")
                .map(|(_, v)| v.as_str())
                .unwrap_or("");
            assert_eq!(auth, format!("Bearer {jwt_c}"));
            return json_ok(
                json!({"enabled": true, "planUsage": {"limit": 40000, "remaining": 32000, "totalPercentUsed": 20}}),
            );
        }
        Ok(Response {
            status: 404,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let provider = CursorProvider::new(store, http);
    let mut c = RefreshContext::new(Scope::MenuBar);
    c.now = NOW;
    let snap = provider.refresh(&c);
    assert!(!snap.is_error());

    let urls = seen.lock().unwrap();
    assert_eq!(urls.first().map(String::as_str), Some(REFRESH_URL));
    assert!(urls.iter().position(|u| u == USAGE_URL).unwrap() > 0);
    drop(urls);
    assert_eq!(
        sqlite.query_item(ACCESS_TOKEN_KEY).unwrap().as_deref(),
        Some(new_jwt.as_str())
    );
}

#[test]
fn refresh_should_logout_reports_expired_session_not_unexpected_response() {
    // Cursor answers an expired or revoked refresh token with 200 OK, an empty access token, and
    // `shouldLogout: true`. Reporting that as a malformed response hid the needed sign-in.
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        REFRESH_TOKEN_KEY.into(),
        "revoked-refresh-token".into(),
    )])));
    let store = CursorAuthStore::with_backends(sqlite.clone(), Arc::new(FakeKeychain::default()));
    let seen = Arc::new(Mutex::new(Vec::new()));
    let seen_c = Arc::clone(&seen);
    let http = Arc::new(FnClient::new(move |req| {
        seen_c.lock().unwrap().push(req.url.clone());
        if req.url == REFRESH_URL {
            return json_ok(json!({"access_token": "", "id_token": "", "shouldLogout": true}));
        }
        panic!("no request should follow a rejected sign-in: {}", req.url);
    }));
    let provider = CursorProvider::new(store, http);
    let mut c = RefreshContext::new(Scope::MenuBar);
    c.now = NOW;
    let snap = provider.refresh(&c);

    assert!(snap.is_error());
    assert!(
        matches!(snap.lines.first(), Some(MetricLine::Badge { text, .. })
            if text == CursorAuthError::SessionExpired.message()),
        "unexpected error lines: {:?}",
        snap.lines
    );
    assert_eq!(snap.error_category, Some(ErrorCategory::AuthExpired));
    assert_eq!(seen.lock().unwrap().as_slice(), [REFRESH_URL.to_string()]);
    assert_eq!(sqlite.query_item(ACCESS_TOKEN_KEY).unwrap(), None);
}

#[test]
fn save_access_token_rejects_access_and_refresh_drift_independently() {
    let subject = "google-oauth2|user-drift";
    let original = make_jwt(Some(subject), Some(0));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([
        (ACCESS_TOKEN_KEY.into(), original.clone()),
        (REFRESH_TOKEN_KEY.into(), "refresh-1".into()),
    ])));
    let store = CursorAuthStore::with_backends(sqlite.clone(), Arc::new(FakeKeychain::default()));
    let observed = store.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(observed.source, CursorAuthSource::Sqlite);

    // A newer access token landed concurrently: same subject, different expiry.
    let newer = make_jwt(Some(subject), Some(1_900_000_000));
    sqlite.write_access_token(&newer).unwrap();
    assert_eq!(
        store.save_access_token("ours", &observed, NOW),
        Err(CursorAuthError::SessionExpired)
    );
    assert_eq!(
        sqlite.query_item(ACCESS_TOKEN_KEY).unwrap().as_deref(),
        Some(newer.as_str())
    );

    // The original access token restored but a rotated refresh token is rejected too.
    sqlite.write_access_token(&original).unwrap();
    sqlite
        .values
        .lock()
        .unwrap()
        .insert(REFRESH_TOKEN_KEY.into(), "refresh-2".into());
    assert_eq!(
        store.save_access_token("ours", &observed, NOW),
        Err(CursorAuthError::SessionExpired)
    );
    assert_eq!(
        sqlite.query_item(ACCESS_TOKEN_KEY).unwrap().as_deref(),
        Some(original.as_str())
    );
}

#[test]
fn usage_export_window_starts_at_local_midnight_thirty_days_back() {
    let zone = chrono::FixedOffset::west_opt(5 * 3600).unwrap();
    let now = crate::time::parse_iso8601("2026-11-24T19:15:00Z").unwrap();
    let start = super::usage_export_start(now, &zone).unwrap();
    assert_eq!(
        start,
        crate::time::parse_iso8601("2026-10-26T05:00:00Z").unwrap()
    );
    assert_eq!(super::usage_export_start(f64::NAN, &zone), None);
}

#[test]
fn invalid_usage_csv_reports_missing_history_without_spend_lines() {
    let access_tok = make_jwt(Some("google-oauth2|utf8-user"), Some(1_900_000_000));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        access_tok,
    )])));
    let csv = format!(
        "Date,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Cost\n{},modelXname,No,0,1000,0,100,0.01\n",
        crate::time::format_iso8601(NOW)
    );
    let mut body = csv.into_bytes();
    let pos = body.iter().position(|b| *b == b'X').unwrap();
    body[pos] = 0xff;
    let http = Arc::new(FnClient::new(move |req| {
        assert!(req.url.starts_with(EXPORT_CSV_URL));
        Ok(Response {
            status: 200,
            headers: Vec::new(),
            body: body.clone(),
        })
    }));
    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite, Arc::new(FakeKeychain::default())),
        http,
    )
    .with_pricing_override(Arc::new(crate::pricing::ModelPricing::default()));
    let mut c = RefreshContext::new(Scope::PanelAccounting);
    c.now = NOW;
    let snap = provider.refresh(&c);
    assert!(snap.usage_history.is_none());
    assert_eq!(
        snap.history_warning.as_deref(),
        Some(super::HISTORY_UNAVAILABLE)
    );
    assert!(snap.lines.iter().all(|l| {
        !matches!(l, MetricLine::Values { values, .. } if values.iter().any(|v| v.kind == MetricKind::Dollars))
    }));
}

#[test]
fn history_refresh_renews_a_rejected_export_login_once() {
    for second_export_works in [true, false] {
        let first = make_jwt(Some("google-oauth2|export-user"), Some(1_850_000_000));
        let renewed = make_jwt(Some("google-oauth2|export-user"), Some(1_900_000_000));
        let sqlite = Arc::new(MemorySqlite::new(HashMap::from([
            (ACCESS_TOKEN_KEY.into(), first),
            (REFRESH_TOKEN_KEY.into(), "fixture-refresh".into()),
        ])));
        let calls = std::sync::atomic::AtomicUsize::new(0);
        let new_access = renewed.clone();
        let http = Arc::new(FnClient::new(move |request| {
            let rejected = Ok(Response {
                status: 401,
                headers: vec![],
                body: vec![],
            });
            match calls.fetch_add(1, std::sync::atomic::Ordering::Relaxed) {
                0 => {
                    assert!(request.url.starts_with(EXPORT_CSV_URL));
                    rejected
                }
                1 => {
                    assert_eq!(request.url, REFRESH_URL);
                    json_ok(json!({ "access_token": new_access }))
                }
                2 => {
                    assert!(request.url.starts_with(EXPORT_CSV_URL));
                    if !second_export_works {
                        return rejected;
                    }
                    Ok(Response {
                        status: 200,
                        headers: vec![],
                        body: format!(
                            "Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Cost\n{},grok-bot-chat,0,100,0,5,0.01\n",
                            crate::time::format_iso8601(NOW)
                        )
                        .into_bytes(),
                    })
                }
                _ => panic!("the export must be retried only once"),
            }
        }));
        let provider = CursorProvider::new(
            CursorAuthStore::with_backends(sqlite.clone(), Arc::new(FakeKeychain::default())),
            http,
        )
        .with_pricing_override(Arc::new(crate::pricing::ModelPricing::default()));
        let mut c = RefreshContext::new(Scope::PanelAccounting);
        c.now = NOW;
        let snap = provider.refresh(&c);
        assert!(snap.error_category.is_none());
        assert_eq!(snap.history_warning.is_none(), second_export_works);
        assert_eq!(
            snap.usage_history.map(|h| h.series.daily[0].total_tokens),
            second_export_works.then_some(105)
        );
        assert_eq!(sqlite.query_item(ACCESS_TOKEN_KEY).unwrap(), Some(renewed));
    }
}

#[test]
fn over_limit_and_negative_percents_are_clamped_to_the_meter_range() {
    // Cursor can report more than 100% used once a seat spends past its plan
    // allowance, and a stray negative must not render as negative usage. Every
    // other provider clamps through `clamp_percent`; the meter is 0..=100.
    let mapped = map_usage(
        json!({
            "enabled": true,
            "planUsage": { "limit": 40_000, "totalPercentUsed": 150, "autoPercentUsed": 130, "apiPercentUsed": -5 }
        })
        .as_object()
        .unwrap(),
        Some("Pro"),
        None,
        0.0,
    )
    .unwrap();
    for (label, used) in [
        ("Total usage", 100.0),
        ("Cursor Models", 100.0),
        ("Other Models", 0.0),
    ] {
        assert!(
            matches!(
                mapped.lines.iter().find(|l| l.label() == label),
                Some(MetricLine::Progress { used: u, limit: 100.0, .. }) if *u == used
            ),
            "expected {label} clamped to {used}, got {:?}",
            mapped.lines.iter().find(|l| l.label() == label)
        );
    }

    // Team percent-only payloads take the same path.
    let team = map_usage(
        json!({ "enabled": true, "planUsage": { "totalPercentUsed": 125 } })
            .as_object()
            .unwrap(),
        Some("Team"),
        None,
        0.0,
    )
    .unwrap();
    assert!(matches!(
        team.lines.iter().find(|l| l.label() == "Total usage"),
        Some(MetricLine::Progress {
            used: 100.0,
            limit: 100.0,
            ..
        })
    ));

    // The summary mapper clamps its per-model and pooled percents the same way.
    let summary = summary::map(
        Some(json!({
            "membershipType": "enterprise",
            "individualUsage": {
                "plan": { "enabled": true, "limit": 0, "autoPercentUsed": 140, "apiPercentUsed": 6.25, "totalPercentUsed": 6.25 },
                "onDemand": { "enabled": true, "used": 0, "limit": 25000, "remaining": 25000 }
            }
        }).as_object().unwrap()),
        None,
        Some("Enterprise"),
        "unavailable",
    )
    .unwrap();
    assert!(matches!(
        summary.lines.iter().find(|l| l.label() == "Cursor Models"),
        Some(MetricLine::Progress {
            used: 100.0,
            limit: 100.0,
            format: ProgressFormat::Percent,
            ..
        })
    ));

    let pooled = summary::map(
        Some(
            json!({
                "membershipType": "pro",
                "individualUsage": {
                    "plan": { "enabled": true, "limit": 0, "totalPercentUsed": 150 },
                    "onDemand": { "enabled": true, "used": 0, "limit": 25000, "remaining": 25000 }
                }
            })
            .as_object()
            .unwrap(),
        ),
        None,
        Some("Pro"),
        "unavailable",
    )
    .unwrap();
    assert!(matches!(
        pooled.lines.iter().find(|l| l.label() == "Total usage"),
        Some(MetricLine::Progress {
            used: 100.0,
            limit: 100.0,
            format: ProgressFormat::Percent,
            ..
        })
    ));
}

/// Consecutive eligible (fold-only) refreshes for the same account must reuse the completed
/// spend export instead of re-downloading the 30-day CSV — across provider instances too,
/// because fold passes run in short-lived scan-worker processes. Manual refreshes, an account
/// switch, a pricing change, and TTL expiry must each force a fresh download.
#[test]
fn consecutive_spend_refreshes_reuse_export_until_identity_pricing_ttl_or_manual_change() {
    let dir = tempfile::tempdir().unwrap();
    let cache_file = dir.path().join("spend-cache.json");
    let jwt_a = make_jwt(Some("google-oauth2|user-a"), Some(1_900_000_000));
    let jwt_b = make_jwt(Some("google-oauth2|user-b"), Some(1_900_000_000));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        jwt_a.clone(),
    )])));
    let csv = format!(
        "Date,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Cost\n{},model-x,No,0,1000,0,100,0.01\n",
        crate::time::format_iso8601(NOW)
    );
    let http = Arc::new(FnClient::new(move |req| {
        if req.url.starts_with(EXPORT_CSV_URL) {
            return Ok(Response {
                status: 200,
                headers: Vec::new(),
                body: csv.clone().into_bytes(),
            });
        }
        Ok(Response {
            status: 404,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let csv_fetches = |http: &FnClient| {
        http.requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r.url.starts_with(EXPORT_CSV_URL))
            .count()
    };
    let provider = |pricing: Arc<crate::pricing::ModelPricing>| {
        CursorProvider::new(
            CursorAuthStore::with_backends(sqlite.clone(), Arc::new(FakeKeychain::default())),
            http.clone(),
        )
        .with_spend_cache_file(cache_file.clone())
        .with_pricing_override(pricing)
    };
    // PanelAccounting is the scan-worker fold scope: no live-quota endpoints, spend only.
    let fold_ctx = |now: f64, manual: bool| {
        let mut c = ctx(now);
        c.scope = Scope::PanelAccounting;
        c.is_manual = manual;
        c
    };
    let empty_pricing = Arc::new(crate::pricing::ModelPricing::default());

    // A successful export still needs the second instance and its lifetime history. It
    // must stay separate from both the active account and its five-minute export cache.
    let old = ((NOW - 80.0 * 86_400.0) * 1000.0) as i64;
    super::local::tests::write_cache(
        dir.path(),
        old,
        json!([[old, 0, 1, 10, 20, 0, 5, null, "old"]]),
    );
    let first = provider(empty_pricing.clone()).with_local_home(dir.path().to_owned());
    let snap = first.refresh(&fold_ctx(NOW, false));
    assert!(snap.usage_history.is_some());
    let local_tokens = |snapshot: &crate::model::ProviderSnapshot| {
        snapshot
            .local_fallback_history
            .as_ref()
            .unwrap()
            .series
            .daily
            .iter()
            .map(|day| day.total_tokens)
            .sum::<i64>()
    };
    assert_eq!(local_tokens(&snap), 35);
    super::local::tests::write_cache(
        dir.path(),
        (NOW * 1000.0) as i64,
        json!([
            [old, 0, 1, 10, 20, 0, 5, null, "old"],
            [NOW * 1000.0, 0, 1, 5, 0, 0, 7, null, "new"]
        ]),
    );
    assert_eq!(csv_fetches(&http), 1, "first refresh downloads the export");
    let first_history = snap.usage_history.clone();
    let first_lines = snap.lines.clone();

    let snap = first.refresh(&fold_ctx(NOW + 60.0, false));
    assert_eq!(
        local_tokens(&snap),
        47,
        "a changed ledger bypasses the cached local total"
    );
    assert_eq!(
        snap.usage_history, first_history,
        "same-process reuse serves the same history"
    );
    assert_eq!(snap.lines, first_lines);
    assert_eq!(
        csv_fetches(&http),
        1,
        "consecutive same-process refresh reuses"
    );

    // A fresh provider instance stands in for the next short-lived scan worker.
    let second = provider(empty_pricing.clone());
    let snap2 = second.refresh(&fold_ctx(NOW + 120.0, false));
    assert_eq!(snap2.usage_history, first_history);
    assert_eq!(snap2.lines, first_lines);
    assert_eq!(
        csv_fetches(&http),
        1,
        "fresh worker instance reuses the persisted export"
    );

    let snap = second.refresh(&fold_ctx(NOW + 180.0, true));
    assert!(snap.usage_history.is_some());
    assert_eq!(
        csv_fetches(&http),
        2,
        "explicit user refresh always re-downloads"
    );

    sqlite
        .values
        .lock()
        .unwrap()
        .insert(ACCESS_TOKEN_KEY.into(), jwt_b.clone());
    let snap = second.refresh(&fold_ctx(NOW + 240.0, false));
    assert!(snap.usage_history.is_some());
    assert_eq!(
        csv_fetches(&http),
        3,
        "another account must not reuse the export"
    );

    sqlite
        .values
        .lock()
        .unwrap()
        .insert(ACCESS_TOKEN_KEY.into(), jwt_a.clone());
    let snap = second.refresh(&fold_ctx(NOW + 300.0, false));
    assert!(snap.usage_history.is_some());
    assert_eq!(
        csv_fetches(&http),
        4,
        "switching back must not reuse the other account's export"
    );

    let mut supplement = crate::pricing::PricingSupplement::default();
    supplement.pricing.insert(
        "model-x".into(),
        crate::pricing::ModelRates::new(1.0, 2.0, 0.1, 0.05),
    );
    let priced = Arc::new(crate::pricing::ModelPricing::new(
        supplement,
        Default::default(),
        Default::default(),
        Default::default(),
        None,
    ));
    let repriced = provider(priced);
    let snap = repriced.refresh(&fold_ctx(NOW + 360.0, false));
    assert!(snap.usage_history.is_some());
    assert_eq!(
        csv_fetches(&http),
        5,
        "a pricing change invalidates the reuse"
    );

    let snap = repriced.refresh(&fold_ctx(NOW + 360.0 + 301.0, false));
    assert!(snap.usage_history.is_some());
    assert_eq!(csv_fetches(&http), 6, "reuse expires after the bounded TTL");

    let snap = repriced.refresh(&fold_ctx(NOW + 360.0 + 361.0, false));
    assert!(snap.usage_history.is_some());
    assert_eq!(
        csv_fetches(&http),
        6,
        "the fresh download is itself reusable"
    );
}

/// The export window is a local-calendar window: crossing local midnight inside the TTL still
/// forces a fresh download for the new day.
#[test]
fn spend_cache_reuse_stops_at_local_midnight() {
    use chrono::TimeZone;
    let before_midnight = chrono::Local
        .with_ymd_and_hms(2026, 6, 15, 23, 58, 0)
        .earliest()
        .expect("23:58 local exists")
        .timestamp() as f64;
    let dir = tempfile::tempdir().unwrap();
    let cache_file = dir.path().join("spend-cache.json");
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        make_jwt(Some("google-oauth2|user-a"), Some(1_900_000_000)),
    )])));
    let csv = format!(
        "Date,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Cost\n{},model-x,No,0,1000,0,100,0.01\n",
        crate::time::format_iso8601(before_midnight)
    );
    let http = Arc::new(FnClient::new(move |req| {
        assert!(req.url.starts_with(EXPORT_CSV_URL));
        Ok(Response {
            status: 200,
            headers: Vec::new(),
            body: csv.clone().into_bytes(),
        })
    }));
    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite, Arc::new(FakeKeychain::default())),
        http.clone(),
    )
    .with_spend_cache_file(cache_file)
    .with_pricing_override(Arc::new(crate::pricing::ModelPricing::default()));
    let fold_ctx = |now: f64| {
        let mut c = ctx(now);
        c.scope = Scope::PanelAccounting;
        c
    };
    let csv_fetches = http
        .requests
        .lock()
        .unwrap()
        .iter()
        .filter(|r| r.url.starts_with(EXPORT_CSV_URL))
        .count();
    assert_eq!(csv_fetches, 0);

    assert!(provider
        .refresh(&fold_ctx(before_midnight))
        .usage_history
        .is_some());
    assert!(provider
        .refresh(&fold_ctx(before_midnight + 60.0))
        .usage_history
        .is_some());
    assert_eq!(
        http.requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r.url.starts_with(EXPORT_CSV_URL))
            .count(),
        1,
        "same local day reuses within the TTL"
    );

    assert!(provider
        .refresh(&fold_ctx(before_midnight + 120.0))
        .usage_history
        .is_some());
    assert_eq!(
        http.requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r.url.starts_with(EXPORT_CSV_URL))
            .count(),
        2,
        "crossing local midnight starts a new export window"
    );
}

#[test]
fn summary_fallback_omits_rows_without_usage_numbers() {
    // Limit-only buckets carry no usage number: they must be omitted (unknown), not
    // rendered as $0 spent / 0 requests. A reported percent still renders Total usage.
    let mapped = summary::map(
        Some(json!({
            "billingCycleStart": "2026-07-01T00:00:00.000Z",
            "billingCycleEnd": "2026-08-01T00:00:00.000Z",
            "individualUsage": {
                "plan": { "enabled": true, "limit": 20000, "totalPercentUsed": 25 },
                "onDemand": { "enabled": true, "limit": 25000 }
            }
        }).as_object().unwrap()),
        Some(json!({ "gpt-4": { "maxRequestUsage": 750 }, "startOfMonth": "2026-07-01T00:00:00.000Z" }).as_object().unwrap()),
        Some("Pro"),
        "unavailable",
    )
    .unwrap();
    assert!(
        !mapped.lines.iter().any(|l| l.label() == "On-demand"),
        "limit-only on-demand bucket must not claim $0 spent: {:?}",
        mapped.lines
    );
    assert!(
        !mapped.lines.iter().any(|l| l.label() == "Requests"),
        "limit-only request allowance must not claim 0 requests: {:?}",
        mapped.lines
    );
    assert!(mapped.lines.iter().any(|l| l.label() == "Total usage"));

    // Plan bucket with a limit but neither used nor remaining nor percent: no usable
    // total exists, so the fallback must fail instead of claiming $0.00 spent.
    let limit_only = summary::map(
        Some(
            json!({
                "billingCycleStart": "2026-07-01T00:00:00.000Z",
                "billingCycleEnd": "2026-08-01T00:00:00.000Z",
                "individualUsage": {
                    "plan": { "enabled": true, "limit": 20000 },
                    "onDemand": { "enabled": true, "limit": 25000 }
                }
            })
            .as_object()
            .unwrap(),
        ),
        None,
        Some("Pro"),
        "unavailable",
    );
    assert!(
        limit_only.is_err(),
        "limit-only buckets must not produce zero-usage lines: {:?}",
        limit_only.map(|m| m.lines)
    );
}

/// A 200 response with an empty body is a failed download, not a complete zero-usage export:
/// it must be withheld like every other unusable CSV and must not enter the spend cache, so the
/// next consecutive refresh retries the download instead of reusing an empty result for the TTL.
#[test]
fn empty_usage_csv_response_is_withheld_and_not_cached() {
    let dir = tempfile::tempdir().unwrap();
    let cache_file = dir.path().join("spend-cache.json");
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        make_jwt(Some("google-oauth2|user-empty"), Some(1_900_000_000)),
    )])));
    let valid_csv = format!(
        "Date,Model,Max Mode,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Cost\n{},model-x,No,0,1000,0,100,0.01\n",
        crate::time::format_iso8601(NOW)
    );
    let csv_bodies: Arc<Mutex<Vec<Vec<u8>>>> =
        Arc::new(Mutex::new(vec![Vec::new(), valid_csv.into_bytes()]));
    let bodies = Arc::clone(&csv_bodies);
    let http = Arc::new(FnClient::new(move |req| {
        assert!(req.url.starts_with(EXPORT_CSV_URL));
        let mut bodies = bodies.lock().unwrap();
        let body = if bodies.len() > 1 {
            bodies.remove(0)
        } else {
            bodies[0].clone()
        };
        Ok(Response {
            status: 200,
            headers: Vec::new(),
            body,
        })
    }));
    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite, Arc::new(FakeKeychain::default())),
        http.clone(),
    )
    .with_spend_cache_file(cache_file.clone())
    .with_pricing_override(Arc::new(crate::pricing::ModelPricing::default()));
    let fold_ctx = |now: f64| {
        let mut c = ctx(now);
        c.scope = Scope::PanelAccounting;
        c
    };
    let csv_fetches = |http: &FnClient| {
        http.requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r.url.starts_with(EXPORT_CSV_URL))
            .count()
    };

    let snap = provider.refresh(&fold_ctx(NOW));
    assert!(
        snap.usage_history.is_none(),
        "empty export body must be withheld instead of served as a complete empty history"
    );
    assert!(
        !cache_file.exists(),
        "empty export must not be persisted to the spend cache"
    );

    let snap = provider.refresh(&fold_ctx(NOW + 60.0));
    assert!(
        snap.usage_history.is_some(),
        "retry with a valid export must produce history"
    );
    assert_eq!(
        csv_fetches(&http),
        2,
        "empty response must not be reused from cache; the retry must re-download"
    );
}

#[test]
fn saved_cursor_credential_wins_and_skips_local_history() {
    let saved_jwt = make_jwt(Some("google-oauth2|saved-user"), Some(1_900_000_000));
    let local_jwt = make_jwt(Some("google-oauth2|local-user"), Some(1_900_000_000));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([
        (ACCESS_TOKEN_KEY.into(), local_jwt.clone()),
        (MEMBERSHIP_TYPE_KEY.into(), "pro".into()),
    ])));
    let saved_c = saved_jwt.clone();
    let http = Arc::new(FnClient::new(move |req| {
        if req.url == USAGE_URL {
            assert_eq!(
                req.headers
                    .iter()
                    .find(|(k, _)| k == "Authorization")
                    .map(|(_, v)| v.as_str()),
                Some(format!("Bearer {saved_c}").as_str())
            );
            return json_ok(json!({
                "enabled": true,
                "planUsage": { "limit": 2000, "remaining": 1600, "totalPercentUsed": 20 }
            }));
        }
        if req.url == PLAN_URL {
            return json_ok(json!({ "planInfo": { "planName": "Pro" } }));
        }
        if req.url == GROK_BOT_USAGE_URL {
            return json_ok(json!({ "usagePercent": 30.0, "hasNonZeroIncludedLimit": true }));
        }
        Ok(Response {
            status: 404,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let local_home = tempfile::tempdir().unwrap();
    let old = ((NOW - 80.0 * 86_400.0) * 1000.0) as i64;
    super::local::tests::write_cache(
        local_home.path(),
        (NOW * 1000.0) as i64,
        json!([[old, 0, 1, 10, 20, 0, 5, null, "old"]]),
    );
    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite.clone(), Arc::new(FakeKeychain::default())),
        http,
    )
    .with_local_home(local_home.path().to_owned());
    let mut c = ctx(NOW);
    c.config = Some(json!({
        "providerID": "cursor",
        "baseProviderID": "cursor",
        "cardID": "cursor",
        "credentialSource": "saved",
        "accessToken": saved_jwt,
    }));
    assert!(provider.has_local_credentials_with_config(c.config.as_ref()));
    let snap = provider.refresh(&c);
    assert_eq!(snap.error_category, None, "{:?}", snap.lines);
    assert!(
        snap.local_fallback_history.is_none(),
        "a saved account must not receive the machine login's local history"
    );
    assert_eq!(
        sqlite.query_item(ACCESS_TOKEN_KEY).unwrap().as_deref(),
        Some(local_jwt.as_str()),
        "a saved refresh must not overwrite the local Cursor login"
    );
    assert!(c
        .observed_identity_key()
        .as_deref()
        .is_some_and(|key| key.starts_with("cursor-")));
}

#[test]
fn extra_cursor_account_without_a_saved_credential_fails_closed() {
    let local_jwt = make_jwt(Some("google-oauth2|local-user"), Some(1_900_000_000));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        local_jwt,
    )])));
    let http = Arc::new(FnClient::new(|_| {
        panic!("extra account must not use the local login")
    }));
    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite, Arc::new(FakeKeychain::default())),
        http,
    );
    let mut c = ctx(NOW);
    c.config = Some(json!({
        "providerID": "cursor:work",
        "baseProviderID": "cursor",
        "cardID": "cursor:work",
        "credentialSource": "local",
        "displayName": "Grok Build (Work)",
    }));
    assert!(!provider.has_local_credentials_with_config(c.config.as_ref()));
    let snap = provider.refresh(&c);
    assert_eq!(snap.error_category, Some(ErrorCategory::NotLoggedIn));
    assert!(
        matches!(snap.lines.first(), Some(MetricLine::Badge { label, text, .. })
            if label == "Error" && text == super::SAVED_CREDENTIAL_MISSING),
        "{:?}",
        snap.lines
    );
    assert_eq!(
        c.observed_identity_key().as_deref(),
        Some(provider.unresolved_identity_key.as_str())
    );
}

#[test]
fn saved_cursor_refresh_rotates_in_memory_without_touching_local_login() {
    let expired = make_jwt(Some("google-oauth2|saved-user"), Some(0));
    let renewed = make_jwt(Some("google-oauth2|saved-user"), Some(1_900_000_000));
    let local_jwt = make_jwt(Some("google-oauth2|local-user"), Some(1_900_000_000));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        local_jwt.clone(),
    )])));
    let renewed_c = renewed.clone();
    let http = Arc::new(FnClient::new(move |req| {
        if req.url == REFRESH_URL {
            let body: Value = serde_json::from_slice(req.body.as_ref().unwrap()).unwrap();
            assert_eq!(body["refresh_token"], "saved-refresh");
            return json_ok(json!({
                "access_token": renewed_c,
                "refresh_token": "saved-refresh-2",
            }));
        }
        if req.url == USAGE_URL {
            assert_eq!(
                req.headers
                    .iter()
                    .find(|(k, _)| k == "Authorization")
                    .map(|(_, v)| v.as_str()),
                Some(format!("Bearer {renewed_c}").as_str())
            );
            return json_ok(json!({
                "enabled": true,
                "planUsage": { "limit": 40000, "remaining": 32000, "totalPercentUsed": 20 }
            }));
        }
        if req.url == PLAN_URL {
            return json_ok(json!({ "planInfo": { "planName": "Pro" } }));
        }
        Ok(Response {
            status: 404,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite.clone(), Arc::new(FakeKeychain::default())),
        http.clone(),
    );
    let mut c = RefreshContext::new(Scope::MenuBar);
    c.now = NOW;
    c.config = Some(json!({
        "providerID": "cursor",
        "baseProviderID": "cursor",
        "cardID": "cursor",
        "credentialSource": "saved",
        "accessToken": expired,
        "refreshToken": "saved-refresh",
    }));
    let snap = provider.refresh(&c);
    assert_eq!(snap.error_category, None, "{:?}", snap.lines);
    let urls: Vec<String> = http
        .requests
        .lock()
        .unwrap()
        .iter()
        .map(|r| r.url.clone())
        .collect();
    assert_eq!(urls.first().map(String::as_str), Some(REFRESH_URL));
    assert!(urls.iter().any(|url| url == USAGE_URL));
    assert_eq!(
        sqlite.query_item(ACCESS_TOKEN_KEY).unwrap().as_deref(),
        Some(local_jwt.as_str())
    );
    assert!(sqlite.written_values.lock().unwrap().is_empty());
}

#[test]
fn cleared_base_cursor_credential_uses_local_login_again() {
    let local_jwt = make_jwt(Some("google-oauth2|local-user"), Some(1_900_000_000));
    let sqlite = Arc::new(MemorySqlite::new(HashMap::from([(
        ACCESS_TOKEN_KEY.into(),
        local_jwt.clone(),
    )])));
    let local_c = local_jwt.clone();
    let http = Arc::new(FnClient::new(move |req| {
        if req.url == USAGE_URL {
            assert_eq!(
                req.headers
                    .iter()
                    .find(|(k, _)| k == "Authorization")
                    .map(|(_, v)| v.as_str()),
                Some(format!("Bearer {local_c}").as_str())
            );
            return json_ok(json!({
                "enabled": true,
                "planUsage": { "limit": 40000, "remaining": 32000, "totalPercentUsed": 20 }
            }));
        }
        if req.url == PLAN_URL {
            return json_ok(json!({ "planInfo": { "planName": "Pro" } }));
        }
        Ok(Response {
            status: 404,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let provider = CursorProvider::new(
        CursorAuthStore::with_backends(sqlite, Arc::new(FakeKeychain::default())),
        http,
    );
    let mut c = RefreshContext::new(Scope::MenuBar);
    c.now = NOW;
    c.config = Some(json!({
        "providerID": "cursor",
        "baseProviderID": "cursor",
        "cardID": "cursor",
        "credentialSource": "local",
    }));
    let snap = provider.refresh(&c);
    assert_eq!(snap.error_category, None, "{:?}", snap.lines);
}

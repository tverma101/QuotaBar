//! Tests for the read-only Grok Bot desktop login.

use super::auth::{
    CursorAuthError, CursorAuthSource, CursorAuthStore, KeychainBackend, MemorySqlite,
    KEYCHAIN_ACCESS_SERVICE, KEYCHAIN_REFRESH_SERVICE,
};
use super::client::REFRESH_URL;
use super::grok_bot::{active_encrypted_token, decrypt_token, GrokBotBackend};
use super::CursorProvider;
use crate::context::{RefreshContext, Scope};
use crate::host::SecureAccount;
use crate::http::{mock::FnClient, Response};
use crate::model::{ErrorCategory, MetricLine};
use crate::providers::claude::desktop::derive_key;
use crate::providers::ProviderRuntime;
use aes::Aes128;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine as _;
use cbc::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
use serde_json::json;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

const NOW: f64 = 1_800_000_000.0;

fn jwt(sub: &str, exp: i64) -> String {
    let hdr = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let body = URL_SAFE_NO_PAD.encode(json!({"sub": sub, "exp": exp}).to_string());
    format!("{hdr}.{body}.sig")
}

fn encrypt_v10(plaintext: &str, password: &str) -> Vec<u8> {
    let key = derive_key(password);
    let mut buf = plaintext.as_bytes().to_vec();
    let len = buf.len();
    buf.resize(len + 16, 0);
    let encrypted = cbc::Encryptor::<Aes128>::new_from_slices(&key, &[0x20u8; 16])
        .unwrap()
        .encrypt_padded_mut::<Pkcs7>(&mut buf, len)
        .unwrap()
        .to_vec();
    let mut framed = b"v10".to_vec();
    framed.extend(encrypted);
    framed
}

/// Grok Bot's `sand-secrets.json` shape, with one signed-out and one active account.
fn secrets_file(active_token: &[u8]) -> String {
    let accounts = json!({
        "active": "b".repeat(64),
        "accounts": {
            "a".repeat(64): {"cursor-access-token": STANDARD.encode(b"v10other")},
            "b".repeat(64): {
                "cursor-access-token": STANDARD.encode(active_token),
                "cursor-refresh-token": STANDARD.encode(b"v10refresh"),
            },
        },
    });
    json!({
        "version": 1,
        "cursor-machine-id": "machine",
        "cursor-accounts": accounts.to_string(),
    })
    .to_string()
}

struct FakeGrokBot {
    reads: Mutex<Vec<Result<Option<String>, CursorAuthError>>>,
}

impl FakeGrokBot {
    fn new(reads: Vec<Result<Option<String>, CursorAuthError>>) -> Arc<Self> {
        Arc::new(FakeGrokBot {
            reads: Mutex::new(reads),
        })
    }
}

impl GrokBotBackend for FakeGrokBot {
    fn has_login(&self) -> bool {
        true
    }

    fn read_access_token(
        &self,
        _ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        let mut reads = self.reads.lock().unwrap();
        // The last scripted read repeats, so later reloads see Grok Bot's current state.
        if reads.len() > 1 {
            reads.remove(0)
        } else {
            reads[0].clone()
        }
    }
}

#[derive(Default)]
struct Keychain {
    values: HashMap<String, String>,
    writes: Mutex<Vec<String>>,
}

impl KeychainBackend for Keychain {
    fn read_item(
        &self,
        service: &str,
        _account: SecureAccount,
        _ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        Ok(self.values.get(service).cloned())
    }

    fn write_current_user(&self, service: &str, _value: &str) -> Result<(), String> {
        self.writes.lock().unwrap().push(service.into());
        Ok(())
    }

    fn item_exists(&self, service: &str) -> Option<bool> {
        Some(self.values.contains_key(service))
    }
}

fn store(grok_bot: Arc<FakeGrokBot>, keychain: Arc<Keychain>) -> CursorAuthStore {
    CursorAuthStore::with_backends(Arc::new(MemorySqlite::new(HashMap::new())), keychain)
        .with_grok_bot(grok_bot)
}

fn ctx() -> RefreshContext {
    let mut c = RefreshContext::new(Scope::Full);
    c.now = NOW;
    c
}

#[test]
fn decrypts_the_active_account_token_from_the_secrets_file() {
    let token = jwt("auth0|grok-bot-user", 1_900_000_000);
    let file = secrets_file(&encrypt_v10(&token, "safe-storage-password"));
    let encrypted = active_encrypted_token(&file).unwrap().unwrap();
    assert_eq!(
        decrypt_token(&encrypted, "safe-storage-password").as_deref(),
        Some(token.as_str())
    );
    // A replaced Safe Storage key cannot decrypt the old blob.
    assert_eq!(decrypt_token(&encrypted, "another-password"), None);
}

#[test]
fn signed_out_or_malformed_secrets_are_distinguished() {
    let signed_out = json!({"cursor-accounts": json!({"active": "", "accounts": {}}).to_string()});
    assert_eq!(active_encrypted_token(&signed_out.to_string()), Ok(None));
    assert_eq!(active_encrypted_token(r#"{"version":1}"#), Ok(None));
    assert_eq!(
        active_encrypted_token("not json"),
        Err(CursorAuthError::CredentialsUnreadable)
    );
    let bad_base64 = json!({"cursor-accounts": json!({
        "active": "x",
        "accounts": {"x": {"cursor-access-token": "%%%"}},
    })
    .to_string()});
    assert_eq!(
        active_encrypted_token(&bad_base64.to_string()),
        Err(CursorAuthError::CredentialsUnreadable)
    );
}

#[test]
fn grok_bot_login_is_used_when_cursor_has_no_usable_login() {
    let token = jwt("auth0|grok-bot-user", 1_900_000_000);
    let expired_cli = jwt("auth0|grok-bot-user", 1_000);
    let keychain = Arc::new(Keychain {
        values: HashMap::from([
            (KEYCHAIN_ACCESS_SERVICE.into(), expired_cli),
            (
                KEYCHAIN_REFRESH_SERVICE.into(),
                "revoked-cli-refresh".into(),
            ),
        ]),
        ..Default::default()
    });
    let store = store(FakeGrokBot::new(vec![Ok(Some(token.clone()))]), keychain);
    assert!(store.has_local_credentials());
    let state = store.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(state.source, CursorAuthSource::GrokBot);
    assert_eq!(state.access_token, token);
    assert_eq!(state.refresh_token, None);
    // QuotaBar never writes Grok Bot's login.
    assert_eq!(
        store.save_access_token("new", &state, NOW),
        Err(CursorAuthError::SessionExpired)
    );
}

#[test]
fn grok_bot_permission_wins_over_an_expired_cli_login_without_refresh() {
    let keychain = Arc::new(Keychain {
        values: HashMap::from([(KEYCHAIN_ACCESS_SERVICE.into(), jwt("auth0|cli", 1_000))]),
        ..Default::default()
    });
    let store = store(
        FakeGrokBot::new(vec![Err(CursorAuthError::CredentialPermissionRequired)]),
        keychain,
    );
    assert_eq!(
        store.load_auth_state(None, NOW, false),
        Err(CursorAuthError::CredentialPermissionRequired)
    );
}

#[test]
fn an_expired_cli_login_can_still_refresh_while_grok_bot_waits_for_permission() {
    let keychain = Arc::new(Keychain {
        values: HashMap::from([
            (KEYCHAIN_ACCESS_SERVICE.into(), jwt("auth0|cli", 1_000)),
            (KEYCHAIN_REFRESH_SERVICE.into(), "cli-refresh".into()),
        ]),
        ..Default::default()
    });
    let store = store(
        FakeGrokBot::new(vec![Err(CursorAuthError::CredentialPermissionRequired)]),
        keychain,
    );
    let state = store.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(state.source, CursorAuthSource::Keychain);
    assert_eq!(state.refresh_token.as_deref(), Some("cli-refresh"));
}

#[test]
fn a_valid_cli_login_still_works_while_grok_bot_waits_for_permission() {
    let cli = jwt("auth0|cli", 1_900_000_000);
    let keychain = Arc::new(Keychain {
        values: HashMap::from([(KEYCHAIN_ACCESS_SERVICE.into(), cli.clone())]),
        ..Default::default()
    });
    let store = store(
        FakeGrokBot::new(vec![Err(CursorAuthError::CredentialPermissionRequired)]),
        keychain,
    );
    let state = store.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(state.source, CursorAuthSource::Keychain);
    assert_eq!(state.access_token, cli);
}

#[test]
fn expired_grok_bot_token_asks_to_open_grok_bot() {
    let store = store(
        FakeGrokBot::new(vec![Ok(Some(jwt("auth0|grok-bot-user", 1_000)))]),
        Arc::new(Keychain::default()),
    );
    assert_eq!(
        store.load_auth_state(None, NOW, false),
        Err(CursorAuthError::DesktopLoginStale)
    );
}

fn refresh_with_rejected_token(
    reads: Vec<Result<Option<String>, CursorAuthError>>,
    accepted: Option<String>,
) -> (crate::model::ProviderSnapshot, Vec<String>) {
    let keychain = Arc::new(Keychain::default());
    let store = store(FakeGrokBot::new(reads), keychain.clone());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let seen_c = Arc::clone(&seen);
    let http = Arc::new(FnClient::new(move |req| {
        seen_c.lock().unwrap().push(req.url.clone());
        assert_ne!(
            req.url, REFRESH_URL,
            "Grok Bot's login must never be refreshed"
        );
        let auth = req
            .headers
            .iter()
            .find(|(k, _)| k == "Authorization")
            .map(|(_, v)| v.clone())
            .unwrap_or_default();
        let ok = accepted
            .as_ref()
            .is_some_and(|t| auth == format!("Bearer {t}"));
        Ok(Response {
            status: if ok { 404 } else { 401 },
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let snap = CursorProvider::new(store, http).refresh(&ctx());
    assert!(keychain.writes.lock().unwrap().is_empty());
    let urls = seen.lock().unwrap().clone();
    (snap, urls)
}

#[test]
fn rejected_grok_bot_token_reports_stale_login_without_refreshing() {
    let token = jwt("auth0|grok-bot-user", 1_900_000_000);
    let (snap, urls) = refresh_with_rejected_token(vec![Ok(Some(token))], None);
    assert!(snap.is_error());
    assert_eq!(snap.error_category, Some(ErrorCategory::AuthExpired));
    let badge = snap.lines.iter().find_map(|line| match line {
        MetricLine::Badge { text, .. } => Some(text.clone()),
        _ => None,
    });
    assert_eq!(
        badge.as_deref(),
        Some(CursorAuthError::DesktopLoginStale.message())
    );
    assert!(!urls.is_empty());
    assert!(!urls.iter().any(|u| u == REFRESH_URL));
}

#[test]
fn rejected_grok_bot_token_picks_up_the_token_grok_bot_renewed() {
    let old = jwt("auth0|grok-bot-user", 1_900_000_000);
    let renewed = jwt("auth0|grok-bot-user", 1_900_000_100);
    let (snap, urls) = refresh_with_rejected_token(
        vec![Ok(Some(old)), Ok(Some(renewed.clone()))],
        Some(renewed),
    );
    assert_ne!(
        snap.error_category,
        Some(ErrorCategory::AuthExpired),
        "renewed token should be used"
    );
    assert!(!urls.iter().any(|u| u == REFRESH_URL));
}

fn encrypted_store(
    token: &str,
    keychain: Arc<Keychain>,
    grok_bot: Arc<FakeGrokBot>,
) -> CursorAuthStore {
    use super::auth::{ACCESS_TOKEN_KEY, REFRESH_TOKEN_KEY};
    let sealed = |value: &str| {
        format!(
            "cursor-safe-storage:v1:{}",
            STANDARD.encode(encrypt_v10(value, "desktop"))
        )
    };
    let sqlite = MemorySqlite::new(HashMap::from([
        (ACCESS_TOKEN_KEY.to_owned(), sealed(token)),
        (REFRESH_TOKEN_KEY.to_owned(), sealed("session_rt_bound")),
    ]));
    CursorAuthStore::with_backends(Arc::new(sqlite), keychain).with_grok_bot(grok_bot)
}

fn desktop_keychain() -> Arc<Keychain> {
    Arc::new(Keychain {
        values: HashMap::from([(super::safe_storage::SERVICE.into(), "desktop".into())]),
        ..Default::default()
    })
}

#[test]
fn encrypted_desktop_login_is_decrypted_read_only() {
    let token = jwt("auth0|desktop", 1_900_000_000);
    let store = encrypted_store(&token, desktop_keychain(), FakeGrokBot::new(vec![Ok(None)]));
    assert!(store.has_local_credentials());
    assert!(store
        .cache_identity_key_for_launch()
        .starts_with("cursor-unresolved-"));
    let state = store.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(state.source, CursorAuthSource::EncryptedSqlite);
    assert_eq!(state.access_token, token);
    assert_eq!(state.refresh_token, None);
    assert_eq!(
        store.save_access_token("new", &state, NOW),
        Err(CursorAuthError::SessionExpired)
    );
}

#[test]
fn missing_desktop_key_uses_grok_bot_or_reports_the_sign_in() {
    let token = jwt("auth0|desktop", 1_900_000_000);
    let bot = jwt("auth0|grok-bot-user", 1_900_000_000);
    let store = encrypted_store(
        &token,
        Arc::new(Keychain::default()),
        FakeGrokBot::new(vec![Ok(Some(bot.clone()))]),
    );
    assert_eq!(
        store
            .load_auth_state(None, NOW, false)
            .unwrap()
            .unwrap()
            .access_token,
        bot
    );

    let store = encrypted_store(
        &token,
        Arc::new(Keychain::default()),
        FakeGrokBot::new(vec![Ok(None)]),
    );
    assert_eq!(
        store.load_auth_state(None, NOW, false),
        Err(CursorAuthError::SessionExpired)
    );
}

#[test]
fn rejected_desktop_login_falls_back_to_grok_bot() {
    let token = jwt("auth0|desktop", 1_900_000_000);
    let bot = jwt("auth0|grok-bot-user", 1_900_000_000);
    let store = encrypted_store(
        &token,
        desktop_keychain(),
        FakeGrokBot::new(vec![Ok(Some(bot.clone()))]),
    );
    let http = Arc::new(FnClient::new(move |req| {
        assert_ne!(req.url, REFRESH_URL);
        let ok = req
            .headers
            .iter()
            .any(|(k, v)| k == "Authorization" && *v == format!("Bearer {bot}"));
        Ok(Response {
            status: if ok { 404 } else { 401 },
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    let snap = CursorProvider::new(store, http).refresh(&ctx());
    assert_ne!(snap.error_category, Some(ErrorCategory::AuthExpired));
}

#[test]
fn unavailable_sign_in_still_reports_usage_saved_on_this_computer() {
    let home = tempfile::tempdir().unwrap();
    let at = (NOW * 1000.0) as i64 - 60_000;
    super::local::tests::write_cache(
        home.path(),
        at,
        json!([[at, 0, 1, 10, 20, 0, 5, null, "one"]]),
    );
    let store = encrypted_store(
        &jwt("auth0|desktop", 1_900_000_000),
        Arc::new(Keychain::default()),
        FakeGrokBot::new(vec![Ok(None)]),
    );
    let http = Arc::new(FnClient::new(|req| {
        panic!("unexpected request {}", req.url)
    }));
    let provider = CursorProvider::new(store, http)
        .with_pricing_override(Arc::new(crate::pricing::ModelPricing::default()))
        .with_local_home(home.path().to_path_buf());
    let snap = provider.refresh(&ctx());
    assert!(snap.is_error());
    assert!(snap.usage_history.is_none());
    let history = snap.local_fallback_history.unwrap();
    assert_eq!(
        history
            .series
            .daily
            .iter()
            .map(|day| day.total_tokens)
            .sum::<i64>(),
        35
    );

    let mut meters = RefreshContext::new(Scope::PanelMeters);
    meters.now = NOW;
    assert!(provider.refresh(&meters).local_fallback_history.is_none());
}

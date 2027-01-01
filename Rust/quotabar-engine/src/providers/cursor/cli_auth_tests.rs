use super::auth::{
    CursorAuthError, CursorAuthSource, CursorAuthStore, KeychainBackend, MemorySqlite,
    ACCESS_TOKEN_KEY, KEYCHAIN_ACCESS_SERVICE, MEMBERSHIP_TYPE_KEY, REFRESH_TOKEN_KEY,
};
use super::cli_auth::CliAuthFiles;
use super::{client::REFRESH_URL, CursorProvider};
use crate::context::{RefreshContext, Scope};
use crate::host::SecureAccount;
use crate::http::{mock::FnClient, Response};
use crate::model::ErrorCategory;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use serde_json::json;
use std::collections::HashMap;
use std::path::Path;
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
};

const NOW: f64 = 1_800_000_000.0;
const CIPHER: &str = "cursor-safe-storage:v1:synthetic";

#[derive(Default)]
struct Keychain {
    values: HashMap<String, String>,
    writes: AtomicUsize,
}
impl KeychainBackend for Keychain {
    fn read_item(
        &self,
        service: &str,
        _: SecureAccount,
        _: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        Ok(self.values.get(service).cloned())
    }
    fn write_current_user(&self, _: &str, _: &str) -> Result<(), String> {
        self.writes.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }
    fn item_exists(&self, service: &str) -> Option<bool> {
        Some(self.values.contains_key(service))
    }
}
fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}
fn token(subject: &str, exp: i64) -> String {
    format!(
        "e30.{}.sig",
        URL_SAFE_NO_PAD.encode(json!({"sub": subject, "exp": exp}).to_string())
    )
}
fn store(path: &Path) -> (CursorAuthStore, Arc<MemorySqlite>, Arc<Keychain>) {
    let db = Arc::new(MemorySqlite::new(HashMap::new()));
    let kc = Arc::new(Keychain::default());
    (
        CursorAuthStore::with_backends(db.clone(), kc.clone())
            .with_cli_files(vec![path.to_path_buf()]),
        db,
        kc,
    )
}

#[test]
fn cli_parser_accepts_bom_and_partial_credentials_without_exposing_secrets() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("auth.json");
    let files = CliAuthFiles::new(vec![path.clone()]);
    assert!(files.load().unwrap().is_none());
    for text in [
        "{\"accessToken\":\" secret-access \"}",
        "{\"refreshToken\":\" secret-refresh \"}",
        "﻿{\"accessToken\":\"secret-access\",\"refreshToken\":\"secret-refresh\"}",
    ] {
        write(&path, text);
        let auth = files.load().unwrap().unwrap();
        assert_eq!(auth.source, CursorAuthSource::CliFile);
        assert_eq!(auth.membership_type, None);
        let debug = format!("{auth:?}");
        assert!(!debug.contains("secret-access") && !debug.contains("secret-refresh"));
        assert!(!format!("{:?}", auth.cli_anchor).contains(temp.path().to_str().unwrap()));
    }
    for text in [
        "{}",
        "{\"accessToken\":7,\"refreshToken\":\" \"}",
        "{\"accessToken\":\"cursor-safe-storage:v1:synthetic\"}",
    ] {
        write(&path, text);
        assert!(files.load().unwrap().is_none());
    }
    for text in ["broken", "[]"] {
        write(&path, text);
        assert_eq!(
            files.load().unwrap_err(),
            CursorAuthError::CredentialsUnreadable
        );
    }
    write(&path, &"x".repeat(65_537));
    assert!(files.load().is_err());
}

#[test]
fn redirected_roaming_and_root_order_match_native_cursor_cli_selection() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let roaming = temp.path().join("redirected");
    let paths = super::locations::cli_auth_candidates_for(&home, &roaming);
    let first = roaming.join("cursor/auth.json");
    let other = home.join(".config/Cursor/auth.json");
    write(&first, r#"{"accessToken":"near"}"#);
    write(&other, r#"{"accessToken":"far"}"#);
    let files = CliAuthFiles::new(paths);
    assert_eq!(files.load().unwrap().unwrap().access_token, "near");
    write(&first, "{}");
    assert!(
        files.load().unwrap().is_none(),
        "an empty owning file must not borrow a shadowed login"
    );
    write(&first, "malformed");
    assert!(files.load().is_err());
    std::fs::remove_file(&first).unwrap();
    assert_eq!(files.load().unwrap().unwrap().access_token, "far");
}

#[test]
fn cli_fallback_keeps_usable_primary_precedence_and_its_own_identity() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("auth.json");
    write(
        &path,
        &json!({"accessToken": token("cli-user", 2_000_000_000), "refreshToken": "cli-refresh"})
            .to_string(),
    );
    let (auth, db, _) = store(&path);
    assert!(auth.has_local_credentials());
    let cli = auth.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(cli.source, CursorAuthSource::CliFile);
    let identity = super::auth::cache_identity_key(&cli).unwrap();
    db.values.lock().unwrap().extend([
        (ACCESS_TOKEN_KEY.into(), "database".into()),
        (MEMBERSHIP_TYPE_KEY.into(), "pro".into()),
    ]);
    assert_eq!(
        auth.load_auth_state(None, NOW, false)
            .unwrap()
            .unwrap()
            .source,
        CursorAuthSource::Sqlite
    );
    db.values
        .lock()
        .unwrap()
        .insert(ACCESS_TOKEN_KEY.into(), CIPHER.into());
    let cli = auth.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert_eq!(cli.source, CursorAuthSource::CliFile);
    assert_eq!(cli.membership_type, None);
    assert_eq!(super::auth::cache_identity_key(&cli).unwrap(), identity);
    db.values
        .lock()
        .unwrap()
        .insert(REFRESH_TOKEN_KEY.into(), "readable-db-refresh".into());
    assert_eq!(
        auth.load_auth_state(None, NOW, false)
            .unwrap()
            .unwrap()
            .source,
        CursorAuthSource::Sqlite
    );
    let kc = Arc::new(Keychain {
        values: HashMap::from([(KEYCHAIN_ACCESS_SERVICE.into(), "keychain".into())]),
        writes: AtomicUsize::new(0),
    });
    let primary = CursorAuthStore::with_backends(Arc::new(MemorySqlite::new(HashMap::new())), kc)
        .with_cli_files(vec![path]);
    assert_eq!(
        primary
            .load_auth_state(None, NOW, false)
            .unwrap()
            .unwrap()
            .source,
        CursorAuthSource::Keychain
    );
}

#[test]
fn repeated_cli_refreshes_stay_in_memory_and_validate_the_original_source() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("auth.json");
    let original =
        json!({"accessToken": token("cli-user", 1), "refreshToken": "refresh"}).to_string();
    write(&path, &original);
    let (auth, db, kc) = store(&path);
    let state = auth.load_auth_state(None, NOW, false).unwrap().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let count = calls.clone();
    let provider = CursorProvider::new(
        auth,
        Arc::new(FnClient::new(move |request| {
            assert_eq!(request.url, REFRESH_URL);
            let n = count.fetch_add(1, Ordering::Relaxed);
            Ok(Response {
                status: 200,
                headers: vec![],
                body: json!({"access_token": format!("rotated-{n}")})
                    .to_string()
                    .into_bytes(),
            })
        })),
    );
    let mut state = state;
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = NOW;
    provider.rotate_token(&mut state, &ctx, false).unwrap();
    provider.rotate_token(&mut state, &ctx, true).unwrap();
    assert_eq!(state.access_token, "rotated-1");
    assert_eq!(calls.load(Ordering::Relaxed), 2);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
    assert!(db.written_values.lock().unwrap().is_empty());
    assert_eq!(kc.writes.load(Ordering::Relaxed), 0);
    write(
        &path,
        r#"{"accessToken":"replacement","refreshToken":"refresh"}"#,
    );
    assert_eq!(
        provider.auth.save_access_token("late", &state, NOW),
        Err(CursorAuthError::SessionExpired)
    );
    std::fs::remove_file(path).unwrap();
    assert_eq!(
        provider.auth.save_access_token("late", &state, NOW),
        Err(CursorAuthError::SessionExpired)
    );
}

#[test]
fn cancellation_during_cli_refresh_never_accepts_the_response() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("auth.json");
    write(&path, r#"{"accessToken":"old","refreshToken":"refresh"}"#);
    let (auth, _, _) = store(&path);
    let mut state = auth.load_auth_state(None, NOW, false).unwrap().unwrap();
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = NOW;
    let cancel = ctx.cancel.clone();
    let provider = CursorProvider::new(
        auth,
        Arc::new(FnClient::new(move |_| {
            cancel.cancel();
            Ok(Response {
                status: 200,
                headers: vec![],
                body: br#"{"access_token":"late"}"#.to_vec(),
            })
        })),
    );
    let error = provider.rotate_token(&mut state, &ctx, false).unwrap_err();
    assert_eq!(error.error_category, Some(ErrorCategory::Cancelled));
    assert_eq!(state.access_token, "old");
}

#[test]
fn cli_expiry_refresh_only_and_cancelled_load_use_the_same_discovery_rules() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("auth.json");
    let (auth, _, _) = store(&path);
    assert!(!auth.has_local_credentials());
    write(&path, &json!({"accessToken": token("old", 1)}).to_string());
    assert!(auth.has_local_credentials());
    assert_eq!(
        auth.load_auth_state(None, NOW, false).unwrap_err(),
        CursorAuthError::TokenExpired
    );
    write(&path, r#"{"refreshToken":"renewable"}"#);
    let state = auth.load_auth_state(None, NOW, false).unwrap().unwrap();
    assert!(state.access_token.is_empty());
    assert_eq!(state.refresh_token.as_deref(), Some("renewable"));
    let ctx = RefreshContext::new(Scope::Full);
    ctx.cancel.cancel();
    assert_eq!(
        auth.load_auth_state(Some(&ctx), NOW, false).unwrap_err(),
        CursorAuthError::Cancelled
    );
    write(&path, "broken");
    assert!(auth.has_local_credentials());
    assert_eq!(
        auth.load_auth_state(None, NOW, false).unwrap_err(),
        CursorAuthError::CredentialsUnreadable
    );
}

#[test]
fn a_primary_source_appearing_during_cli_refresh_rejects_the_late_token() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("auth.json");
    write(&path, r#"{"accessToken":"old","refreshToken":"refresh"}"#);
    let (auth, db, kc) = store(&path);
    let mut state = auth.load_auth_state(None, NOW, false).unwrap().unwrap();
    let switched = db.clone();
    let provider = CursorProvider::new(
        auth,
        Arc::new(FnClient::new(move |_| {
            switched
                .values
                .lock()
                .unwrap()
                .insert(ACCESS_TOKEN_KEY.into(), "other-account".into());
            Ok(Response {
                status: 200,
                headers: vec![],
                body: br#"{"access_token":"late"}"#.to_vec(),
            })
        })),
    );
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = NOW;
    assert_eq!(
        provider
            .rotate_token(&mut state, &ctx, false)
            .unwrap_err()
            .error_category,
        Some(ErrorCategory::AuthExpired)
    );
    assert_eq!(state.access_token, "old");
    assert!(db.written_values.lock().unwrap().is_empty());
    assert_eq!(kc.writes.load(Ordering::Relaxed), 0);
}

#[test]
fn explicit_stores_do_not_gain_cli_discovery() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("Cursor/auth.json");
    write(&path, r#"{"accessToken":"cli"}"#);
    let db = Arc::new(MemorySqlite::new(HashMap::new()));
    let auth = CursorAuthStore::with_backends(db, Arc::new(Keychain::default()));
    assert!(auth.load_auth_state(None, NOW, false).unwrap().is_none());
    assert!(!auth.has_local_credentials());
}

//! Grok Bot desktop login, read-only.
//!
//! Grok Bot.app keeps its Cursor login in `sand-secrets.json`. The `cursor-accounts` entry is JSON
//! naming the `active` account, and each account's tokens are Chromium Safe Storage blobs (`v10`,
//! base64) encrypted with the "Grok Bot Safe Storage" Keychain key. QuotaBar decrypts the active
//! access token and never renews or rewrites it: Grok Bot renews its own login, and a second client
//! rotating the refresh token could sign Grok Bot out.

use super::auth::CursorAuthError;
use crate::context::RefreshContext;
use crate::host::{self, SecureAccount, SecureReadOutcome, SecureReadRequest};
use crate::paths;
use crate::providers::claude::desktop::{decrypt, derive_key};
use base64::Engine as _;
use serde_json::Value;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

pub const SECRETS_RELATIVE: &str = "Grok Bot/sand-secrets.json";
pub const SAFE_STORAGE_SERVICE: &str = "Grok Bot Safe Storage";
pub const SAFE_STORAGE_ACCOUNT: &str = "Grok Bot Key";
const ACCOUNTS_KEY: &str = "cursor-accounts";
const ACCESS_TOKEN_KEY: &str = "cursor-access-token";

pub trait GrokBotBackend: Send + Sync {
    /// Whether the secrets file names an active account. Never touches the Keychain.
    fn has_login(&self) -> bool;
    /// The active account's decrypted access token. `ctx` carries a manual retry's permission to
    /// show the Safe Storage dialog; background reads stay silent.
    fn read_access_token(
        &self,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError>;
}

/// No Grok Bot login. Used by test stores that only model Cursor's own sources.
pub struct NoGrokBot;

impl GrokBotBackend for NoGrokBot {
    fn has_login(&self) -> bool {
        false
    }

    fn read_access_token(
        &self,
        _ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        Ok(None)
    }
}

pub struct LiveGrokBot {
    path: PathBuf,
}

impl LiveGrokBot {
    pub fn live() -> Self {
        LiveGrokBot {
            path: paths::platform_app_support().join(SECRETS_RELATIVE),
        }
    }

    fn encrypted_active_token(&self) -> Result<Option<Vec<u8>>, CursorAuthError> {
        // Grok Bot's Safe Storage scheme here is the macOS one; Windows protects it differently.
        if !cfg!(target_os = "macos") {
            return Ok(None);
        }
        let text = match std::fs::read_to_string(&self.path) {
            Ok(text) => text,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(CursorAuthError::CredentialsUnreadable),
        };
        active_encrypted_token(&text)
    }
}

impl GrokBotBackend for LiveGrokBot {
    fn has_login(&self) -> bool {
        matches!(self.encrypted_active_token(), Ok(Some(_)) | Err(_))
    }

    fn read_access_token(
        &self,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CursorAuthError> {
        let Some(encrypted) = self.encrypted_active_token()? else {
            return Ok(None);
        };
        let Some(password) = safe_storage_password(ctx)? else {
            // The secrets file exists without its key, so Grok Bot cannot read it either.
            return Ok(None);
        };
        match decrypt_token(&encrypted, &password) {
            Some(token) => Ok(Some(token)),
            None => {
                // Grok Bot may have replaced its key. Read it again on the next attempt.
                forget_password();
                Err(CursorAuthError::CredentialsUnreadable)
            }
        }
    }
}

/// The active account's encrypted access token from the secrets file text.
pub fn active_encrypted_token(text: &str) -> Result<Option<Vec<u8>>, CursorAuthError> {
    let secrets: Value =
        serde_json::from_str(text).map_err(|_| CursorAuthError::CredentialsUnreadable)?;
    let Some(accounts_text) = secrets.get(ACCOUNTS_KEY).and_then(Value::as_str) else {
        return Ok(None);
    };
    let accounts: Value =
        serde_json::from_str(accounts_text).map_err(|_| CursorAuthError::CredentialsUnreadable)?;
    let Some(active) = accounts
        .get("active")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
    else {
        return Ok(None);
    };
    let Some(encoded) = accounts
        .get("accounts")
        .and_then(|all| all.get(active))
        .and_then(|account| account.get(ACCESS_TOKEN_KEY))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|token| !token.is_empty())
    else {
        return Ok(None);
    };
    base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .map(Some)
        .map_err(|_| CursorAuthError::CredentialsUnreadable)
}

pub fn decrypt_token(encrypted: &[u8], password: &str) -> Option<String> {
    let plaintext = decrypt(encrypted, &derive_key(password)).ok()?;
    let token = String::from_utf8(plaintext).ok()?;
    let token = token.trim();
    (!token.is_empty()).then(|| token.to_string())
}

fn password_cache() -> &'static Mutex<Option<String>> {
    static CACHE: OnceLock<Mutex<Option<String>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn forget_password() {
    *password_cache().lock().unwrap_or_else(|e| e.into_inner()) = None;
}

/// One successful read serves the process, so a one-time "Allow" is not asked again on each refresh.
fn safe_storage_password(ctx: Option<&RefreshContext>) -> Result<Option<String>, CursorAuthError> {
    if let Some(password) = password_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
    {
        return Ok(Some(password));
    }
    let account = SecureAccount::Named(SAFE_STORAGE_ACCOUNT.into());
    let request = match ctx {
        Some(ctx) => SecureReadRequest::for_refresh(SAFE_STORAGE_SERVICE, account, "cursor", ctx),
        None => SecureReadRequest::silent(SAFE_STORAGE_SERVICE, account, "cursor"),
    };
    match host::secure_read(&request) {
        SecureReadOutcome::Found { value } => {
            let password = value.trim().to_string();
            if password.is_empty() {
                return Err(CursorAuthError::CredentialsUnreadable);
            }
            *password_cache().lock().unwrap_or_else(|e| e.into_inner()) = Some(password.clone());
            Ok(Some(password))
        }
        SecureReadOutcome::NotFound => Ok(None),
        SecureReadOutcome::InteractionRequired
        | SecureReadOutcome::Denied
        | SecureReadOutcome::Deferred => Err(CursorAuthError::CredentialPermissionRequired),
        SecureReadOutcome::Cancelled => Err(CursorAuthError::Cancelled),
        SecureReadOutcome::Failed { .. } => Err(CursorAuthError::CredentialsUnreadable),
    }
}

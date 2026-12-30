//! Encrypted Grok Build desktop login, read-only.
//!
//! Newer desktop builds store `cursorAuth/accessToken` and `cursorAuth/refreshToken` as
//! `cursor-safe-storage:v1:<base64>`, a Chromium Safe Storage blob (`v10`) encrypted with the
//! "Cursor Safe Storage" Keychain key. QuotaBar decrypts only the access token. The refresh token
//! is bound to the desktop app's device key, so it is never read or used.

use super::auth::{CursorAuthError, KeychainBackend};
use super::grok_bot::decrypt_token;
use crate::context::RefreshContext;
use crate::host::SecureAccount;
use base64::Engine as _;
use std::sync::{Mutex, OnceLock};

const PREFIX: &str = "cursor-safe-storage:";
const V1_PREFIX: &str = "cursor-safe-storage:v1:";
pub const SERVICE: &str = "Cursor Safe Storage";
const ACCOUNTS: [&str; 2] = ["Cursor Key", "Cursor"];

pub fn is_encrypted(value: &str) -> bool {
    value.starts_with(PREFIX)
}

fn password_cache() -> &'static Mutex<Option<String>> {
    static CACHE: OnceLock<Mutex<Option<String>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

/// The decrypted access token, or `None` when its key is missing.
pub fn read_access_token(
    stored: &str,
    keychain: &dyn KeychainBackend,
    ctx: Option<&RefreshContext>,
    remember: bool,
) -> Result<Option<String>, CursorAuthError> {
    let encrypted = stored
        .strip_prefix(V1_PREFIX)
        .and_then(|encoded| {
            base64::engine::general_purpose::STANDARD
                .decode(encoded)
                .ok()
        })
        .ok_or(CursorAuthError::CredentialsUnreadable)?;
    if remember {
        let cached = password_cache()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if let Some(token) = cached.and_then(|password| decrypt_token(&encrypted, &password)) {
            return Ok(Some(token));
        }
    }
    let mut found = false;
    let mut failure = None;
    for account in ACCOUNTS {
        let password = match keychain.read_item(SERVICE, SecureAccount::Named(account.into()), ctx)
        {
            Ok(Some(password)) => password,
            Ok(None) => continue,
            Err(CursorAuthError::Cancelled) => return Err(CursorAuthError::Cancelled),
            Err(error) => {
                failure.get_or_insert(error);
                continue;
            }
        };
        found = true;
        if let Some(token) = decrypt_token(&encrypted, &password) {
            if remember {
                *password_cache().lock().unwrap_or_else(|e| e.into_inner()) = Some(password);
            }
            return Ok(Some(token));
        }
    }
    if let Some(error) = failure {
        Err(error)
    } else if found {
        Err(CursorAuthError::CredentialsUnreadable)
    } else {
        Ok(None)
    }
}

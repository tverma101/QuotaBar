//! Grok CLI auth store (`~/.grok/auth.json`) with conflict-safe OAuth rotation.

use crate::host::{auth_tag, diagnostic_gate, SavedCredentialFields};
use crate::model::ErrorCategory;
use crate::parse;
use crate::paths;
use crate::qlog;
use crate::time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use std::path::PathBuf;

/// Grok CLI stores its login under the user's profile on every platform, including Windows
/// (`%USERPROFILE%\.grok\auth.json`).
pub fn auth_path_for(home: &std::path::Path) -> PathBuf {
    home.join(".grok/auth.json")
}

pub const ID: &str = "grok";
pub const DEFAULT_CLIENT_ID: &str = "b1a00492-073a-47ea-816f-4c329264a828";
pub const REFRESH_BUFFER_SECS: f64 = 5.0 * 60.0;

pub const NOT_LOGGED_IN_MSG: &str = "Grok not logged in. Run `grok login`.";
pub const INVALID_AUTH_MSG: &str = "Grok auth invalid. Run `grok login` again.";
pub const EXPIRED_MSG: &str = "Grok auth expired. Run `grok login` again.";
pub const CREDENTIALS_UNREADABLE_MSG: &str =
    "QuotaBar couldn't read Grok CLI credentials at ~/.grok/auth.json. Check the file permissions, then refresh again.";
pub const AUTH_CONFLICT_MSG: &str =
    "Grok login changed while the token was refreshing. Refresh again to load the current account.";
pub const SAVED_CREDENTIAL_MISSING_MSG: &str =
    "No saved Grok account credential. Add an access token for this account in Settings.";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GrokAuthEntry {
    #[serde(default)]
    pub key: Option<String>,
    #[serde(default)]
    pub refresh_token: Option<String>,
    #[serde(default)]
    pub refresh: Option<String>,
    #[serde(default)]
    pub id_token: Option<String>,
    #[serde(default)]
    pub expires_at: Option<String>,
    #[serde(default)]
    pub expires: Option<String>,
    #[serde(default)]
    pub oidc_client_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GrokAuthState {
    pub auth: BTreeMap<String, GrokAuthEntry>,
    pub entry_key: String,
    pub entry: GrokAuthEntry,
    pub token: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GrokAuthError {
    NotLoggedIn,
    InvalidAuth,
    Expired,
    CredentialsUnreadable,
    AuthConflict,
    SavedCredentialMissing,
}

impl GrokAuthError {
    pub fn message(self) -> &'static str {
        match self {
            GrokAuthError::NotLoggedIn => NOT_LOGGED_IN_MSG,
            GrokAuthError::InvalidAuth => INVALID_AUTH_MSG,
            GrokAuthError::Expired => EXPIRED_MSG,
            GrokAuthError::CredentialsUnreadable => CREDENTIALS_UNREADABLE_MSG,
            GrokAuthError::AuthConflict => AUTH_CONFLICT_MSG,
            GrokAuthError::SavedCredentialMissing => SAVED_CREDENTIAL_MISSING_MSG,
        }
    }

    pub fn category(self) -> ErrorCategory {
        match self {
            GrokAuthError::NotLoggedIn | GrokAuthError::SavedCredentialMissing => {
                ErrorCategory::NotLoggedIn
            }
            GrokAuthError::InvalidAuth => ErrorCategory::AuthInvalid,
            GrokAuthError::Expired | GrokAuthError::AuthConflict => ErrorCategory::AuthExpired,
            GrokAuthError::CredentialsUnreadable => ErrorCategory::CredentialAccess,
        }
    }
}

/// Saved account fields from the Windows refresh config. A saved or extra Grok account uses
/// only its own token and never reads or falls back to the machine's Grok CLI login.
#[derive(Clone, Debug, Default)]
pub struct SavedGrokCredential {
    provider_id: Option<String>,
    base_provider_id: Option<String>,
    credential_source: Option<String>,
    access_token: Option<String>,
    session_key: Option<String>,
    effective_access_token: Option<String>,
    api_key: Option<String>,
    refresh_token: Option<String>,
    expires_at: Option<i64>,
}

impl SavedGrokCredential {
    pub fn from_ctx(ctx: &crate::context::RefreshContext) -> Self {
        Self::from_value(ctx.config.as_ref())
    }

    pub fn from_value(value: Option<&Value>) -> Self {
        let Some(map) = value.and_then(Value::as_object) else {
            return Self::default();
        };
        let nested = map.get("credential").and_then(Value::as_object);
        let string = |key: &str| {
            map.get(key)
                .and_then(Value::as_str)
                .or_else(|| {
                    nested
                        .and_then(|credential| credential.get(key))
                        .and_then(Value::as_str)
                })
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(str::to_string)
        };
        let expires_at = map
            .get("expiresAt")
            .or_else(|| nested.and_then(|credential| credential.get("expiresAt")))
            .and_then(Value::as_i64);
        SavedGrokCredential {
            provider_id: string("providerID").or_else(|| string("providerId")),
            base_provider_id: string("baseProviderID").or_else(|| string("baseProviderId")),
            credential_source: string("credentialSource"),
            access_token: string("accessToken"),
            session_key: string("sessionKey"),
            effective_access_token: string("effectiveAccessToken"),
            api_key: string("apiKey"),
            refresh_token: string("refreshToken"),
            expires_at,
        }
    }

    pub fn is_extra(&self) -> bool {
        matches!(
            (&self.base_provider_id, &self.provider_id),
            (Some(base), Some(id)) if !base.is_empty() && !id.is_empty() && base != id
        )
    }

    pub fn instance_id(&self) -> Option<&str> {
        self.provider_id.as_deref()
    }

    pub fn expected_fields(&self) -> SavedCredentialFields {
        SavedCredentialFields {
            access_token: self.access_token.clone(),
            refresh_token: self.refresh_token.clone(),
            session_key: self.session_key.clone(),
            expires_at: self.expires_at,
        }
    }

    pub fn updated_fields(
        &self,
        access_token: &str,
        refresh_token: Option<String>,
        expires_at: Option<i64>,
    ) -> SavedCredentialFields {
        let token = Some(access_token.trim().to_string()).filter(|value| !value.is_empty());
        let (next_access, next_session) = if self.access_token.is_some() {
            (token, None)
        } else if self.session_key.is_some() {
            (None, token)
        } else {
            (token, None)
        };
        SavedCredentialFields {
            access_token: next_access,
            refresh_token,
            session_key: next_session,
            expires_at,
        }
    }

    fn is_saved(&self) -> bool {
        self.credential_source.as_deref() == Some("saved")
    }

    pub fn requires_saved_credential(&self) -> bool {
        self.is_saved() || self.is_extra()
    }

    pub fn has_credential(&self) -> bool {
        self.access_token.is_some()
            || self.session_key.is_some()
            || self.refresh_token.is_some()
            || self.effective_access_token.is_some()
            || self.api_key.is_some()
    }

    pub fn auth_state(&self) -> Option<GrokAuthState> {
        let token = self
            .access_token
            .clone()
            .or_else(|| self.session_key.clone())
            .or_else(|| self.effective_access_token.clone())
            .or_else(|| self.api_key.clone())
            .unwrap_or_default();
        if token.is_empty() && self.refresh_token.is_none() {
            return None;
        }
        let expires_at = self.expires_at.map(|raw| {
            let seconds = if raw > 1_000_000_000_000 {
                raw as f64 / 1_000.0
            } else {
                raw as f64
            };
            time::format_iso8601(seconds)
        });
        let entry = GrokAuthEntry {
            key: (!token.is_empty()).then(|| token.clone()),
            refresh_token: self.refresh_token.clone(),
            refresh: None,
            id_token: None,
            expires_at,
            expires: None,
            oidc_client_id: None,
        };
        let entry_key = format!(
            "quotabar:saved:{}",
            self.provider_id.as_deref().unwrap_or(ID)
        );
        let mut auth = BTreeMap::new();
        auth.insert(entry_key.clone(), entry.clone());
        Some(GrokAuthState {
            auth,
            entry_key,
            entry,
            token,
        })
    }
}

#[derive(Clone, Debug)]
pub struct GrokAuthStore {
    fixed_path: Option<PathBuf>,
}

impl GrokAuthStore {
    pub fn live() -> Self {
        GrokAuthStore { fixed_path: None }
    }

    pub fn at(path: PathBuf) -> Self {
        GrokAuthStore {
            fixed_path: Some(path),
        }
    }

    pub fn auth_path(&self) -> PathBuf {
        self.fixed_path
            .clone()
            .unwrap_or_else(|| auth_path_for(&paths::home()))
    }

    pub fn load_auth_candidates(&self) -> Result<Vec<GrokAuthState>, GrokAuthError> {
        let path = self.auth_path();
        if !path.exists() {
            diagnostic_gate::clear("auth.grok.auth-file-read");
            return Err(GrokAuthError::NotLoggedIn);
        }
        let text = match std::fs::read_to_string(&path) {
            Ok(t) => {
                diagnostic_gate::clear("auth.grok.auth-file-read");
                t
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                diagnostic_gate::clear("auth.grok.auth-file-read");
                return Err(GrokAuthError::NotLoggedIn);
            }
            Err(_) => {
                diagnostic_gate::log_once("auth.grok.auth-file-read", || {
                    qlog!(Error, auth_tag(ID), "Grok auth file read failed");
                });
                return Err(GrokAuthError::CredentialsUnreadable);
            }
        };
        let Some(auth) = parse_auth(&text) else {
            return Err(GrokAuthError::InvalidAuth);
        };
        let candidates: Vec<GrokAuthState> = auth
            .iter()
            .filter_map(|(k, e)| {
                let token = trimmed(e.key.as_deref())?;
                Some(GrokAuthState {
                    auth: auth.clone(),
                    entry_key: k.clone(),
                    entry: e.clone(),
                    token,
                })
            })
            .collect();
        if candidates.is_empty() {
            return Err(GrokAuthError::InvalidAuth);
        }
        Ok(candidates)
    }

    pub fn save_replacing(
        &self,
        state: &GrokAuthState,
        original: &GrokAuthState,
    ) -> Result<(), GrokAuthError> {
        if state.entry_key != original.entry_key {
            return Err(GrokAuthError::AuthConflict);
        }
        let Some(existing_text) = self.read_auth_text_for_save()? else {
            return Err(GrokAuthError::AuthConflict);
        };
        let Some(parsed) = parse_auth(&existing_text) else {
            return Err(GrokAuthError::AuthConflict);
        };
        if parsed.get(&original.entry_key) != Some(&original.entry) {
            return Err(GrokAuthError::AuthConflict);
        }
        self.save_with_existing(state, Some(&existing_text))
    }

    pub fn save(&self, state: &GrokAuthState) -> Result<(), GrokAuthError> {
        let existing = self.read_auth_text_for_save()?;
        self.save_with_existing(state, existing.as_deref())
    }

    fn read_auth_text_for_save(&self) -> Result<Option<String>, GrokAuthError> {
        let path = self.auth_path();
        if !path.exists() {
            diagnostic_gate::clear("auth.grok.auth-file-read");
            return Ok(None);
        }
        match std::fs::read_to_string(&path) {
            Ok(t) => {
                diagnostic_gate::clear("auth.grok.auth-file-read");
                Ok(Some(t))
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(_) => {
                diagnostic_gate::log_once("auth.grok.auth-file-read", || {
                    qlog!(
                        Error,
                        auth_tag(ID),
                        "Grok auth file read failed while saving"
                    );
                });
                Err(GrokAuthError::CredentialsUnreadable)
            }
        }
    }

    fn save_with_existing(
        &self,
        state: &GrokAuthState,
        existing_text: Option<&str>,
    ) -> Result<(), GrokAuthError> {
        let mut auth_object: Map<String, Value> = match existing_text {
            Some(text) => serde_json::from_str::<Value>(text)
                .ok()
                .and_then(|v| v.as_object().cloned())
                .ok_or(GrokAuthError::InvalidAuth)?,
            None => serde_json::to_value(&state.auth)
                .ok()
                .and_then(|v| v.as_object().cloned())
                .ok_or(GrokAuthError::InvalidAuth)?,
        };
        let mut entry_obj = auth_object
            .get(&state.entry_key)
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        if let Some(ref key) = state.entry.key {
            entry_obj.insert("key".into(), Value::String(key.clone()));
        }
        if let Some(ref rt) = state.entry.refresh_token {
            entry_obj.insert("refresh_token".into(), Value::String(rt.clone()));
        }
        if let Some(ref id_tok) = state.entry.id_token {
            entry_obj.insert("id_token".into(), Value::String(id_tok.clone()));
        }
        if let Some(ref exp) = state.entry.expires_at {
            entry_obj.insert("expires_at".into(), Value::String(exp.clone()));
        }
        auth_object.insert(state.entry_key.clone(), Value::Object(entry_obj));

        let path = self.auth_path();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(|_| GrokAuthError::InvalidAuth)?;
        }
        let encoded = serde_json::to_vec_pretty(&Value::Object(auth_object))
            .map_err(|_| GrokAuthError::InvalidAuth)?;
        crate::providers::private_file::write_private_file(&path, &encoded)
            .map_err(|_| GrokAuthError::CredentialsUnreadable)
    }

    pub fn needs_refresh(&self, entry: &GrokAuthEntry, token: &str, now: f64) -> bool {
        let entry_due = entry_expires_at(entry).is_some_and(|exp| exp - now <= REFRESH_BUFFER_SECS);
        let token_due = token_expires_at(token).is_some_and(|exp| exp - now <= REFRESH_BUFFER_SECS);
        entry_due || token_due
    }

    pub fn is_expired(&self, entry: &GrokAuthEntry, token: &str, now: f64) -> bool {
        let Some(exp) = token_expires_at(token).or_else(|| entry_expires_at(entry)) else {
            return false;
        };
        now >= exp
    }

    pub fn refresh_token(&self, entry: &GrokAuthEntry) -> Option<String> {
        trimmed(entry.refresh_token.as_deref()).or_else(|| trimmed(entry.refresh.as_deref()))
    }

    pub fn client_id(&self, entry_key: &str, entry: &GrokAuthEntry) -> String {
        if let Some(cid) = trimmed(entry.oidc_client_id.as_deref()) {
            return cid;
        }
        if let Some(last) = entry_key.split("::").last() {
            let trimmed_last = last.trim();
            if !trimmed_last.is_empty() {
                return trimmed_last.to_string();
            }
        }
        DEFAULT_CLIENT_ID.to_string()
    }
}

pub fn token_expires_at(token: &str) -> Option<f64> {
    let payload = parse::jwt_payload(token)?;
    parse::number(payload.get("exp"))
}

fn entry_expires_at(entry: &GrokAuthEntry) -> Option<f64> {
    if let Some(s) = trimmed(entry.expires_at.as_deref()) {
        if let Some(ts) = time::parse_iso8601(&s) {
            return Some(ts);
        }
    }
    if let Some(s) = trimmed(entry.expires.as_deref()) {
        if let Some(ts) = time::parse_iso8601(&s) {
            return Some(ts);
        }
    }
    None
}

pub fn parse_auth(text: &str) -> Option<BTreeMap<String, GrokAuthEntry>> {
    serde_json::from_str::<BTreeMap<String, GrokAuthEntry>>(text).ok()
}

fn trimmed(value: Option<&str>) -> Option<String> {
    let t = value?.trim();
    (!t.is_empty()).then(|| t.to_string())
}

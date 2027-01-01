//! Codex CLI credentials (Swift `CodexAuthStore`): `auth.json` homes and the `Codex Auth` Keychain
//! item, account-identity verification, and rotation-safe persistence.

use crate::host::{
    self, SavedCredentialFields, SavedCredentialSaveOutcome, SavedCredentialUpdate, SecureAccount,
    SecureReadOutcome, SecureReadRequest, SecureWriteOutcome, SecureWriteRequest,
};
use crate::paths;
use crate::providers::private_file;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

pub const ID: &str = "codex";
pub const KEYCHAIN_SERVICE: &str = "Codex Auth";
pub const ACCESS_TOKEN_REFRESH_WINDOW: f64 = 5.0 * 60.0;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CodexTokens {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub access_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_id: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CodexAuth {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tokens: Option<CodexTokens>,
    #[serde(
        default,
        rename = "last_refresh",
        skip_serializing_if = "Option::is_none"
    )]
    pub last_refresh: Option<String>,
    #[serde(
        default,
        rename = "OPENAI_API_KEY",
        skip_serializing_if = "Option::is_none"
    )]
    pub api_key: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum CodexAuthSource {
    File(PathBuf),
    Keychain(String),
    /// A saved account credential supplied by the host configuration (Windows provider accounts).
    ProviderAccount,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CodexAuthState {
    pub auth: CodexAuth,
    pub source: CodexAuthSource,
}

impl CodexAuthState {
    pub fn has_usable_access_token(&self) -> bool {
        self.auth
            .tokens
            .as_ref()
            .and_then(|t| t.access_token.as_deref())
            .is_some_and(|v| !v.is_empty())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CodexAuthError {
    NotLoggedIn,
    CredentialPermissionRequired,
    CredentialsUnreadable,
    SessionExpired,
    TokenConflict,
    TokenRevoked,
    TokenExpired,
    UsageApiKey,
    InvalidAuthPayload,
    AccountMismatch,
}

impl CodexAuthError {
    pub fn message(self) -> &'static str {
        match self {
            CodexAuthError::NotLoggedIn => "Not logged in. Run `codex` to authenticate.",
            CodexAuthError::CredentialPermissionRequired => {
                "macOS needs permission to read your Codex Keychain item. Refresh to be asked once, then choose Always Allow."
            }
            CodexAuthError::CredentialsUnreadable => {
                "QuotaBar found Codex credential data but couldn't read it. Check file permissions and that your login Keychain is unlocked, then refresh again."
            }
            CodexAuthError::SessionExpired => "Session expired. Run `codex` to log in again.",
            CodexAuthError::TokenConflict => "Token conflict. Run `codex` to log in again.",
            CodexAuthError::TokenRevoked => "Token revoked. Run `codex` to log in again.",
            CodexAuthError::TokenExpired => "Token expired. Run `codex` to log in again.",
            CodexAuthError::UsageApiKey => "Usage not available for API key.",
            CodexAuthError::InvalidAuthPayload => "Codex saved unreadable sign-in data. Check this home's Codex configuration and sign in again.",
            CodexAuthError::AccountMismatch => {
                "This Codex home contains a different ChatGPT account. Run `codex` to log in again."
            }
        }
    }

    pub fn allows_auth_fallback(self) -> bool {
        matches!(
            self,
            CodexAuthError::SessionExpired
                | CodexAuthError::TokenConflict
                | CodexAuthError::TokenRevoked
                | CodexAuthError::TokenExpired
                | CodexAuthError::AccountMismatch
        )
    }
}

pub type EnvLookup = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;

pub struct CodexAuthStore {
    pub home: PathBuf,
    pub env: EnvLookup,
    pub expected_identity_key: Option<String>,
    pub candidate_auth_homes: Vec<PathBuf>,
    pub additional_auth_homes: Vec<PathBuf>,
    pub keychain_auth_homes: Vec<PathBuf>,
    pub saved_access_token: Option<String>,
    pub saved_refresh_token: Option<String>,
    pub saved_session_key: bool,
    pub isolated_account: bool,
}

impl CodexAuthStore {
    pub fn live(
        expected_identity_key: Option<String>,
        candidate_auth_homes: Vec<String>,
        additional_auth_homes: Vec<String>,
    ) -> Self {
        Self::new(
            paths::home(),
            Arc::new(host::env_var),
            expected_identity_key,
            candidate_auth_homes,
            additional_auth_homes,
        )
    }

    pub fn new(
        home: PathBuf,
        env: EnvLookup,
        expected_identity_key: Option<String>,
        candidate_auth_homes: Vec<String>,
        additional_auth_homes: Vec<String>,
    ) -> Self {
        let absolute = |value: String| {
            let expanded = paths::expand_home(value.trim_end_matches('/'));
            expanded.to_string_lossy().into_owned()
        };
        CodexAuthStore {
            home,
            env,
            expected_identity_key: normalized_identity_key(expected_identity_key.as_deref()),
            candidate_auth_homes: candidate_auth_homes
                .into_iter()
                .map(absolute)
                .map(PathBuf::from)
                .collect(),
            additional_auth_homes: additional_auth_homes
                .into_iter()
                .map(absolute)
                .map(PathBuf::from)
                .collect(),
            keychain_auth_homes: Vec::new(),
            saved_access_token: None,
            saved_refresh_token: None,
            saved_session_key: false,
            isolated_account: false,
        }
    }

    pub fn with_saved_credential(
        mut self,
        access_token: Option<String>,
        refresh_token: Option<String>,
    ) -> Self {
        self.saved_access_token = access_token
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty());
        self.saved_refresh_token = refresh_token
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty());
        self
    }

    pub fn with_saved_session_key(mut self, session_key: bool) -> Self {
        self.saved_session_key = session_key;
        self
    }

    pub fn with_isolated_account(mut self, isolated: bool) -> Self {
        self.isolated_account = isolated;
        self
    }

    fn has_saved_credential(&self) -> bool {
        self.saved_access_token.is_some() || self.saved_refresh_token.is_some()
    }

    fn saved_state(&self) -> Option<CodexAuthState> {
        if !self.has_saved_credential() {
            return None;
        }
        Some(CodexAuthState {
            auth: CodexAuth {
                tokens: Some(CodexTokens {
                    access_token: self.saved_access_token.clone(),
                    refresh_token: self.saved_refresh_token.clone(),
                    account_id: self.saved_access_token.as_deref().and_then(token_account_id),
                    ..Default::default()
                }),
                ..Default::default()
            },
            source: CodexAuthSource::ProviderAccount,
        })
    }

    pub fn with_keychain_auth_homes(mut self, homes: &[String]) -> Self {
        self.keychain_auth_homes = homes
            .iter()
            .map(|home| paths::expand_home(home))
            .filter(|home| home.is_absolute())
            .collect();
        self
    }

    pub fn codex_home(&self) -> Option<String> {
        (self.env)("CODEX_HOME")
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty())
    }

    pub fn auth_paths(&self) -> Vec<PathBuf> {
        let mut seen = std::collections::HashSet::new();
        let mut paths = Vec::new();
        if !self.candidate_auth_homes.is_empty() {
            for home in &self.candidate_auth_homes {
                let path = home.join("auth.json");
                if seen.insert(path.clone()) {
                    paths.push(path);
                }
            }
            return paths;
        }
        let primary: Vec<PathBuf> = match self.codex_home() {
            Some(home) => vec![PathBuf::from(home).join("auth.json")],
            None => [self.home.join(".config/codex"), self.home.join(".codex")]
                .into_iter()
                .map(|home| home.join("auth.json"))
                .collect(),
        };
        for path in primary.into_iter().chain(
            self.additional_auth_homes
                .iter()
                .map(|h| h.join("auth.json")),
        ) {
            if seen.insert(path.clone()) {
                paths.push(path);
            }
        }
        paths
    }

    pub fn load_auth_candidates(&self) -> Result<Vec<CodexAuthState>, CodexAuthError> {
        if let Some(state) = self.saved_state() {
            if !self.matches_expected_account(&state.auth) {
                return Err(CodexAuthError::AccountMismatch);
            }
            return Ok(vec![state]);
        }
        if self.isolated_account
            && self.candidate_auth_homes.is_empty()
            && self.keychain_auth_homes.is_empty()
        {
            return Ok(Vec::new());
        }
        let mut candidates = Vec::new();
        let mut first_error = None;
        for path in self.auth_paths() {
            match self.load_auth(&path) {
                Ok(Some(candidate)) => candidates.push(candidate),
                Ok(None) => {}
                Err(error) => {
                    if first_error.is_none() {
                        first_error = Some(error);
                    }
                }
            }
        }
        if candidates.is_empty() {
            if let Some(error) = first_error {
                return Err(error);
            }
        }
        if self.candidate_auth_homes.len() > 1 {
            candidates.sort_by(|a, b| {
                credential_freshness(b)
                    .partial_cmp(&credential_freshness(a))
                    .unwrap_or(std::cmp::Ordering::Equal)
            });
        }
        Ok(candidates)
    }

    pub fn load_auth(&self, path: &Path) -> Result<Option<CodexAuthState>, CodexAuthError> {
        let text = match std::fs::read_to_string(path) {
            Ok(text) => text,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(CodexAuthError::CredentialsUnreadable),
        };
        let auth = parse_auth(&text).ok_or(CodexAuthError::InvalidAuthPayload)?;
        if !has_token_like_auth(&auth) {
            return Ok(None);
        }
        if !self.matches_expected_account(&auth) {
            return Err(CodexAuthError::AccountMismatch);
        }
        Ok(Some(CodexAuthState {
            auth,
            source: CodexAuthSource::File(path.to_path_buf()),
        }))
    }

    pub fn scoped_keychain_account_candidates(&self) -> Vec<String> {
        self.keychain_auth_homes
            .iter()
            .map(|home| keychain_account_for_codex_home(home))
            .collect()
    }

    pub fn load_keychain_auth(
        &self,
        ctx: Option<&crate::context::RefreshContext>,
    ) -> Result<Option<CodexAuthState>, CodexAuthError> {
        if self.has_saved_credential() || self.isolated_account {
            return Ok(None);
        }
        self.load_keychain_accounts(self.keychain_account_candidates(), ctx)
    }

    pub fn load_allowed_keychain_auth(
        &self,
        ctx: Option<&crate::context::RefreshContext>,
        allow_default: bool,
    ) -> Result<Option<CodexAuthState>, CodexAuthError> {
        if self.has_saved_credential()
            || (self.isolated_account && self.keychain_auth_homes.is_empty())
        {
            return Ok(None);
        }
        let mut seen = std::collections::HashSet::new();
        let mut accounts = Vec::new();
        for account in self.scoped_keychain_account_candidates() {
            if seen.insert(account.clone()) {
                accounts.push(account);
            }
        }
        if allow_default {
            for account in self.keychain_account_candidates() {
                if seen.insert(account.clone()) {
                    accounts.push(account);
                }
            }
        }
        self.load_keychain_accounts(accounts, ctx)
    }

    fn load_keychain_accounts(
        &self,
        accounts: impl IntoIterator<Item = String>,
        ctx: Option<&crate::context::RefreshContext>,
    ) -> Result<Option<CodexAuthState>, CodexAuthError> {
        let mut permission_required = false;
        let mut unreadable: Option<CodexAuthError> = None;
        let mut mismatch = false;
        for account in accounts {
            match self.load_keychain_account(&account, ctx) {
                Ok(Some(state)) => return Ok(Some(state)),
                Ok(None) => {}
                Err(CodexAuthError::CredentialPermissionRequired) => permission_required = true,
                Err(
                    error @ (CodexAuthError::CredentialsUnreadable
                    | CodexAuthError::InvalidAuthPayload),
                ) => {
                    if unreadable.is_none() {
                        unreadable = Some(error);
                    }
                }
                Err(CodexAuthError::AccountMismatch) => mismatch = true,
                Err(_) => {
                    if unreadable.is_none() {
                        unreadable = Some(CodexAuthError::CredentialsUnreadable);
                    }
                }
            }
        }
        if permission_required {
            return Err(CodexAuthError::CredentialPermissionRequired);
        }
        if let Some(error) = unreadable {
            return Err(error);
        }
        if mismatch {
            return Err(CodexAuthError::AccountMismatch);
        }
        Ok(None)
    }

    pub fn load_keychain_account(
        &self,
        account: &str,
        ctx: Option<&crate::context::RefreshContext>,
    ) -> Result<Option<CodexAuthState>, CodexAuthError> {
        let request = match ctx {
            Some(ctx) => SecureReadRequest::for_refresh(
                KEYCHAIN_SERVICE,
                SecureAccount::Named(account.into()),
                ID,
                ctx,
            ),
            None => SecureReadRequest::silent(
                KEYCHAIN_SERVICE,
                SecureAccount::Named(account.into()),
                ID,
            ),
        };
        let value = match host::secure_read(&request) {
            SecureReadOutcome::Found { value } => value,
            SecureReadOutcome::NotFound => return Ok(None),
            SecureReadOutcome::InteractionRequired
            | SecureReadOutcome::Denied
            | SecureReadOutcome::Deferred => {
                return Err(CodexAuthError::CredentialPermissionRequired)
            }
            SecureReadOutcome::Cancelled => return Err(CodexAuthError::SessionExpired),
            SecureReadOutcome::Failed { .. } => return Err(CodexAuthError::CredentialsUnreadable),
        };
        let Some(auth) = parse_auth(&value) else {
            return Err(CodexAuthError::InvalidAuthPayload);
        };
        if !has_token_like_auth(&auth) {
            return Ok(None);
        }
        if !self.matches_expected_account(&auth) {
            return Err(CodexAuthError::AccountMismatch);
        }
        Ok(Some(CodexAuthState {
            auth,
            source: CodexAuthSource::Keychain(account.to_string()),
        }))
    }

    pub fn save(
        &self,
        ctx: &crate::context::RefreshContext,
        state: &CodexAuthState,
        replacing: &CodexAuthState,
    ) -> Result<(), CodexAuthError> {
        if state.source != replacing.source {
            return Err(CodexAuthError::TokenConflict);
        }
        if matches!(replacing.source, CodexAuthSource::ProviderAccount) {
            // Never overwrite a local login. The Windows host writes the saved row with a
            // compare-and-swap so a concurrent account edit is not clobbered.
            let previous_tokens = replacing.auth.tokens.as_ref();
            let next_tokens = state.auth.tokens.as_ref();
            let route = |token: Option<String>| {
                if self.saved_session_key {
                    (None, token)
                } else {
                    (token, None)
                }
            };
            let (expected_access, expected_session) =
                route(previous_tokens.and_then(|tokens| tokens.access_token.clone()));
            let (next_access, next_session) =
                route(next_tokens.and_then(|tokens| tokens.access_token.clone()));
            let expected = SavedCredentialFields {
                access_token: expected_access,
                refresh_token: previous_tokens.and_then(|tokens| tokens.refresh_token.clone()),
                session_key: expected_session,
                expires_at: None,
            };
            let update = SavedCredentialFields {
                access_token: next_access,
                refresh_token: next_tokens.and_then(|tokens| tokens.refresh_token.clone()),
                session_key: next_session,
                expires_at: next_tokens
                    .and_then(|tokens| tokens.access_token.as_deref())
                    .and_then(access_token_expires_at)
                    .map(|seconds| seconds.round() as i64),
            };
            let outcome = match host::saved_instance_id(ctx) {
                Some(instance_id) => host::save_saved_credential(&SavedCredentialUpdate {
                    instance_id,
                    expected,
                    update,
                }),
                None => SavedCredentialSaveOutcome::NotSupported,
            };
            match outcome {
                SavedCredentialSaveOutcome::Saved => {}
                SavedCredentialSaveOutcome::Stale => {
                    crate::qlog!(
                        Warn,
                        crate::host::auth_tag(ID),
                        "saved Codex account changed during token refresh; kept the new token for this refresh only"
                    );
                }
                SavedCredentialSaveOutcome::NotSupported | SavedCredentialSaveOutcome::Failed => {
                    crate::qlog!(
                        Warn,
                        crate::host::auth_tag(ID),
                        "rotated saved-account Codex credential was not persisted by the host"
                    );
                }
            }
            return Ok(());
        }
        let live = match &replacing.source {
            CodexAuthSource::File(path) => self.load_auth(path)?,
            CodexAuthSource::Keychain(account) => self.load_keychain_account(account, None)?,
            CodexAuthSource::ProviderAccount => return Err(CodexAuthError::TokenConflict),
        };
        let Some(mut live) = live else {
            return Err(CodexAuthError::TokenConflict);
        };
        if live.auth.tokens != replacing.auth.tokens || !self.matches_expected_account(&live.auth) {
            return Err(CodexAuthError::TokenConflict);
        }
        live.auth.tokens = state.auth.tokens.clone();
        live.auth.last_refresh = state.auth.last_refresh.clone();
        self.write(&live)
    }

    fn write(&self, state: &CodexAuthState) -> Result<(), CodexAuthError> {
        let text = match &state.source {
            CodexAuthSource::File(_) => serde_json::to_string_pretty(&state.auth)
                .map_err(|_| CodexAuthError::InvalidAuthPayload)?,
            CodexAuthSource::Keychain(_) => serde_json::to_string(&state.auth)
                .map_err(|_| CodexAuthError::InvalidAuthPayload)?,
            CodexAuthSource::ProviderAccount => return Err(CodexAuthError::TokenConflict),
        };
        match &state.source {
            CodexAuthSource::File(path) => private_file::write_private_file(path, text.as_bytes())
                .map_err(|_| CodexAuthError::CredentialsUnreadable),
            CodexAuthSource::Keychain(account) => {
                let request = SecureWriteRequest {
                    service: KEYCHAIN_SERVICE.into(),
                    account: SecureAccount::Named(account.clone()),
                    provider: ID.into(),
                    value: text,
                };
                match host::secure_write(&request) {
                    SecureWriteOutcome::Written => Ok(()),
                    SecureWriteOutcome::Failed { .. } => Err(CodexAuthError::CredentialsUnreadable),
                }
            }
            CodexAuthSource::ProviderAccount => Err(CodexAuthError::TokenConflict),
        }
    }

    pub fn needs_refresh(&self, auth: &CodexAuth) -> bool {
        if let Some(token) = auth.tokens.as_ref().and_then(|t| t.access_token.as_deref()) {
            if let Some(expires_at) = access_token_expires_at(token) {
                return expires_at - now_seconds() <= ACCESS_TOKEN_REFRESH_WINDOW;
            }
        }
        let Some(last_refresh) = auth.last_refresh.as_deref() else {
            return false;
        };
        let Some(date) = crate::time::parse_iso8601(last_refresh) else {
            return false;
        };
        now_seconds() - date > 8.0 * 24.0 * 3600.0
    }

    pub fn keychain_account_candidates(&self) -> Vec<String> {
        match self.codex_home() {
            Some(home) => vec![keychain_account_for_codex_home(Path::new(&home))],
            None => [self.home.join(".config/codex"), self.home.join(".codex")]
                .iter()
                .map(|home| keychain_account_for_codex_home(home))
                .collect(),
        }
    }

    pub fn matches_expected_account(&self, auth: &CodexAuth) -> bool {
        if has_identity_conflict(auth) {
            return false;
        }
        let Some(expected) = self.expected_identity_key.as_deref() else {
            return true;
        };
        let Some(actual) = Self::account_identity(auth) else {
            return false;
        };
        actual.eq_ignore_ascii_case(expected)
    }

    pub fn account_identity(auth: &CodexAuth) -> Option<String> {
        if has_identity_conflict(auth) {
            return None;
        }
        identity_parts(auth).0.or(identity_parts(auth).1)
    }
}

pub fn keychain_account_for_codex_home(home: &Path) -> String {
    let expanded = if home.is_absolute() {
        home.to_path_buf()
    } else {
        paths::expand_home(&home.to_string_lossy())
    };
    let canonical = std::fs::canonicalize(&expanded).unwrap_or(expanded);
    let digest = Sha256::digest(canonical.to_string_lossy().as_bytes());
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    format!("cli|{}", &hex[..16])
}

fn normalized_identity_key(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_lowercase)
}

fn now_seconds() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn credential_freshness(state: &CodexAuthState) -> (f64, f64) {
    let expiry = state
        .auth
        .tokens
        .as_ref()
        .and_then(|t| t.access_token.as_deref())
        .and_then(access_token_expires_at)
        .unwrap_or(-1.0);
    let refreshed = state
        .auth
        .last_refresh
        .as_deref()
        .and_then(crate::time::parse_iso8601)
        .unwrap_or(-1.0);
    (expiry, refreshed)
}

pub fn access_token_expires_at(token: &str) -> Option<f64> {
    let payload = jwt_payload(token)?;
    payload.get("exp").and_then(Value::as_f64)
}

fn jwt_payload(token: &str) -> Option<Value> {
    let part = token.split('.').nth(1)?;
    let bytes = URL_SAFE_NO_PAD
        .decode(part)
        .or_else(|_| {
            let mut padded = part.to_string();
            while padded.len() % 4 != 0 {
                padded.push('=');
            }
            base64::engine::general_purpose::URL_SAFE.decode(padded)
        })
        .ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn parse_auth(text: &str) -> Option<CodexAuth> {
    if let Ok(auth) = serde_json::from_str::<CodexAuth>(text) {
        return Some(auth);
    }
    let mut hex = text.trim();
    if let Some(stripped) = hex.strip_prefix("0x").or_else(|| hex.strip_prefix("0X")) {
        hex = stripped;
    }
    if hex.is_empty() || hex.len() % 2 != 0 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut bytes = Vec::with_capacity(hex.len() / 2);
    let mut index = 0;
    while index < hex.len() {
        bytes.push(u8::from_str_radix(&hex[index..index + 2], 16).ok()?);
        index += 2;
    }
    serde_json::from_slice(&bytes).ok()
}

pub fn has_token_like_auth(auth: &CodexAuth) -> bool {
    auth.tokens
        .as_ref()
        .and_then(|t| t.access_token.as_deref())
        .is_some_and(|v| !v.is_empty())
        || auth.api_key.as_deref().is_some_and(|v| !v.is_empty())
}

fn token_account_id(token: &str) -> Option<String> {
    jwt_payload(token)
        .and_then(|payload| {
            payload
                .get("https://api.openai.com/auth")
                .and_then(Value::as_object)
                .and_then(|claim| claim.get("chatgpt_account_id"))
                .or_else(|| payload.get("chatgpt_account_id"))
                .and_then(Value::as_str)
                .map(str::to_string)
        })
        .and_then(|v| normalized_identity_key(Some(&v)))
}

fn identity_parts(auth: &CodexAuth) -> (Option<String>, Option<String>) {
    let tokens = auth.tokens.as_ref();
    let account_id = tokens
        .and_then(|t| t.account_id.as_deref())
        .and_then(|v| normalized_identity_key(Some(v)));
    let id_token_id = tokens
        .and_then(|t| t.id_token.as_deref())
        .and_then(token_account_id);
    let access_token_id = tokens
        .and_then(|t| t.access_token.as_deref())
        .and_then(token_account_id);
    (account_id, id_token_id.or(access_token_id))
}

fn has_identity_conflict(auth: &CodexAuth) -> bool {
    let tokens = auth.tokens.as_ref();
    let account_id = tokens
        .and_then(|t| t.account_id.as_deref())
        .and_then(|v| normalized_identity_key(Some(v)));
    let id_token_id = tokens
        .and_then(|t| t.id_token.as_deref())
        .and_then(token_account_id);
    let access_token_id = tokens
        .and_then(|t| t.access_token.as_deref())
        .and_then(token_account_id);
    let token_ids_conflict = matches!(
        (&id_token_id, &access_token_id),
        (Some(a), Some(b)) if !a.eq_ignore_ascii_case(b)
    );
    let account_conflicts = |token: &Option<String>| matches!((&account_id, token), (Some(a), Some(b)) if !a.eq_ignore_ascii_case(b));
    token_ids_conflict || account_conflicts(&id_token_id) || account_conflicts(&access_token_id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn store(expected: Option<&str>) -> CodexAuthStore {
        CodexAuthStore::new(
            PathBuf::from("/tmp/none"),
            Arc::new(|_| None),
            expected.map(str::to_string),
            vec![],
            vec![],
        )
    }

    #[test]
    fn parses_direct_and_hex_auth_payloads() {
        let text = r#"{"tokens":{"access_token":"a","refresh_token":"r"},"last_refresh":"2026-01-01T00:00:00Z"}"#;
        assert_eq!(
            parse_auth(text)
                .unwrap()
                .tokens
                .unwrap()
                .access_token
                .as_deref(),
            Some("a")
        );
        let hex: String = text.bytes().map(|b| format!("{b:02x}")).collect();
        assert!(parse_auth(&hex).is_some());
        assert!(parse_auth("nope").is_none());
    }

    #[test]
    fn identity_prefers_account_id_and_fails_closed_on_conflict() {
        let token = format!(
            "x.{}.y",
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(
                serde_json::to_vec(
                    &json!({"https://api.openai.com/auth": {"chatgpt_account_id": "acct-b"}})
                )
                .unwrap()
            )
        );
        let mut auth = CodexAuth {
            tokens: Some(CodexTokens {
                id_token: Some(token),
                ..Default::default()
            }),
            ..Default::default()
        };
        assert_eq!(
            CodexAuthStore::account_identity(&auth).as_deref(),
            Some("acct-b")
        );
        auth.tokens.as_mut().unwrap().account_id = Some("acct-a".into());
        assert_eq!(CodexAuthStore::account_identity(&auth), None);
        assert!(!store(Some("acct-b")).matches_expected_account(&auth));
    }

    #[test]
    fn saved_access_token_identity_uses_the_same_jwt_claim() {
        let token = format!(
            "x.{}.y",
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(
                serde_json::to_vec(&json!({
                    "https://api.openai.com/auth": {"chatgpt_account_id": "ACCT-WORK"}
                }))
                .unwrap()
            )
        );
        let saved = CodexAuthStore::new(
            PathBuf::from("/tmp/none"),
            Arc::new(|_| None),
            Some("acct-work".into()),
            vec![],
            vec![],
        )
        .with_saved_credential(Some(token), None)
        .with_isolated_account(true);
        let candidates = saved.load_auth_candidates().unwrap();
        assert_eq!(candidates.len(), 1);
        assert_eq!(candidates[0].source, CodexAuthSource::ProviderAccount);
        assert_eq!(
            CodexAuthStore::account_identity(&candidates[0].auth).as_deref(),
            Some("acct-work")
        );
        assert_eq!(
            candidates[0]
                .auth
                .tokens
                .as_ref()
                .and_then(|tokens| tokens.account_id.as_deref()),
            Some("acct-work")
        );
    }

    #[test]
    fn saved_session_key_rotation_targets_session_key() {
        struct Capture(std::sync::Mutex<Option<SavedCredentialUpdate>>);
        impl crate::host::Host for Capture {
            fn log(&self, _level: crate::host::LogLevel, _tag: &str, _message: &str) {}
            fn log_level(&self) -> crate::host::LogLevel {
                crate::host::LogLevel::Error
            }
            fn secure_read(&self, _request: &SecureReadRequest) -> SecureReadOutcome {
                SecureReadOutcome::NotFound
            }
            fn save_saved_credential(
                &self,
                update: &SavedCredentialUpdate,
            ) -> SavedCredentialSaveOutcome {
                *self.0.lock().unwrap() = Some(update.clone());
                SavedCredentialSaveOutcome::Saved
            }
        }
        let host = Arc::new(Capture(std::sync::Mutex::new(None)));
        let store = CodexAuthStore::new(
            PathBuf::from("/tmp/none"),
            Arc::new(|_| None),
            None,
            vec![],
            vec![],
        )
        .with_saved_credential(Some("old-session".into()), Some("old-refresh".into()))
        .with_saved_session_key(true)
        .with_isolated_account(true);
        let original = store.load_auth_candidates().unwrap().remove(0);
        let mut next = original.clone();
        next.auth.tokens.as_mut().unwrap().access_token = Some("new-session".into());
        next.auth.tokens.as_mut().unwrap().refresh_token = Some("new-refresh".into());
        let mut ctx = crate::context::RefreshContext::new(crate::context::Scope::PanelMeters);
        ctx.config = Some(serde_json::json!({
            "providerID": "codex:work",
            "baseProviderID": "codex"
        }));
        crate::host::with_test_host(host.clone(), || {
            store.save(&ctx, &next, &original).unwrap();
        });
        let update = host.0.lock().unwrap().clone().unwrap();
        assert_eq!(update.expected.session_key.as_deref(), Some("old-session"));
        assert_eq!(update.expected.access_token, None);
        assert_eq!(update.update.session_key.as_deref(), Some("new-session"));
        assert_eq!(update.update.access_token, None);
        assert_eq!(update.update.refresh_token.as_deref(), Some("new-refresh"));
    }

    enum ScopedReadBehavior {
        Missing,
        Permission,
        Value(&'static str),
    }

    struct ScopedKeychainHost {
        exact_account: String,
        behavior: std::sync::Mutex<ScopedReadBehavior>,
        requests: std::sync::Mutex<Vec<SecureAccount>>,
        logs: std::sync::Mutex<Vec<String>>,
    }

    impl crate::host::Host for ScopedKeychainHost {
        fn log(&self, _level: crate::host::LogLevel, _tag: &str, message: &str) {
            self.logs.lock().unwrap().push(message.to_string());
        }

        fn log_level(&self) -> crate::host::LogLevel {
            crate::host::LogLevel::Debug
        }

        fn secure_read(&self, request: &SecureReadRequest) -> SecureReadOutcome {
            self.requests.lock().unwrap().push(request.account.clone());
            let SecureAccount::Named(account) = &request.account else {
                return SecureReadOutcome::Failed {
                    message: "service-only lookup forbidden".into(),
                };
            };
            if account != &self.exact_account {
                return SecureReadOutcome::NotFound;
            }
            match &*self.behavior.lock().unwrap() {
                ScopedReadBehavior::Missing => SecureReadOutcome::NotFound,
                ScopedReadBehavior::Permission => SecureReadOutcome::InteractionRequired,
                ScopedReadBehavior::Value(value) => SecureReadOutcome::Found {
                    value: (*value).to_string(),
                },
            }
        }

        fn env_var(&self, name: &str) -> Option<String> {
            (name == "CODEX_HOME").then(|| "/tmp/unrelated-codex-home".to_string())
        }
    }

    fn scoped_store(home: &Path) -> CodexAuthStore {
        CodexAuthStore::new(
            PathBuf::from("/tmp/no-default-home"),
            Arc::new(crate::host::env_var),
            Some("acct-keychain".into()),
            vec![],
            vec![],
        )
        .with_keychain_auth_homes(&[home.to_string_lossy().into_owned()])
    }

    #[test]
    fn windows_profile_home_uses_the_same_config_and_dotfolders() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("Users/dana");
        let store = CodexAuthStore::new(
            home.clone(),
            Arc::new(|_| None),
            None,
            Vec::new(),
            Vec::new(),
        );
        assert_eq!(
            store.auth_paths(),
            vec![
                home.join(".config/codex/auth.json"),
                home.join(".codex/auth.json"),
            ]
        );
    }

    #[test]
    fn scoped_keychain_uses_only_the_exact_registered_home_account() {
        let root =
            std::env::temp_dir().join(format!("quotabar-scoped-keychain-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let home = std::fs::canonicalize(&root).unwrap();
        let exact = keychain_account_for_codex_home(&home);
        let host = Arc::new(ScopedKeychainHost {
            exact_account: exact.clone(),
            behavior: std::sync::Mutex::new(ScopedReadBehavior::Value(
                r#"{"tokens":{"access_token":"token","account_id":"ACCT-KEYCHAIN"}}"#,
            )),
            requests: std::sync::Mutex::new(vec![]),
            logs: std::sync::Mutex::new(vec![]),
        });
        let store = scoped_store(&home);
        crate::host::with_test_host(host.clone(), || {
            let state = store
                .load_allowed_keychain_auth(None, false)
                .unwrap()
                .expect("scoped keychain credential");
            assert_eq!(state.source, CodexAuthSource::Keychain(exact.clone()));
        });
        assert_eq!(
            host.requests.lock().unwrap().as_slice(),
            &[SecureAccount::Named(exact)]
        );
        assert!(
            host.logs
                .lock()
                .unwrap()
                .iter()
                .all(|line| !line.contains("token")),
            "synthetic credential material must not enter host logs"
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn scoped_keychain_missing_permission_invalid_and_mismatch_are_typed() {
        let root = std::env::temp_dir().join(format!(
            "quotabar-scoped-keychain-errors-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&root).unwrap();
        let home = std::fs::canonicalize(&root).unwrap();
        let exact = keychain_account_for_codex_home(&home);
        let host = Arc::new(ScopedKeychainHost {
            exact_account: exact.clone(),
            behavior: std::sync::Mutex::new(ScopedReadBehavior::Missing),
            requests: std::sync::Mutex::new(vec![]),
            logs: std::sync::Mutex::new(vec![]),
        });
        let store = scoped_store(&home);
        crate::host::with_test_host(host.clone(), || {
            assert_eq!(store.load_allowed_keychain_auth(None, false).unwrap(), None);
            *host.behavior.lock().unwrap() = ScopedReadBehavior::Permission;
            assert_eq!(
                store.load_allowed_keychain_auth(None, false),
                Err(CodexAuthError::CredentialPermissionRequired)
            );
            *host.behavior.lock().unwrap() = ScopedReadBehavior::Value("not-json");
            assert_eq!(
                store.load_allowed_keychain_auth(None, false),
                Err(CodexAuthError::InvalidAuthPayload)
            );
            *host.behavior.lock().unwrap() = ScopedReadBehavior::Value(
                r#"{"tokens":{"access_token":"token","account_id":"OTHER-ACCOUNT"}}"#,
            );
            assert_eq!(
                store.load_allowed_keychain_auth(None, false),
                Err(CodexAuthError::AccountMismatch)
            );
        });
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn keychain_account_is_the_first_sixteen_sha256_hex_chars() {
        let path = PathBuf::from("/tmp/quotabar-codex-home");
        let digest = Sha256::digest(path.to_string_lossy().as_bytes());
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            keychain_account_for_codex_home(&path),
            format!("cli|{}", &hex[..16])
        );
    }

    #[test]
    fn refresh_window_uses_jwt_exp_when_readable() {
        let exp = now_seconds() + 60.0;
        let token = format!(
            "x.{}.y",
            base64::engine::general_purpose::URL_SAFE_NO_PAD
                .encode(serde_json::to_vec(&json!({"exp": exp})).unwrap())
        );
        let auth = CodexAuth {
            tokens: Some(CodexTokens {
                access_token: Some(token),
                ..Default::default()
            }),
            ..Default::default()
        };
        assert!(store(None).needs_refresh(&auth));
        assert!(!store(None).needs_refresh(&CodexAuth::default()));
    }
}

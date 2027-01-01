//! Copilot credential loading: editor JSON files, `gh` hosts.yml, and GitHub CLI Keychain.

use crate::context::RefreshContext;
use crate::host::{
    self, auth_tag, diagnostic_gate, SecureAccount, SecureReadOutcome, SecureReadRequest,
};
use crate::parse;
use crate::paths;
use crate::qlog;
use serde_json::Value;
use std::path::{Path, PathBuf};

pub const ID: &str = "copilot";
pub const GH_KEYCHAIN_SERVICE: &str = "gh:github.com";
/// QuotaBar's Windows plugin token cache, then its pre-rebrand cache.
pub const QUOTABAR_KEYCHAIN_SERVICES: [&str; 2] = ["QuotaBar-copilot", "OpenUsage-copilot"];

pub const NOT_LOGGED_IN_MSG: &str =
    "Sign in to GitHub Copilot in your editor, or run gh auth login, and try again.";
pub const CREDENTIAL_PERMISSION_MSG: &str = "macOS needs permission to read your Copilot Keychain item. Refresh to be asked once, then choose Always Allow.";
pub const CREDENTIALS_UNREADABLE_MSG: &str = "QuotaBar couldn't read a Copilot credential source. Check file access for your editor or GitHub CLI config, or unlock your login Keychain, then refresh again.";
pub const INVALID_CREDENTIALS_MSG: &str = "QuotaBar found malformed Copilot editor credentials. Repair or remove the invalid apps.json or hosts.json file, then sign in again with your editor or GitHub CLI.";
pub const TOKEN_INVALID_MSG: &str =
    "GitHub token invalid or expired. Re-authenticate (gh auth login) and try again.";
pub const RATE_LIMITED_MSG: &str =
    "GitHub rate-limited the Copilot usage request. Try again later.";
pub const ACCESS_DENIED_MSG: &str =
    "GitHub denied access to Copilot usage. Check your Copilot license and organization policy.";
pub const SAVED_TOKEN_MISSING_MSG: &str = "Add a GitHub token for this Copilot account.";
pub const SAVED_TOKEN_INVALID_MSG: &str =
    "Token invalid. Update this Copilot account's saved token.";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CopilotAuthError {
    NotLoggedIn,
    CredentialPermissionRequired,
    CredentialsUnreadable,
    InvalidCredentials,
    Cancelled,
}

impl CopilotAuthError {
    pub fn message(self) -> &'static str {
        match self {
            CopilotAuthError::NotLoggedIn => NOT_LOGGED_IN_MSG,
            CopilotAuthError::CredentialPermissionRequired => CREDENTIAL_PERMISSION_MSG,
            CopilotAuthError::CredentialsUnreadable => CREDENTIALS_UNREADABLE_MSG,
            CopilotAuthError::InvalidCredentials => INVALID_CREDENTIALS_MSG,
            CopilotAuthError::Cancelled => "Refresh cancelled.",
        }
    }

    pub fn category(self) -> crate::model::ErrorCategory {
        use crate::model::ErrorCategory;
        match self {
            CopilotAuthError::NotLoggedIn => ErrorCategory::NotLoggedIn,
            CopilotAuthError::CredentialPermissionRequired
            | CopilotAuthError::CredentialsUnreadable => ErrorCategory::CredentialAccess,
            CopilotAuthError::InvalidCredentials => ErrorCategory::AuthInvalid,
            CopilotAuthError::Cancelled => ErrorCategory::Cancelled,
        }
    }
}

#[derive(Clone, Debug)]
pub struct CopilotAuthStore {
    pub editor_paths: Vec<PathBuf>,
    pub gh_hosts_paths: Vec<PathBuf>,
    pub require_gh_account: bool,
    /// Match the Windows plugin's discovery: retry rejected tokens and read its legacy caches.
    pub windows_discovery: bool,
    /// Windows plugin state-file fallback (`plugins_data/copilot/auth.json`).
    pub state_path: Option<PathBuf>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CopilotTokenSource {
    Editor,
    GhConfig,
    QuotaBarKeychain,
    GhCliKeychain,
    StateFile,
}

impl CopilotTokenSource {
    pub fn label(self) -> &'static str {
        match self {
            CopilotTokenSource::Editor => "editor",
            CopilotTokenSource::GhConfig => "gh-config",
            CopilotTokenSource::QuotaBarKeychain => "keychain",
            CopilotTokenSource::GhCliKeychain => "gh-cli",
            CopilotTokenSource::StateFile => "state",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CopilotCandidate {
    pub token: String,
    pub source: CopilotTokenSource,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CopilotDiscovery {
    pub candidates: Vec<CopilotCandidate>,
    pub error: Option<CopilotAuthError>,
}

impl CopilotAuthStore {
    pub fn live() -> Self {
        let mut store = super::paths::auth_paths_for(
            &paths::home(),
            cfg!(windows),
            &paths::local_app_data(),
            &host::env_var("APPDATA")
                .filter(|value| !value.trim().is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(paths::roaming_app_data),
            host::env_var("GH_CONFIG_DIR").as_deref(),
        );
        if cfg!(windows) {
            store.state_path = Some(
                paths::app_data()
                    .join("plugins_data")
                    .join("copilot")
                    .join("auth.json"),
            );
        }
        store
    }

    pub fn load_token(
        &self,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CopilotAuthError> {
        let mut saw_unreadable = false;
        let mut saw_invalid = false;

        for path in &self.editor_paths {
            match load_editor_token(path) {
                Ok(Some(tok)) => return Ok(Some(tok)),
                Ok(None) => {}
                Err(CopilotAuthError::CredentialsUnreadable) => saw_unreadable = true,
                Err(CopilotAuthError::InvalidCredentials) => saw_invalid = true,
                Err(other) => return Err(other),
            }
        }

        match self.load_gh_token(ctx) {
            Ok(Some(tok)) => return Ok(Some(tok)),
            Ok(None) => {}
            Err(CopilotAuthError::CredentialsUnreadable) => saw_unreadable = true,
            Err(other) => return Err(other),
        }

        if saw_invalid {
            return Err(CopilotAuthError::InvalidCredentials);
        }
        if saw_unreadable {
            return Err(CopilotAuthError::CredentialsUnreadable);
        }
        Ok(None)
    }

    /// Collect Windows-plugin-compatible token candidates without sending a request.
    ///
    /// Order matches the legacy plugin: all editor tokens, GitHub CLI config, QuotaBar's
    /// keychain cache (then the legacy cache), GitHub CLI keychain, and the plugin state file.
    /// Secret values stay out of logs and errors; only their source label is exposed.
    pub fn discover_windows(&self, ctx: Option<&RefreshContext>) -> CopilotDiscovery {
        let mut candidates = Vec::new();
        let mut saw_invalid = false;
        let mut saw_unreadable = false;
        let mut permission_required = false;
        let mut cancelled = false;

        for path in &self.editor_paths {
            match collect_editor_tokens(path) {
                Ok((tokens, invalid)) => {
                    if invalid {
                        saw_invalid = true;
                    }
                    for token in tokens {
                        candidates.push(CopilotCandidate {
                            token,
                            source: CopilotTokenSource::Editor,
                        });
                    }
                }
                Err(CopilotAuthError::CredentialsUnreadable) => saw_unreadable = true,
                Err(CopilotAuthError::Cancelled) => cancelled = true,
                Err(_) => {}
            }
        }

        let mut gh_user: Option<String> = None;
        let mut gh_readable = true;
        if let Some(path) = self.gh_hosts_paths.iter().find(|path| path.exists()) {
            match read_optional_file(path) {
                FileState::Present(text) => {
                    if let Some(tok) = yaml_value(&text, "oauth_token", "github.com") {
                        let tok = decode_gh_token(&tok);
                        if !tok.is_empty() {
                            candidates.push(CopilotCandidate {
                                token: tok,
                                source: CopilotTokenSource::GhConfig,
                            });
                        }
                    }
                    gh_user = yaml_value(&text, "user", "github.com");
                }
                FileState::Unreadable => {
                    saw_unreadable = true;
                    gh_readable = false;
                }
                FileState::Missing => {}
            }
        }

        let mut cached_raw: Option<String> = None;
        for service in QUOTABAR_KEYCHAIN_SERVICES {
            match read_secure(service, SecureAccount::Any, ctx) {
                SecureReadOutcome::Found { value } if !value.trim().is_empty() => {
                    cached_raw = Some(value);
                    break;
                }
                SecureReadOutcome::Found { .. } | SecureReadOutcome::NotFound => {}
                SecureReadOutcome::InteractionRequired | SecureReadOutcome::Denied => {
                    permission_required = true;
                }
                SecureReadOutcome::Cancelled => {
                    cancelled = true;
                    break;
                }
                SecureReadOutcome::Deferred | SecureReadOutcome::Failed { .. } => {
                    saw_unreadable = true;
                }
            }
        }
        if let Some(raw) = cached_raw {
            if let Some(token) = token_from_json_object(&raw) {
                candidates.push(CopilotCandidate {
                    token,
                    source: CopilotTokenSource::QuotaBarKeychain,
                });
            }
        }

        if gh_readable && !(self.require_gh_account && gh_user.is_none()) {
            let account = match gh_user {
                Some(user) => SecureAccount::Named(user),
                None => SecureAccount::Any,
            };
            match read_secure(GH_KEYCHAIN_SERVICE, account, ctx) {
                SecureReadOutcome::Found { value } => {
                    let token = decode_gh_token(&value);
                    if !token.is_empty() {
                        candidates.push(CopilotCandidate {
                            token,
                            source: CopilotTokenSource::GhCliKeychain,
                        });
                    }
                }
                SecureReadOutcome::NotFound => {}
                SecureReadOutcome::InteractionRequired | SecureReadOutcome::Denied => {
                    permission_required = true;
                }
                SecureReadOutcome::Cancelled => cancelled = true,
                SecureReadOutcome::Deferred | SecureReadOutcome::Failed { .. } => {
                    saw_unreadable = true;
                }
            }
        }

        if let Some(path) = &self.state_path {
            match read_optional_file(path) {
                FileState::Present(text) => {
                    if let Some(token) = token_from_json_object(&text) {
                        candidates.push(CopilotCandidate {
                            token,
                            source: CopilotTokenSource::StateFile,
                        });
                    }
                }
                FileState::Unreadable => saw_unreadable = true,
                FileState::Missing => {}
            }
        }

        let error = if cancelled {
            Some(CopilotAuthError::Cancelled)
        } else if candidates.is_empty() {
            if permission_required {
                Some(CopilotAuthError::CredentialPermissionRequired)
            } else if saw_invalid {
                Some(CopilotAuthError::InvalidCredentials)
            } else if saw_unreadable {
                Some(CopilotAuthError::CredentialsUnreadable)
            } else {
                Some(CopilotAuthError::NotLoggedIn)
            }
        } else {
            None
        };
        CopilotDiscovery { candidates, error }
    }

    fn load_gh_token(
        &self,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CopilotAuthError> {
        // One selected CLI profile owns the account used for the secure-store read. Do not fall
        // through an unreadable or token-less file to another profile.
        let yaml = match self
            .gh_hosts_paths
            .iter()
            .find(|path| path.exists())
            .map(|path| read_optional_file(path))
            .unwrap_or(FileState::Missing)
        {
            FileState::Missing => None,
            FileState::Unreadable => {
                // Without a readable username, a service-only Keychain lookup could select a different account.
                return Err(CopilotAuthError::CredentialsUnreadable);
            }
            FileState::Present(text) => Some(text),
        };
        if let Some(ref text) = yaml {
            if let Some(tok) = yaml_value(text, "oauth_token", "github.com") {
                return Ok(Some(decode_gh_token(&tok)));
            }
        }
        let account = yaml
            .as_deref()
            .and_then(|t| yaml_value(t, "user", "github.com"));
        if self.require_gh_account && account.is_none() {
            return Ok(None);
        }
        let req = match account {
            Some(user) => match ctx {
                Some(ctx) => SecureReadRequest::for_refresh(
                    GH_KEYCHAIN_SERVICE,
                    SecureAccount::Named(user),
                    ID,
                    ctx,
                ),
                None => {
                    SecureReadRequest::silent(GH_KEYCHAIN_SERVICE, SecureAccount::Named(user), ID)
                }
            },
            None => match ctx {
                Some(ctx) => {
                    SecureReadRequest::for_refresh(GH_KEYCHAIN_SERVICE, SecureAccount::Any, ID, ctx)
                }
                None => SecureReadRequest::silent(GH_KEYCHAIN_SERVICE, SecureAccount::Any, ID),
            },
        };
        match host::secure_read(&req) {
            SecureReadOutcome::Found { value: raw } => {
                let decoded = decode_gh_token(&raw);
                if decoded.is_empty() {
                    Ok(None)
                } else {
                    Ok(Some(decoded))
                }
            }
            SecureReadOutcome::NotFound => Ok(None),
            SecureReadOutcome::InteractionRequired | SecureReadOutcome::Denied => {
                Err(CopilotAuthError::CredentialPermissionRequired)
            }
            SecureReadOutcome::Cancelled => Err(CopilotAuthError::Cancelled),
            SecureReadOutcome::Deferred | SecureReadOutcome::Failed { .. } => {
                Err(CopilotAuthError::CredentialsUnreadable)
            }
        }
    }
}

enum FileState {
    Missing,
    Unreadable,
    Present(String),
}

fn read_optional_file(path: &Path) -> FileState {
    if !path.exists() {
        return FileState::Missing;
    }
    match std::fs::read_to_string(path) {
        Ok(text) => {
            diagnostic_gate::clear(&format!("auth.copilot.read.{}", file_fingerprint(path)));
            FileState::Present(text)
        }
        Err(_) => {
            diagnostic_gate::log_once(
                &format!("auth.copilot.read.{}", file_fingerprint(path)),
                || {
                    qlog!(Error, auth_tag(ID), "copilot credential file read failed");
                },
            );
            FileState::Unreadable
        }
    }
}

fn read_secure(
    service: &str,
    account: SecureAccount,
    ctx: Option<&RefreshContext>,
) -> SecureReadOutcome {
    let req = match ctx {
        Some(ctx) => SecureReadRequest::for_refresh(service, account, ID, ctx),
        None => SecureReadRequest::silent(service, account, ID),
    };
    host::secure_read(&req)
}

fn token_from_json_object(text: &str) -> Option<String> {
    let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(text) else {
        return None;
    };
    parse::trimmed_string(obj.get("token"))
}

/// Tolerant editor scan for Windows retry discovery: valid tokens from a file remain usable
/// when another entry is malformed, matching the legacy plugin's per-entry skip.
fn collect_editor_tokens(path: &Path) -> Result<(Vec<String>, bool), CopilotAuthError> {
    let text = match read_optional_file(path) {
        FileState::Missing => return Ok((Vec::new(), false)),
        FileState::Unreadable => return Err(CopilotAuthError::CredentialsUnreadable),
        FileState::Present(t) => t,
    };
    let Ok(Value::Object(root)) = serde_json::from_str::<Value>(&text) else {
        return Ok((Vec::new(), true));
    };
    let mut tokens = Vec::new();
    let mut invalid = false;
    for (host, entry) in root {
        if !(host == "github.com" || host.starts_with("github.com:")) {
            continue;
        }
        let Some(obj) = entry.as_object() else {
            invalid = true;
            continue;
        };
        match obj.get("oauth_token") {
            None | Some(Value::Null) => {}
            Some(Value::String(s)) => {
                let trimmed = s.trim();
                if !trimmed.is_empty() {
                    tokens.push(trimmed.to_string());
                }
            }
            Some(_) => invalid = true,
        }
    }
    Ok((tokens, invalid))
}

fn load_editor_token(path: &Path) -> Result<Option<String>, CopilotAuthError> {
    let text = match read_optional_file(path) {
        FileState::Missing => return Ok(None),
        FileState::Unreadable => return Err(CopilotAuthError::CredentialsUnreadable),
        FileState::Present(t) => t,
    };
    let Ok(Value::Object(root)) = serde_json::from_str::<Value>(&text) else {
        return Err(CopilotAuthError::InvalidCredentials);
    };
    for (host, entry) in root {
        if !(host == "github.com" || host.starts_with("github.com:")) {
            continue;
        }
        let Some(obj) = entry.as_object() else {
            return Err(CopilotAuthError::InvalidCredentials);
        };
        match obj.get("oauth_token") {
            None | Some(Value::Null) => continue,
            Some(Value::String(s)) => {
                let trimmed = s.trim();
                if !trimmed.is_empty() {
                    return Ok(Some(trimmed.to_string()));
                }
            }
            Some(_) => return Err(CopilotAuthError::InvalidCredentials),
        }
    }
    Ok(None)
}

pub fn decode_gh_token(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(encoded) = trimmed.strip_prefix("go-keyring-base64:") {
        if let Some(bytes) = parse::decode_base64(encoded) {
            if let Ok(text) = String::from_utf8(bytes) {
                return text.trim().to_string();
            }
        }
    }
    trimmed.to_string()
}

pub fn yaml_value(text: &str, key: &str, host: &str) -> Option<String> {
    let prefix = format!("{key}:");
    let host_header = format!("{host}:");
    let mut in_host = false;
    for line in text.lines() {
        let Some(first) = line.chars().next() else {
            continue;
        };
        if !first.is_whitespace() {
            in_host = line.trim().starts_with(&host_header);
            continue;
        }
        if !in_host {
            continue;
        }
        let trimmed = line.trim();
        let Some(rest) = trimmed.strip_prefix(&prefix) else {
            continue;
        };
        let value = rest.trim().trim_matches(|c| c == '"' || c == '\'');
        if !value.is_empty() {
            return Some(value.to_string());
        }
    }
    None
}

fn file_fingerprint(path: &Path) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(path.to_string_lossy().as_bytes())
        .iter()
        .take(8)
        .map(|b| format!("{b:02x}"))
        .collect()
}

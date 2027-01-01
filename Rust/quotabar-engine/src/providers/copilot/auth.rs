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

pub const NOT_LOGGED_IN_MSG: &str =
    "Sign in to GitHub Copilot in your editor, or run gh auth login, and try again.";
pub const MISSING_ACCOUNT_TOKEN_MSG: &str = "Add a GitHub token for this Copilot account.";
pub const CREDENTIAL_PERMISSION_MSG: &str =
    "macOS needs permission to read your Copilot Keychain item. Refresh to be asked once, then choose Always Allow.";
pub const CREDENTIALS_UNREADABLE_MSG: &str =
    "QuotaBar couldn't read a Copilot credential source. Check file access for your editor or GitHub CLI config, or unlock your login Keychain, then refresh again.";
pub const INVALID_CREDENTIALS_MSG: &str =
    "QuotaBar found malformed Copilot editor credentials. Repair or remove the invalid apps.json or hosts.json file, then sign in again with your editor or GitHub CLI.";
pub const TOKEN_INVALID_MSG: &str =
    "GitHub token invalid or expired. Re-authenticate (gh auth login) and try again.";
pub const RATE_LIMITED_MSG: &str =
    "GitHub rate-limited the Copilot usage request. Try again later.";
pub const ACCESS_DENIED_MSG: &str =
    "GitHub denied access to Copilot usage. Check your Copilot license and organization policy.";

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
    pub editor_apps_path: PathBuf,
    pub editor_hosts_path: PathBuf,
    pub gh_hosts_path: PathBuf,
}

fn expand_for(home: &Path, raw: &str) -> PathBuf {
    let raw = raw.trim();
    if raw == "~" {
        return home.to_path_buf();
    }
    match raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
        Some(rest) => home.join(rest),
        None => PathBuf::from(raw),
    }
}

fn env_text(env: &dyn Fn(&str) -> Option<String>, name: &str) -> Option<String> {
    env(name)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// Editor and GitHub CLI credential paths on one platform. Windows checks `%LOCALAPPDATA%`'s
/// `github-copilot` folder first, then `~/.config/github-copilot`; GitHub CLI prefers
/// `GH_CONFIG_DIR`, then Roaming AppData `GitHub CLI`, then `~/.config/gh`.
pub fn live_paths_for(
    platform: paths::Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
    known_local: Option<&Path>,
) -> (PathBuf, PathBuf, PathBuf) {
    let (apps, hosts) = if platform == paths::Platform::Windows {
        let local_root =
            paths::local_app_data_for(platform, home, env, known_local).join("github-copilot");
        let fallback_root = home.join(".config/github-copilot");
        let root =
            if local_root.join("apps.json").exists() || local_root.join("hosts.json").exists() {
                local_root
            } else {
                fallback_root
            };
        (root.join("apps.json"), root.join("hosts.json"))
    } else {
        (
            home.join(".config/github-copilot/apps.json"),
            home.join(".config/github-copilot/hosts.json"),
        )
    };
    let gh_hosts = if let Some(override_dir) = env_text(env, "GH_CONFIG_DIR") {
        expand_for(home, &override_dir).join("hosts.yml")
    } else if platform == paths::Platform::Windows {
        let roaming = paths::roaming_app_data_for(platform, home, env, known_roaming);
        let candidates = [
            roaming.join("GitHub CLI/hosts.yml"),
            home.join("AppData/Roaming/GitHub CLI/hosts.yml"),
            home.join(".config/gh/hosts.yml"),
        ];
        paths::first_existing_path(&candidates).unwrap_or_else(|| candidates[2].clone())
    } else {
        home.join(".config/gh/hosts.yml")
    };
    (apps, hosts, gh_hosts)
}

impl CopilotAuthStore {
    pub fn live() -> Self {
        let home = paths::home();
        let (editor_apps_path, editor_hosts_path, gh_hosts_path) = live_paths_for(
            paths::Platform::current(),
            &home,
            &host::env_var,
            paths::known_roaming_app_data().as_deref(),
            paths::known_local_app_data().as_deref(),
        );
        CopilotAuthStore {
            editor_apps_path,
            editor_hosts_path,
            gh_hosts_path,
        }
    }

    pub fn load_token(
        &self,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CopilotAuthError> {
        self.load_token_with_config(ctx, None)
    }

    /// Resolve a token for a host-configured account. A saved token wins over every local
    /// source; an extra or saved account never falls back to this computer's editor or gh login.
    pub fn load_token_with_config(
        &self,
        ctx: Option<&RefreshContext>,
        config: Option<&Value>,
    ) -> Result<Option<String>, CopilotAuthError> {
        let config = config.or_else(|| ctx.and_then(|ctx| ctx.config.as_ref()));
        if let Some(token) = crate::providers::api_key::configured_key(config) {
            return Ok(Some(token));
        }
        if crate::providers::api_key::is_scoped_account(config) {
            return Ok(None);
        }
        let mut saw_unreadable = false;
        let mut saw_invalid = false;

        match load_editor_token(&self.editor_apps_path) {
            Ok(Some(tok)) => return Ok(Some(tok)),
            Ok(None) => {}
            Err(CopilotAuthError::CredentialsUnreadable) => saw_unreadable = true,
            Err(CopilotAuthError::InvalidCredentials) => saw_invalid = true,
            Err(other) => return Err(other),
        }

        match load_editor_token(&self.editor_hosts_path) {
            Ok(Some(tok)) => return Ok(Some(tok)),
            Ok(None) => {}
            Err(CopilotAuthError::CredentialsUnreadable) => saw_unreadable = true,
            Err(CopilotAuthError::InvalidCredentials) => saw_invalid = true,
            Err(other) => return Err(other),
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

    fn load_gh_token(
        &self,
        ctx: Option<&RefreshContext>,
    ) -> Result<Option<String>, CopilotAuthError> {
        let yaml = match read_optional_file(&self.gh_hosts_path) {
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

#[cfg(test)]
mod path_tests {
    use super::*;

    #[test]
    fn windows_paths_match_the_editor_and_gh_cli_roots() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("roaming");
        let local = temp.path().join("local");
        let env = |_: &str| None;
        let (apps, hosts, gh) = live_paths_for(
            paths::Platform::Windows,
            &home,
            &env,
            Some(&roaming),
            Some(&local),
        );
        assert_eq!(gh, home.join(".config/gh/hosts.yml"));
        assert!(apps.ends_with("github-copilot/apps.json"));
        assert!(hosts.ends_with("github-copilot/hosts.json"));
        let roaming_gh = roaming.join("GitHub CLI/hosts.yml");
        std::fs::create_dir_all(roaming_gh.parent().unwrap()).unwrap();
        std::fs::write(&roaming_gh, "").unwrap();
        let (_, _, gh) = live_paths_for(
            paths::Platform::Windows,
            &home,
            &env,
            Some(&roaming),
            Some(&local),
        );
        assert_eq!(gh, roaming_gh);

        let local_root = local.join("github-copilot");
        std::fs::create_dir_all(&local_root).unwrap();
        std::fs::write(local_root.join("apps.json"), "{}").unwrap();
        let (apps, hosts, _) = live_paths_for(
            paths::Platform::Windows,
            &home,
            &env,
            Some(&roaming),
            Some(&local),
        );
        assert_eq!(apps, local_root.join("apps.json"));
        assert_eq!(hosts, local_root.join("hosts.json"));

        let custom = temp.path().join("gh-config");
        let gh_env =
            |name: &str| (name == "GH_CONFIG_DIR").then(|| custom.to_string_lossy().into_owned());
        let (_, _, gh) = live_paths_for(
            paths::Platform::Windows,
            &home,
            &gh_env,
            Some(&roaming),
            Some(&local),
        );
        assert_eq!(gh, custom.join("hosts.yml"));
    }

    #[test]
    fn macos_paths_keep_the_existing_config_locations() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let (apps, hosts, gh) =
            live_paths_for(paths::Platform::MacOs, &home, &|_| None, None, None);
        assert_eq!(apps, home.join(".config/github-copilot/apps.json"));
        assert_eq!(hosts, home.join(".config/github-copilot/hosts.json"));
        assert_eq!(gh, home.join(".config/gh/hosts.yml"));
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

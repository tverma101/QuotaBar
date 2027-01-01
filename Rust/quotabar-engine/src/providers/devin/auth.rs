//! Devin authentication sources: CLI `credentials.toml` and IDE `state.vscdb`.

use crate::host::{auth_tag, diagnostic_gate};
use crate::parse;
use crate::paths;
use crate::qlog;
use crate::sqlite::{self, SourceSignature};
use serde_json::Value;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub const ID: &str = "devin";
pub const DEFAULT_API_SERVER_URL: &str = "https://server.codeium.com";

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct DevinAuth {
    pub api_key: String,
    pub api_server_url: Option<String>,
}

impl DevinAuth {
    pub fn effective_api_server_url(&self) -> &str {
        self.api_server_url
            .as_deref()
            .unwrap_or(DEFAULT_API_SERVER_URL)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CredentialsUnreadable;

/// Saved account fields from the Windows refresh config. A saved or extra Devin account uses
/// only its own token and never reads or falls back to the machine's Devin login.
#[derive(Clone, Debug, Default)]
pub struct SavedDevinCredential {
    provider_id: Option<String>,
    base_provider_id: Option<String>,
    credential_source: Option<String>,
    access_token: Option<String>,
    session_key: Option<String>,
    effective_access_token: Option<String>,
    api_key: Option<String>,
}

impl SavedDevinCredential {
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
        SavedDevinCredential {
            provider_id: string("providerID").or_else(|| string("providerId")),
            base_provider_id: string("baseProviderID").or_else(|| string("baseProviderId")),
            credential_source: string("credentialSource"),
            access_token: string("accessToken"),
            session_key: string("sessionKey"),
            effective_access_token: string("effectiveAccessToken"),
            api_key: string("apiKey"),
        }
    }

    pub fn is_extra(&self) -> bool {
        matches!(
            (&self.base_provider_id, &self.provider_id),
            (Some(base), Some(id)) if !base.is_empty() && !id.is_empty() && base != id
        )
    }

    fn is_saved(&self) -> bool {
        self.credential_source.as_deref() == Some("saved")
    }

    pub fn requires_saved_credential(&self) -> bool {
        self.is_saved() || self.is_extra()
    }

    pub fn api_key(&self) -> Option<String> {
        self.access_token
            .clone()
            .or_else(|| self.session_key.clone())
            .or_else(|| self.effective_access_token.clone())
            .or_else(|| self.api_key.clone())
    }

    pub fn has_credential(&self) -> bool {
        self.api_key().is_some()
    }
}

pub struct DevinAuthStore {
    fixed: Option<(Vec<PathBuf>, Vec<PathBuf>)>,
    pub(super) app_auth_cache: Mutex<HashMap<PathBuf, (SourceSignature, Option<DevinAuth>)>>,
}

impl DevinAuthStore {
    pub fn new(credentials_paths: Vec<PathBuf>, state_db_paths: Vec<PathBuf>) -> Self {
        DevinAuthStore {
            fixed: Some((credentials_paths, state_db_paths)),
            app_auth_cache: Mutex::new(HashMap::new()),
        }
    }

    pub fn live() -> Self {
        DevinAuthStore {
            fixed: None,
            app_auth_cache: Mutex::new(HashMap::new()),
        }
    }

    pub fn unload_caches(&self) {
        self.app_auth_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }

    pub fn credentials_paths(&self) -> Vec<PathBuf> {
        match &self.fixed {
            Some((credentials, _)) => credentials.clone(),
            None => live_locations().0,
        }
    }

    pub fn state_db_paths(&self) -> Vec<PathBuf> {
        match &self.fixed {
            Some((_, state)) => state.clone(),
            None => live_locations().1,
        }
    }

    pub fn load_credentials_file(&self) -> Result<Option<DevinAuth>, CredentialsUnreadable> {
        let Some(path) = self.credentials_paths().into_iter().find(|p| p.exists()) else {
            diagnostic_gate::clear("auth.devin.credentials-file-read");
            return Ok(None);
        };
        let text = match std::fs::read_to_string(&path) {
            Ok(text) => text,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => {
                diagnostic_gate::log_once("auth.devin.credentials-file-read", || {
                    qlog!(Error, auth_tag(ID), "CLI credentials file read failed");
                });
                return Err(CredentialsUnreadable);
            }
        };
        diagnostic_gate::clear("auth.devin.credentials-file-read");
        let Some(api_key) = read_toml_string(&text, "windsurf_api_key") else {
            return Ok(None);
        };
        Ok(Some(DevinAuth {
            api_key,
            api_server_url: clean_api_server_url(
                read_toml_string(&text, "api_server_url").as_deref(),
            ),
        }))
    }

    pub fn load_app_auth(&self, path: &Path) -> Result<Option<DevinAuth>, CredentialsUnreadable> {
        let signature = sqlite::source_signature(path);
        if let Some((cached_signature, auth)) = self
            .app_auth_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(path)
        {
            if *cached_signature == signature {
                return Ok(auth.clone());
            }
        }
        let auth = read_app_auth(path)?;
        self.app_auth_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(path.to_path_buf(), (signature, auth.clone()));
        Ok(auth)
    }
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

fn xdg_data_home_for(home: &Path, env: &dyn Fn(&str) -> Option<String>) -> PathBuf {
    env("XDG_DATA_HOME")
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .map(|value| expand_for(home, &value))
        .unwrap_or_else(|| home.join(".local/share"))
}

/// Devin credential and IDE state locations on one platform. Windows follows the plugin order:
/// Roaming AppData (redirected known folder included), then `%LOCALAPPDATA%`, then the historical
/// Unix paths. macOS/Linux keep the existing `$XDG_DATA_HOME` locations.
pub fn live_locations_for(
    platform: paths::Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&Path>,
    known_local: Option<&Path>,
) -> (Vec<PathBuf>, Vec<PathBuf>) {
    let xdg = xdg_data_home_for(home, env);
    let mut credentials = Vec::new();
    let state;
    if platform == paths::Platform::Windows {
        // firstExistingAppSupport("devin/credentials.toml")
        credentials.extend(paths::app_support_candidates_for(
            "devin/credentials.toml",
            platform,
            home,
            env,
            known_roaming,
        ));
        let local = paths::local_app_data_for(platform, home, env, known_local);
        credentials.extend([
            local.join("devin/credentials.toml"),
            local.join("cognition/credentials.toml"),
            home.join(".local/share/devin/credentials.toml"),
            home.join("AppData/Local/devin/credentials.toml"),
            home.join(".local/share/cognition/credentials.toml"),
            home.join("AppData/Local/cognition/credentials.toml"),
        ]);
        credentials.dedup();
        let mut state_paths = Vec::new();
        for app in ["Devin", "Devin - Next", "Windsurf"] {
            let relative = format!("{app}/User/globalStorage/state.vscdb");
            state_paths.extend(paths::app_support_candidates_for(
                &relative,
                platform,
                home,
                env,
                known_roaming,
            ));
        }
        state_paths.dedup();
        state = state_paths;
    } else {
        credentials.extend([
            xdg.join("devin/credentials.toml"),
            xdg.join("cognition/credentials.toml"),
        ]);
        let support = paths::platform_app_support_for(platform, home, env, known_roaming);
        state = ["Devin", "Devin - Next", "Windsurf"]
            .iter()
            .map(|app| support.join(app).join("User/globalStorage/state.vscdb"))
            .collect();
    }
    (credentials, state)
}

fn live_locations() -> (Vec<PathBuf>, Vec<PathBuf>) {
    live_locations_for(
        paths::Platform::current(),
        &paths::home(),
        &crate::host::env_var,
        paths::known_roaming_app_data().as_deref(),
        paths::known_local_app_data().as_deref(),
    )
}

#[cfg(test)]
mod path_tests {
    use super::*;

    #[test]
    fn windows_locations_try_roaming_then_local_then_unix() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("roaming");
        let local = temp.path().join("local");
        let env = |_: &str| None;
        let (credentials, state) = live_locations_for(
            paths::Platform::Windows,
            &home,
            &env,
            Some(&roaming),
            Some(&local),
        );
        assert_eq!(credentials[0], roaming.join("devin/credentials.toml"));
        let local_at = credentials
            .iter()
            .position(|path| *path == local.join("devin/credentials.toml"))
            .unwrap();
        let unix_at = credentials
            .iter()
            .position(|path| *path == home.join(".local/share/devin/credentials.toml"))
            .unwrap();
        assert!(local_at < unix_at);
        assert_eq!(
            state[0],
            roaming.join("Devin/User/globalStorage/state.vscdb")
        );
        assert!(
            state.contains(&home.join("AppData/Roaming/Windsurf/User/globalStorage/state.vscdb"))
        );
        assert!(state.contains(&home.join(".config/Devin/User/globalStorage/state.vscdb")));
    }

    #[test]
    fn non_windows_locations_keep_xdg_paths() {
        let home = Path::new("/Users/dana");
        let env = |name: &str| (name == "XDG_DATA_HOME").then(|| "/xdg/data".to_string());
        let (credentials, state) =
            live_locations_for(paths::Platform::MacOs, home, &env, None, None);
        assert_eq!(
            credentials,
            vec![
                PathBuf::from("/xdg/data/devin/credentials.toml"),
                PathBuf::from("/xdg/data/cognition/credentials.toml"),
            ]
        );
        assert_eq!(
            state[0],
            home.join("Library/Application Support/Devin/User/globalStorage/state.vscdb")
        );
    }
}

fn read_app_auth(path: &Path) -> Result<Option<DevinAuth>, CredentialsUnreadable> {
    let sql = "SELECT value FROM ItemTable WHERE key = 'windsurfAuthStatus' LIMIT 1";
    let value = match sqlite::query_value_tolerating_missing_table(path, sql) {
        Ok(value) => value,
        Err(_) => {
            diagnostic_gate::log_once("auth.devin.state-db-read", || {
                qlog!(
                    Error,
                    auth_tag(ID),
                    "app state database credential read failed"
                );
            });
            return Err(CredentialsUnreadable);
        }
    };
    diagnostic_gate::clear("auth.devin.state-db-read");
    let Some(value) = value else {
        diagnostic_gate::clear("auth.devin.state-db-decode");
        return Ok(None);
    };
    let Some(object) = serde_json::from_str::<Value>(&value)
        .ok()
        .filter(Value::is_object)
    else {
        diagnostic_gate::log_once("auth.devin.state-db-decode", || {
            qlog!(
                Error,
                auth_tag(ID),
                "app state database credential data could not be decoded"
            );
        });
        return Err(CredentialsUnreadable);
    };
    diagnostic_gate::clear("auth.devin.state-db-decode");
    Ok(
        parse::trimmed_string(object.get("apiKey")).map(|api_key| DevinAuth {
            api_key,
            api_server_url: None,
        }),
    )
}

pub fn clean_api_server_url(value: Option<&str>) -> Option<String> {
    let trimmed = value?.trim();
    if !trimmed.starts_with("https://") {
        return None;
    }
    let cleaned = trimmed.trim_end_matches('/');
    (!cleaned.is_empty()).then(|| cleaned.to_string())
}

pub fn read_toml_string(text: &str, key: &str) -> Option<String> {
    for line in text.split(['\n', '\r']).filter(|l| !l.is_empty()) {
        let Some((name, value)) = line.split_once('=') else {
            continue;
        };
        if name.trim() != key {
            continue;
        }
        let value = value.trim();
        if value.is_empty() {
            return None;
        }
        if value.starts_with('"') || value.starts_with('\'') {
            return read_quoted(value);
        }
        let value = value.split('#').next().unwrap_or("").trim();
        return (!value.is_empty()).then(|| value.to_string());
    }
    None
}

fn read_quoted(value: &str) -> Option<String> {
    let mut chars = value.chars();
    let quote = chars.next()?;
    let mut output = String::new();
    let mut previous: Option<char> = None;
    for ch in chars {
        if ch == quote && previous != Some('\\') {
            let trimmed = output.trim();
            return (!trimmed.is_empty()).then(|| trimmed.to_string());
        }
        output.push(ch);
        previous = Some(ch);
    }
    None
}

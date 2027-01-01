//! Shared user-supplied API key storage (Swift `UserAPIKeyStore` + `APIKeyStatus`).
//!
//! Used by providers that take a plain API key from config files or environment variables
//! (OpenRouter, Z.ai). Config files take precedence over environment variables so in-app overrides
//! always beat stale shell environment values.

use crate::host::{self, auth_tag};
use crate::qlog;
use serde::Serialize;
use serde_json::{json, Value};
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ApiKeyStatus {
    NotSet,
    FromEnvironment,
    Saved,
    OverrideActive,
    SavedUnreadable,
    EnvironmentFallback,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReadKeyError {
    ConfigUnreadable,
}

#[derive(Clone, Debug)]
pub struct ApiKeySpec {
    pub provider_id: &'static str,
    pub config_paths: Vec<PathBuf>,
    pub env_names: &'static [&'static str],
    pub missing_key_error: &'static str,
    pub save_failed_error: &'static str,
    pub delete_failed_error: &'static str,
}

impl ApiKeySpec {
    /// Effective key (`config > env`) without distinguishing unreadable files (used by `currentAPIKey()`).
    pub fn load_key(&self) -> Option<String> {
        self.key_from_config_file()
            .or_else(|| self.key_from_environment())
    }

    /// Key resolution for refresh: keeps scanning later paths/env when an earlier file is unreadable,
    /// and reports `ConfigUnreadable` only if a present file was unreadable and no fallback key exists.
    pub fn load_key_for_refresh(&self) -> Result<Option<String>, ReadKeyError> {
        let mut saw_unreadable = false;
        for path in &self.config_paths {
            if !path.exists() {
                continue;
            }
            match std::fs::read_to_string(path) {
                Ok(text) => {
                    if let Some(key) = key_from_config_text(&text) {
                        return Ok(Some(key));
                    }
                }
                Err(_) => saw_unreadable = true,
            }
        }
        if let Some(env_key) = self.key_from_environment() {
            return Ok(Some(env_key));
        }
        if saw_unreadable {
            return Err(ReadKeyError::ConfigUnreadable);
        }
        Ok(None)
    }

    pub fn has_key_or_unreadable_config(&self) -> bool {
        !matches!(self.load_key_for_refresh(), Ok(None))
    }

    /// Resolve a key for a provider account. A key supplied in the host config wins over every
    /// local source. A saved or extra account never falls back to this computer's Vault/login.
    pub fn load_key_for_refresh_with_config(
        &self,
        config: Option<&Value>,
    ) -> Result<Option<String>, ReadKeyError> {
        if let Some(key) = configured_key(config) {
            return Ok(Some(key));
        }
        if is_scoped_account(config) {
            return Ok(None);
        }
        self.load_key_for_refresh()
    }

    pub fn key_status(&self) -> ApiKeyStatus {
        let has_config = self.key_from_config_file().is_some();
        let has_env = self.key_from_environment().is_some();
        match (has_config, has_env) {
            (true, true) => ApiKeyStatus::OverrideActive,
            (true, false) => ApiKeyStatus::Saved,
            (false, true) => {
                if self.has_unreadable_config_file() {
                    ApiKeyStatus::EnvironmentFallback
                } else {
                    ApiKeyStatus::FromEnvironment
                }
            }
            (false, false) => {
                if self.has_unreadable_config_file() {
                    ApiKeyStatus::SavedUnreadable
                } else {
                    ApiKeyStatus::NotSet
                }
            }
        }
    }

    /// Persist `key` into `config_paths[0]` as `{"apiKey":"..."}`.
    pub fn save_key(&self, key: &str) -> Result<(), String> {
        let trimmed = key.trim();
        if trimmed.is_empty() {
            return Err(self.missing_key_error.to_string());
        }
        let Some(primary) = self.config_paths.first() else {
            return Err(self.save_failed_error.to_string());
        };
        let encoded = serde_json::to_string(&json!({ "apiKey": trimmed }))
            .map_err(|_| self.save_failed_error.to_string())?;
        super::private_file::write_private_file(primary, encoded.as_bytes()).map_err(|err| {
            qlog!(
                Error,
                auth_tag(self.provider_id),
                "save API key failed: {err}"
            );
            self.save_failed_error.to_string()
        })
    }

    /// Remove any saved key files across all candidate paths; missing files are no-ops.
    pub fn delete_key(&self) -> Result<(), String> {
        for path in &self.config_paths {
            if !path.exists() {
                continue;
            }
            if let Err(err) = std::fs::remove_file(path) {
                if err.kind() != std::io::ErrorKind::NotFound {
                    qlog!(
                        Error,
                        auth_tag(self.provider_id),
                        "delete API key failed: {err}"
                    );
                    return Err(self.delete_failed_error.to_string());
                }
            }
        }
        Ok(())
    }

    fn key_from_environment(&self) -> Option<String> {
        for name in self.env_names {
            if let Some(val) = host::env_var(name) {
                let trimmed = val.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed.to_string());
                }
            }
        }
        None
    }

    fn key_from_config_file(&self) -> Option<String> {
        for path in &self.config_paths {
            if !path.exists() {
                continue;
            }
            let Ok(text) = std::fs::read_to_string(path) else {
                continue;
            };
            if let Some(key) = key_from_config_text(&text) {
                return Some(key);
            }
        }
        None
    }

    fn has_unreadable_config_file(&self) -> bool {
        self.config_paths
            .iter()
            .filter(|p| p.exists())
            .any(|p| std::fs::read_to_string(p).is_err())
    }
}

/// A key supplied by the host for one account (the Windows account bridge stores pasted keys in
/// the account context rather than in a config file). Returns the trimmed value when usable.
pub fn configured_key(config: Option<&Value>) -> Option<String> {
    let map = config?.as_object()?;
    let string = |object: &serde_json::Map<String, Value>, fields: &[&str]| {
        fields.iter().find_map(|field| {
            object
                .get(*field)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(str::to_string)
        })
    };
    if let Some(key) = string(
        map,
        &[
            "apiKey",
            "effectiveAccessToken",
            "accessToken",
            "sessionKey",
        ],
    ) {
        return Some(key);
    }
    map.get("credential")
        .and_then(Value::as_object)
        .and_then(|credential| {
            string(
                credential,
                &["apiKey", "api_key", "key", "accessToken", "sessionKey"],
            )
        })
}

/// Whether the host config describes an account that must not borrow this computer's local login:
/// an extra account (`providerID` differs from `baseProviderID`) or a saved credential row.
pub fn is_scoped_account(config: Option<&Value>) -> bool {
    let Some(map) = config.and_then(Value::as_object) else {
        return false;
    };
    let field = |name: &str| {
        map.get(name)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
    };
    let extra = match (
        field("providerID").or_else(|| field("cardID")),
        field("baseProviderID"),
    ) {
        (Some(instance), Some(base)) => instance != base,
        _ => false,
    };
    extra || field("credentialSource") == Some("saved")
}

/// Whether the host config describes an extra account (it has its own saved credential only).
pub fn is_extra_account(config: Option<&Value>) -> bool {
    let Some(map) = config.and_then(Value::as_object) else {
        return false;
    };
    let field = |name: &str| {
        map.get(name)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
    };
    match (
        field("providerID").or_else(|| field("cardID")),
        field("baseProviderID"),
    ) {
        (Some(instance), Some(base)) => instance != base,
        _ => false,
    }
}

/// Accept `{"apiKey": ...}` / `{"api_key": ...}` / `{"key": ...}`, or plain text without `{`.
pub fn key_from_config_text(text: &str) -> Option<String> {
    if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(text) {
        for field in ["apiKey", "api_key", "key"] {
            if let Some(val) = obj.get(field).and_then(Value::as_str) {
                let trimmed = val.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed.to_string());
                }
            }
        }
        return None;
    }
    let trimmed = text.trim();
    if trimmed.is_empty() || trimmed.contains('{') {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Dispatch `credentialAction` RPC for user API-key providers (`openrouter`, `zai`).
pub fn dispatch(provider_id: &str, action: &str, key: Option<&str>) -> Result<Value, String> {
    let spec = match provider_id {
        "openrouter" => super::openrouter::auth::live_spec(),
        "zai" => super::zai::auth::live_spec(),
        other => {
            return Err(format!(
                "provider does not support credentialAction: {other}"
            ))
        }
    };
    dispatch_for_spec(&spec, action, key)
}

/// The action routing shared by live dispatch and its tests. Keeping resolution of the live spec
/// separate lets the full Swift key-editor flow (status / current / save / delete) be exercised
/// against temporary config files instead of the user's real ones.
fn dispatch_for_spec(spec: &ApiKeySpec, action: &str, key: Option<&str>) -> Result<Value, String> {
    match action {
        "status" => Ok(json!({ "status": spec.key_status() })),
        "current" => Ok(json!({ "key": spec.load_key() })),
        "save" => {
            spec.save_key(key.unwrap_or(""))?;
            Ok(json!({ "status": spec.key_status() }))
        }
        "delete" => {
            spec.delete_key()?;
            Ok(json!({ "status": spec.key_status() }))
        }
        other => Err(format!("unknown credentialAction: {other}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn account_config_keys_win_and_scoped_accounts_fail_closed() {
        let saved = json!({
            "providerID": "openrouter:work",
            "baseProviderID": "openrouter",
            "credentialSource": "saved",
            "apiKey": "  sk-or-saved  ",
            "credential": { "accessToken": "sk-or-credential" }
        });
        assert_eq!(configured_key(Some(&saved)).as_deref(), Some("sk-or-saved"));
        assert!(is_scoped_account(Some(&saved)));
        assert!(is_extra_account(Some(&saved)));

        let credential_only = json!({
            "providerID": "zai:work",
            "baseProviderID": "zai",
            "credential": { "sessionKey": " zai-session " }
        });
        assert_eq!(
            configured_key(Some(&credential_only)).as_deref(),
            Some("zai-session")
        );

        let local_base = json!({
            "providerID": "openrouter",
            "baseProviderID": "openrouter",
            "credentialSource": "local"
        });
        assert_eq!(configured_key(Some(&local_base)), None);
        assert!(!is_scoped_account(Some(&local_base)));
        assert!(!is_extra_account(Some(&local_base)));

        let cleared_base = json!({
            "providerID": "openrouter",
            "baseProviderID": "openrouter",
            "credentialSource": "saved",
            "credential": {}
        });
        assert_eq!(configured_key(Some(&cleared_base)), None);
        assert!(is_scoped_account(Some(&cleared_base)));
        assert!(!is_extra_account(Some(&cleared_base)));

        let blank_key = json!({ "apiKey": "   ", "credential": { "accessToken": "" } });
        assert_eq!(configured_key(Some(&blank_key)), None);
        assert_eq!(configured_key(None), None);
        assert!(!is_scoped_account(None));
    }

    #[test]
    fn refresh_with_config_prefers_saved_key_and_blocks_extra_account_fallback() {
        let dir = tempfile::tempdir().unwrap();
        let primary = dir.path().join("primary.json");
        std::fs::write(&primary, r#"{"apiKey":"local-file-key"}"#).unwrap();
        let spec = ApiKeySpec {
            provider_id: "openrouter",
            config_paths: vec![primary],
            env_names: &[],
            missing_key_error: "missing",
            save_failed_error: "save",
            delete_failed_error: "delete",
        };
        let saved = json!({
            "providerID": "openrouter:work",
            "baseProviderID": "openrouter",
            "credentialSource": "saved",
            "apiKey": "saved-key"
        });
        assert_eq!(
            spec.load_key_for_refresh_with_config(Some(&saved))
                .unwrap()
                .as_deref(),
            Some("saved-key")
        );

        let extra_without_key = json!({
            "providerID": "openrouter:work",
            "baseProviderID": "openrouter",
            "credentialSource": "local"
        });
        assert_eq!(
            spec.load_key_for_refresh_with_config(Some(&extra_without_key))
                .unwrap(),
            None
        );

        let local_base = json!({
            "providerID": "openrouter",
            "baseProviderID": "openrouter",
            "credentialSource": "local"
        });
        assert_eq!(
            spec.load_key_for_refresh_with_config(Some(&local_base))
                .unwrap()
                .as_deref(),
            Some("local-file-key")
        );
        assert_eq!(
            spec.load_key_for_refresh_with_config(None)
                .unwrap()
                .as_deref(),
            Some("local-file-key")
        );
    }

    #[test]
    fn parses_json_and_plain_text_keys() {
        assert_eq!(
            key_from_config_text(r#"{"apiKey":" sk-1 "}"#).as_deref(),
            Some("sk-1")
        );
        assert_eq!(
            key_from_config_text(r#"{"api_key":"sk-2"}"#).as_deref(),
            Some("sk-2")
        );
        assert_eq!(
            key_from_config_text(r#"{"key":"sk-3"}"#).as_deref(),
            Some("sk-3")
        );
        assert_eq!(
            key_from_config_text("  sk-plain\n").as_deref(),
            Some("sk-plain")
        );
        assert_eq!(key_from_config_text("   "), None);
        assert_eq!(key_from_config_text("{broken"), None);
    }

    #[test]
    fn save_read_and_delete_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let primary = dir.path().join("primary.json");
        let alt = dir.path().join("alt.txt");
        let spec = ApiKeySpec {
            provider_id: "openrouter",
            config_paths: vec![primary.clone(), alt.clone()],
            env_names: &[],
            missing_key_error: "missing",
            save_failed_error: "save_failed",
            delete_failed_error: "delete_failed",
        };
        assert_eq!(spec.key_status(), ApiKeyStatus::NotSet);
        assert!(spec.save_key("   ").is_err());

        spec.save_key("  sk-or-new  ").unwrap();
        assert_eq!(
            std::fs::read_to_string(&primary).unwrap(),
            r#"{"apiKey":"sk-or-new"}"#
        );
        assert_eq!(spec.key_status(), ApiKeyStatus::Saved);
        assert_eq!(spec.load_key().as_deref(), Some("sk-or-new"));

        std::fs::write(&alt, "sk-alt").unwrap();
        spec.delete_key().unwrap();
        assert!(!primary.exists());
        assert!(!alt.exists());
        assert_eq!(spec.key_status(), ApiKeyStatus::NotSet);
    }

    /// The Swift `APIKeyManaging` flow for Z.ai / OpenRouter: `status` drives the editor mode,
    /// `current` is the reveal action, `save` is add *and* replace (config beats env), and `delete`
    /// clears every saved path. Mirrors `ZAIProviderTests.testProviderAPIKeyManagingDelegatesToAuthStore`
    /// and `OpenRouterProviderTests.testProviderAPIKeyManagingDelegatesToAuthStore`.
    #[test]
    fn dispatch_covers_add_replace_reveal_and_clear_for_both_providers() {
        for provider_id in ["openrouter", "zai"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("key.json");
            let spec = ApiKeySpec {
                provider_id,
                config_paths: vec![path.clone()],
                env_names: &[],
                missing_key_error: "missing",
                save_failed_error: "save_failed",
                delete_failed_error: "delete_failed",
            };

            assert_eq!(
                dispatch_for_spec(&spec, "status", None).unwrap()["status"],
                "notSet"
            );
            assert!(dispatch_for_spec(&spec, "current", None).unwrap()["key"].is_null());

            // Add: trimmed JSON write, then the revealed key and the Saved status.
            let added = dispatch_for_spec(&spec, "save", Some("  sk-first  ")).unwrap();
            assert_eq!(added["status"], "saved");
            assert_eq!(
                std::fs::read_to_string(&path).unwrap(),
                r#"{"apiKey":"sk-first"}"#
            );
            assert_eq!(
                dispatch_for_spec(&spec, "current", None).unwrap()["key"],
                "sk-first"
            );

            // Replace: saving again overwrites the same primary file.
            dispatch_for_spec(&spec, "save", Some("sk-second")).unwrap();
            assert_eq!(
                dispatch_for_spec(&spec, "current", None).unwrap()["key"],
                "sk-second"
            );

            // Clear: the file is gone and status returns to NotSet.
            let cleared = dispatch_for_spec(&spec, "delete", None).unwrap();
            assert_eq!(cleared["status"], "notSet");
            assert!(!path.exists());
            assert!(dispatch_for_spec(&spec, "current", None).unwrap()["key"].is_null());
        }
        assert!(dispatch("nope", "status", None).is_err());
        assert!(dispatch("zai", "bogus", None).is_err());
    }
}

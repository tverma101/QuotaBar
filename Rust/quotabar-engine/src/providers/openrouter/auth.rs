//! OpenRouter API-key resolution via the shared `api_key` store.

use super::super::api_key::{self, ApiKeySpec, ReadKeyError};
use crate::host;
use crate::model::ErrorCategory;
use crate::paths::{self, Platform};
use serde_json::Value;
use std::path::PathBuf;

pub const CONFIG_PATHS: [&str; 3] = [
    "~/.config/quotabar/openrouter.json",
    "~/.config/openusage/openrouter.json",
    "~/.config/openrouter/key.json",
];
pub const ENV_NAMES: [&str; 2] = ["OPENROUTER_API_KEY", "OPENROUTER_KEY"];

pub const MISSING_KEY_ERROR: &str =
    "No OpenRouter API key. Set OPENROUTER_API_KEY or add it to ~/.config/quotabar/openrouter.json.";
pub const MISSING_ACCOUNT_KEY_ERROR: &str = "No saved OpenRouter API key for this account.";
pub const CREDENTIALS_UNREADABLE_ERROR: &str =
    "Couldn't read the saved OpenRouter API key. Check the config file permissions, then refresh again.";
pub const INVALID_KEY_ERROR: &str =
    "OpenRouter API key invalid. Check your key at openrouter.ai/keys.";
pub const SAVE_FAILED_ERROR: &str = "Couldn't save the OpenRouter API key.";
pub const DELETE_FAILED_ERROR: &str = "Couldn't remove the saved OpenRouter API key.";

const CONFIG_RELATIVES: [&str; 3] = [
    "quotabar/openrouter.json",
    "openusage/openrouter.json",
    "openrouter/key.json",
];

/// Windows checks the redirected Roaming AppData config first, then the historical locations.
/// Other platforms keep the existing `~/.config` paths.
pub fn config_paths_for(
    platform: Platform,
    home: &std::path::Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_roaming: Option<&std::path::Path>,
) -> Vec<PathBuf> {
    paths::config_paths_for(&CONFIG_RELATIVES, platform, home, env, known_roaming)
}

pub fn live_spec() -> ApiKeySpec {
    let home = paths::home();
    let config_paths = config_paths_for(
        Platform::current(),
        &home,
        &host::env_var,
        paths::known_roaming_app_data().as_deref(),
    );
    ApiKeySpec {
        provider_id: "openrouter",
        config_paths,
        env_names: &ENV_NAMES,
        missing_key_error: MISSING_KEY_ERROR,
        save_failed_error: SAVE_FAILED_ERROR,
        delete_failed_error: DELETE_FAILED_ERROR,
    }
}

pub fn spec_with_paths(config_paths: Vec<PathBuf>) -> ApiKeySpec {
    ApiKeySpec {
        provider_id: "openrouter",
        config_paths,
        env_names: &ENV_NAMES,
        missing_key_error: MISSING_KEY_ERROR,
        save_failed_error: SAVE_FAILED_ERROR,
        delete_failed_error: DELETE_FAILED_ERROR,
    }
}

pub fn load_for_refresh(spec: &ApiKeySpec) -> Result<String, (&'static str, ErrorCategory)> {
    load_for_refresh_with_config(spec, None)
}

pub fn load_for_refresh_with_config(
    spec: &ApiKeySpec,
    config: Option<&Value>,
) -> Result<String, (&'static str, ErrorCategory)> {
    match spec.load_key_for_refresh_with_config(config) {
        Ok(Some(key)) => Ok(key),
        Ok(None) => {
            let extra = api_key::is_extra_account(config);
            Err((
                if extra {
                    MISSING_ACCOUNT_KEY_ERROR
                } else {
                    MISSING_KEY_ERROR
                },
                ErrorCategory::NotLoggedIn,
            ))
        }
        Err(ReadKeyError::ConfigUnreadable) => Err((
            CREDENTIALS_UNREADABLE_ERROR,
            ErrorCategory::CredentialAccess,
        )),
    }
}

#[cfg(test)]
mod path_tests {
    use super::*;

    #[test]
    fn windows_paths_prefer_roaming_app_data_and_keep_config_priority() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("roaming");
        let env = |_: &str| None;
        let paths = config_paths_for(Platform::Windows, &home, &env, Some(&roaming));
        assert_eq!(paths[0], roaming.join("quotabar/openrouter.json"));
        assert!(paths.contains(&home.join("AppData/Roaming/openrouter/key.json")));
        assert!(paths.contains(&home.join(".config/openrouter/key.json")));
        let mac = config_paths_for(Platform::MacOs, &home, &env, Some(&roaming));
        assert_eq!(
            mac,
            CONFIG_PATHS
                .iter()
                .map(|path| home.join(path.strip_prefix("~/").unwrap()))
                .collect::<Vec<_>>()
        );
    }
}

//! Hermes source discovery shared by the native shells.

use crate::{host, paths};
use std::path::{Path, PathBuf};

pub fn state_db_path_for(home: &Path, env: &dyn Fn(&str) -> Option<String>) -> PathBuf {
    state_db_path_for_platform(home, env, cfg!(windows))
}

fn state_db_path_for_platform(
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    windows: bool,
) -> PathBuf {
    if let Some(override_dir) = env("HERMES_HOME") {
        let trimmed = override_dir.trim();
        if !trimmed.is_empty() {
            return super::super::claude::util::expand_home(home, trimmed).join("state.db");
        }
    }
    if windows {
        let local = env("LOCALAPPDATA")
            .filter(|value| !value.trim().is_empty())
            .map(|value| PathBuf::from(value.trim()))
            .unwrap_or_else(|| home.join("AppData/Local"));
        let native = local.join("hermes/state.db");
        if native.exists() {
            return native;
        }
    }
    home.join(".hermes/state.db")
}

pub fn default_state_db_path() -> PathBuf {
    state_db_path_for(&paths::home(), &host::env_var)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_prefers_existing_local_data_and_keeps_explicit_overrides() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        let local = root.path().join("redirected local data");
        let native = local.join("hermes/state.db");
        let env =
            |name: &str| (name == "LOCALAPPDATA").then(|| local.to_string_lossy().into_owned());
        let resolve = |windows| state_db_path_for_platform(&home, &env, windows);
        assert_eq!(resolve(true), home.join(".hermes/state.db"));
        std::fs::create_dir_all(native.parent().unwrap()).unwrap();
        std::fs::write(&native, []).unwrap();
        assert_eq!(resolve(true), native);
        assert_eq!(resolve(false), home.join(".hermes/state.db"));
        assert_eq!(
            state_db_path_for_platform(
                &home,
                &|name| match name {
                    "HERMES_HOME" => Some("~/explicit".into()),
                    _ => env(name),
                },
                true
            ),
            home.join("explicit/state.db")
        );

        // A missing explicitly selected database must stay missing, never read another profile.
        let missing = root.path().join("missing");
        assert_eq!(
            state_db_path_for_platform(
                &home,
                &|name| match name {
                    "HERMES_HOME" => Some(missing.to_string_lossy().into_owned()),
                    _ => env(name),
                },
                true
            ),
            missing.join("state.db")
        );
    }

    #[test]
    fn windows_uses_the_profile_local_folder_when_appdata_is_unset_or_blank() {
        let home = tempfile::tempdir().unwrap();
        let native = home.path().join("AppData/Local/hermes/state.db");
        std::fs::create_dir_all(native.parent().unwrap()).unwrap();
        std::fs::write(&native, []).unwrap();
        for value in [None, Some("  ".to_string())] {
            assert_eq!(
                state_db_path_for_platform(home.path(), &|_| value.clone(), true),
                native
            );
        }
        #[cfg(windows)]
        assert_eq!(state_db_path_for(home.path(), &|_| None), native);
    }
}

use super::*;
use crate::host::{Host, LogLevel, SecureReadOutcome, SecureReadRequest};
use crate::providers::{openrouter, zai};
use std::collections::HashMap;
use std::sync::Arc;

#[derive(Default)]
struct DataHost {
    env: HashMap<String, String>,
    roaming: Option<PathBuf>,
    local: Option<PathBuf>,
}

impl Host for DataHost {
    fn log(&self, _: LogLevel, _: &str, _: &str) {}
    fn log_level(&self) -> LogLevel {
        LogLevel::Error
    }
    fn secure_read(&self, _: &SecureReadRequest) -> SecureReadOutcome {
        SecureReadOutcome::NotFound
    }
    fn env_var(&self, name: &str) -> Option<String> {
        self.env.get(name).cloned()
    }
    fn roaming_app_data(&self) -> Option<PathBuf> {
        self.roaming.clone()
    }
    fn local_app_data(&self) -> Option<PathBuf> {
        self.local.clone()
    }
}

fn write(path: &Path, value: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, value).unwrap();
}

#[test]
fn host_known_roaming_and_explicit_local_and_xdg_values_are_preserved() {
    let root = tempfile::tempdir().unwrap();
    let known = root.path().join("redirected roaming");
    let local = root.path().join("local override");
    let xdg = root.path().join("saved XDG");
    let host = DataHost {
        env: HashMap::from([
            (
                "APPDATA".into(),
                root.path().join("stale roaming").display().to_string(),
            ),
            ("LOCALAPPDATA".into(), local.display().to_string()),
            ("XDG_DATA_HOME".into(), xdg.display().to_string()),
        ]),
        roaming: Some(known.clone()),
        local: Some(root.path().join("known local")),
    };
    host::with_test_host(Arc::new(host), || {
        assert_eq!(roaming_app_data(), known);
        assert_eq!(local_app_data(), local);
        assert_eq!(env_path("XDG_DATA_HOME"), Some(xdg.clone()));
        #[cfg(windows)]
        assert_eq!(xdg_data_home(), xdg);
        #[cfg(windows)]
        assert_eq!(platform_app_support(), known);
    });
}

#[cfg(not(windows))]
#[test]
fn shell_only_xdg_does_not_move_the_scanner_away_from_the_macos_change_detector() {
    let root = tempfile::tempdir().unwrap();
    let shell = root.path().join("shell-only data");
    let host = DataHost {
        env: HashMap::from([("XDG_DATA_HOME".into(), shell.display().to_string())]),
        ..Default::default()
    };
    let expected = std::env::var_os("XDG_DATA_HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| crate::paths::home().join(".local/share"));
    host::with_test_host(Arc::new(host), || {
        assert_eq!(xdg_data_home(), expected);
        assert_ne!(xdg_data_home(), shell);
    });
}

#[test]
fn blank_environment_does_not_hide_known_local_folder() {
    let root = tempfile::tempdir().unwrap();
    let local = root.path().join("known local");
    let host = DataHost {
        local: Some(local.clone()),
        env: HashMap::from([("LOCALAPPDATA".into(), "  ".into())]),
        ..Default::default()
    };
    host::with_test_host(Arc::new(host), || assert_eq!(local_app_data(), local));
}

#[test]
fn app_support_checks_redirected_roaming_then_each_compatibility_root() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let roaming = root.path().join("redirected roaming");
    let relative = "quotabar/key.json";
    let candidates = app_support_candidates_for(&home, &roaming, relative);
    assert_eq!(
        candidates,
        vec![
            roaming.join(relative),
            home.join("AppData/Roaming").join(relative),
            home.join(".config").join(relative),
            home.join("Library/Application Support").join(relative),
        ]
    );
    for candidate in candidates.iter().rev() {
        write(candidate, "key");
    }
    for candidate in &candidates {
        assert_eq!(
            candidates.iter().find(|path| path.exists()),
            Some(candidate)
        );
        std::fs::remove_file(candidate).unwrap();
    }
    assert_eq!(
        app_support_candidates_for(&home, &home.join("AppData/Roaming"), relative).len(),
        3
    );
}

#[test]
fn both_api_key_providers_preserve_filename_priority_and_save_delete_contracts() {
    for (filenames, spec) in [
        (
            &openrouter::auth::CONFIG_PATHS,
            openrouter::auth::spec_with_paths
                as fn(Vec<PathBuf>) -> crate::providers::api_key::ApiKeySpec,
        ),
        (
            &zai::auth::CONFIG_PATHS,
            zai::auth::spec_with_paths as fn(Vec<PathBuf>) -> crate::providers::api_key::ApiKeySpec,
        ),
    ] {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        let roaming = root.path().join("redirected roaming");
        let unix = home.join(filenames[0].strip_prefix("~/").unwrap());
        let native = roaming.join(filenames[0].strip_prefix("~/.config/").unwrap());
        let second = roaming.join(filenames[1].strip_prefix("~/.config/").unwrap());
        write(&unix, r#"{"apiKey":"first-unix"}"#);
        write(&second, r#"{"apiKey":"second-native"}"#);
        let resolve = || {
            let mut selected = spec(config_paths_for(&home, true, &roaming, filenames));
            selected.env_names = &[];
            selected.additional_delete_paths =
                config_delete_paths_for(&home, true, &roaming, filenames);
            selected
        };
        assert_eq!(resolve().load_key().as_deref(), Some("first-unix"));
        write(&native, r#"{"apiKey":"first-native"}"#);
        let selected = resolve();
        assert_eq!(selected.load_key().as_deref(), Some("first-native"));
        let shadowed = home
            .join("AppData/Roaming")
            .join(filenames[0].strip_prefix("~/.config/").unwrap());
        write(&shadowed, r#"{"apiKey":"shadowed-key"}"#);
        selected.save_key("updated-native").unwrap();
        assert_eq!(resolve().load_key().as_deref(), Some("updated-native"));
        assert!(std::fs::read_to_string(&unix)
            .unwrap()
            .contains("first-unix"));
        selected.delete_key().unwrap();
        assert!(!native.exists() && !unix.exists() && !second.exists() && !shadowed.exists());
        assert_eq!(resolve().load_key(), None);

        // A new profile keeps the existing save location instead of silently migrating it.
        let fresh = resolve();
        assert_eq!(fresh.config_paths.first(), Some(&unix));
        fresh.save_key("new-key").unwrap();
        assert_eq!(resolve().load_key().as_deref(), Some("new-key"));
        assert!(!native.exists());
    }
}

#[test]
fn macos_config_files_keep_the_original_order_even_when_windows_files_exist() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let roaming = root.path().join("roaming");
    for filenames in [&openrouter::auth::CONFIG_PATHS, &zai::auth::CONFIG_PATHS] {
        for filename in filenames {
            write(
                &roaming.join(filename.strip_prefix("~/.config/").unwrap()),
                "key",
            );
        }
        assert_eq!(
            config_paths_for(&home, false, &roaming, filenames),
            filenames
                .iter()
                .map(|path| home.join(path.strip_prefix("~/").unwrap()))
                .collect::<Vec<_>>()
        );
    }
}

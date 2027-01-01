use super::*;
use crate::host::{self, Host, LogLevel, SecureAccount, SecureReadOutcome, SecureReadRequest};
use std::sync::Arc;

struct ScopedHost;
impl Host for ScopedHost {
    fn log(&self, _: LogLevel, _: &str, _: &str) {}
    fn log_level(&self) -> LogLevel {
        LogLevel::Error
    }
    fn secure_read(&self, request: &SecureReadRequest) -> SecureReadOutcome {
        assert_eq!(request.account, SecureAccount::Named("native-user".into()));
        SecureReadOutcome::Found {
            value: "scoped-token".into(),
        }
    }
}

fn write(path: &Path, token: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(
        path,
        format!(r#"{{"github.com":{{"oauth_token":"{token}"}}}}"#),
    )
    .unwrap();
}

#[test]
fn windows_editor_files_keep_root_then_filename_priority_and_unix_fallbacks() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let local = root.path().join("redirected local data");
    let roaming = root.path().join("roaming");
    let app_data = root.path().join("app-data");
    let store = auth_paths_for(&home, true, &local, &roaming, &app_data, None);
    assert_eq!(
        store.state_path,
        Some(app_data.join("plugins_data/copilot/auth.json"))
    );
    assert_eq!(
        store.editor_paths,
        vec![
            local.join("github-copilot/apps.json"),
            local.join("github-copilot/hosts.json"),
            home.join(".config/github-copilot/apps.json"),
            home.join(".config/github-copilot/hosts.json")
        ]
    );
    for (index, path) in store.editor_paths.iter().enumerate() {
        write(path, &format!("token-{index}"));
    }
    for (index, path) in store.editor_paths.iter().enumerate() {
        assert_eq!(
            store.load_token(None).unwrap(),
            Some(format!("token-{index}"))
        );
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn native_github_cli_file_selects_the_secure_store_account_before_unix_fallback() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let roaming = root.path().join("redirected roaming");
    let native = roaming.join("GitHub CLI/hosts.yml");
    let unix = home.join(".config/gh/hosts.yml");
    std::fs::create_dir_all(native.parent().unwrap()).unwrap();
    std::fs::create_dir_all(unix.parent().unwrap()).unwrap();
    std::fs::write(&native, "github.com:\n  user: native-user\n").unwrap();
    std::fs::write(&unix, "github.com:\n  oauth_token: unix-token\n").unwrap();
    let app_data = root.path().join("app-data");
    let store = auth_paths_for(
        &home,
        true,
        &root.path().join("local"),
        &roaming,
        &app_data,
        None,
    );
    host::with_test_host(Arc::new(ScopedHost), || {
        assert_eq!(
            store.load_token(None).unwrap().as_deref(),
            Some("scoped-token")
        );
    });
    std::fs::remove_file(native).unwrap();
    assert_eq!(
        store.load_token(None).unwrap().as_deref(),
        Some("unix-token")
    );
}

#[test]
fn explicit_github_cli_profile_never_borrows_another_file_or_unscoped_credential() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let roaming = root.path().join("roaming");
    let other = roaming.join("GitHub CLI/hosts.yml");
    std::fs::create_dir_all(other.parent().unwrap()).unwrap();
    std::fs::write(other, "github.com:\n  oauth_token: other-profile\n").unwrap();
    for configured in ["~/missing-profile", "~\\missing-profile"] {
        let store = auth_paths_for(
            &home,
            true,
            &root.path().join("local"),
            &roaming,
            &root.path().join("app-data"),
            Some(configured),
        );
        assert_eq!(
            store.gh_hosts_paths,
            vec![home.join("missing-profile/hosts.yml")]
        );
        host::with_test_host(Arc::new(ScopedHost), || {
            assert_eq!(store.load_token(None).unwrap(), None)
        });
        let path = &store.gh_hosts_paths[0];
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, "github.com:\n  user: native-user\n").unwrap();
        host::with_test_host(Arc::new(ScopedHost), || {
            assert_eq!(
                store.load_token(None).unwrap().as_deref(),
                Some("scoped-token")
            );
        });
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn macos_and_blank_overrides_keep_existing_paths() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    for configured in [None, Some(""), Some("  "), Some("~/other-profile")] {
        let store = auth_paths_for(
            &home,
            false,
            root.path(),
            root.path(),
            &root.path().join("app-data"),
            configured,
        );
        assert_eq!(store.state_path, None);
        assert_eq!(
            store.editor_paths,
            vec![
                home.join(".config/github-copilot/apps.json"),
                home.join(".config/github-copilot/hosts.json")
            ]
        );
        assert_eq!(
            store.gh_hosts_paths,
            vec![home.join(".config/gh/hosts.yml")]
        );
        assert!(!store.require_gh_account);
    }
    let windows_store = auth_paths_for(
        &home,
        true,
        root.path(),
        root.path(),
        &root.path().join("app-data"),
        Some("  "),
    );
    assert_eq!(windows_store.gh_hosts_paths.len(), 2);
    assert_eq!(
        windows_store.state_path,
        Some(root.path().join("app-data/plugins_data/copilot/auth.json"))
    );
}

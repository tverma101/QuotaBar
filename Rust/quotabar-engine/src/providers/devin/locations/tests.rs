use super::*;
use crate::providers::devin::auth::DevinAuthStore;

fn write_key(path: &Path, key: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, format!("windsurf_api_key = '{key}'\n")).unwrap();
}

#[test]
fn windows_credentials_keep_app_support_then_native_local_then_legacy_order() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let roaming = root.path().join("redirected roaming");
    let local = root.path().join("redirected local");
    let xdg = root.path().join("XDG history");
    let (credentials, _) = auth_locations_for(&home, true, &xdg, &roaming, &local);
    assert_eq!(
        credentials,
        vec![
            roaming.join("devin/credentials.toml"),
            home.join("AppData/Roaming/devin/credentials.toml"),
            home.join(".config/devin/credentials.toml"),
            home.join("Library/Application Support/devin/credentials.toml"),
            local.join("devin/credentials.toml"),
            local.join("cognition/credentials.toml"),
            home.join(".local/share/devin/credentials.toml"),
            home.join("AppData/Local/devin/credentials.toml"),
            home.join(".local/share/cognition/credentials.toml"),
            home.join("AppData/Local/cognition/credentials.toml"),
        ]
    );
    // XDG history roots are not another Windows credential profile.
    write_key(&xdg.join("devin/credentials.toml"), "history-profile");
    for (index, path) in credentials.iter().enumerate() {
        write_key(path, &format!("key-{index}"));
    }
    let store = DevinAuthStore::new(credentials.clone(), Vec::new());
    for (index, path) in credentials.iter().enumerate() {
        assert_eq!(
            store.load_credentials_file().unwrap().unwrap().api_key,
            format!("key-{index}")
        );
        std::fs::remove_file(path).unwrap();
    }
    assert!(store.load_credentials_file().unwrap().is_none());
    write_key(&credentials[1], "other-profile");
    std::fs::write(&credentials[0], "not_a_credential = true").unwrap();
    assert!(store.load_credentials_file().unwrap().is_none());
}

#[test]
fn windows_selects_one_state_file_per_install_even_when_native_auth_is_empty() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let roaming = root.path().join("redirected roaming");
    let local = root.path().join("local");
    let xdg = root.path().join("xdg");
    for app in ["Devin", "Devin - Next", "Windsurf"] {
        let relative = format!("{app}/User/globalStorage/state.vscdb");
        let candidates = paths::app_support_candidates_for(&home, &roaming, &relative);
        for path in &candidates {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, []).unwrap();
        }
        for expected in &candidates {
            let (_, states) = auth_locations_for(&home, true, &xdg, &roaming, &local);
            assert_eq!(states.len(), 3);
            assert!(states.contains(expected));
            std::fs::remove_file(expected).unwrap();
        }
    }
}

#[test]
fn macos_auth_uses_only_existing_xdg_and_support_layouts() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let xdg = root.path().join("XDG data");
    let support = home.join("Library/Application Support");
    let (credentials, states) =
        auth_locations_for(&home, false, &xdg, &support, &root.path().join("local"));
    assert_eq!(
        credentials,
        vec![
            xdg.join("devin/credentials.toml"),
            xdg.join("cognition/credentials.toml")
        ]
    );
    assert_eq!(
        states,
        ["Devin", "Devin - Next", "Windsurf"]
            .map(|app| support.join(app).join("User/globalStorage/state.vscdb"))
    );
}

#[test]
fn windows_history_honors_explicit_xdg_and_roaming_before_default_unix_and_local() {
    for explicit_xdg in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        let xdg = root.path().join("explicit XDG");
        let roaming = root.path().join("redirected roaming");
        let local = root.path().join("redirected local");
        let mut roots = vec![roaming.clone(), home.join(".local/share"), local.clone()];
        if explicit_xdg {
            roots.insert(0, xdg.clone());
        }
        for path in &roots {
            std::fs::create_dir_all(path.join("devin/cli/sessions")).unwrap();
        }
        for expected in roots {
            let (transcripts, db) = history_locations_for(
                &home,
                true,
                explicit_xdg.then_some(xdg.as_path()),
                &roaming,
                &local,
            )
            .unwrap();
            assert_eq!(transcripts, expected.join("devin/cli/transcripts"));
            assert_eq!(db, Some(expected.join("devin/cli/sessions.db")));
            std::fs::remove_dir_all(expected.join("devin/cli")).unwrap();
        }
    }
}

#[test]
fn measured_sources_beat_exports_and_disappearing_sources_reset_to_the_normal_root() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let xdg = root.path().join("XDG");
    let roaming = root.path().join("roaming");
    let local = root.path().join("local");
    let exported = xdg.join("devin/cli/transcripts");
    std::fs::create_dir_all(&exported).unwrap();
    let measured = local.join("devin/cli/sessions");
    std::fs::create_dir_all(&measured).unwrap();
    let resolve =
        |windows| history_locations_for(&home, windows, Some(&xdg), &roaming, &local).unwrap();
    assert_eq!(resolve(true).0, local.join("devin/cli/transcripts"));
    assert_eq!(resolve(false).0, exported);
    std::fs::remove_dir_all(measured.parent().unwrap()).unwrap();
    assert_eq!(resolve(true).0, exported);
    std::fs::remove_dir_all(exported.parent().unwrap()).unwrap();
    assert_eq!(
        resolve(true),
        (exported.clone(), Some(xdg.join("devin/cli/sessions.db")))
    );
    assert_eq!(resolve(false).0, exported);
}

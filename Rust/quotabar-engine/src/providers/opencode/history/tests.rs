use super::*;

fn database(root: &Path, name: &str) -> PathBuf {
    std::fs::create_dir_all(root).unwrap();
    let path = root.join(name);
    std::fs::write(&path, []).unwrap();
    path
}

#[test]
fn windows_default_reads_unix_and_redirected_local_without_loading_fallback_auth() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let local = temp.path().join("Redirected Local");
    let primary = home.join(".local/share/opencode");
    let unix_db = database(&primary, "opencode.db");
    let local_db = database(&local.join("opencode"), "opencode-next.db");
    std::fs::write(local.join("opencode/auth.json"), "invalid JSON").unwrap();
    assert_eq!(
        windows_databases(&Config::default(), &home, &primary, &local, &|_| None).unwrap(),
        vec![
            unix_db.canonicalize().unwrap(),
            local_db.canonicalize().unwrap()
        ]
    );
    assert!(auth::load_auth_file_keys(&primary).unwrap().is_empty());
}

#[test]
fn explicit_profile_suppresses_default_roots_even_when_missing() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let local = temp.path().join("local");
    database(&home.join(".local/share/opencode"), "opencode.db");
    database(&local.join("opencode"), "opencode.db");
    let selected = temp.path().join("selected");
    let other = temp.path().join("other");
    database(&other, "opencode.db");
    let config = Config {
        data_directory: Some(selected.clone()),
        ..Config::default()
    };
    let env =
        |name: &str| (name == "OPENCODE_DATA_DIR").then(|| other.to_string_lossy().into_owned());
    assert!(windows_databases(&config, &home, &selected, &local, &env)
        .unwrap()
        .is_empty());
    let selected_db = database(&selected, "opencode.db");
    assert_eq!(
        windows_databases(&config, &home, &selected, &local, &env).unwrap(),
        vec![selected_db]
    );
}

#[test]
fn explicit_xdg_and_additional_profiles_deduplicate_but_do_not_read_local_fallback() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let local = temp.path().join("local");
    let xdg = temp.path().join("XDG profile");
    let primary = xdg.join("opencode");
    let selected_db = database(&primary, "opencode.db");
    database(&local.join("opencode"), "opencode.db");
    let extra = temp.path().join("extra history");
    let extra_db = database(&extra, "opencode-preview.db");
    let config = Config {
        additional_history_directories: vec![extra.clone()],
        ..Config::default()
    };
    let env = |name: &str| match name {
        "XDG_DATA_HOME" => Some(xdg.to_string_lossy().into_owned()),
        "QUOTABAR_OPENCODE_HISTORY_DIRS" => Some(extra.to_string_lossy().into_owned()),
        _ => None,
    };
    let found = windows_databases(&config, &home, &primary, &local, &env).unwrap();
    assert_eq!(found.len(), 2);
    assert!(found.contains(&selected_db.canonicalize().unwrap()));
    assert!(found.contains(&extra_db.canonicalize().unwrap()));
}

#[test]
fn custom_database_is_relative_to_primary_and_is_added_once() {
    let temp = tempfile::tempdir().unwrap();
    let primary = temp.path().join("primary");
    let local = temp.path().join("local");
    let custom = database(&primary, "custom #1.sqlite");
    database(&local.join("opencode"), "custom #1.sqlite");
    let config = Config {
        data_directory: Some(primary.clone()),
        ..Config::default()
    };
    let env = |name: &str| (name == "OPENCODE_DB").then(|| "custom #1.sqlite".into());
    assert_eq!(
        windows_databases(&config, temp.path(), &primary, &local, &env).unwrap(),
        vec![custom.canonicalize().unwrap()]
    );
    let ordinary = database(&primary, "opencode.db");
    let env = |name: &str| (name == "OPENCODE_DB").then(|| "opencode.db".into());
    assert_eq!(
        windows_databases(&config, temp.path(), &primary, &local, &env).unwrap(),
        vec![ordinary]
    );
}

#[test]
fn relative_additional_roots_are_reported_as_errors() {
    let temp = tempfile::tempdir().unwrap();
    let config = Config {
        additional_history_directories: vec!["relative".into()],
        ..Config::default()
    };
    assert!(windows_databases(&config, temp.path(), temp.path(), temp.path(), &|_| None).is_err());
    assert!(windows_databases(
        &Config::default(),
        temp.path(),
        temp.path(),
        temp.path(),
        &|name| { (name == "QUOTABAR_OPENCODE_HISTORY_DIRS").then(|| "relative".into()) }
    )
    .is_err());
}

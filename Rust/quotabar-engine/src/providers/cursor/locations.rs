//! Stable Cursor's provider-specific database order; never borrow a Nightly login.

#[cfg(any(windows, test))]
use std::path::Path;
use std::path::PathBuf;

const STATE_DB: &str = "Cursor/User/globalStorage/state.vscdb";

#[cfg(windows)]
pub(super) fn cli_auth_candidates() -> Vec<PathBuf> {
    cli_auth_candidates_for(&crate::paths::home(), &crate::paths::roaming_app_data())
}

/// Match the native Stable CLI resolver: root priority precedes filename casing.
#[cfg(any(windows, test))]
pub(super) fn cli_auth_candidates_for(home: &Path, roaming: &Path) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    for root in [
        roaming.to_path_buf(),
        home.join(".config"),
        home.join("Library/Application Support"),
        home.join("AppData/Roaming"),
    ] {
        for relative in ["Cursor/auth.json", "cursor/auth.json"] {
            let candidate = root.join(relative);
            if !paths.contains(&candidate) {
                paths.push(candidate);
            }
        }
    }
    paths
}

pub(super) fn state_database() -> PathBuf {
    #[cfg(windows)]
    {
        windows_state_database(
            &crate::paths::home(),
            &crate::paths::roaming_app_data(),
            crate::host::env_var("CURSOR_STATE_DB").as_deref(),
        )
    }
    #[cfg(not(windows))]
    {
        crate::paths::platform_app_support().join(STATE_DB)
    }
}

#[cfg(any(windows, test))]
fn windows_state_database(home: &Path, roaming: &Path, configured: Option<&str>) -> PathBuf {
    let configured = configured
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|value| {
            if value == "~" {
                home.to_path_buf()
            } else if let Some(relative) = value
                .strip_prefix("~/")
                .or_else(|| value.strip_prefix("~\\"))
            {
                home.join(relative)
            } else {
                PathBuf::from(value)
            }
        });
    if let Some(path) = configured.filter(|path| path.is_file()) {
        return path;
    }
    [
        roaming.to_path_buf(),
        home.join(".config"),
        home.join("Library/Application Support"),
        home.join("AppData/Roaming"),
    ]
    .into_iter()
    .map(|root| root.join(STATE_DB))
    .find(|path| path.is_file())
    .unwrap_or_else(|| roaming.join(STATE_DB))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(path: PathBuf) -> PathBuf {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, []).unwrap();
        path
    }

    #[test]
    fn windows_search_order_matches_the_stable_native_resolver() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("Redirected Roaming");
        let ordered = [
            &roaming,
            &home.join(".config"),
            &home.join("Library/Application Support"),
            &home.join("AppData/Roaming"),
        ]
        .map(|root| file(root.join(STATE_DB)));
        for expected in &ordered {
            assert_eq!(windows_state_database(&home, &roaming, None), *expected);
            std::fs::remove_file(expected).unwrap();
        }
        assert_eq!(
            windows_state_database(&home, &roaming, None),
            roaming.join(STATE_DB)
        );
    }

    #[test]
    fn existing_override_wins_and_home_alias_uses_the_configured_home() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("roaming");
        file(roaming.join(STATE_DB));
        let selected = file(home.join("profiles/stable.db"));
        assert_eq!(
            windows_state_database(&home, &roaming, selected.to_str()),
            selected
        );
        assert_eq!(
            windows_state_database(&home, &roaming, Some(" ~/profiles/stable.db ")),
            selected
        );
        assert_eq!(
            windows_state_database(&home, &roaming, Some("~\\profiles/stable.db")),
            selected
        );
    }

    #[test]
    fn missing_directory_and_blank_overrides_keep_the_native_fallback() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("roaming");
        let selected = file(home.join(".config").join(STATE_DB));
        for custom in [
            Some(""),
            Some("  "),
            temp.path().to_str(),
            Some("~/missing.db"),
        ] {
            assert_eq!(windows_state_database(&home, &roaming, custom), selected);
        }
    }

    #[test]
    fn stable_discovery_never_selects_a_nightly_database() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let roaming = temp.path().join("roaming");
        file(roaming.join("Cursor Nightly/User/globalStorage/state.vscdb"));
        file(home.join(".config/Cursor Nightly/User/globalStorage/state.vscdb"));
        assert_eq!(
            windows_state_database(&home, &roaming, None),
            roaming.join(STATE_DB)
        );
    }
}

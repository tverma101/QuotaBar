//! Cursor Stable vs Cursor Nightly install paths (separate `state.vscdb` per app).

use std::path::{Path, PathBuf};

use rusqlite::{Connection, OpenFlags};

const STATE_DB_SUFFIX: &str = "User/globalStorage/state.vscdb";
const ACCESS_KEY: &str = "cursorAuth/accessToken";
const REFRESH_KEY: &str = "cursorAuth/refreshToken";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CursorInstall {
    Stable,
    Nightly,
}

impl CursorInstall {
    pub fn app_dir_name(self) -> &'static str {
        match self {
            Self::Stable => "Cursor",
            Self::Nightly => "Cursor Nightly",
        }
    }

    pub fn from_plugin_id(plugin_id: &str) -> Option<Self> {
        match plugin_id.trim() {
            "cursor" => Some(Self::Stable),
            "cursor-nightly" => Some(Self::Nightly),
            _ => None,
        }
    }
}

fn expand_home(path: &str) -> PathBuf {
    let trimmed = path.trim();
    if trimmed == "~" {
        return dirs::home_dir().unwrap_or_else(|| PathBuf::from("."));
    }
    if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

fn platform_roots() -> Vec<PathBuf> {
    let platform_root = if cfg!(target_os = "linux") {
        dirs::config_dir()
    } else {
        dirs::data_dir()
    };
    let mut roots: Vec<_> = platform_root.into_iter().collect();
    for fallback in [
        expand_home("~/.config"),
        expand_home("~/Library/Application Support"),
        expand_home("~/AppData/Roaming"),
    ] {
        if !roots.contains(&fallback) {
            roots.push(fallback);
        }
    }
    roots
}

/// `state.vscdb` for one install only (stable **or** nightly — never merged).
/// The legacy global override is Stable-only; Nightly must resolve its own installation.
pub fn resolve_cursor_state_db_for(install: CursorInstall) -> Option<PathBuf> {
    let custom = state_db_override_for(install);
    resolve_cursor_state_db_in_roots(install, custom.as_deref(), &platform_roots())
}

fn state_db_override_for(install: CursorInstall) -> Option<PathBuf> {
    if install == CursorInstall::Stable {
        std::env::var("CURSOR_STATE_DB").ok()
            .filter(|value| !value.trim().is_empty())
            .map(|value| expand_home(&value))
    } else {
        None
    }
}

pub(crate) fn has_local_setup_for(install: CursorInstall) -> bool {
    setup_in_roots(
        install,
        state_db_override_for(install).as_deref(),
        &platform_roots(),
    )
}

fn setup_in_roots(install: CursorInstall, stable_override: Option<&Path>, roots: &[PathBuf]) -> bool {
    resolve_cursor_state_db_in_roots(install, stable_override, roots).is_some()
        || (install == CursorInstall::Stable && resolve_cursor_cli_auth_file_in_roots(roots).is_some())
}

fn resolve_cursor_state_db_in_roots(
    install: CursorInstall,
    stable_override: Option<&Path>,
    roots: &[PathBuf],
) -> Option<PathBuf> {
    if install == CursorInstall::Stable {
        if let Some(path) = stable_override.filter(|p| p.is_file()) {
            return Some(path.to_path_buf());
        }
    }
    roots.iter()
        .map(|root| root.join(install.app_dir_name()).join(STATE_DB_SUFFIX))
        .find(|path| path.is_file())
}

pub fn resolve_cursor_state_db_for_plugin_id(plugin_id: &str) -> Option<PathBuf> {
    CursorInstall::from_plugin_id(plugin_id).and_then(resolve_cursor_state_db_for)
}

/// Default stable DB (CLI / legacy callers).
pub fn resolve_cursor_state_db() -> Option<PathBuf> {
    resolve_cursor_state_db_for(CursorInstall::Stable).or_else(|| {
        resolve_cursor_state_db_for(CursorInstall::Nightly)
    })
}

fn read_sqlite_value(db_path: &Path, key: &str) -> Option<String> {
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
    let mut stmt = conn
        .prepare("SELECT value FROM ItemTable WHERE key = ?1 LIMIT 1")
        .ok()?;
    let mut rows = stmt.query_map([key], |row| row.get::<_, String>(0)).ok()?;
    let row = rows.next()?.ok()?;
    let trimmed = row.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

pub fn cursor_state_db_has_auth(db_path: &Path) -> bool {
    let readable = |key| read_sqlite_value(db_path, key).is_some_and(|v| !is_encrypted_auth_value(&v));
    readable(ACCESS_KEY) || readable(REFRESH_KEY)
}

/// Cursor 3.2x+ stores the desktop app's own tokens in `state.vscdb` as
/// `cursor-safe-storage:v1:<base64>` (Electron `safeStorage`). That is ciphertext,
/// not a token, and sending it to the API is rejected as "not logged in".
const ENCRYPTED_AUTH_PREFIX: &str = "cursor-safe-storage:";

pub fn is_encrypted_auth_value(value: &str) -> bool {
    value.trim_start().starts_with(ENCRYPTED_AUTH_PREFIX)
}

/// `agent login` (Cursor CLI) writes plaintext `accessToken` / `refreshToken` here,
/// next to the desktop app's data. It is the readable source when `state.vscdb`
/// holds ciphertext. Stable Cursor only: the CLI login is not tied to Nightly.
/// On Linux (case-sensitive), `agent login` writes lowercase `~/.config/cursor/auth.json`,
/// while macOS/Windows use `Cursor/auth.json`.
const CLI_AUTH_APP_DIR_NAMES: [&str; 2] = ["Cursor", "cursor"];

pub fn resolve_cursor_cli_auth_file() -> Option<PathBuf> {
    resolve_cursor_cli_auth_file_in_roots(&platform_roots())
}

fn resolve_cursor_cli_auth_file_in_roots(roots: &[PathBuf]) -> Option<PathBuf> {
    roots
        .iter()
        .flat_map(|root| {
            CLI_AUTH_APP_DIR_NAMES
                .iter()
                .map(move |dir| root.join(dir).join("auth.json"))
        })
        .find(|p| p.is_file())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expand_home_handles_windows_separator() {
        let home = dirs::home_dir().expect("home dir");
        let expanded = expand_home(r"~\AppData\Roaming\Cursor\User\globalStorage\state.vscdb");
        assert_eq!(
            expanded,
            home.join(r"AppData\Roaming\Cursor\User\globalStorage\state.vscdb")
        );
    }

    #[test]
    fn stable_and_nightly_resolve_to_distinct_linux_paths() {
        let stable = resolve_cursor_state_db_for(CursorInstall::Stable).map(|p| p.to_string_lossy().to_string());
        let nightly = resolve_cursor_state_db_for(CursorInstall::Nightly).map(|p| p.to_string_lossy().to_string());
        let stable_path = expand_home("~/.config/Cursor/User/globalStorage/state.vscdb");
        let nightly_path = expand_home("~/.config/Cursor Nightly/User/globalStorage/state.vscdb");
        if stable_path.is_file() {
            assert_eq!(stable.as_deref(), Some(stable_path.to_string_lossy().as_ref()));
        }
        if nightly_path.is_file() {
            assert_eq!(nightly.as_deref(), Some(nightly_path.to_string_lossy().as_ref()));
        }
        if stable.is_some() && nightly.is_some() {
            assert_ne!(stable, nightly);
        }
    }

    #[test]
    fn stable_override_never_aliases_nightly() {
        let root = tempfile::tempdir().expect("create test root");
        let stable = root.path().join("Cursor").join(STATE_DB_SUFFIX);
        let nightly = root.path().join("Cursor Nightly").join(STATE_DB_SUFFIX);
        let custom = root.path().join("custom-stable.vscdb");
        std::fs::create_dir_all(stable.parent().unwrap()).unwrap();
        std::fs::write(&stable, b"fixture stable").unwrap();
        std::fs::write(&custom, b"fixture override").unwrap();
        let roots = [root.path().to_path_buf()];
        assert_eq!(resolve_cursor_state_db_in_roots(CursorInstall::Stable, Some(&custom), &roots), Some(custom.clone()));
        assert_eq!(resolve_cursor_state_db_in_roots(CursorInstall::Nightly, Some(&custom), &roots), None);
        std::fs::create_dir_all(nightly.parent().unwrap()).unwrap();
        std::fs::write(&nightly, b"fixture nightly").unwrap();
        assert_eq!(resolve_cursor_state_db_in_roots(CursorInstall::Nightly, Some(&custom), &roots), Some(nightly));
        let missing = root.path().join("missing.vscdb");
        assert_eq!(resolve_cursor_state_db_in_roots(CursorInstall::Stable, Some(&missing), &roots), Some(stable));
    }

    #[test]
    fn from_plugin_id_maps_both_providers() {
        assert_eq!(
            CursorInstall::from_plugin_id("cursor"),
            Some(CursorInstall::Stable)
        );
        assert_eq!(
            CursorInstall::from_plugin_id("cursor-nightly"),
            Some(CursorInstall::Nightly)
        );
        assert_eq!(CursorInstall::from_plugin_id("claude"), None);
    }

    #[test]
    fn detects_cursor_encrypted_auth_values() {
        assert!(is_encrypted_auth_value("cursor-safe-storage:v1:AAAA"));
        assert!(is_encrypted_auth_value("  cursor-safe-storage:v1:AAAA"));
        // A real JWT and an empty value are not ciphertext.
        assert!(!is_encrypted_auth_value("eyJhbGciOiJIUzI1NiJ9.e30.sig"));
        assert!(!is_encrypted_auth_value(""));
    }

    #[test]
    fn resolves_lowercase_linux_cli_auth_file() {
        let root = tempfile::tempdir().expect("create test root");
        let lowercase_dir = root.path().join("cursor");
        let auth_file = lowercase_dir.join("auth.json");
        let fixture = r#"{"accessToken":"tok"}"#;
        std::fs::create_dir_all(&lowercase_dir).expect("create lowercase cursor dir");
        std::fs::write(&auth_file, fixture).expect("write auth.json");

        let found = resolve_cursor_cli_auth_file_in_roots(&[root.path().to_path_buf()])
            .expect("find the Cursor CLI auth file");
        // NTFS and default APFS can resolve the same file through either spelling.
        assert_eq!(std::fs::read_to_string(found).expect("read auth.json"), fixture);
    }

    #[test]
    fn setup_discovery_includes_cli_only_stable_without_borrowing_it_for_nightly() {
        let root = tempfile::tempdir().unwrap();
        let roots = [root.path().to_path_buf()];
        assert!(!setup_in_roots(CursorInstall::Stable, None, &roots));
        assert!(!setup_in_roots(CursorInstall::Nightly, None, &roots));
        let cli = root.path().join("Cursor/auth.json");
        std::fs::create_dir_all(cli.parent().unwrap()).unwrap();
        std::fs::write(&cli, r#"{"refreshToken":"synthetic-cli-token"}"#).unwrap();
        assert!(setup_in_roots(CursorInstall::Stable, None, &roots));
        assert!(!setup_in_roots(CursorInstall::Nightly, None, &roots));
        let nightly = root.path().join("Cursor Nightly").join(STATE_DB_SUFFIX);
        std::fs::create_dir_all(nightly.parent().unwrap()).unwrap();
        std::fs::write(&nightly, []).unwrap();
        assert!(setup_in_roots(CursorInstall::Nightly, None, &roots));
        std::fs::remove_file(cli).unwrap();
        assert!(!setup_in_roots(CursorInstall::Stable, None, &roots));
        assert!(setup_in_roots(CursorInstall::Nightly, None, &roots));
    }
}

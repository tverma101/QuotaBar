//! Provider data roots. Search order belongs to each provider; these helpers don't regroup it.

use crate::host;
use std::path::{Path, PathBuf};

/// The actual Roaming known folder wins over a stale process APPDATA value.
pub fn roaming_app_data() -> PathBuf {
    host::host()
        .roaming_app_data()
        .or_else(|| env_path("APPDATA"))
        .unwrap_or_else(|| super::home().join("AppData/Roaming"))
}

/// Local provider overrides retain process/host environment precedence.
pub fn local_app_data() -> PathBuf {
    env_path("LOCALAPPDATA")
        .or_else(|| host::host().local_app_data())
        .unwrap_or_else(|| super::home().join("AppData/Local"))
}

fn env_path(name: &str) -> Option<PathBuf> {
    host::env_var(name)
        .filter(|value| !value.trim().is_empty())
        .map(PathBuf::from)
}

/// CLI data roots use XDG even on macOS and Windows. Only Windows needs persisted host overrides;
/// macOS keeps the process environment used by its history change detector.
pub fn xdg_data_home() -> PathBuf {
    #[cfg(windows)]
    let configured = env_path("XDG_DATA_HOME");
    #[cfg(not(windows))]
    let configured = std::env::var_os("XDG_DATA_HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from);
    configured.unwrap_or_else(|| super::home().join(".local/share"))
}

/// Primary Electron/VS Code application root; compatibility search is provider-specific.
pub fn platform_app_support() -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        super::home().join("Library/Application Support")
    }
    #[cfg(windows)]
    {
        roaming_app_data()
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| super::home().join(".config"))
    }
}

/// Match the Windows plugin's firstExistingAppSupport candidates. Callers pass fixed relative paths.
pub(crate) fn app_support_candidates_for(
    home: &Path,
    roaming: &Path,
    relative: &str,
) -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    for root in [
        roaming.to_path_buf(),
        home.join("AppData/Roaming"),
        home.join(".config"),
        home.join("Library/Application Support"),
    ] {
        let path = root.join(relative);
        if !candidates.contains(&path) {
            candidates.push(path);
        }
    }
    candidates
}

/// Preserve filename priority: for each Unix config filename, try its first existing Windows
/// App Support counterpart and then the original file. An existing primary native file is updated
/// in place on save; a fresh install retains the Unix save path.
pub(crate) fn config_paths_for(
    home: &Path,
    windows: bool,
    roaming: &Path,
    config_paths: &[&str],
) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    for configured in config_paths {
        if let Some(relative) = configured.strip_prefix("~/.config/").filter(|_| windows) {
            if let Some(path) = app_support_candidates_for(home, roaming, relative)
                .into_iter()
                .find(|path| path.exists())
            {
                if !paths.contains(&path) {
                    paths.push(path);
                }
            }
        }
        let path = match configured.strip_prefix("~/") {
            Some(relative) => home.join(relative),
            None => PathBuf::from(configured),
        };
        if !paths.contains(&path) {
            paths.push(path);
        }
    }
    paths
}

/// Delete also removes shadowed compatibility files so they cannot restore a key after removal.
pub(crate) fn config_delete_paths_for(
    home: &Path,
    windows: bool,
    roaming: &Path,
    config_paths: &[&str],
) -> Vec<PathBuf> {
    if !windows {
        return Vec::new();
    }
    let mut paths = Vec::new();
    for configured in config_paths {
        if let Some(relative) = configured.strip_prefix("~/.config/") {
            for candidate in app_support_candidates_for(home, roaming, relative) {
                if !paths.contains(&candidate) {
                    paths.push(candidate);
                }
            }
        }
    }
    paths
}

#[cfg(test)]
mod tests;

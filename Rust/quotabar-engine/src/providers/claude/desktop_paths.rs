//! Desktop history locations only. These paths grant no access to Desktop authentication.

use std::path::{Path, PathBuf};

/// The established Windows desktop layouts, including both packaged-install locations.
/// Shared with the retained Windows native scanner until its provider cutover.
pub fn windows_desktop_roots(roaming: Option<&Path>, local: Option<&Path>) -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Some(local) = local {
        roots.push(local.join("Claude-Data/claude_pzs8sxrjxfjjc"));
        roots.push(local.join("Packages/Claude_pzs8sxrjxfjjc/LocalCache/Roaming/Claude"));
    }
    if let Some(roaming) = roaming {
        roots.push(roaming.join("Claude"));
    }
    roots
}

pub(super) fn for_home(home: &Path) -> Vec<PathBuf> {
    #[cfg(windows)]
    {
        windows_desktop_roots(
            Some(&home.join("AppData/Roaming")),
            Some(&home.join("AppData/Local")),
        )
    }
    #[cfg(not(windows))]
    {
        vec![home.join("Library/Application Support/Claude")]
    }
}

pub(super) fn live(home: &Path) -> Vec<PathBuf> {
    #[cfg(windows)]
    {
        let _ = home;
        windows_live_roots()
    }
    #[cfg(not(windows))]
    {
        for_home(home)
    }
}

#[cfg(any(windows, test))]
fn windows_live_roots() -> Vec<PathBuf> {
    // The native desktop scanner uses the actual Local known folder. Other providers may
    // intentionally honor LOCALAPPDATA first, so keep Claude's precedence here.
    let local = crate::host::host()
        .local_app_data()
        .unwrap_or_else(crate::paths::local_app_data);
    windows_desktop_roots(Some(&crate::paths::roaming_app_data()), Some(&local))
}

#[cfg(test)]
mod tests;

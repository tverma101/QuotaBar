//! Ordered Copilot editor and GitHub CLI configuration candidates.

use super::auth::CopilotAuthStore;
use std::path::{Path, PathBuf};

pub(super) fn auth_paths_for(
    home: &Path,
    windows: bool,
    local: &Path,
    roaming: &Path,
    app_data: &Path,
    gh_override: Option<&str>,
) -> CopilotAuthStore {
    let mut editor_roots = Vec::new();
    if windows {
        editor_roots.push(local.join("github-copilot"));
    }
    editor_roots.push(home.join(".config/github-copilot"));
    let editor_paths = editor_roots
        .into_iter()
        .flat_map(|root| [root.join("apps.json"), root.join("hosts.json")])
        .collect();
    // This is a Windows compatibility addition. macOS retains its original fixed CLI path.
    let gh_override = gh_override
        .map(str::trim)
        .filter(|raw| windows && !raw.is_empty());
    let gh_hosts_paths = match gh_override {
        Some(raw) => {
            let root = if raw == "~" {
                home.to_path_buf()
            } else if let Some(relative) =
                raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\"))
            {
                home.join(relative)
            } else {
                PathBuf::from(raw)
            };
            vec![root.join("hosts.yml")]
        }
        None => {
            let mut candidates = Vec::new();
            if windows {
                candidates.push(roaming.join("GitHub CLI/hosts.yml"));
            }
            candidates.push(home.join(".config/gh/hosts.yml"));
            candidates
        }
    };
    CopilotAuthStore {
        editor_paths,
        gh_hosts_paths,
        require_gh_account: gh_override.is_some(),
        windows_discovery: windows,
        state_path: windows.then(|| {
            app_data
                .join("plugins_data")
                .join("copilot")
                .join("auth.json")
        }),
    }
}

#[cfg(test)]
mod tests;

//! Devin's credential and history searches deliberately have different Windows ordering.

use crate::{host, paths};
use std::io;
use std::path::{Path, PathBuf};

pub(super) fn auth_locations_for(
    home: &Path,
    windows: bool,
    xdg: &Path,
    support: &Path,
    local: &Path,
) -> (Vec<PathBuf>, Vec<PathBuf>) {
    if !windows {
        return (
            vec![
                xdg.join("devin/credentials.toml"),
                xdg.join("cognition/credentials.toml"),
            ],
            ["Devin", "Devin - Next", "Windsurf"]
                .map(|app| support.join(app).join("User/globalStorage/state.vscdb"))
                .into(),
        );
    }
    // firstExistingAppSupport's entire compatibility chain precedes the CLI fallbacks, matching
    // the Windows plugin. The first existing credentials file remains authoritative.
    let mut credentials =
        paths::app_support_candidates_for(home, support, "devin/credentials.toml");
    // The plugin checks both Local app names before its interleaved legacy list below.
    credentials.extend([
        local.join("devin/credentials.toml"),
        local.join("cognition/credentials.toml"),
    ]);
    credentials.extend([
        home.join(".local/share/devin/credentials.toml"),
        home.join("AppData/Local/devin/credentials.toml"),
        home.join(".local/share/cognition/credentials.toml"),
        home.join("AppData/Local/cognition/credentials.toml"),
    ]);
    let mut unique = Vec::new();
    for candidate in credentials {
        if !unique.contains(&candidate) {
            unique.push(candidate);
        }
    }
    let state = ["Devin", "Devin - Next", "Windsurf"]
        .map(|app| {
            let relative = format!("{app}/User/globalStorage/state.vscdb");
            let candidates = paths::app_support_candidates_for(home, support, &relative);
            candidates
                .iter()
                .find(|path| path.exists())
                .unwrap_or(&candidates[0])
                .clone()
        })
        .into();
    (unique, state)
}

pub(super) fn live_history_locations() -> io::Result<(PathBuf, Option<PathBuf>)> {
    let home = paths::home();
    #[cfg(windows)]
    let xdg = host::env_var("XDG_DATA_HOME")
        .filter(|raw| !raw.trim().is_empty())
        .map(PathBuf::from);
    #[cfg(not(windows))]
    let xdg = Some(paths::xdg_data_home());
    let roaming = host::env_var("APPDATA")
        .filter(|raw| !raw.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(paths::roaming_app_data);
    history_locations_for(
        &home,
        cfg!(windows),
        xdg.as_deref(),
        &roaming,
        &paths::local_app_data(),
    )
}

fn history_locations_for(
    home: &Path,
    windows: bool,
    xdg: Option<&Path>,
    roaming: &Path,
    local: &Path,
) -> io::Result<(PathBuf, Option<PathBuf>)> {
    let fallback = xdg
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".local/share"));
    let roots = if windows {
        super::history_source::data_roots(
            xdg.map(Path::to_path_buf),
            Some(roaming.into()),
            Some(home.into()),
            Some(local.into()),
        )
    } else {
        vec![fallback.clone()]
    };
    // Visit the normal root even after its sources disappear, clearing stale session checkpoints.
    let cli =
        super::history_source::locate_cli(roots)?.unwrap_or_else(|| fallback.join("devin/cli"));
    Ok((cli.join("transcripts"), Some(cli.join("sessions.db"))))
}

#[cfg(test)]
mod tests;

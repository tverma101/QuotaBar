//! Common Devin CLI history discovery for the native engine and the Windows bridge.

use std::io;
use std::path::PathBuf;

pub fn data_roots(
    xdg: Option<PathBuf>,
    roaming: Option<PathBuf>,
    home: Option<PathBuf>,
    local: Option<PathBuf>,
) -> Vec<PathBuf> {
    [
        xdg,
        roaming,
        home.map(|path| path.join(".local/share")),
        local,
    ]
    .into_iter()
    .flatten()
    .collect()
}

/// Select one CLI directory; never combine independent roots. Search order matters within a
/// source type, but measured session data takes precedence over legacy exports in any root.
pub fn locate_cli(roots: impl IntoIterator<Item = PathBuf>) -> io::Result<Option<PathBuf>> {
    let mut transcripts = None;
    for root in roots {
        let cli = root.join("devin/cli");
        if cli.join("sessions.db").try_exists()? || cli.join("sessions").try_exists()? {
            return Ok(Some(cli));
        }
        if transcripts.is_none() && cli.join("transcripts").try_exists()? {
            transcripts = Some(cli);
        }
    }
    Ok(transcripts)
}

#[cfg(test)]
mod tests {
    use super::locate_cli;
    use std::fs;

    #[test]
    fn measured_sessions_outrank_exports_but_earliest_measured_root_wins() {
        let temp = tempfile::tempdir().unwrap();
        let xdg = temp.path().join("XDG Data");
        let roaming = temp.path().join("Redirected Roaming");
        let home = temp.path().join("User Data");
        let roots = [xdg.clone(), roaming.clone(), home.clone()];
        assert_eq!(locate_cli(roots.clone()).unwrap(), None);

        let exported = xdg.join("devin/cli");
        fs::create_dir_all(exported.join("transcripts")).unwrap();
        assert_eq!(locate_cli(roots.clone()).unwrap(), Some(exported));

        let later = home.join("devin/cli");
        fs::create_dir_all(later.join("sessions")).unwrap();
        assert_eq!(locate_cli(roots.clone()).unwrap(), Some(later));

        let earlier = roaming.join("devin/cli");
        fs::create_dir_all(&earlier).unwrap();
        fs::write(earlier.join("sessions.db"), "").unwrap();
        assert_eq!(locate_cli(roots).unwrap(), Some(earlier));
    }
}

//! OpenCode history discovery shared by the Windows card, daily scanner and Token Speed.
use std::collections::HashSet;
use std::path::{Path, PathBuf};

// Windows history uses the same ordered roots in the native daily scanner and the Go plugin.
// Credential lookup stays anchored on the single primary root in the plugin.
pub fn windows_history_dirs(
    explicit: Option<&str>,
    xdg: Option<&Path>,
    home: Option<&Path>,
    local_data: Option<&Path>,
    additional: Option<&str>,
) -> Result<Vec<PathBuf>, &'static str> {
    fn directory_exists(path: &Path) -> Result<bool, &'static str> {
        match path.metadata() {
            Ok(metadata) if metadata.is_dir() => Ok(true),
            Ok(_) => Err("OpenCode history root is not a directory"),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(_) => Err("OpenCode history directory could not be inspected"),
        }
    }
    let mut roots = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |path: PathBuf| -> Result<(), &'static str> {
        if directory_exists(&path)? {
            // Keep the original spelling for the scanner, but suppress directory aliases.
            let identity = path
                .canonicalize()
                .map_err(|_| "OpenCode history directory could not be resolved")?;
            if seen.insert(identity) {
                roots.push(path);
            }
        }
        Ok(())
    };
    if let Some(explicit) = explicit.map(str::trim).filter(|value| !value.is_empty()) {
        let literal = if explicit == "~" {
            home.map(Path::to_path_buf)
                .unwrap_or_else(|| PathBuf::from(explicit))
        } else if let Some(relative) = explicit
            .strip_prefix("~/")
            .or_else(|| explicit.strip_prefix("~\\"))
        {
            home.map(|path| path.join(relative))
                .unwrap_or_else(|| PathBuf::from(explicit))
        } else {
            PathBuf::from(explicit)
        };
        let literal_exists = directory_exists(&literal);
        if literal_exists == Ok(true) {
            // A comma can be part of an ordinary directory name. The literal wins.
            push(literal)?;
        } else {
            // Legacy native history accepted comma-separated OPENCODE_DATA_DIR. Retain
            // it only when every entry is an existing absolute directory. Never use
            // these legacy extra roots to obtain Go credentials.
            let legacy: Vec<_> = explicit
                .split(',')
                .map(str::trim)
                .map(PathBuf::from)
                .collect();
            if legacy.len() > 1 && legacy.iter().all(|path| path.is_absolute()) {
                // A list of drive-qualified Windows paths is not itself a valid filename.
                // Check its components before interpreting a literal-path metadata error.
                let available = legacy
                    .iter()
                    .map(|path| directory_exists(path))
                    .collect::<Result<Vec<_>, _>>()?;
                if available.into_iter().all(|exists| exists) {
                    for path in legacy {
                        push(path)?;
                    }
                }
            } else {
                literal_exists?;
            }
        }
    } else if let Some(xdg) = xdg {
        // An explicit XDG root takes precedence; don't look in another profile.
        if !xdg.is_absolute() {
            return Err("OpenCode XDG data directory must be an absolute path");
        }
        push(xdg.join("opencode"))?;
    } else {
        if let Some(home) = home {
            push(home.join(".local").join("share").join("opencode"))?;
        }
        if let Some(local_data) = local_data {
            push(local_data.join("opencode"))?;
        }
    }

    // These are history-only profile directories, as in the shared Token Speed engine.
    let additional: Vec<_> = additional
        .unwrap_or_default()
        .split([',', '\n'])
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .collect();
    if additional.iter().any(|path| !path.is_absolute()) {
        return Err("OpenCode additional history directories must be absolute paths");
    }
    for path in additional {
        push(path)?;
    }
    Ok(roots)
}

/// Resolve a relative database name against the primary data folder, never a fallback history.
pub fn database_override(raw: Option<&str>, primary: &Path) -> Option<PathBuf> {
    let value = raw
        .map(str::trim)
        .filter(|v| !v.is_empty() && *v != ":memory:")?;
    let path = primary.join(crate::paths::expand_home(value));
    path.is_file().then_some(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn existing_non_directory_roots_are_errors_and_missing_roots_stay_empty() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        let data = home.join(".local/share/opencode");
        assert!(windows_history_dirs(None, None, Some(home), None, None)
            .unwrap()
            .is_empty());
        std::fs::create_dir_all(data.parent().unwrap()).unwrap();
        std::fs::write(&data, []).unwrap();
        assert!(windows_history_dirs(None, None, Some(home), None, None).is_err());
        assert!(windows_history_dirs(data.to_str(), None, Some(home), None, None).is_err());
        assert!(windows_history_dirs(None, None, None, None, data.to_str()).is_err());
    }

    #[test]
    fn resolves_custom_files_without_consulting_other_profiles() {
        let root = tempfile::tempdir().unwrap();
        let db = root.path().join("custom #1.sqlite");
        std::fs::write(&db, []).unwrap();
        assert_eq!(
            database_override(Some("custom #1.sqlite"), root.path()),
            Some(db.clone())
        );
        assert_eq!(
            database_override(db.to_str(), &root.path().join("absent")),
            Some(db)
        );
        assert_eq!(database_override(Some(":memory:"), root.path()), None);
        assert_eq!(database_override(Some("absent.sqlite"), root.path()), None);
    }
}

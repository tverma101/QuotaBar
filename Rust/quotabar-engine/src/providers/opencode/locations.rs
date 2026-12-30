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
    let mut roots = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |path: PathBuf| {
        if path.is_dir() {
            // Keep the original spelling for the scanner, but suppress directory aliases.
            let identity = path.canonicalize().unwrap_or_else(|_| path.clone());
            if seen.insert(identity) {
                roots.push(path);
            }
        }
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
        if literal.is_dir() {
            // A comma can be part of an ordinary directory name. The literal wins.
            push(literal);
        } else {
            // Legacy native history accepted comma-separated OPENCODE_DATA_DIR. Retain
            // it only when every entry is an existing absolute directory. Never use
            // these legacy extra roots to obtain Go credentials.
            let legacy: Vec<_> = explicit
                .split(',')
                .map(str::trim)
                .map(PathBuf::from)
                .collect();
            if legacy.len() > 1
                && legacy
                    .iter()
                    .all(|path| path.is_absolute() && path.is_dir())
            {
                for path in legacy {
                    push(path);
                }
            }
        }
    } else if let Some(xdg) = xdg {
        // An explicit XDG root takes precedence; don't look in another profile.
        if !xdg.is_absolute() {
            return Err("OpenCode XDG data directory must be an absolute path");
        }
        push(xdg.join("opencode"));
    } else {
        if let Some(home) = home {
            push(home.join(".local").join("share").join("opencode"));
        }
        if let Some(local_data) = local_data {
            push(local_data.join("opencode"));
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
        push(path);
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

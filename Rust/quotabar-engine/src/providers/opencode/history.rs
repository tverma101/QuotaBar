//! Provider history discovery. Compatibility roots never participate in credential lookup.

use super::{auth, Config};
use std::path::{Path, PathBuf};

pub(super) fn databases(
    config: &Config,
    home: &Path,
    primary: &Path,
) -> Result<Vec<PathBuf>, auth::AuthError> {
    #[cfg(windows)]
    {
        windows_databases(
            config,
            home,
            primary,
            &crate::paths::local_app_data(),
            &crate::host::env_var,
        )
    }
    #[cfg(not(windows))]
    {
        let _ = home;
        auth::history_databases(primary, &config.additional_history_directories)
    }
}

#[cfg(any(windows, test))]
fn windows_databases(
    config: &Config,
    home: &Path,
    primary: &Path,
    local: &Path,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<Vec<PathBuf>, auth::AuthError> {
    use super::locations;
    let invalid = |message: &str| auth::AuthError::CredentialsUnreadable(message.into());
    let configured = config
        .data_directory
        .as_deref()
        .map(|path| {
            path.to_str()
                .ok_or_else(|| invalid("OpenCode data directory must be valid Unicode"))
        })
        .transpose()?;
    let explicit = environment("OPENCODE_DATA_DIR");
    let xdg = environment("XDG_DATA_HOME");
    let additional = environment("QUOTABAR_OPENCODE_HISTORY_DIRS");
    let mut roots = locations::windows_history_dirs(
        configured.or(explicit.as_deref()),
        xdg.as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(Path::new),
        Some(home),
        Some(local),
        additional.as_deref(),
    )
    .map_err(invalid)?;
    if config
        .additional_history_directories
        .iter()
        .any(|path| !path.is_absolute())
    {
        return Err(invalid(
            "OpenCode additional history directories must be absolute paths",
        ));
    }
    roots.extend(config.additional_history_directories.iter().cloned());
    let mut files = match roots.split_first() {
        Some((first, rest)) => auth::history_databases(first, rest)?,
        None => Vec::new(),
    };
    // Relative custom filenames are anchored to the credential profile, never a history fallback.
    if let Some(database) =
        locations::database_override(environment("OPENCODE_DB").as_deref(), primary)
    {
        let canonical = database
            .canonicalize()
            .map_err(|error| invalid(&error.to_string()))?;
        files.push(canonical);
    }
    auth::unique_databases(files)
}

/// Probe the same credential sources and hosted-usage filter as refresh, without network access.
pub(super) fn has_setup(
    primary: &Path,
    app_data: &Path,
    home: &Path,
    databases: impl FnOnce() -> Result<Vec<PathBuf>, auth::AuthError>,
) -> bool {
    if auth::load_auth_file_keys(primary)
        .map(|keys| !keys.is_empty())
        .unwrap_or(true)
        || auth::load_saved_keys(app_data)
            .map(|keys| !keys.is_empty())
            .unwrap_or(true)
    {
        return true;
    }
    let extra_providers = match super::sources::extra_provider_ids(home) {
        Ok(providers) => providers,
        Err(_) => return true,
    };
    databases()
        .map(|files| {
            files.iter().any(|path| {
                auth::database_has_hosted_usage(path, &extra_providers).unwrap_or(false)
            })
        })
        .unwrap_or(true)
}

#[cfg(test)]
mod tests;

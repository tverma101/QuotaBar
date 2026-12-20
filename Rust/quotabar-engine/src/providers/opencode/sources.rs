//! Owner-local extra OpenCode `providerID` configuration shared by the app and CLI.

use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::fs::File;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

const LIMIT: u64 = 65_536;
const MAX_PROVIDER_LEN: usize = 128;
pub const BUILTIN_PROVIDER_IDS: [&str; 2] = ["opencode-go", "opencode"];

#[derive(Serialize, Deserialize)]
struct Config {
    version: u32,
    providers: Vec<String>,
}

fn config_file(home: &Path) -> PathBuf {
    home.join(".quotabar/opencode-history.json")
}

/// Validates one OpenCode `providerID` for safe storage and SQL literal formatting.
pub fn is_valid_provider_id(value: &str) -> bool {
    let mut bytes = value.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    value.len() <= MAX_PROVIDER_LEN
        && first.is_ascii_alphanumeric()
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'/' | b'-'))
}

/// Normalizes a slice of extra provider IDs: validates each entry, drops built-ins, deduplicates,
/// and sorts so caches and SQL statements stay deterministic.
pub fn normalize_provider_ids(values: &[String]) -> io::Result<Vec<String>> {
    let mut unique = BTreeSet::new();
    for value in values {
        if !is_valid_provider_id(value) {
            return Err(invalid(
                "Enter a valid OpenCode provider ID (letters, digits, '.', '_', ':', '/', or '-').",
            ));
        }
        if !BUILTIN_PROVIDER_IDS.contains(&value.as_str()) {
            unique.insert(value.clone());
        }
    }
    Ok(unique.into_iter().collect())
}

/// Loads extra OpenCode `providerID`s from `~/.quotabar/opencode-history.json`.
/// Returns an empty list when the file does not exist; fails loudly on malformed settings.
pub fn extra_provider_ids(home: &Path) -> io::Result<Vec<String>> {
    let file = match File::open(config_file(home)) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let mut bytes = Vec::new();
    file.take(LIMIT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > LIMIT {
        return Err(invalid("OpenCode history settings are too large."));
    }
    let settings: Config = serde_json::from_slice(&bytes).map_err(io::Error::other)?;
    if settings.version != 1 {
        return Err(invalid("Invalid OpenCode history settings version."));
    }
    normalize_provider_ids(&settings.providers)
}

/// Formats the built-in plus extra tracked `providerID`s as a SQL `IN (...)` tuple.
/// Every entry is validated against `is_valid_provider_id` before interpolation.
pub fn provider_list_sql(extra: &[String]) -> String {
    let mut sql = String::from("('opencode-go','opencode'");
    for provider in extra {
        if is_valid_provider_id(provider) && !BUILTIN_PROVIDER_IDS.contains(&provider.as_str()) {
            sql.push_str(",'");
            sql.push_str(provider);
            sql.push('\'');
        }
    }
    sql.push(')');
    sql
}

/// Returns true if `value` is a built-in hosted OpenCode provider or in `extra`.
pub fn is_tracked_provider(value: &str, extra: &[String]) -> bool {
    BUILTIN_PROVIDER_IDS.contains(&value) || extra.iter().any(|entry| entry == value)
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_config_returns_empty_and_default_sql() {
        let home = tempfile::tempdir().unwrap();
        let extra = extra_provider_ids(home.path()).unwrap();
        assert!(extra.is_empty());
        assert_eq!(provider_list_sql(&extra), "('opencode-go','opencode')");
        assert!(is_tracked_provider("opencode-go", &extra));
        assert!(is_tracked_provider("opencode", &extra));
        assert!(!is_tracked_provider("subq", &extra));
    }

    #[test]
    fn reads_normalizes_and_formats_extra_providers() {
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join(".quotabar");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("opencode-history.json"),
            r#"{"version":1,"providers":["subq","opencode","acme-gw:v2","subq"]}"#,
        )
        .unwrap();
        let extra = extra_provider_ids(home.path()).unwrap();
        assert_eq!(extra, vec!["acme-gw:v2", "subq"]);
        assert_eq!(
            provider_list_sql(&extra),
            "('opencode-go','opencode','acme-gw:v2','subq')"
        );
        assert!(is_tracked_provider("subq", &extra));
        assert!(!is_tracked_provider("anthropic", &extra));
    }

    #[test]
    fn rejects_invalid_provider_ids_and_malformed_files() {
        for bad in ["", "-subq", "subq' OR 1=1", "has space", "subq\n"] {
            assert!(!is_valid_provider_id(bad), "expected invalid: {bad:?}");
        }
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join(".quotabar");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("opencode-history.json"),
            r#"{"version":1,"providers":["bad'id"]}"#,
        )
        .unwrap();
        assert!(extra_provider_ids(home.path()).is_err());

        std::fs::write(
            dir.join("opencode-history.json"),
            r#"{"version":2,"providers":[]}"#,
        )
        .unwrap();
        assert!(extra_provider_ids(home.path()).is_err());

        std::fs::write(dir.join("opencode-history.json"), "{").unwrap();
        assert!(extra_provider_ids(home.path()).is_err());

        std::fs::write(
            dir.join("opencode-history.json"),
            format!(
                r#"{{"version":1,"providers":["subq"]}}{}"#,
                " ".repeat(65_536)
            ),
        )
        .unwrap();
        assert!(extra_provider_ids(home.path()).is_err());
    }
}

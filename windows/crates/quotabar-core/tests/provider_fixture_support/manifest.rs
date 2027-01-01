//! Manifest parsing and validation for shared provider fixtures.

use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeSet;
use std::fs;
use std::path::{Component, Path, PathBuf};

pub const SCHEMA_VERSION: u32 = 1;
pub const BLESS_ENV: &str = "QUOTABAR_BLESS_PROVIDER_FIXTURES";
pub const ALLOWED_CATEGORIES: &[&str] = &[
    "happy-path",
    "missing",
    "corrupt",
    "truncated",
    "malformed",
    "timestamp-boundary",
    "rotation",
    "empty",
];
pub const HERMES_REQUIRED_CATEGORIES: &[&str] = &[
    "happy-path",
    "missing",
    "corrupt",
    "truncated",
    "malformed",
    "timestamp-boundary",
    "rotation",
    "empty",
];

pub fn bless_enabled() -> bool {
    std::env::var(BLESS_ENV).is_ok_and(|value| value == "1")
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FixtureManifest {
    pub schema_version: u32,
    pub provider: String,
    pub display_name: String,
    pub description: String,
    pub categories: Vec<String>,
    pub now: f64,
    pub home_env: String,
    pub inputs: Vec<FixtureInput>,
    pub expected: String,
    #[serde(default)]
    pub legacy_expected: Option<String>,
    #[serde(default)]
    pub legacy_differences: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "kebab-case", deny_unknown_fields)]
pub enum FixtureInput {
    SqliteSql {
        target: String,
        #[serde(default)]
        sql: Option<String>,
        #[serde(default)]
        source: Option<String>,
    },
    WriteText {
        target: String,
        text: String,
    },
    Truncate {
        target: String,
        bytes: u64,
    },
    Remove {
        target: String,
    },
}

#[derive(Debug)]
pub struct FixtureCase {
    pub id: String,
    pub manifest_dir: PathBuf,
    pub manifest: FixtureManifest,
    pub expected: Value,
    pub legacy_expected: Option<Value>,
}

pub fn safe_relative_path(value: &str, what: &str) -> Result<PathBuf, String> {
    if value.trim().is_empty() || value.contains('\\') || value.contains(':') {
        return Err(format!(
            "{what} must be a relative forward-slash path: {value:?}"
        ));
    }
    let path = Path::new(value);
    if path.is_absolute() {
        return Err(format!("{what} must be relative: {value:?}"));
    }
    let mut safe = PathBuf::new();
    for component in path.components() {
        match component {
            Component::Normal(part) => safe.push(part),
            Component::CurDir => {}
            _ => return Err(format!("{what} escapes its directory: {value:?}")),
        }
    }
    if safe.as_os_str().is_empty() {
        return Err(format!("{what} is empty: {value:?}"));
    }
    Ok(safe)
}

pub fn load_case(
    manifest_dir: &Path,
    provider_dir_name: &str,
    id: String,
) -> Result<FixtureCase, String> {
    let manifest_path = manifest_dir.join("fixture.json");
    let text = fs::read_to_string(&manifest_path).map_err(|error| {
        format!(
            "{}: cannot read fixture.json: {error}",
            manifest_dir.display()
        )
    })?;
    let manifest: FixtureManifest = serde_json::from_str(&text)
        .map_err(|error| format!("{}: invalid fixture.json: {error}", manifest_dir.display()))?;
    validate_manifest(&manifest, manifest_dir, provider_dir_name)
        .map_err(|error| format!("{}: {error}", manifest_dir.display()))?;

    let expected_path = manifest_dir.join(&manifest.expected);
    let expected = match fs::read_to_string(&expected_path) {
        Ok(text) => {
            let value: Value = serde_json::from_str(&text).map_err(|error| {
                format!(
                    "{}: invalid expected golden: {error}",
                    manifest_dir.display()
                )
            })?;
            if !value.is_object() {
                return Err(format!(
                    "{}: expected golden must be a JSON object",
                    manifest_dir.display()
                ));
            }
            value
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound && bless_enabled() => {
            // Bless mode can create a new case's golden on its first run.
            Value::Null
        }
        Err(error) => {
            return Err(format!(
                "{}: cannot read expected golden: {error}",
                manifest_dir.display()
            ));
        }
    };

    let legacy_expected = match &manifest.legacy_expected {
        Some(relative) => {
            let path = manifest_dir.join(relative);
            let text = fs::read_to_string(&path).map_err(|error| {
                format!(
                    "{}: cannot read legacy golden: {error}",
                    manifest_dir.display()
                )
            })?;
            let value: Value = serde_json::from_str(&text).map_err(|error| {
                format!("{}: invalid legacy golden: {error}", manifest_dir.display())
            })?;
            validate_legacy_report(manifest_dir, &manifest, &value)?;
            Some(value)
        }
        None => None,
    };
    if manifest.legacy_expected.is_none() && manifest.legacy_differences.is_some() {
        return Err("legacyDifferences requires legacyExpected".into());
    }

    Ok(FixtureCase {
        id,
        manifest_dir: manifest_dir.to_path_buf(),
        manifest,
        expected,
        legacy_expected,
    })
}

pub fn validate_legacy_report(
    manifest_dir: &Path,
    manifest: &FixtureManifest,
    legacy: &Value,
) -> Result<(), String> {
    let relative = manifest
        .legacy_differences
        .as_ref()
        .ok_or("legacyExpected requires legacyDifferences")?;
    let path = manifest_dir.join(safe_relative_path(relative, "legacyDifferences")?);
    let text = fs::read_to_string(&path)
        .map_err(|error| format!("cannot read legacyDifferences {relative}: {error}"))?;
    let report: Value = serde_json::from_str(&text)
        .map_err(|error| format!("invalid legacyDifferences {relative}: {error}"))?;
    if report.get("schemaVersion").and_then(Value::as_u64) != Some(SCHEMA_VERSION as u64) {
        return Err(format!(
            "legacyDifferences {relative} has an unsupported schemaVersion"
        ));
    }
    if report.get("provider").and_then(Value::as_str) != Some(manifest.provider.as_str()) {
        return Err(format!(
            "legacyDifferences {relative} names a different provider"
        ));
    }
    if !report
        .get("semanticEqual")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return Err(format!(
            "legacyDifferences {relative} must record semanticEqual: true"
        ));
    }
    let differences = report
        .get("differences")
        .and_then(Value::as_array)
        .ok_or_else(|| format!("legacyDifferences {relative} has no differences array"))?;
    for (index, difference) in differences.iter().enumerate() {
        for key in ["area", "engine", "legacy", "reason"] {
            if difference
                .get(key)
                .and_then(Value::as_str)
                .is_none_or(|value| value.trim().is_empty())
            {
                return Err(format!(
                    "legacyDifferences {relative} entry {index} is missing {key}"
                ));
            }
        }
        if !matches!(
            difference.get("right").and_then(Value::as_str),
            Some("engine" | "legacy")
        ) {
            return Err(format!(
                "legacyDifferences {relative} entry {index} must say which side is right"
            ));
        }
    }
    if legacy.get("providerId").and_then(Value::as_str) != Some(manifest.provider.as_str()) {
        return Err("legacyExpected names a different provider".into());
    }
    Ok(())
}

pub fn validate_manifest(
    manifest: &FixtureManifest,
    manifest_dir: &Path,
    provider_dir_name: &str,
) -> Result<(), String> {
    if manifest.schema_version != SCHEMA_VERSION {
        return Err(format!(
            "unsupported schemaVersion {} (expected {SCHEMA_VERSION})",
            manifest.schema_version
        ));
    }
    if manifest.provider != provider_dir_name {
        return Err(format!(
            "provider {:?} does not match directory {:?}",
            manifest.provider, provider_dir_name
        ));
    }
    if manifest.display_name.trim().is_empty() || manifest.description.trim().is_empty() {
        return Err("displayName and description must not be empty".into());
    }
    if !manifest.now.is_finite() || manifest.now <= 0.0 {
        return Err("now must be a positive Unix timestamp".into());
    }
    if manifest.categories.is_empty() {
        return Err("categories must list at least one category".into());
    }
    let mut seen = BTreeSet::new();
    for category in &manifest.categories {
        if !ALLOWED_CATEGORIES.contains(&category.as_str()) {
            return Err(format!("unknown category {category:?}"));
        }
        if !seen.insert(category.as_str()) {
            return Err(format!("duplicate category {category:?}"));
        }
    }
    let env_name = manifest.home_env.as_str();
    if env_name.is_empty()
        || env_name.starts_with(|c: char| c.is_ascii_digit())
        || !env_name
            .chars()
            .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
    {
        return Err(format!(
            "homeEnv must be an uppercase environment variable name: {env_name:?}"
        ));
    }
    safe_relative_path(&manifest.expected, "expected")?;
    if let Some(relative) = &manifest.legacy_expected {
        safe_relative_path(relative, "legacyExpected")?;
    }
    if let Some(relative) = &manifest.legacy_differences {
        safe_relative_path(relative, "legacyDifferences")?;
    }
    for (index, input) in manifest.inputs.iter().enumerate() {
        let (target, what) = match input {
            FixtureInput::SqliteSql {
                target,
                sql,
                source,
            } => {
                if sql.is_some() == source.is_some() {
                    return Err(format!(
                        "inputs[{index}] sqlite-sql needs exactly one of sql or source"
                    ));
                }
                if let Some(source) = source {
                    let source = safe_relative_path(source, "source")?;
                    let source_path = manifest_dir.join(&source);
                    if !source_path.is_file() {
                        return Err(format!(
                            "inputs[{index}] source does not exist: {}",
                            source.display()
                        ));
                    }
                }
                (target, "target")
            }
            FixtureInput::WriteText { target, .. } => (target, "target"),
            FixtureInput::Truncate { target, bytes } => {
                if *bytes == 0 {
                    return Err(format!(
                        "inputs[{index}] truncate bytes must be greater than zero"
                    ));
                }
                (target, "target")
            }
            FixtureInput::Remove { target } => (target, "target"),
        };
        safe_relative_path(target, what)?;
    }
    Ok(())
}

pub fn discover_cases(root: &Path) -> Result<Vec<FixtureCase>, String> {
    let mut cases = Vec::new();
    let mut provider_dirs: Vec<_> = fs::read_dir(root)
        .map_err(|error| format!("cannot read {}: {error}", root.display()))?
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .collect();
    provider_dirs.sort();
    for provider_dir in provider_dirs {
        let name = provider_dir
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or("fixture provider directory has a non-UTF-8 name")?
            .to_string();
        let root_manifest = provider_dir.join("fixture.json");
        if !root_manifest.is_file() {
            return Err(format!(
                "{}: missing base fixture.json",
                provider_dir.display()
            ));
        }
        cases.push(load_case(&provider_dir, &name, name.clone())?);
        let cases_dir = provider_dir.join("cases");
        if cases_dir.is_dir() {
            let mut case_dirs: Vec<_> = fs::read_dir(&cases_dir)
                .map_err(|error| format!("cannot read {}: {error}", cases_dir.display()))?
                .filter_map(Result::ok)
                .map(|entry| entry.path())
                .filter(|path| path.is_dir())
                .collect();
            case_dirs.sort();
            for case_dir in case_dirs {
                let case_name = case_dir
                    .file_name()
                    .and_then(|name| name.to_str())
                    .ok_or("fixture case directory has a non-UTF-8 name")?;
                cases.push(load_case(&case_dir, &name, format!("{name}/{case_name}"))?);
            }
        }
    }
    if cases.is_empty() {
        return Err(format!("no provider fixtures found in {}", root.display()));
    }
    Ok(cases)
}

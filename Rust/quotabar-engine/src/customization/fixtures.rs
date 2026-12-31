use super::catalog::canonical_json_bytes;
use super::dispatch;
use serde::Deserialize;
use serde_json::Value;
use std::path::{Path, PathBuf};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct FixtureCase {
    name: String,
    method: String,
    input: Value,
    #[serde(default)]
    expected: Option<Value>,
    #[serde(default)]
    expected_error_contains: Option<String>,
}

/// Default repo path to `fixtures/customization/cases` resolved relative to `quotabar-engine`.
pub fn default_fixtures_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("fixtures")
        .join("customization")
        .join("cases")
}

/// Execute every golden fixture case in `dir` and verify canonical JSON output (or expected error).
pub fn run_fixtures_in(dir: &Path) -> Result<usize, String> {
    let entries = std::fs::read_dir(dir)
        .map_err(|e| format!("failed to read fixtures dir {}: {e}", dir.display()))?;
    let mut paths: Vec<PathBuf> = entries
        .filter_map(|entry| entry.ok().map(|e| e.path()))
        .filter(|path| path.extension().and_then(|s| s.to_str()) == Some("json"))
        .collect();
    paths.sort();
    if paths.is_empty() {
        return Err(format!("no JSON fixture cases found in {}", dir.display()));
    }

    for path in &paths {
        let raw = std::fs::read_to_string(path)
            .map_err(|e| format!("failed to read {}: {e}", path.display()))?;
        let case: FixtureCase = serde_json::from_str(&raw)
            .map_err(|e| format!("failed to parse fixture {}: {e}", path.display()))?;
        let Some(outcome) = dispatch(&case.method, case.input.clone()) else {
            return Err(format!(
                "fixture '{}' ({}) references unknown method '{}'",
                case.name,
                path.display(),
                case.method
            ));
        };
        match (outcome, case.expected, case.expected_error_contains) {
            (Ok(actual), Some(expected), None) => {
                let actual_canon =
                    String::from_utf8(canonical_json_bytes(&actual)).map_err(|e| e.to_string())?;
                let expected_canon = String::from_utf8(canonical_json_bytes(&expected))
                    .map_err(|e| e.to_string())?;
                if actual_canon != expected_canon {
                    return Err(format!(
                        "fixture '{}' ({}) mismatch:\nactual:   {actual_canon}\nexpected: {expected_canon}",
                        case.name,
                        path.display()
                    ));
                }
            }
            (Err(err), None, Some(substr)) => {
                if !err.contains(&substr) {
                    return Err(format!(
                        "fixture '{}' ({}) error mismatch:\nactual:   {err}\nexpected substring: {substr}",
                        case.name,
                        path.display()
                    ));
                }
            }
            (Ok(actual), None, Some(substr)) => {
                return Err(format!(
                    "fixture '{}' ({}) succeeded with {actual} but expected error containing '{substr}'",
                    case.name,
                    path.display()
                ));
            }
            (Err(err), Some(_), None) => {
                return Err(format!(
                    "fixture '{}' ({}) failed unexpectedly: {err}",
                    case.name,
                    path.display()
                ));
            }
            _ => {
                return Err(format!(
                    "fixture '{}' ({}) must specify exactly one of expected or expectedErrorContains",
                    case.name,
                    path.display()
                ));
            }
        }
    }

    Ok(paths.len())
}

pub fn run_all_fixtures() -> Result<usize, String> {
    run_fixtures_in(&default_fixtures_dir())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn golden_customization_fixtures_match_engine() {
        let count = run_all_fixtures().expect("all golden customization fixtures must pass");
        assert!(
            count >= 6,
            "expected at least 6 golden fixtures, got {count}"
        );
    }
}

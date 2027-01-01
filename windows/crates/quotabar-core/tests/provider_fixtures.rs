//! Shared provider fixture harness.
//!
//! Reads manifest-driven cases under `fixtures/providers/`, runs the shared engine through the
//! Windows bridge on an isolated temporary home, and compares the exact `PluginOutput` to its golden.
//! The same harness also checks the saved legacy-plugin output semantically and reports every
//! difference. Run with `QUOTABAR_BLESS_PROVIDER_FIXTURES=1` to rewrite goldens after a reviewed
//! behavior change.

mod provider_fixture_support;

use provider_fixture_support::*;
use quotabar_core::engine_bridge;
use quotabar_engine::context::{RefreshContext, Scope};
use serde_json::{Value, json};
use serial_test::serial;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;

#[test]
#[serial]
fn all_provider_fixtures_match_their_goldens() {
    app_data();
    let cases = discover_cases(&repo_fixtures_root()).expect("fixture manifests must be valid");
    let bless = bless_enabled();
    let mut failures = Vec::new();
    let mut blessed = 0usize;
    for case in &cases {
        let first = match run_case(case) {
            Ok(output) => output,
            Err(error) => {
                failures.push(format!("{}: {error}", case.id));
                continue;
            }
        };
        let second = match run_case(case) {
            Ok(output) => output,
            Err(error) => {
                failures.push(format!("{}: second run failed: {error}", case.id));
                continue;
            }
        };
        if first != second {
            failures.push(format!(
                "{}: output changed between two identical refreshes",
                case.id
            ));
            continue;
        }
        if let Err(error) = compare_case(case, &first, &fixture_home()) {
            if bless {
                let golden = case.manifest_dir.join(&case.manifest.expected);
                let text = serde_json::to_string_pretty(&first).unwrap() + "\n";
                match fs::write(&golden, text) {
                    Ok(()) => {
                        blessed += 1;
                        eprintln!("blessed {}", golden.display());
                    }
                    Err(write_error) => {
                        failures.push(format!("{}: cannot write golden: {write_error}", case.id))
                    }
                }
            } else {
                failures.push(error);
            }
        }
        if let Err(error) = check_legacy_oracle(case) {
            failures.push(error);
        }
    }
    if bless && blessed > 0 {
        eprintln!("blessed {blessed} golden(s); review them before committing");
    }
    assert!(failures.is_empty(), "\n{}", failures.join("\n\n"));
}

#[test]
fn hermes_fixture_covers_the_required_adversarial_categories() {
    let cases = discover_cases(&repo_fixtures_root()).expect("fixture manifests must be valid");
    let hermes: BTreeMap<&str, &FixtureCase> = cases
        .iter()
        .filter(|case| case.manifest.provider == "hermes")
        .map(|case| (case.id.as_str(), case))
        .collect();
    assert!(hermes.contains_key("hermes"), "Hermes needs a base case");
    let covered: BTreeSet<&str> = hermes
        .values()
        .flat_map(|case| case.manifest.categories.iter().map(String::as_str))
        .collect();
    for required in HERMES_REQUIRED_CATEGORIES {
        assert!(
            covered.contains(required),
            "Hermes fixtures are missing category {required}"
        );
    }
}

#[test]
fn the_base_hermes_legacy_oracle_has_a_checked_difference_report() {
    let cases = discover_cases(&repo_fixtures_root()).expect("fixture manifests must be valid");
    let base = cases
        .iter()
        .find(|case| case.manifest.provider == "hermes" && case.id == "hermes")
        .expect("Hermes base fixture");
    assert!(
        base.legacy_expected.is_some(),
        "Hermes base fixture needs legacyExpected"
    );
    assert_eq!(
        base.manifest.legacy_differences.as_deref(),
        Some("legacy-diff.json")
    );
    check_legacy_oracle(base)
        .expect("legacy oracle must agree semantically with the engine golden");
}

#[test]
fn a_divergent_golden_fails_with_a_readable_redacted_diff() {
    let home = tempfile::tempdir().unwrap();
    let home_text = home.path().to_string_lossy().into_owned();
    let expected = json!({
        "lines": [{
            "value": "~$0.50 · 9.3K tokens",
            "accessToken": "expected-secret-token",
            "message": "read from fixture"
        }]
    });
    let actual = json!({
        "lines": [{
            "value": "~$0.51 · 9.3K tokens",
            "accessToken": "actual-secret-token",
            "message": format!("read from {home_text} failed")
        }]
    });
    let error = describe_differences(&expected, &actual, &redaction_terms(home.path()))
        .expect("tampered output must produce a diff");
    assert!(error.contains("/lines/0/value"), "{error}");
    assert!(error.contains("~$0.50 · 9.3K tokens"), "{error}");
    assert!(error.contains("~$0.51 · 9.3K tokens"), "{error}");
    assert!(error.contains("/lines/0/accessToken"), "{error}");
    assert!(!error.contains("actual-secret-token"), "{error}");
    assert!(!error.contains("expected-secret-token"), "{error}");
    assert!(!error.contains(&home_text), "{error}");
    assert!(
        error.contains("<home>") || error.contains("<redacted>"),
        "{error}"
    );
}

#[test]
fn manifest_validation_rejects_future_versions_unsafe_paths_and_unknown_fields() {
    let dir = tempfile::tempdir().unwrap();
    let manifest_dir = dir.path();
    fs::write(manifest_dir.join("state.sql"), "SELECT 1;").unwrap();
    fs::write(manifest_dir.join("expected.json"), "{}").unwrap();
    let fixture_text = |change: &dyn Fn(&mut Value)| -> String {
        let mut value = json!({
            "schemaVersion": 1,
            "provider": "hermes",
            "displayName": "Hermes",
            "description": "Synthetic case.",
            "categories": ["happy-path"],
            "now": 1784115000,
            "homeEnv": "HERMES_HOME",
            "inputs": [{"kind": "sqlite-sql", "source": "state.sql", "target": "state.db"}],
            "expected": "expected.json"
        });
        change(&mut value);
        serde_json::to_string(&value).unwrap()
    };
    let check = |text: &str| -> String {
        fs::write(manifest_dir.join("fixture.json"), text).unwrap();
        load_case(manifest_dir, "hermes", "hermes".into()).unwrap_err()
    };
    let future = check(&fixture_text(&|value| value["schemaVersion"] = json!(2)));
    assert!(future.contains("schemaVersion"), "{future}");
    let unsafe_target = check(&fixture_text(&|value| {
        value["inputs"][0]["target"] = json!("../escape.db")
    }));
    assert!(unsafe_target.contains("escapes"), "{unsafe_target}");
    let missing_provider = check(&fixture_text(&|value| value["provider"] = json!("other")));
    assert!(
        missing_provider.contains("does not match directory"),
        "{missing_provider}"
    );
    let unknown_category = check(&fixture_text(&|value| {
        value["categories"] = json!(["made-up"])
    }));
    assert!(
        unknown_category.contains("unknown category"),
        "{unknown_category}"
    );
    let mut with_unknown_field = serde_json::from_str::<Value>(&fixture_text(&|_| {})).unwrap();
    with_unknown_field["extra"] = json!(true);
    let unknown_field = check(&with_unknown_field.to_string());
    assert!(unknown_field.contains("unknown field"), "{unknown_field}");
    fs::write(manifest_dir.join("fixture.json"), fixture_text(&|_| {})).unwrap();
    let valid = validate_manifest(
        &serde_json::from_str::<FixtureManifest>(
            &fs::read_to_string(manifest_dir.join("fixture.json")).unwrap(),
        )
        .unwrap(),
        manifest_dir,
        "hermes",
    );
    assert_eq!(valid, Ok(()));
}

/// Hermes has one database file. Replacing it between refreshes (rotation) and cutting it short
/// (truncation) must invalidate the scanner cache rather than serve the previous totals.
#[test]
#[serial]
fn hermes_rotation_and_truncation_invalidate_cache() {
    app_data();
    let home = tempfile::tempdir().unwrap();
    let db_path = home.path().join("state.db");
    let create = |tokens: i64, model: &str| {
        let sql = format!(
            "CREATE TABLE sessions (id TEXT, model TEXT, started_at REAL, ended_at REAL, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, api_call_count INTEGER, estimated_cost_usd REAL, billing_provider TEXT, billing_base_url TEXT);\
             INSERT INTO sessions VALUES ('run', '{model}', 1784114400, 1784114700, {tokens}, 0, 0, 0, 0, 1, 0.5, 'example', NULL);"
        );
        let db = rusqlite::Connection::open(&db_path).unwrap();
        db.execute_batch(&sql).unwrap();
    };
    let refresh = || {
        let mut ctx = RefreshContext::new(Scope::Full);
        ctx.now = 1784115000.0;
        let snapshot = engine_bridge::refresh("hermes", "hermes", ctx).unwrap();
        serde_json::to_value(engine_bridge::plugin_output(
            snapshot, "hermes", "Hermes", "icon.svg",
        ))
        .unwrap()
    };
    let previous = std::env::var_os("HERMES_HOME");
    // SAFETY: This test is serial.
    unsafe { std::env::set_var("HERMES_HOME", home.path()) };

    create(100, "rotation/old");
    let first = refresh();
    assert!(
        first["lines"][0]["value"]
            .as_str()
            .unwrap()
            .contains("100 tokens"),
        "{first}"
    );

    let staging = home.path().join("state.db.next");
    let db = rusqlite::Connection::open(&staging).unwrap();
    db.execute_batch(
        "CREATE TABLE sessions (id TEXT, model TEXT, started_at REAL, ended_at REAL, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, api_call_count INTEGER, estimated_cost_usd REAL, billing_provider TEXT, billing_base_url TEXT);\
         INSERT INTO sessions VALUES ('run', 'rotation/new', 1784114400, 1784114700, 200, 0, 0, 0, 0, 1, 0.5, 'example', NULL);",
    )
    .unwrap();
    drop(db);
    fs::rename(&staging, &db_path).unwrap();
    let rotated = refresh();
    assert!(
        rotated["lines"][0]["value"]
            .as_str()
            .unwrap()
            .contains("200 tokens"),
        "{rotated}"
    );
    assert!(rotated.to_string().contains("rotation/new"), "{rotated}");

    let mut file = fs::OpenOptions::new().write(true).open(&db_path).unwrap();
    file.set_len(128).unwrap();
    file.flush().unwrap();
    let truncated = refresh();
    assert_eq!(
        error_text(&truncated),
        Some(quotabar_engine::providers::hermes::DATABASE_UNREADABLE_MSG)
    );

    // SAFETY: This test is serial.
    unsafe {
        match previous {
            Some(value) => std::env::set_var("HERMES_HOME", value),
            None => std::env::remove_var("HERMES_HOME"),
        }
    }
}

/// A developer's credentials, Windows folders, PATH tools, or external CLI tools must never change
/// a shared provider fixture or run during a test.
#[test]
#[serial]
fn fixture_cases_ignore_host_credentials_and_external_tools() {
    app_data();
    let cases = discover_cases(&repo_fixtures_root()).expect("fixture manifests must be valid");
    let fake_bin = tempfile::tempdir().unwrap();
    let marker = fake_bin.path().join("agy-ran");
    let executable = fake_bin.path().join(if cfg!(windows) { "agy.exe" } else { "agy" });
    let script = if cfg!(windows) {
        format!("@echo off\r\necho ran > \"{}\"\r\n", marker.display())
    } else {
        format!("#!/bin/sh\necho ran > \"{}\"\n", marker.display())
    };
    fs::write(&executable, script).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut permissions = fs::metadata(&executable).unwrap().permissions();
        permissions.set_mode(0o755);
        fs::set_permissions(&executable, permissions).unwrap();
    }
    let hostile: [(&str, std::ffi::OsString); 7] = [
        ("PATH", fake_bin.path().as_os_str().to_os_string()),
        ("OPENROUTER_API_KEY", "sk-leak".into()),
        ("OPENROUTER_KEY", "sk-leak".into()),
        ("ZAI_API_KEY", "sk-leak".into()),
        ("GLM_API_KEY", "sk-leak".into()),
        ("FCC_USAGE_DB", fake_bin.path().join("leak.db").into_os_string()),
        (
            "OPENUSAGE_CODEX_PROXY_USAGE_DB",
            fake_bin.path().join("leak.db").into_os_string(),
        ),
    ];
    let previous: Vec<_> = hostile
        .iter()
        .map(|(name, _)| (*name, std::env::var_os(name)))
        .collect();
    // SAFETY: This fixture test is serial.
    unsafe {
        for (name, value) in &hostile {
            std::env::set_var(name, value);
        }
    }
    let mut outputs = Vec::new();
    for id in ["antigravity", "openrouter", "zai"] {
        let case = cases.iter().find(|case| case.id == id).expect("base fixture");
        let expected: Value = serde_json::from_str(
            &fs::read_to_string(case.manifest_dir.join(&case.manifest.expected)).unwrap(),
        )
        .unwrap();
        outputs.push((id, run_case(case), expected));
    }
    // SAFETY: This fixture test is serial.
    unsafe {
        for (name, value) in previous.into_iter().rev() {
            match value {
                Some(value) => std::env::set_var(name, value),
                None => std::env::remove_var(name),
            }
        }
    }
    for (id, actual, expected) in outputs {
        let actual = actual.unwrap_or_else(|error| panic!("{id}: {error}"));
        assert_eq!(
            actual, expected,
            "fixture {id} changed under hostile host environment"
        );
    }
    assert!(
        !marker.exists(),
        "fixture must never execute external tools such as agy"
    );
}

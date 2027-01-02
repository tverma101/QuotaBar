//! Production default selection and env rollback for Hermes, isolated from the test runner.

use super::provider_test_support;
use super::*;
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{
    engine_metadata,
    manifest::load_single_plugin,
    runtime::{MetricLine, run_probe},
};
use std::path::PathBuf;

const TEST_ROOT: &str = "QUOTABAR_HERMES_ROLLOUT_TEST_ROOT";
const TRAP: &str = "Hermes rollback JavaScript control";

static LOGS: Mutex<Vec<String>> = Mutex::new(Vec::new());

struct CaptureLog;

impl log::Log for CaptureLog {
    fn enabled(&self, _: &log::Metadata) -> bool {
        true
    }
    fn log(&self, record: &log::Record) {
        LOGS.lock()
            .unwrap()
            .push(format!("{} {}", record.level(), record.args()));
    }
    fn flush(&self) {}
}

#[test]
fn hermes_default_and_explicit_rollback_restart_cleanly() {
    let root = tempfile::tempdir().unwrap();
    for (index, selection) in [
        None,
        Some(""),
        Some("openrouter"),
        Some("hermes,openrouter"),
    ]
    .into_iter()
    .enumerate()
    {
        let case_root = root.path().join(format!("case-{index}"));
        std::fs::create_dir_all(&case_root).unwrap();
        let mut command = provider_test_support::isolated_command(
            "hermes_rollout_tests",
            "isolated_default_and_rollback_dispatch",
            TEST_ROOT,
            &case_root,
            selection,
        );
        command.env("HERMES_HOME", case_root.join("hermes-home"));
        let output = command.output().unwrap();
        provider_test_support::assert_case_output(
            &output,
            selection,
            "hermes rollout cases completed",
        );
    }
}

// Only the parent test launches this case. No environment changes or test engine injection occur
// after startup. Hermes reads a synthetic SQLite fixture, so no network or user history is used.
#[test]
fn isolated_default_and_rollback_dispatch() {
    let Some(root) = std::env::var_os(TEST_ROOT) else {
        return;
    };
    let data = PathBuf::from(root);
    let _ = log::set_logger(&CaptureLog);
    log::set_max_level(log::LevelFilter::Debug);
    let selection = std::env::var(PROVIDERS_ENV).ok();
    let (expected_hermes, expected_openrouter) = match selection.as_deref() {
        None => (true, false),
        Some("") => (false, false),
        Some("openrouter") => (false, true),
        Some("hermes,openrouter") => (true, true),
        other => panic!("unexpected selection: {other:?}"),
    };
    let home = PathBuf::from(std::env::var_os("HERMES_HOME").unwrap());
    std::fs::create_dir_all(&home).unwrap();
    let database = rusqlite::Connection::open(home.join("state.db")).unwrap();
    database
        .execute_batch(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../fixtures/providers/hermes/state.sql"
        )))
        .unwrap();
    drop(database);

    assert!(configure_once(&data));
    assert_eq!(serves("hermes"), expected_hermes);
    assert_eq!(serves("openrouter"), expected_openrouter);
    assert!(!serves("zai"));

    let logs = LOGS.lock().unwrap().join("\n");
    if expected_hermes {
        assert!(
            logs.contains("INFO [engine] hermes refreshes in the shared engine"),
            "{logs}"
        );
    } else {
        assert!(
            logs.contains(
                "WARN [engine] hermes uses its retained plugin (QUOTABAR_ENGINE_PROVIDERS overrides the default)"
            ),
            "{logs}"
        );
    }
    if selection.is_none() {
        assert!(
            logs.contains("INFO [engine] hermes refreshes in the shared engine (default)"),
            "{logs}"
        );
    }
    if expected_openrouter {
        assert!(
            logs.contains("INFO [engine] openrouter refreshes in the shared engine"),
            "{logs}"
        );
    }

    let mut plugin =
        load_single_plugin(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/hermes"))
            .unwrap();
    plugin.entry_script =
        format!(r#"globalThis.__openusage_plugin={{probe(){{throw "{TRAP}";}}}};"#);
    let output = run_probe(&plugin, &data, "test");
    if expected_hermes {
        assert!(probe_error_message(&output).is_none(), "{output:?}");
        assert_eq!(output.provider_id, "hermes");
        assert_eq!(output.display_name, "Hermes");
        assert_eq!(output.icon_url, plugin.icon_data_url);
        assert!(
            output.lines.iter().any(
                |line| matches!(line, MetricLine::BarChart { label, .. } if label == "Usage Trend")
            ),
            "{output:?}"
        );
        let metadata = engine_metadata::load(&data, "hermes").unwrap();
        assert!(metadata.entry_script.is_empty());
        assert!(!metadata.plugin_dir.join("plugin.js").exists());
        assert!(metadata.icon_file_path.is_file());
    } else {
        let error = probe_error_message(&output).unwrap();
        assert!(error.contains(TRAP), "{error}");
        assert!(engine_metadata::load(&data, "hermes").is_err());
    }
    assert_eq!(serves("hermes"), expected_hermes);
    println!("hermes rollout cases completed");
}

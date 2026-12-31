//! Runs Hermes in the shared engine the way the app and CLI do, on synthetic history.
//! This file is its own process, so it can set the opt-in and the engine's paths.

use quotabar_core::engine_bridge;
use quotabar_core::plugin_engine::manifest::{LoadedPlugin, load_plugins_from_dir, load_single_plugin};
use quotabar_core::plugin_engine::runtime::{MetricLine, PluginOutput, run_probe, run_probe_with_account};
use quotabar_core::provider_accounts::ProviderAccountContext;
use quotabar_engine::context::{RefreshContext, Scope};
use serde_json::{Value, json};
use serial_test::serial;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};

/// 2026-07-15T11:30:00Z. The fixture's local days are the same from UTC-11 to UTC+12.
const NOW: f64 = 1_784_115_000.0;

static LOGS: Mutex<Vec<String>> = Mutex::new(Vec::new());

struct CaptureLog;

impl log::Log for CaptureLog {
    fn enabled(&self, _: &log::Metadata) -> bool {
        true
    }
    fn log(&self, record: &log::Record) {
        LOGS.lock().unwrap().push(format!("{} {}", record.level(), record.args()));
    }
    fn flush(&self) {}
}

static APP_DATA: LazyLock<tempfile::TempDir> = LazyLock::new(|| {
    log::set_logger(&CaptureLog).unwrap();
    log::set_max_level(log::LevelFilter::Debug);
    // SAFETY: Every test here is serial and starts by reading this value.
    unsafe { std::env::set_var(engine_bridge::PROVIDERS_ENV, "hermes, cursor") };
    let dir = tempfile::tempdir().unwrap();
    assert!(engine_bridge::configure_once(dir.path()));
    dir
});

fn app_data() -> PathBuf {
    APP_DATA.path().to_path_buf()
}

/// A Hermes folder that `HERMES_HOME` names for as long as the test keeps it.
fn hermes_home() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    // SAFETY: Every test here is serial.
    unsafe { std::env::set_var("HERMES_HOME", dir.path()) };
    dir
}

fn repo(path: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..").join(path)
}

/// The bundled plugin with a script that fails, so a passing test shows that the script didn't run.
fn plugin(id: &str) -> LoadedPlugin {
    let mut plugin = load_single_plugin(&repo("windows/plugins").join(id)).unwrap();
    plugin.entry_script = r#"globalThis.__openusage_plugin = { probe: () => { throw "the plugin ran" } }"#.into();
    plugin
}

fn error(output: &PluginOutput) -> &str {
    match output.lines.as_slice() {
        [MetricLine::Badge { label, text, .. }] if label == "Error" => text,
        other => panic!("expected one error badge, got {other:?}"),
    }
}

#[test]
#[serial]
fn hermes_history_matches_the_checked_output() {
    app_data();
    let home = hermes_home();
    let database = rusqlite::Connection::open(home.path().join("state.db")).unwrap();
    database.execute_batch(include_str!("../../../../fixtures/providers/hermes/state.sql")).unwrap();
    drop(database);
    let expected: Value =
        serde_json::from_str(include_str!("../../../../fixtures/providers/hermes/expected.json")).unwrap();

    for _ in 0..2 {
        let mut ctx = RefreshContext::new(Scope::Full);
        ctx.now = NOW;
        let snapshot = engine_bridge::refresh("hermes", "hermes", ctx).unwrap();
        let usage = engine_bridge::usage_daily_payload(&snapshot, "Hermes").unwrap();
        let actual = json!({
            "output": engine_bridge::plugin_output(snapshot, "hermes", "Hermes", "icon.svg"),
            "usageDaily": serde_json::from_str::<Value>(&usage).unwrap(),
        });
        assert!(actual == expected, "{}", serde_json::to_string_pretty(&actual).unwrap());
    }
}

#[test]
#[serial]
fn a_probe_uses_the_engine_and_never_the_plugin() {
    let app_data = app_data();
    let home = hermes_home();
    let hermes = plugin("hermes");

    let missing = run_probe(&hermes, &app_data, "test");
    assert_eq!(error(&missing), quotabar_engine::providers::hermes::NOT_DETECTED_MSG);
    assert_eq!((missing.provider_id.as_str(), missing.display_name.as_str()), ("hermes", "Hermes"));
    assert_eq!(missing.icon_url, hermes.icon_data_url);

    std::fs::write(home.path().join("state.db"), "not a database".repeat(100)).unwrap();
    let corrupt = run_probe(&hermes, &app_data, "test");
    assert_eq!(error(&corrupt), quotabar_engine::providers::hermes::DATABASE_UNREADABLE_MSG);

    // Cursor is in the setting too, but the engine doesn't refresh it on Windows yet.
    assert_eq!(error(&run_probe(&plugin("cursor"), &app_data, "test")), "the plugin ran");

    let logs = LOGS.lock().unwrap().join("\n");
    assert!(logs.contains("INFO [engine] hermes refreshes in the shared engine"), "{logs}");
    assert!(logs.contains("WARN [engine] QUOTABAR_ENGINE_PROVIDERS names cursor"), "{logs}");
    assert!(logs.contains("ERROR [hermes] database unreadable"), "{logs}");
    assert!(!logs.contains(&*home.path().to_string_lossy()), "{logs}");
}

#[test]
#[serial]
fn hermes_refuses_an_extra_account() {
    let account = ProviderAccountContext {
        instance_id: "hermes:work".into(),
        base_provider_id: "hermes".into(),
        label: "Work".into(),
        credential: None,
        codex_home: None,
        store_path: None,
    };
    let output = run_probe_with_account(&plugin("hermes"), &app_data(), "test", Some(account));
    assert_eq!(output.provider_id, "hermes:work");
    assert_eq!(output.display_name, "Hermes (Work)");
    assert!(error(&output).starts_with("Extra Hermes accounts need a separate Hermes login."));
}

#[test]
#[serial]
fn an_engine_provider_loads_without_a_script() {
    app_data();
    let plugins = tempfile::tempdir().unwrap();
    for id in ["hermes", "cursor"] {
        let target = plugins.path().join(id);
        std::fs::create_dir(&target).unwrap();
        for file in ["plugin.json", "icon.svg"] {
            std::fs::copy(repo("windows/plugins").join(id).join(file), target.join(file)).unwrap();
        }
    }
    let loaded = load_plugins_from_dir(plugins.path());
    assert_eq!(loaded.iter().map(|plugin| plugin.manifest.id.as_str()).collect::<Vec<_>>(), ["hermes"]);
    assert_eq!(loaded[0].manifest.lines.len(), 4);
    assert!(loaded[0].icon_data_url.starts_with("data:image/svg+xml;base64,"));
}

#[test]
#[serial]
fn only_the_first_setup_counts() {
    let app_data = app_data();
    assert!(!engine_bridge::configure_once(Path::new("elsewhere")));
    assert_eq!(quotabar_engine::paths::app_data(), app_data);
}

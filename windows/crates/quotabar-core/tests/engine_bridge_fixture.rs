//! Runs Hermes in the shared engine the way the app and CLI do, on synthetic history.
//! This file is its own process, so it can set the engine selection and the engine's paths.

use quotabar_core::engine_bridge;
use quotabar_core::plugin_engine::manifest::{
    LoadedPlugin, load_plugins_from_dir, load_single_plugin,
};
use quotabar_core::plugin_engine::runtime::{
    CollectedProbe, MetricLine, PluginOutput, run_probe, run_probe_with_account,
};
use quotabar_core::provider_accounts::ProviderAccountContext;
use quotabar_engine::context::{RefreshContext, Scope};
use serde_json::Value;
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
        LOGS.lock()
            .unwrap()
            .push(format!("{} {}", record.level(), record.args()));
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
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(path)
}

/// The bundled plugin with a script that fails, so a passing test shows that the script didn't run.
fn plugin(id: &str) -> LoadedPlugin {
    let mut plugin = load_single_plugin(&repo("windows/plugins").join(id)).unwrap();
    plugin.entry_script =
        r#"globalThis.__openusage_plugin = { probe: () => { throw "the plugin ran" } }"#.into();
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
    database
        .execute_batch(include_str!(
            "../../../../fixtures/providers/hermes/state.sql"
        ))
        .unwrap();
    drop(database);
    let expected: Value = serde_json::from_str(include_str!(
        "../../../../fixtures/providers/hermes/expected.json"
    ))
    .unwrap();

    for _ in 0..2 {
        let mut ctx = RefreshContext::new(Scope::Full);
        ctx.now = NOW;
        let snapshot = engine_bridge::refresh("hermes", "hermes", ctx).unwrap();
        let output = engine_bridge::plugin_output(snapshot, "hermes", "Hermes", "icon.svg");
        let actual = serde_json::to_value(output).unwrap();
        assert!(
            actual == expected,
            "{}",
            serde_json::to_string_pretty(&actual).unwrap()
        );
    }
}

#[test]
#[serial]
fn shared_and_legacy_hermes_report_the_same_daily_tokens_and_costs() {
    let app_data = app_data();
    let home = hermes_home();
    let database = rusqlite::Connection::open(home.path().join("state.db")).unwrap();
    database
        .execute_batch(include_str!(
            "../../../../fixtures/providers/hermes/state.sql"
        ))
        .unwrap();
    drop(database);
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = NOW;
    let snapshot = engine_bridge::refresh("hermes", "hermes", ctx).unwrap();
    assert!(snapshot.error_category.is_none());
    let history = snapshot.usage_history.unwrap();

    let mut legacy = load_single_plugin(&repo("windows/plugins/hermes")).unwrap();
    let original = legacy.entry_script.clone();
    legacy.entry_script = original.replace("ctx.nowIso || Date.now()", "\"2026-07-15T11:30:00Z\"");
    assert_ne!(
        legacy.entry_script, original,
        "the legacy clock must be frozen"
    );
    // All tests in this process are serial. Override the default selection so only the plugin runs,
    // then restore it even if the comparison fails.
    struct RestoreSetting(String);
    impl Drop for RestoreSetting {
        fn drop(&mut self) {
            unsafe { std::env::set_var(engine_bridge::PROVIDERS_ENV, &self.0) };
        }
    }
    let _restore = RestoreSetting(std::env::var(engine_bridge::PROVIDERS_ENV).unwrap());
    unsafe { std::env::set_var(engine_bridge::PROVIDERS_ENV, "") };
    let account = ProviderAccountContext {
        instance_id: "hermes".into(),
        base_provider_id: "hermes".into(),
        label: String::new(),
        credential: None,
        codex_home: None,
        store_path: None,
    };
    let (output, payloads) = CollectedProbe::collect(&legacy, &app_data, "test", Some(account), false, None)
        .accept(|output, payloads| (output, payloads)).unwrap();
    assert!(
        quotabar_core::limits_export::probe_error_message(&output).is_none(),
        "{output:?}"
    );
    assert_eq!(payloads.len(), 1);
    let payload: Value = serde_json::from_str(&payloads[0]).unwrap();
    let legacy_days = payload["daily"].as_array().unwrap();
    assert_eq!(legacy_days.len(), history.series.daily.len());
    for day in history.series.daily {
        let legacy = legacy_days
            .iter()
            .find(|row| row["date"] == day.date)
            .unwrap();
        assert_eq!(
            legacy["totalTokens"].as_i64(),
            Some(day.total_tokens),
            "{}",
            day.date
        );
        assert_eq!(legacy["totalCost"].as_f64(), day.cost_usd, "{}", day.date);
    }
}

#[test]
#[serial]
fn a_probe_uses_the_engine_and_never_the_plugin() {
    let app_data = app_data();
    let home = hermes_home();
    let hermes = plugin("hermes");

    let missing = run_probe(&hermes, &app_data, "test");
    assert_eq!(
        error(&missing),
        quotabar_engine::providers::hermes::NOT_DETECTED_MSG
    );
    assert_eq!(
        (missing.provider_id.as_str(), missing.display_name.as_str()),
        ("hermes", "Hermes")
    );
    assert_eq!(missing.icon_url, hermes.icon_data_url);

    std::fs::write(home.path().join("state.db"), "not a database".repeat(100)).unwrap();
    let corrupt = run_probe(&hermes, &app_data, "test");
    assert_eq!(
        error(&corrupt),
        quotabar_engine::providers::hermes::DATABASE_UNREADABLE_MSG
    );

    // Cursor is in the setting too, but the engine doesn't refresh it on Windows yet.
    assert_eq!(
        error(&run_probe(&plugin("cursor"), &app_data, "test")),
        "the plugin ran"
    );

    let logs = LOGS.lock().unwrap().join("\n");
    assert!(
        logs.contains("INFO [engine] hermes refreshes in the shared engine"),
        "{logs}"
    );
    assert!(
        logs.contains("WARN [engine] QUOTABAR_ENGINE_PROVIDERS names cursor"),
        "{logs}"
    );
    assert!(
        logs.contains("ERROR [hermes] database unreadable"),
        "{logs}"
    );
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
fn engine_history_is_deferred_until_the_caller_accepts_the_probe() {
    app_data();
    let saved = tempfile::tempdir().unwrap();
    let data = saved.path().to_path_buf();
    std::fs::write(
        data.join("settings.json"),
        r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":0}"#,
    )
    .unwrap();
    let home = hermes_home();
    let database = rusqlite::Connection::open(home.path().join("state.db")).unwrap();
    database
        .execute_batch(include_str!(
            "../../../../fixtures/providers/hermes/state.sql"
        ))
        .unwrap();
    let started = chrono::Local::now().timestamp() - 60;
    database
        .execute(
            "DELETE FROM sessions WHERE id NOT IN ('today','running','gateway')",
            [],
        )
        .unwrap();
    database.execute("UPDATE sessions SET started_at=?1, ended_at=CASE WHEN id='running' THEN NULL ELSE ?1+1 END", [started]).unwrap();
    drop(database);
    let account = ProviderAccountContext {
        instance_id: "hermes".into(),
        base_provider_id: "hermes".into(),
        label: String::new(),
        credential: None,
        codex_home: None,
        store_path: None,
    };
    for _ in 0..2 {
        let (output, payloads) =
            CollectedProbe::collect(&plugin("hermes"), &data, "test", Some(account.clone()), false, None)
                .accept(|output, payloads| (output, payloads)).unwrap();
        assert!(quotabar_core::limits_export::probe_error_message(&output).is_none());
        assert_eq!(payloads.len(), 1);
        assert!(!quotabar_core::usage_history::usage_history_db_path(&data).exists());
        let payload: Value = serde_json::from_str(&payloads[0]).unwrap();
        assert_eq!(payload["daily"][0]["totalTokens"], 9_900);
        assert_eq!(payload["daily"][0]["costUsd"], 0.75);
        assert_eq!(payload["daily"][0]["isPartial"], true);
        // The gateway session is excluded, and collecting or discarding either result writes nothing.
    }
    CollectedProbe::collect(&plugin("hermes"), &data, "test", Some(account), false, None)
        .accept(|_, payloads| {
            assert!(quotabar_core::usage_daily::ingest_json(&data, "hermes", &payloads[0]).unwrap());
            assert!(!quotabar_core::usage_daily::ingest_json(&data, "hermes", &payloads[0]).unwrap());
        }).unwrap();
    let rows = quotabar_core::usage_daily::list_all(&data).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].total_tokens, Some(9_900));
    assert_eq!(rows[0].cost_usd, Some(0.75));
    assert_eq!(rows[0].is_partial, Some(true));
    assert_eq!(rows[0].token_count_saturated, Some(false));
}

#[test]
#[serial]
fn failed_engine_probes_never_return_history() {
    let data = app_data();
    let home = hermes_home();
    let mut account = ProviderAccountContext {
        instance_id: "hermes".into(),
        base_provider_id: "hermes".into(),
        label: String::new(),
        credential: None,
        codex_home: None,
        store_path: None,
    };
    for corrupt in [false, true] {
        if corrupt {
            std::fs::write(home.path().join("state.db"), "not a database".repeat(100)).unwrap();
        }
        let (output, payloads) =
            CollectedProbe::collect(&plugin("hermes"), &data, "test", Some(account.clone()), false, None)
                .accept(|output, payloads| (output, payloads)).unwrap();
        assert!(!error(&output).is_empty());
        assert!(payloads.is_empty());
    }
    account.instance_id = "hermes:work".into();
    account.label = "Work".into();
    let (output, payloads) =
        CollectedProbe::collect(&plugin("hermes"), &data, "test", Some(account), false, None)
            .accept(|output, payloads| (output, payloads)).unwrap();
    assert!(error(&output).starts_with("Extra Hermes accounts"));
    assert!(payloads.is_empty());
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
            std::fs::copy(
                repo("windows/plugins").join(id).join(file),
                target.join(file),
            )
            .unwrap();
        }
    }
    let loaded = load_plugins_from_dir(plugins.path());
    assert_eq!(
        loaded
            .iter()
            .map(|plugin| plugin.manifest.id.as_str())
            .collect::<Vec<_>>(),
        ["hermes"]
    );
    assert_eq!(loaded[0].manifest.lines.len(), 4);
    assert!(
        loaded[0]
            .icon_data_url
            .starts_with("data:image/svg+xml;base64,")
    );
}

#[test]
#[serial]
fn compiled_metadata_reaches_normal_engine_dispatch_without_installed_assets() {
    let data = app_data();
    let home = hermes_home();
    let database = rusqlite::Connection::open(home.path().join("state.db")).unwrap();
    database
        .execute_batch(include_str!("../../../../fixtures/providers/hermes/state.sql"))
        .unwrap();
    // Normal dispatch uses the wall clock; retain measured history in its current chart window.
    let now = chrono::Utc::now().timestamp();
    database.execute(
        "UPDATE sessions SET started_at=?1, ended_at=?2 WHERE id='today'",
        rusqlite::params![now - 120, now - 60],
    ).unwrap();
    drop(database);
    let plugin = quotabar_core::plugin_engine::engine_metadata::load(&data, "hermes").unwrap();
    assert!(plugin.entry_script.is_empty());
    assert!(!plugin.plugin_dir.join("plugin.js").exists());
    let output = run_probe(&plugin, &data, "test");
    assert_eq!(output.provider_id, "hermes");
    assert_eq!(output.display_name, "Hermes");
    assert_eq!(output.icon_url, plugin.icon_data_url);
    assert!(output.lines.iter().any(|line| matches!(line, MetricLine::BarChart { label, points, .. }
        if label == "Usage Trend" && points.iter().any(|point| point.value > 0.0))));
    assert!(!output.lines.iter().any(|line| matches!(line, MetricLine::Badge { label, .. } if label == "Error")));
}

#[test]
#[serial]
fn only_the_first_setup_counts() {
    let app_data = app_data();
    assert!(!engine_bridge::configure_once(Path::new("elsewhere")));
    assert_eq!(quotabar_engine::paths::app_data(), app_data);
}

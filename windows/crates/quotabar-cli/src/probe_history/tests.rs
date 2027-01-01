use super::*;
use std::sync::atomic::{AtomicU64, Ordering};

pub(crate) struct TestData(pub PathBuf);

impl TestData {
    pub fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let data = Self(std::env::temp_dir().join(format!(
            "quotabar-cli-daily-history-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        )));
        std::fs::create_dir_all(&data.0).unwrap();
        data.set_enabled(true);
        data
    }

    pub fn set_enabled(&self, enabled: bool) {
        std::fs::write(
            self.0.join("settings.json"),
            format!(r#"{{"persistUsageHistory":{enabled},"usageHistoryRetentionDays":0}}"#),
        )
        .unwrap();
    }

    pub fn exists(&self) -> bool {
        quotabar_core::usage_history::usage_history_db_path(&self.0).exists()
    }
}

impl Drop for TestData {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub(crate) fn history_plugin() -> LoadedPlugin {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../plugins/mock");
    let mut plugin = quotabar_core::plugin_engine::manifest::load_single_plugin(&dir).unwrap();
    plugin.entry_script = r#"globalThis.__openusage_plugin = { probe: function(ctx) {
        ctx.host.usageDaily.ingest({displayName:"Synthetic History", source:"local_logs", daily:[{
            date:"2026-07-15",totalTokens:123,costUsd:0.5,
            costIncomplete:true,isPartial:true,tokenCountSaturated:true
        }]});
        return {warning:"Synthetic qualification.",lines:[{type:"text",label:"Status",value:"Ready"}]};
    }};"#.into();
    plugin
}

#[test]
fn accepted_rows_keep_daily_qualifications_and_instance_identity() {
    let data = TestData::new();
    let plugin = history_plugin();
    let account = ProviderAccountContext {
        instance_id: "mock:work".into(),
        base_provider_id: "mock".into(),
        label: "Work".into(),
        credential: None,
        codex_home: None,
        store_path: None,
    };
    let pending = PendingProbe::collect(&plugin, &data.0, "test", Some(account));
    assert!(!data.exists());
    let output = pending.accept(&data.0, "mock:work");
    assert!(probe_error_message(&output).is_none());
    assert_eq!(output.provider_id, "mock:work");
    let rows = quotabar_core::usage_daily::list_all(&data.0).unwrap();
    assert_eq!(rows.len(), 1);
    let row = &rows[0];
    assert_eq!(row.instance_id, "mock:work");
    assert_eq!(row.total_tokens, Some(123));
    assert_eq!(row.cost_usd, Some(0.5));
    assert!(row.cost_incomplete);
    assert_eq!(row.is_partial, Some(true));
    assert_eq!(row.token_count_saturated, Some(true));
    PendingProbe::collect(&plugin, &data.0, "test", None).accept(&data.0, "mock");
    assert_eq!(
        quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
        2
    );
}

#[test]
fn discarding_or_mismatching_a_result_never_saves_rows() {
    let data = TestData::new();
    let plugin = history_plugin();
    drop(PendingProbe::collect(&plugin, &data.0, "test", None));
    assert!(!data.exists());
    PendingProbe::collect(&plugin, &data.0, "test", None).accept(&data.0, "other");
    assert!(!data.exists());
}

#[test]
fn save_history_is_checked_when_the_receiver_commits() {
    let data = TestData::new();
    let plugin = history_plugin();
    let pending = PendingProbe::collect(&plugin, &data.0, "test", None);
    data.set_enabled(false);
    pending.accept(&data.0, "mock");
    assert!(!data.exists());
    data.set_enabled(true);
    PendingProbe::collect(&plugin, &data.0, "test", None).accept(&data.0, "mock");
    assert_eq!(
        quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
        1
    );
}

#[test]
fn persistence_failure_keeps_the_measurement_and_adds_a_friendly_warning() {
    let data = TestData::new();
    let pending = PendingProbe::collect(&history_plugin(), &data.0, "test", None);
    std::fs::create_dir(quotabar_core::usage_history::usage_history_db_path(&data.0)).unwrap();
    let output = pending.accept(&data.0, "mock");
    assert!(probe_error_message(&output).is_none());
    assert!(output.lines.iter().any(|line| matches!(
        line, MetricLine::Badge { label, text, .. }
            if label == "History" && text == "Couldn't Save History"
    )));
    let warning = output.warning.unwrap();
    assert!(warning.starts_with("Synthetic qualification."));
    assert!(warning.contains("daily history couldn't be saved"));
}

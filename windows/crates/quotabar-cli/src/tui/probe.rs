//! Dashboard workers collect history; the UI receiver publishes accepted results.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::probe_history::PendingProbe;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::{MetricLine, PluginOutput};

/// Collects in `spawn_blocking`; the dashboard receiver owns history publication.
pub(super) async fn run_probe_with_timeout(
    plugins: Arc<Vec<LoadedPlugin>>,
    idx: usize,
    app_data: PathBuf,
    version: String,
    plugin_for_err: LoadedPlugin,
    explicit_combined: bool,
) -> PendingProbe {
    let plugin_id = plugin_for_err.manifest.id.clone();
    if !quotabar_core::usage_snapshot::combined_antigravity_scan_allowed(
        &app_data,
        &plugin_id,
        explicit_combined,
    ) {
        return PendingProbe::without_history(probe_error_output(
            &plugin_for_err,
            "Antigravity history is disabled in Settings.".into(),
        ));
    }
    let timeout_sec = crate::batch_probe::probe_timeout_secs();
    let task = tokio::task::spawn_blocking(move || {
        PendingProbe::collect(&plugins[idx], &app_data, &version, None)
    });
    receive_probe(task, &plugin_for_err, Duration::from_secs(timeout_sec)).await
}

async fn receive_probe(
    task: tokio::task::JoinHandle<PendingProbe>,
    plugin_for_err: &LoadedPlugin,
    timeout: Duration,
) -> PendingProbe {
    let plugin_id = &plugin_for_err.manifest.id;
    let timeout_sec = timeout.as_secs();
    let deadline = Instant::now() + timeout;
    match tokio::time::timeout(timeout, task).await {
        Ok(Ok(o)) if Instant::now() < deadline => o,
        Ok(Err(e)) => PendingProbe::without_history(probe_error_output(
            plugin_for_err,
            format!("probe task panicked or cancelled: {e}"),
        )),
        Err(_) | Ok(Ok(_)) => {
            eprintln!(
                "quotabar-cli: probe timed out after {timeout_sec}s for provider `{plugin_id}` \
                 (increase QUOTABAR_PROBE_TIMEOUT_SEC or disable that plugin)."
            );
            PendingProbe::without_history(probe_error_output(
                plugin_for_err,
                format!(
                    "Probe timed out after {timeout_sec}s. The provider may be waiting on the network — \
                     set QUOTABAR_PROBE_TIMEOUT_SEC or run `quotabar-cli list` to see which plugin hangs."
                ),
            ))
        }
    }
}

fn probe_error_output(plugin: &LoadedPlugin, message: String) -> PluginOutput {
    PluginOutput {
        provider_id: plugin.manifest.id.clone(),
        display_name: plugin.manifest.name.clone(),
        plan: None,
        warning: None,
        lines: vec![MetricLine::Text {
            label: "Error".into(),
            value: message,
            color: None,
            subtitle: None,
            usage: None,
            model_breakdown: None,
            status_dot: None,
            expiry_tooltip: None,
            reset_credit_expiries: None,
        }],
        icon_url: plugin.icon_data_url.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::probe_history::tests::{history_plugin, TestData};
    use quotabar_core::limits_export::probe_error_message;
    use std::sync::mpsc;

    #[test]
    fn a_successful_dashboard_probe_waits_for_ui_acceptance() {
        let data = TestData::new();
        let plugin = history_plugin();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let pending = rt.block_on(run_probe_with_timeout(
            Arc::new(vec![plugin.clone()]),
            0,
            data.0.clone(),
            "test".into(),
            plugin,
            false,
        ));
        assert!(probe_error_message(&pending.output).is_none());
        assert!(!data.exists());
        pending.accept(&data.0, "mock");
        assert_eq!(
            quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
            1
        );
        rt.shutdown_background();
    }

    #[test]
    fn a_timed_out_dashboard_worker_cannot_save_rows_when_it_finishes() {
        let data = TestData::new();
        let plugin = history_plugin();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let worker_data = data.0.clone();
        let worker_plugin = plugin.clone();
        let (release, gate) = mpsc::channel();
        let (finished, completion) = mpsc::channel();
        let task = rt.spawn_blocking(move || {
            gate.recv().unwrap();
            let pending = PendingProbe::collect(&worker_plugin, &worker_data, "test", None);
            finished.send(()).unwrap();
            pending
        });
        let timeout = rt.block_on(receive_probe(task, &plugin, Duration::ZERO));
        assert!(probe_error_message(&timeout.output).is_some());
        timeout.accept(&data.0, "mock");
        release.send(()).unwrap();
        completion.recv_timeout(Duration::from_secs(10)).unwrap();
        assert!(!data.exists());
        rt.shutdown_background();
    }
}

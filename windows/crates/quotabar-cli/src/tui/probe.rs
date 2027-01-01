//! Dashboard probes collect history; the timeout receiver admits guarded publication.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::probe_history::PendingProbe;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::{MetricLine, PluginOutput};

/// Collects in `spawn_blocking`; only the timeout receiver may admit history persistence.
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
    let worker_data = app_data.clone();
    let task = tokio::task::spawn_blocking(move || {
        PendingProbe::collect(&plugins[idx], &worker_data, &version, None)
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

pub(super) fn probe_error_output(plugin: &LoadedPlugin, message: String) -> PluginOutput {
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

    // Collection and acceptance tests complement the queued publication tests.
    async fn run_and_accept(
        plugins: Arc<Vec<LoadedPlugin>>,
        idx: usize,
        app_data: PathBuf,
        version: String,
        plugin: LoadedPlugin,
        explicit_combined: bool,
    ) -> PluginOutput {
        let pending = run_probe_with_timeout(
            plugins, idx, app_data.clone(), version, plugin.clone(), explicit_combined,
        ).await;
        let (tx, rx) = mpsc::channel::<super::super::publication::Publication>();
        let receiver = tokio::task::spawn_blocking(move || {
            let message = rx.recv_timeout(Duration::from_secs(10)).unwrap();
            let mut output = None;
            message.publish(|accepted| output = Some(accepted));
            output.unwrap()
        });
        assert!(super::super::publication::enqueue(pending, app_data, plugin, move |message| {
            tx.send(message).is_ok()
        }).await);
        receiver.await.unwrap()
    }

    #[test]
    fn dashboard_probes_use_the_saved_base_account_in_the_blocking_worker() {
        use crate::probe_history::account_tests::{checking_plugin, saved};
        let _key = crate::probe_history::tests::account_test_key();
        let data = TestData::new();
        quotabar_core::provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
        let plugin = checking_plugin();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let output = rt.block_on(run_and_accept(
            Arc::new(vec![plugin.clone()]),
            0,
            data.0.clone(),
            "test".into(),
            plugin,
            false,
        ));
        assert!(probe_error_message(&output).is_none(), "{output:?}");
        assert_eq!(output.provider_id, "mock");
        assert!(!serde_json::to_string(&output)
            .unwrap()
            .contains("cli-fixture-key"));
        assert_eq!(
            quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
            1
        );
        rt.shutdown_background();
    }

    #[test]
    fn a_busy_account_store_does_not_block_the_async_receiver() {
        use crate::probe_history::account_tests::{checking_plugin, saved};
        let _key = crate::probe_history::tests::account_test_key();
        let data = TestData::new();
        quotabar_core::provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
        let lock_path =
            quotabar_core::provider_accounts::store_path(&data.0).with_extension("lock");
        let lock = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(lock_path)
            .unwrap();
        lock.lock().unwrap();
        let plugin = checking_plugin();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let task = tokio::spawn(run_and_accept(
                Arc::new(vec![plugin.clone()]),
                0,
                data.0.clone(),
                "test".into(),
                plugin,
                false,
            ));
            let started = Instant::now();
            tokio::time::sleep(Duration::from_millis(50)).await;
            assert!(
                started.elapsed() < Duration::from_secs(2),
                "account loading blocked the async receiver"
            );
            assert!(
                !task.is_finished(),
                "the probe should wait for the account-store lock"
            );
            lock.unlock().unwrap();
            let output = task.await.unwrap();
            assert!(probe_error_message(&output).is_none(), "{output:?}");
        });
    }

    #[test]
    fn a_successful_dashboard_probe_saves_accepted_history() {
        let data = TestData::new();
        let plugin = history_plugin();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let output = rt.block_on(run_and_accept(
            Arc::new(vec![plugin.clone()]),
            0,
            data.0.clone(),
            "test".into(),
            plugin,
            false,
        ));
        assert!(probe_error_message(&output).is_none());
        assert_eq!(
            quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
            1
        );
        rt.shutdown_background();
    }

    #[test]
    fn a_busy_history_database_does_not_block_the_async_receiver() {
        let data = TestData::new();
        let plugin = history_plugin();
        let database = rusqlite::Connection::open(
            quotabar_core::usage_history::usage_history_db_path(&data.0),
        )
        .unwrap();
        database.execute_batch("BEGIN EXCLUSIVE").unwrap();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let task = tokio::spawn(run_and_accept(
                Arc::new(vec![plugin.clone()]),
                0,
                data.0.clone(),
                "test".into(),
                plugin,
                false,
            ));
            let started = Instant::now();
            tokio::time::sleep(Duration::from_millis(50)).await;
            assert!(
                started.elapsed() < Duration::from_secs(2),
                "SQLite blocked the async receiver"
            );
            assert!(
                !task.is_finished(),
                "the history writer should still be waiting for its lock"
            );
            database.execute_batch("COMMIT").unwrap();
            let output = task.await.unwrap();
            assert!(probe_error_message(&output).is_none());
            assert_eq!(
                quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
                1
            );
        });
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
        assert!(probe_error_message(&timeout.accept(&data.0, "mock")).is_some());
        release.send(()).unwrap();
        completion.recv_timeout(Duration::from_secs(10)).unwrap();
        assert!(!data.exists());
        rt.shutdown_background();
    }
}

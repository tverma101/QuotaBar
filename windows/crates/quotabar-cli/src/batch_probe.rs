//! Batch CLI (`list` / `probe` / live `export`) uses a wall-clock probe timeout (same default as the TUI).
//!
//! We use **`std::thread` + `mpsc::recv_timeout`** — **not** a per-probe Tokio `Runtime`. Creating and
//! dropping a `Runtime` after `timeout!` can **block forever** on shutdown while a `spawn_blocking`
//! probe is still running, which looked like “stuck on 11/16” after a timeout message.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use crate::probe_history::PendingProbe;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::{self, MetricLine, PluginOutput};
use quotabar_core::provider_accounts::{AccountProbe, ProviderAccountContext};

/// Same as the dashboard: `QUOTABAR_PROBE_TIMEOUT_SEC` or **120** seconds.
pub fn probe_timeout_secs() -> u64 {
    std::env::var("QUOTABAR_PROBE_TIMEOUT_SEC")
        .ok()
        .and_then(|s| s.parse().ok())
        .filter(|&s| s > 0)
        .unwrap_or(120)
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

fn exit_if_interrupted(interrupt: Option<&Arc<AtomicBool>>) {
    if let Some(f) = interrupt {
        if f.load(Ordering::SeqCst) {
            eprintln!("\nquotabar-cli: interrupted");
            std::process::exit(130);
        }
    }
}

/// Wall-clock timeout; optional **SIGINT** flag checked every ~200ms (so Ctrl+C works during a probe).
///
/// On timeout the probe **thread is left running** in the background until it finishes (same as
/// skipping ahead — we do not join it). The process exits after `list` completes, so this is bounded.
pub fn run_probe_with_timeout(
    plugin: &LoadedPlugin,
    app_data: &PathBuf,
    version: &str,
    interrupt: Option<&Arc<AtomicBool>>,
) -> PluginOutput {
    run_account_probe_with_timeout(plugin, app_data, version, interrupt, None).output
}

pub struct ProbeAttempt {
    pub output: PluginOutput,
    pub timed_out: bool,
    pub account_probe: AccountProbe,
}

/// Same concurrency cap as the desktop probe coordinator: never run more than
/// four provider probes at once, even for `list`/`probe` over many providers.
pub const MAX_PARALLEL_PROBES: usize = 4;

/// Probe every plugin in `selected` with at most [`MAX_PARALLEL_PROBES`] probes
/// in flight, and return the results in the order of `selected`. `on_done` runs
/// on the caller's thread as each probe finishes, with the number completed so
/// far and the total.
pub fn run_probes_parallel(
    selected: &[&LoadedPlugin],
    app_data: &PathBuf,
    version: &str,
    interrupt: Option<&Arc<AtomicBool>>,
    mut on_done: impl FnMut(usize, usize, &LoadedPlugin, &PluginOutput),
) -> Vec<PluginOutput> {
    let total = selected.len();
    if total == 0 {
        return Vec::new();
    }
    let worker_count = total.min(MAX_PARALLEL_PROBES);
    let next = AtomicUsize::new(0);
    let (tx, rx) = mpsc::channel::<(usize, PluginOutput)>();
    thread::scope(|scope| {
        for _ in 0..worker_count {
            let tx = tx.clone();
            let next = &next;
            scope.spawn(move || loop {
                let index = next.fetch_add(1, Ordering::SeqCst);
                if index >= total {
                    break;
                }
                let output = run_probe_with_timeout(selected[index], app_data, version, interrupt);
                if tx.send((index, output)).is_err() {
                    break;
                }
            });
        }
        drop(tx);

        let mut results: Vec<Option<PluginOutput>> = (0..total).map(|_| None).collect();
        let mut completed = 0usize;
        while completed < total {
            let Ok((index, output)) = rx.recv() else {
                break;
            };
            completed += 1;
            on_done(completed, total, selected[index], &output);
            results[index] = Some(output);
        }
        results
            .into_iter()
            .enumerate()
            .map(|(index, result)| {
                result.unwrap_or_else(|| {
                    probe_error_output(
                        selected[index],
                        "Probe worker ended unexpectedly.".to_string(),
                    )
                })
            })
            .collect()
    })
}

pub fn run_account_probe_with_timeout(
    plugin: &LoadedPlugin,
    app_data: &PathBuf,
    version: &str,
    interrupt: Option<&Arc<AtomicBool>>,
    account: Option<ProviderAccountContext>,
) -> ProbeAttempt {
    let timeout = Duration::from_secs(probe_timeout_secs());
    let plugin_for_err = plugin.clone();
    let plugin_id = account
        .as_ref()
        .map(|a| a.instance_id.clone())
        .unwrap_or_else(|| plugin.manifest.id.clone());
    let display_name = account
        .as_ref()
        .filter(|a| !a.label.trim().is_empty())
        .map(|a| format!("{} ({})", plugin.manifest.name, a.label.trim()))
        .unwrap_or_else(|| plugin.manifest.name.clone());
    let timeout_sec = timeout.as_secs();
    let deadline = Instant::now() + timeout;

    let plugin_thread = plugin.clone();
    let app_data_thread = app_data.clone();
    let version_thread = version.to_string();
    let (tx, rx) = mpsc::channel();
    let _join = thread::spawn(move || {
        let out = PendingProbe::collect(&plugin_thread, &app_data_thread, &version_thread, account);
        let _ = tx.send(out);
    });

    receive_probe(
        rx,
        &plugin_for_err,
        app_data,
        interrupt,
        &plugin_id,
        &display_name,
        deadline,
        timeout_sec,
    )
}

#[allow(clippy::too_many_arguments)]
fn receive_probe(
    rx: mpsc::Receiver<PendingProbe>,
    plugin_for_err: &LoadedPlugin,
    app_data: &PathBuf,
    interrupt: Option<&Arc<AtomicBool>>,
    plugin_id: &str,
    display_name: &str,
    deadline: Instant,
    timeout_sec: u64,
) -> ProbeAttempt {
    const TICK: Duration = Duration::from_millis(200);

    loop {
        exit_if_interrupted(interrupt);

        let now = Instant::now();
        if now >= deadline {
            eprintln!(
                "quotabar-cli: probe timed out after {timeout_sec}s for provider `{plugin_id}` \
                 (set QUOTABAR_PROBE_TIMEOUT_SEC or e.g. `quotabar-cli list cursor`.)"
            );
            return ProbeAttempt {
                output: runtime::probe_fault_output(
                    plugin_for_err,
                    plugin_id,
                    display_name,
                    format!(
                        "Probe timed out after {timeout_sec}s. The provider may be waiting on the network — \
                         set QUOTABAR_PROBE_TIMEOUT_SEC or probe fewer providers."
                    ),
                ),
                timed_out: true,
                account_probe: AccountProbe::new(None),
            };
        }

        let remaining = deadline.saturating_duration_since(now);
        let wait = TICK.min(remaining);

        match rx.recv_timeout(wait) {
            Ok(pending) => {
                // A result can arrive at the deadline while recv_timeout is returning.
                exit_if_interrupted(interrupt);
                if Instant::now() >= deadline {
                    continue;
                }
                let account_probe = pending.account_probe();
                return ProbeAttempt {
                    output: pending.accept(app_data, plugin_id),
                    timed_out: false,
                    account_probe,
                };
            }
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => {
                return ProbeAttempt {
                    output: runtime::probe_fault_output(
                        plugin_for_err,
                        plugin_id,
                        display_name,
                        "Probe thread ended without returning a result (panic?).".into(),
                    ),
                    timed_out: false,
                    account_probe: AccountProbe::new(None),
                };
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::probe_history::tests::{history_plugin, TestData};

    #[test]
    fn an_accepted_probe_saves_daily_history() {
        let data = TestData::new();
        let output = run_probe_with_timeout(&history_plugin(), &data.0, "test", None);
        assert!(quotabar_core::limits_export::probe_error_message(&output).is_none());
        assert_eq!(
            quotabar_core::usage_daily::list_all(&data.0).unwrap().len(),
            1
        );
    }

    #[test]
    fn a_worker_finishing_after_timeout_cannot_save_history() {
        let data = TestData::new();
        let plugin = history_plugin();
        let (tx, rx) = mpsc::channel();
        let (release, gate) = mpsc::channel();
        let worker_plugin = plugin.clone();
        let worker_data = data.0.clone();
        let worker = thread::spawn(move || {
            gate.recv().unwrap();
            let pending = PendingProbe::collect(&worker_plugin, &worker_data, "test", None);
            assert!(
                tx.send(pending).is_err(),
                "the timeout receiver should be gone"
            );
        });
        let attempt = receive_probe(
            rx,
            &plugin,
            &data.0,
            None,
            "mock",
            "Mock",
            Instant::now(),
            0,
        );
        assert!(attempt.timed_out);
        assert!(!data.exists());
        release.send(()).unwrap();
        worker.join().unwrap();
        assert!(!data.exists());
    }

    #[test]
    fn an_expired_result_already_in_the_channel_is_discarded() {
        let data = TestData::new();
        let plugin = history_plugin();
        let (tx, rx) = mpsc::channel();
        tx.send(PendingProbe::collect(&plugin, &data.0, "test", None))
            .ok()
            .unwrap();
        let attempt = receive_probe(
            rx,
            &plugin,
            &data.0,
            None,
            "mock",
            "Mock",
            Instant::now(),
            0,
        );
        assert!(attempt.timed_out);
        assert!(!data.exists());
    }

    #[test]
    fn a_failed_probe_cannot_save_queued_daily_history() {
        let mut plugin = mock_plugin();
        plugin.entry_script = r#"globalThis.__openusage_plugin = { probe: function(ctx) {
            ctx.host.usageDaily.ingest({daily:[{date:"2026-07-15",totalTokens:123}]});
            throw new Error("synthetic failure after collection");
        }};"#
            .into();
        let data = TestData::new();
        let output = run_probe_with_timeout(&plugin, &data.0, "test", None);
        assert!(quotabar_core::limits_export::probe_error_message(&output).is_some());
        assert!(!data.exists(), "the rejected probe wrote daily history");
    }

    fn mock_plugin() -> LoadedPlugin {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../plugins/mock");
        quotabar_core::plugin_engine::manifest::load_single_plugin(&dir).expect("load mock plugin")
    }

    #[test]
    fn parallel_probes_keep_selection_order_and_report_progress() {
        let plugin = mock_plugin();
        let plugins = vec![plugin.clone(), plugin.clone(), plugin.clone()];
        let selected: Vec<&LoadedPlugin> = plugins.iter().collect();
        let app_data = std::env::temp_dir().join(format!(
            "quotabar-cli-parallel-probe-test-{}",
            std::process::id()
        ));
        let mut done = Vec::new();
        let outputs = run_probes_parallel(
            &selected,
            &app_data,
            "test",
            None,
            |completed, total, plugin, output| {
                assert_eq!(total, 3);
                assert_eq!(plugin.manifest.id, output.provider_id);
                done.push(completed);
            },
        );
        assert_eq!(outputs.len(), 3);
        assert!(outputs.iter().all(|output| output.provider_id == "mock"));
        assert_eq!(done, vec![1, 2, 3]);
        let _ = std::fs::remove_dir_all(&app_data);
    }
}

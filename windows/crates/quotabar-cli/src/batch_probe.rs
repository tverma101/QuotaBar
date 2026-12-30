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

use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::{self, MetricLine, PluginOutput};
use quotabar_core::provider_accounts::ProviderAccountContext;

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
                let output =
                    run_probe_with_timeout(selected[index], app_data, version, interrupt);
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
    let plugin_for_err = plugin.clone();
    let plugin_id = plugin_for_err.manifest.id.clone();
    let timeout_sec = probe_timeout_secs();
    let deadline = Instant::now() + Duration::from_secs(timeout_sec);

    let plugin_thread = plugin.clone();
    let app_data_thread = app_data.clone();
    let version_thread = version.to_string();
    let (tx, rx) = mpsc::channel();
    let _join = thread::spawn(move || {
        let out = runtime::run_probe_with_account(&plugin_thread, &app_data_thread, &version_thread, account);
        let _ = tx.send(out);
    });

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
                output: probe_error_output(
                    &plugin_for_err,
                    format!(
                        "Probe timed out after {timeout_sec}s. The provider may be waiting on the network — \
                         set QUOTABAR_PROBE_TIMEOUT_SEC or probe fewer providers."
                    ),
                ),
                timed_out: true,
            };
        }

        let remaining = deadline.saturating_duration_since(now);
        let wait = TICK.min(remaining);

        match rx.recv_timeout(wait) {
            Ok(output) => return ProbeAttempt { output, timed_out: false },
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => {
                return ProbeAttempt {
                    output: probe_error_output(
                        &plugin_for_err,
                        "Probe thread ended without returning a result (panic?).".into(),
                    ),
                    timed_out: false,
                };
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mock_plugin() -> LoadedPlugin {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../plugins/mock");
        quotabar_core::plugin_engine::manifest::load_single_plugin(&dir)
            .expect("load mock plugin")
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

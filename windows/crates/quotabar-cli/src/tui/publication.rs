//! Keep saved-account acceptance alive while the dashboard consumes a queued result.

use super::{probe::probe_error_output, state::AppState, view_model::NormalizedMetricsMapper};
use crate::history::{self, SnapshotRecord};
use crate::probe_history::PendingProbe;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::PluginOutput;
use std::{
    path::{Path, PathBuf},
    sync::mpsc,
    time::Instant,
};

pub(super) struct Publication {
    output: PluginOutput,
    release: Option<mpsc::Sender<()>>,
}

impl Publication {
    // The consumer must not read or edit the account store while this callback runs.
    pub(super) fn publish(self, consume: impl FnOnce(PluginOutput)) {
        let release = self.release;
        consume(self.output);
        drop(release);
    }
}

/// Account-store and SQLite waits, including the acknowledgement, stay off the executor.
pub(super) async fn enqueue(
    pending: PendingProbe,
    app_data: PathBuf,
    plugin: LoadedPlugin,
    enqueue: impl Fn(Publication) -> bool + Clone + Send + 'static,
) -> bool {
    let id = plugin.manifest.id.clone();
    let worker_enqueue = enqueue.clone();
    match tokio::task::spawn_blocking(move || send(pending, &app_data, &id, worker_enqueue)).await {
        Ok(sent) => sent,
        Err(error) => {
            log::error!(
                "[tui:{}] result publication failed: {error}",
                plugin.manifest.id
            );
            enqueue(Publication {
                output: probe_error_output(
                    &plugin,
                    "Could not publish this provider's usage. Try refreshing again.".into(),
                ),
                release: None,
            })
        }
    }
}

/// Consume all dashboard measurements before releasing the saved-account guard.
pub(super) fn apply(
    publication: Publication,
    state: &mut AppState,
    index: usize,
    append: impl FnOnce(&SnapshotRecord) -> anyhow::Result<()>,
) {
    publication.publish(|output| {
        if index >= state.outputs.len() {
            return;
        }
        // Failed probes show their error without adding a fake measurement.
        if quotabar_core::limits_export::probe_error_message(&output).is_none() {
            let metrics = NormalizedMetricsMapper::from_output(&output);
            state.rings[index].push_percent(metrics.primary_percent);
            if state.config.persist_history {
                let record = history::record_from_output(&output, chrono::Utc::now());
                if let Err(error) = append(&record) {
                    log::error!("[tui:{}] snapshot history could not be saved: {error}", output.provider_id);
                    state.status_msg = Some("Usage refreshed, but snapshot history couldn't be saved. Try refreshing again.".into());
                }
            }
        }
        state.outputs[index] = output;
        state.last_probe[index] = Some(Instant::now());
    });
}

/// Runs on a blocking worker. Dropping an unconsumed queue message also releases the worker.
pub(super) fn send(
    pending: PendingProbe,
    app_data: &Path,
    id: &str,
    enqueue: impl FnOnce(Publication) -> bool,
) -> bool {
    pending.accept_with(app_data, id, |output| {
        let (release, consumed) = mpsc::channel();
        if !enqueue(Publication {
            output,
            release: Some(release),
        }) {
            return false;
        }
        let _ = consumed.recv();
        true
    })
}

#[cfg(test)]
#[path = "publication_tests.rs"]
mod tests;

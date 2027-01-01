//! Probe workers collect daily history. Only the receiver accepting their result may save it.

use std::path::{Path, PathBuf};

use quotabar_core::limits_export::probe_error_message;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::{self, MetricLine, PluginOutput};
use quotabar_core::provider_accounts::ProviderAccountContext;

pub struct PendingProbe {
    pub output: PluginOutput,
    payloads: Vec<String>,
}

impl PendingProbe {
    pub fn collect(
        plugin: &LoadedPlugin,
        app_data: &PathBuf,
        version: &str,
        account: Option<ProviderAccountContext>,
    ) -> Self {
        let (output, payloads) =
            runtime::run_probe_collecting_usage(plugin, app_data, version, account);
        Self { output, payloads }
    }

    pub fn without_history(output: PluginOutput) -> Self {
        Self {
            output,
            payloads: Vec::new(),
        }
    }

    /// Call only after the timeout/interrupt receiver has accepted this result.
    pub fn accept(self, app_data: &Path, expected_id: &str) -> PluginOutput {
        let Self {
            mut output,
            payloads,
        } = self;
        if probe_error_message(&output).is_some() {
            return output;
        }
        if output.provider_id != expected_id {
            log::error!(
                "[cli:{expected_id}] discarded daily history with a different provider identity"
            );
            history_warning(
                &mut output,
                "The provider returned a different account. Daily history wasn't saved.",
            );
            return output;
        }
        for payload in payloads {
            if let Err(error) =
                quotabar_core::usage_daily::ingest_json(app_data, expected_id, &payload)
            {
                log::error!("[cli:{expected_id}] daily history could not be saved: {error}");
                history_warning(
                    &mut output,
                    "Usage refreshed, but daily history couldn't be saved. Try refreshing again.",
                );
                break;
            }
        }
        output
    }
}

fn history_warning(output: &mut PluginOutput, message: &str) {
    output.warning = Some(match output.warning.take() {
        Some(warning) => format!("{warning} {message}"),
        None => message.to_string(),
    });
    // CLI tables and the dashboard render lines, while JSON readers also get the warning.
    output.lines.push(MetricLine::Badge {
        label: "History".into(),
        text: "Couldn't Save History".into(),
        color: None,
        subtitle: Some(message.to_string()),
    });
}

#[cfg(test)]
pub(crate) mod tests;

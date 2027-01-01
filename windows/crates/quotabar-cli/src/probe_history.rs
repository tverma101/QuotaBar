//! Probe workers collect daily history. Only the receiver accepting their result may save it.

use std::path::{Path, PathBuf};

use quotabar_core::limits_export::probe_error_message;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::{CollectedProbe, MetricLine, PluginOutput};
use quotabar_core::provider_accounts::{AccountProbe, ProviderAccountContext};

pub struct PendingProbe(CollectedProbe);

impl PendingProbe {
    pub fn collect(
        plugin: &LoadedPlugin,
        app_data: &PathBuf,
        version: &str,
        account: Option<ProviderAccountContext>,
    ) -> Self {
        Self(CollectedProbe::collect(
            plugin, app_data, version, account, false, None,
        ))
    }

    pub fn without_history(output: PluginOutput) -> Self {
        Self(CollectedProbe::without_history(output))
    }

    pub fn account_probe(&self) -> AccountProbe {
        self.0.account_probe()
    }

    /// Call only after the timeout/interrupt receiver has accepted this result.
    pub fn accept(self, app_data: &Path, expected_id: &str) -> PluginOutput {
        self.0
            .accept(|output, payloads| accept_history(output, payloads, app_data, expected_id))
            .unwrap_or_else(|output| output)
    }
}

fn accept_history(
    mut output: PluginOutput,
    payloads: Vec<String>,
    app_data: &Path,
    expected_id: &str,
) -> PluginOutput {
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
        if let Err(error) = quotabar_core::usage_daily::ingest_json(app_data, expected_id, &payload)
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

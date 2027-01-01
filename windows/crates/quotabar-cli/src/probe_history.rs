//! Probe workers collect daily history. Only the receiver accepting their result may save it.

use std::path::{Path, PathBuf};

use quotabar_core::limits_export::probe_error_message;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::plugin_engine::runtime::{
    probe_fault_output, CollectedProbe, MetricLine, PluginOutput,
};
use quotabar_core::provider_accounts::{self, AccountProbe, ProviderAccountContext};

pub struct PendingProbe(CollectedProbe);

impl PendingProbe {
    pub fn collect(
        plugin: &LoadedPlugin,
        app_data: &PathBuf,
        version: &str,
        account: Option<ProviderAccountContext>,
    ) -> Self {
        // Batch and TUI callers select base cards. Resolve their saved account in this
        // blocking worker on every refresh; an unreadable store must not select a different login.
        let account = match account {
            Some(account) => account,
            None => match load_base_account(app_data, &plugin.manifest.id) {
                Ok(account) => account,
                Err(error) => {
                    log::error!(
                        "[cli:{}] could not load configured account: {error}",
                        plugin.manifest.id
                    );
                    return Self::without_history(probe_fault_output(
                        plugin, &plugin.manifest.id, &plugin.manifest.name,
                        "Could not read the configured provider account. Check account setup and refresh again.".into(),
                    ));
                }
            },
        };
        Self(CollectedProbe::collect(
            plugin,
            app_data,
            version,
            Some(account),
            false,
            None,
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
        self.accept_with(app_data, expected_id, |output| output)
    }

    /// The callback and daily writes share the account guard. It must not edit saved accounts.
    pub fn accept_with<T>(
        self,
        app_data: &Path,
        expected_id: &str,
        publish: impl FnOnce(PluginOutput) -> T,
    ) -> T {
        let mut publish = Some(publish);
        match self.0.accept(|output, payloads| {
            publish.take().unwrap()(accept_history(output, payloads, app_data, expected_id))
        }) {
            Ok(accepted) => accepted,
            Err(error) => publish.take().unwrap()(error),
        }
    }
}

fn load_base_account(app_data: &Path, id: &str) -> std::io::Result<ProviderAccountContext> {
    let store = provider_accounts::load_store(app_data)?;
    let saved = store.accounts.get(id);
    if saved.is_some_and(|account| account.instance_id != id || account.base_provider_id != id) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "The saved base account has a different provider identity",
        ));
    }
    Ok(ProviderAccountContext {
        instance_id: id.into(),
        base_provider_id: id.into(),
        label: saved
            .map(|account| account.label.clone())
            .unwrap_or_default(),
        credential: saved
            .filter(|account| !account.credential.is_empty())
            .map(|account| account.credential.clone()),
        codex_home: saved.and_then(|account| account.codex_home.clone()),
        // Bind even a missing base row: a newly saved key must invalidate an in-flight local probe.
        store_path: Some(provider_accounts::store_path(app_data)),
    })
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
pub(crate) mod account_tests;
#[cfg(test)]
pub(crate) mod tests;

//! A probe result remains tied to its saved account until its caller publishes it.

use super::{host_api, manifest::LoadedPlugin, runtime};
use crate::provider_accounts::{AccountProbe, ProviderAccountContext};
use runtime::{MetricLine, PluginOutput};
use std::{cell::RefCell, path::PathBuf, rc::Rc, sync::Arc, time::Duration};

pub struct CollectedProbe {
    output: PluginOutput,
    payloads: Vec<String>,
    account: AccountProbe,
}

impl CollectedProbe {
    pub fn collect(
        plugin: &LoadedPlugin,
        app_data: &PathBuf,
        version: &str,
        account: Option<ProviderAccountContext>,
        refresh_history: bool,
        batch: Option<Arc<host_api::OpenCodeGoProbeBatch>>,
    ) -> Self {
        let account_probe = AccountProbe::new(account.as_ref());
        let usage = Rc::new(RefCell::new(host_api::DeferredUsageBuffer::default()));
        let output = runtime::run_probe_with_account_timeout(
            plugin,
            app_data,
            version,
            account,
            Duration::from_secs(runtime::PROBE_TIMEOUT_SECS),
            refresh_history,
            Some(usage.clone()),
            batch,
            account_probe.clone(),
        );
        let payloads = usage.borrow_mut().take();
        Self {
            output,
            payloads,
            account: account_probe,
        }
    }

    pub fn without_history(output: PluginOutput) -> Self {
        Self {
            output,
            payloads: Vec::new(),
            account: AccountProbe::new(None),
        }
    }

    pub fn display_name(&self) -> &str {
        &self.output.display_name
    }

    pub fn account_probe(&self) -> AccountProbe {
        self.account.clone()
    }

    pub(super) fn save_history(self, app_data: &std::path::Path) -> PluginOutput {
        self.accept(|mut output, payloads| {
            if crate::limits_export::probe_error_message(&output).is_none() {
                for payload in payloads {
                    if let Err(error) =
                        crate::usage_daily::ingest_json(app_data, &output.provider_id, &payload)
                    {
                        log::warn!(
                            "[probe:{}] daily history could not be saved: {error}",
                            output.provider_id
                        );
                        output.lines.push(MetricLine::Badge {
                            label: "History".into(),
                            text: "Couldn't Save History".into(),
                            color: None,
                            subtitle: Some(
                                "Usage refreshed, but daily history couldn't be saved. Try refreshing again.".into()
                            ),
                        });
                        break;
                    }
                }
            }
            output
        })
        .unwrap_or_else(|output| output)
    }

    /// Publish quota and history while saved-account mutations are excluded.
    /// The callback must not mutate the provider account store.
    pub fn accept<T>(
        self,
        publish: impl FnOnce(PluginOutput, Vec<String>) -> T,
    ) -> Result<T, PluginOutput> {
        let mut result = Some((self.output, self.payloads));
        match self.account.with_current(|| {
            let (output, payloads) = result.take().unwrap();
            if crate::limits_export::probe_error_message(&output).is_none() {
                self.account.publish_history_identity();
            }
            publish(output, payloads)
        }) {
            Ok(Some(accepted)) => Ok(accepted),
            state => {
                let (output, _) = result.take().unwrap();
                log::warn!(
                    "[probe:{}] saved account {} before result acceptance",
                    output.provider_id,
                    if state.is_err() {
                        "could not be checked"
                    } else {
                        "changed"
                    }
                );
                Err(account_error(output))
            }
        }
    }
}

pub(super) fn account_error(mut output: PluginOutput) -> PluginOutput {
    output.plan = None;
    output.warning = None;
    output.lines = vec![MetricLine::Badge {
        label: "Error".into(),
        text: "Account setup changed or couldn't be checked. Select the account and refresh again."
            .into(),
        color: None,
        subtitle: None,
    }];
    output
}

#[cfg(test)]
#[path = "probe_result_tests.rs"]
mod tests;

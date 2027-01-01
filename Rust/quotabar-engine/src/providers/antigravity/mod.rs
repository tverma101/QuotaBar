//! Antigravity quota and local conversation accounting.
//!
//! QuotaBar reads local conversation history and may invoke the user's installed, official
//! read-only `agy usage --json` command. No Google credential or direct quota transport exists here.

mod cli_usage;
mod mapper;
pub mod proto;
mod scanner;
pub(crate) mod timing;
mod timing_proto;

use self::cli_usage::CliUsage;
pub use self::scanner::projection::{read_projection, ProjectionError};
use self::scanner::{AntigravityScanResult, AntigravityScanner};
use super::{cancelled_snapshot, ProviderRuntime};
use crate::accounting::{
    append_token_usage, append_usage_trend, DayZone, TokenUsageOptions, UsageHistoryWindow,
};
use crate::context::RefreshContext;
use crate::host;
use crate::model::{
    ErrorCategory, MetricLine, ProviderInfo, ProviderSnapshot, ProviderUsageHistory,
};
use crate::pricing::{self, ModelPricing};
use crate::qlog;
use serde_json::Value;
use std::sync::Arc;

pub const ID: &str = "antigravity";
const USAGE_SOURCE_NOTE: &str = "From your Antigravity conversations";
/// Once-only diagnostic for a public build: the missing Session/Weekly meters are a deliberate
/// policy state, not a failed refresh. Cleared in tests via `diagnostic_gate::clear`.
const POLICY_DISABLED_LOG_GATE: &str = "antigravity.live-quota-disabled-by-policy";
const POLICY_DISABLED_LOG: &str =
    "the Antigravity CLI (agy) was not found; showing local conversation history without limits";
const HISTORY_UNREADABLE_WARNING: &str =
    "Antigravity conversation history could not be updated. Any displayed totals are last known and may be stale.";
const HISTORY_PARTIAL_WARNING: &str =
    "Some Antigravity history could not be dated or counted. Visible totals are lower bounds.";
const HISTORY_FAILED_WARNING: &str =
    "Some Antigravity conversation stores could not be fully read. Totals may be incomplete or include last-known usage.";
const EXTRA_ACCOUNT_MSG: &str =
    "Extra Antigravity accounts need a separate Antigravity login. QuotaBar reads only this PC's local Antigravity history.";
const HISTORY_PARTIAL_FAILED_WARNING: &str = "Some Antigravity stores could not be fully read, and some history could not be dated or counted. Totals may be incomplete or include last-known usage.";

struct StrategyResult {
    plan: Option<String>,
    lines: Vec<MetricLine>,
    replaces_prior_quota_progress: bool,
    warning: Option<String>,
}

impl StrategyResult {
    fn empty() -> Self {
        StrategyResult {
            plan: None,
            lines: Vec::new(),
            replaces_prior_quota_progress: false,
            warning: None,
        }
    }
}

#[derive(Clone)]
struct HistoryResult {
    history: Option<ProviderUsageHistory>,
    lines: Vec<MetricLine>,
    warning: Option<String>,
}

pub struct AntigravityProvider {
    info: ProviderInfo,
    scanner: AntigravityScanner,
    pricing_override: Option<Arc<ModelPricing>>,
    /// Whether public builds read limits through the user's own `agy usage --json`. Off for
    /// test fixtures so a developer's installed `agy` never runs under `cargo test`.
    reads_agy_usage: bool,
}

impl AntigravityProvider {
    pub fn live() -> Self {
        AntigravityProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: "Antigravity".into(),
            },
            scanner: AntigravityScanner::live(),
            pricing_override: None,
            reads_agy_usage: true,
        }
    }

    #[cfg(test)]
    fn with_scanner(scanner: AntigravityScanner) -> Self {
        AntigravityProvider {
            info: ProviderInfo {
                id: ID.into(),
                display_name: "Antigravity".into(),
            },
            scanner,
            pricing_override: None,
            reads_agy_usage: false,
        }
    }

    /// Public live limits: the official `agy usage --json` command, relaunched only when local
    /// Antigravity activity, a passed reset, or the idle ceiling says the limits could have moved.
    fn agy_usage_quota(&self, ctx: &RefreshContext) -> StrategyResult {
        let usage = if self.reads_agy_usage {
            cli_usage::read(ctx, || Some(self.scanner.activity_fingerprint()))
        } else {
            CliUsage::NotInstalled
        };
        match usage {
            CliUsage::Limits(lines) => StrategyResult {
                lines,
                replaces_prior_quota_progress: true,
                ..StrategyResult::empty()
            },
            CliUsage::Unavailable {
                warning,
                keeps_prior,
            } => StrategyResult {
                replaces_prior_quota_progress: !keeps_prior,
                warning: Some(warning.to_string()),
                ..StrategyResult::empty()
            },
            CliUsage::NotInstalled => {
                if host::log_enabled(host::LogLevel::Info) {
                    host::diagnostic_gate::log_once(POLICY_DISABLED_LOG_GATE, || {
                        qlog!(Info, host::plugin_tag(ID), "{POLICY_DISABLED_LOG}");
                    });
                }
                StrategyResult {
                    replaces_prior_quota_progress: true,
                    ..StrategyResult::empty()
                }
            }
        }
    }

    pub fn with_pricing_override(mut self, pricing: Arc<ModelPricing>) -> Self {
        self.pricing_override = Some(pricing);
        self
    }

    fn pricing(&self, ctx: &RefreshContext) -> Arc<ModelPricing> {
        self.pricing_override
            .clone()
            .unwrap_or_else(|| pricing::shared().current(ctx.skip_model_catalog_refresh))
    }

    fn scan_history(&self, ctx: &RefreshContext, pricing: &ModelPricing) -> Option<HistoryResult> {
        if ctx.is_cancelled() {
            return None;
        }
        let days = UsageHistoryWindow::lifetime_days(ctx.now, DayZone::Local);
        let AntigravityScanResult {
            scan,
            has_read_failures,
            ..
        } = self.scanner.scan(days, ctx.now, pricing, &ctx.cancel);
        if ctx.is_cancelled() {
            return None;
        }
        let Some(scan) = scan else {
            return has_read_failures.then(|| HistoryResult {
                history: None,
                lines: Vec::new(),
                warning: Some(HISTORY_UNREADABLE_WARNING.into()),
            });
        };
        let partial_days = scan.unmeasured_usage_days.clone().unwrap_or_default();
        let has_only_unmeasured = scan.series.daily.is_empty() && !partial_days.is_empty();
        let history = (!has_only_unmeasured).then(|| ProviderUsageHistory {
            series: scan.series.clone(),
            model_usage: scan.model_usage.clone(),
            unknown_models_by_day: scan.unknown_models_by_day.clone(),
            api_estimate_by_day: scan.api_estimate_by_day.clone(),
            api_estimate_incomplete_days: scan.api_estimate_incomplete_days.clone(),
            partial_days: scan.unmeasured_usage_days.clone(),
            estimated_cost_days: scan.estimated_cost_days.clone(),
        });
        let mut lines = Vec::new();
        if !has_only_unmeasured {
            let options = TokenUsageOptions {
                estimated: false,
                unknown_models_by_day: scan.unknown_models_by_day.clone(),
                model_usage: scan.model_usage.clone(),
                model_source_note: Some(USAGE_SOURCE_NOTE.into()),
                partial_days: partial_days.clone(),
                api_estimate_by_day: scan.api_estimate_by_day.clone(),
                estimated_cost_days: scan.estimated_cost_days.clone(),
            };
            append_token_usage(&scan.series, &mut lines, ctx.now, &options);
            append_usage_trend(
                &scan.series,
                &mut lines,
                ctx.now,
                USAGE_SOURCE_NOTE,
                &partial_days,
                Some("incomplete Antigravity history is shown as a lower bound"),
            );
        }
        let warning = if partial_days.is_empty() {
            has_read_failures.then(|| HISTORY_FAILED_WARNING.to_string())
        } else if has_read_failures {
            Some(HISTORY_PARTIAL_FAILED_WARNING.to_string())
        } else {
            Some(HISTORY_PARTIAL_WARNING.to_string())
        };
        Some(HistoryResult {
            history,
            lines,
            warning,
        })
    }
}

/// Extra rows would repeat the base card's machine-local history. Saved credentials are not a
/// substitute: public builds never read Google logins, so the row must fail closed.
fn extra_account_requested(config: Option<&Value>) -> bool {
    let Some(object) = config.and_then(Value::as_object) else {
        return false;
    };
    let read = |key: &str| {
        object
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
    };
    let base = read("baseProviderID").unwrap_or(ID);
    let Some(instance) = read("providerID").or_else(|| read("cardID")) else {
        return false;
    };
    if instance == base || matches!(instance, ID | "antigravity-cli") {
        return false;
    }
    true
}

impl ProviderRuntime for AntigravityProvider {
    fn info(&self) -> &ProviderInfo {
        &self.info
    }

    fn has_local_credentials(&self) -> bool {
        // Silent setup probe only locates history or an installed executable; never launches agy.
        self.scanner.has_local_history() || (self.reads_agy_usage && cli_usage::locate().is_some())
    }

    fn has_local_credentials_with_config(&self, config: Option<&Value>) -> bool {
        !extra_account_requested(config) && self.has_local_credentials()
    }

    fn unload_caches(&self) {
        AntigravityScanner::unload_caches();
    }

    fn refresh(&self, ctx: &RefreshContext) -> ProviderSnapshot {
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        if extra_account_requested(ctx.config.as_ref()) {
            return ProviderSnapshot::error(
                &self.info,
                EXTRA_ACCOUNT_MSG,
                ErrorCategory::NotAvailable,
                ctx.now,
            );
        }
        let may_replace = ctx.scope.refreshes_quota_domain();
        let history = if ctx.scope.skips_local_accounting() {
            None
        } else {
            let pricing = self.pricing(ctx);
            self.scan_history(ctx, &pricing)
        };
        let result = if ctx.scope.suppresses_live_quota() {
            StrategyResult::empty()
        } else {
            self.agy_usage_quota(ctx)
        };
        if ctx.is_cancelled() {
            return cancelled_snapshot(&self.info, ctx);
        }
        if ctx.scope.skips_local_accounting() {
            let mut snapshot =
                ProviderSnapshot::new(&self.info, result.plan, result.lines, ctx.now);
            snapshot.warning = result.warning;
            snapshot.replaces_prior_quota_progress =
                may_replace.then_some(result.replaces_prior_quota_progress);
            return snapshot;
        }
        let mut lines = result.lines;
        if let Some(history) = &history {
            lines.extend(history.lines.iter().cloned());
        }
        let mut snapshot = ProviderSnapshot::new(&self.info, result.plan, lines, ctx.now);
        snapshot.usage_history = history.as_ref().and_then(|history| history.history.clone());
        snapshot.history_refreshed_at = snapshot.usage_history.as_ref().map(|_| ctx.now);
        snapshot.warning = result.warning;
        snapshot.history_warning = history.as_ref().and_then(|history| history.warning.clone());
        snapshot.replaces_prior_quota_progress =
            may_replace.then_some(result.replaces_prior_quota_progress);
        snapshot
    }
}

#[cfg(test)]
mod tests;

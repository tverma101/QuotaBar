//! Refreshes a provider in the shared Rust engine and returns the output its plugin would.
//!
//! A provider's `plugin.json` and icon still describe it to the app and the CLI. Only the refresh
//! moves, and one refresh uses the engine or the plugin, never both.

use crate::engine_host::EngineHost;
use crate::plugin_engine::host_api::DeferredUsage;
use crate::plugin_engine::manifest::LoadedPlugin;
use crate::plugin_engine::runtime::{
    BarChartPoint, MetricLine, ModelSpendBreakdown, PluginOutput, ProgressFormat, UsageMeasurement,
    probe_fault_output,
};
use crate::provider_accounts::ProviderAccountContext;
use quotabar_engine::Engine;
use quotabar_engine::accounting::format_count_row;
use quotabar_engine::context::{CancelToken, RefreshContext, Scope};
use quotabar_engine::model::{
    self, MetricChartPoint, MetricKind, MetricValue, ModelUsageBreakdown, ProviderSnapshot,
    Timestamp,
};
use quotabar_engine::paths::{self, Paths};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, Once};
use std::time::{Duration, Instant};

mod accounts;
mod history;
#[cfg(test)]
pub(crate) mod test_runtime;

/// Providers that may refresh in the engine on Windows.
pub const PROVIDERS: &[&str] = &["hermes", "openrouter", "copilot", "zai"];

/// Providers that refresh in the engine unless [`PROVIDERS_ENV`] overrides the selection.
pub const DEFAULT_PROVIDERS: &[&str] = &["hermes"];

/// Comma-separated provider IDs to refresh in the engine. Unset uses [`DEFAULT_PROVIDERS`] in the
/// engine and every other provider's plugin. When set, the list replaces the default selection;
/// an empty value returns every provider to its plugin.
pub const PROVIDERS_ENV: &str = "QUOTABAR_ENGINE_PROVIDERS";

/// Gives the engine this app's log, credentials and data folder. Call before any engine use.
/// Later calls change nothing and return false.
pub fn configure_once(app_data: &Path) -> bool {
    static CONFIGURED: Once = Once::new();
    let mut first = false;
    CONFIGURED.call_once(|| {
        first = true;
        quotabar_engine::host::set_host(Arc::new(EngineHost));
        paths::configure(Paths { home: paths::home(), app_data: app_data.to_path_buf() });
        let proxy = crate::proxy_config::get_resolved_proxy().map(|resolved| resolved.proxy.clone());
        if !quotabar_engine::http::configure_plugin_host(proxy) {
            log::error!("[engine] HTTP was initialized before desktop host configuration");
            panic!("shared engine HTTP must be configured before first use");
        }
        let setting = std::env::var(PROVIDERS_ENV).ok();
        for id in requested(setting.as_deref().unwrap_or_default()) {
            if !PROVIDERS.contains(&id) {
                log::warn!("[engine] {PROVIDERS_ENV} names {id}, which the shared engine doesn't refresh yet");
            }
        }
        for id in PROVIDERS {
            if serves_setting(setting.as_deref(), id) {
                if setting.is_none() && DEFAULT_PROVIDERS.contains(id) {
                    log::info!("[engine] {id} refreshes in the shared engine (default)");
                } else {
                    log::info!("[engine] {id} refreshes in the shared engine");
                }
            } else if setting.is_some() && DEFAULT_PROVIDERS.contains(id) {
                log::warn!("[engine] {id} uses its retained plugin ({PROVIDERS_ENV} overrides the default)");
            }
        }
    });
    first
}

/// Whether this provider's refresh goes to the engine instead of its plugin.
pub fn serves(provider_id: &str) -> bool {
    #[cfg(test)]
    if test_runtime::engine(provider_id).is_some() {
        return true;
    }
    serves_setting(std::env::var(PROVIDERS_ENV).ok().as_deref(), provider_id)
}

fn serves_setting(setting: Option<&str>, provider_id: &str) -> bool {
    match setting {
        Some(setting) => selects(setting, provider_id),
        None => DEFAULT_PROVIDERS.contains(&provider_id),
    }
}

fn selects(setting: &str, provider_id: &str) -> bool {
    PROVIDERS.contains(&provider_id) && requested(setting).any(|id| id == provider_id)
}

fn requested(setting: &str) -> impl Iterator<Item = &str> {
    setting
        .split(',')
        .map(str::trim)
        .filter(|id| !id.is_empty())
}

/// One engine refresh. `None` when the engine doesn't have the provider.
pub fn refresh(
    provider_id: &str,
    instance_id: &str,
    ctx: RefreshContext,
) -> Option<ProviderSnapshot> {
    let request = InFlight::start(instance_id, &ctx.cancel);
    #[cfg(test)]
    if let Some(engine) = test_runtime::engine(provider_id) {
        return engine.refresh(provider_id, ctx, Some(request.id));
    }
    Engine::global().refresh(provider_id, ctx, Some(request.id))
}

/// Stops the engine refresh running for this account. Returns whether there was one.
pub fn cancel(instance_id: &str) -> bool {
    let Some(token) = in_flight()
        .get(instance_id)
        .map(|request| request.cancel.clone())
    else {
        return false;
    };
    token.cancel();
    true
}

/// Keep the caller's token so a late cancel cannot leave an unused engine registry entry.
struct RunningRequest {
    id: u64,
    cancel: CancelToken,
}

struct InFlight {
    instance_id: String,
    id: u64,
}

fn in_flight() -> MutexGuard<'static, HashMap<String, RunningRequest>> {
    static RUNNING: LazyLock<Mutex<HashMap<String, RunningRequest>>> =
        LazyLock::new(Mutex::default);
    RUNNING
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl InFlight {
    fn start(instance_id: &str, cancel: &CancelToken) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        in_flight().insert(
            instance_id.to_string(),
            RunningRequest {
                id,
                cancel: cancel.clone(),
            },
        );
        Self {
            instance_id: instance_id.to_string(),
            id,
        }
    }
}

impl Drop for InFlight {
    fn drop(&mut self) {
        let mut running = in_flight();
        if running
            .get(&self.instance_id)
            .is_some_and(|request| request.id == self.id)
        {
            running.remove(&self.instance_id);
        }
    }
}

/// The engine's side of a probe. History returns through the caller's deferred buffer;
/// only the caller's accepted publication may write it to the Windows history store.
pub(crate) fn probe(
    plugin: &LoadedPlugin,
    instance_id: &str,
    display_name: &str,
    account: Option<&ProviderAccountContext>,
    timeout: Duration,
    deferred_usage: Option<DeferredUsage>,
) -> PluginOutput {
    let failed = |message: String| probe_fault_output(plugin, instance_id, display_name, message);
    let name = &plugin.manifest.name;
    let credentials = match accounts::credentials(&plugin.manifest.id, instance_id, account) {
        Ok(credentials) => credentials,
        Err(message) => {
            log::warn!("[engine] account binding failed: {message}");
            return failed(message.to_string());
        }
    };
    let deadline = Instant::now() + timeout;
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.cancel = CancelToken::with_deadline(deadline);
    ctx.account_credentials = credentials;
    let Some(snapshot) = refresh(&plugin.manifest.id, instance_id, ctx) else {
        return failed(format!("{name} isn't available in the shared engine."));
    };
    // A provider can finish its final operation as its deadline expires. Never publish that
    // result as success, even if it has not classified the cancellation itself.
    if Instant::now() >= deadline {
        return failed(format!("probe timed out after {}s", timeout.as_secs()));
    }
    if let Some(usage) = deferred_usage {
        let payload = match history::hermes_payload(&snapshot, display_name) {
            Ok(payload) => payload,
            Err(error) => {
                log::error!("[engine:{instance_id}] history serialization failed: {error}");
                return failed("Couldn't prepare usage history. Try refreshing again.".into());
            }
        };
        if Instant::now() >= deadline {
            return failed(format!("probe timed out after {}s", timeout.as_secs()));
        }
        if let Some(payload) = payload {
            if let Err(message) = usage.borrow_mut().push(payload) {
                log::error!("[engine:{instance_id}] history queue failed: {message}");
                return failed("Usage history is too large to save. Try refreshing again.".into());
            }
        }
    }
    plugin_output(snapshot, instance_id, display_name, &plugin.icon_data_url)
}

/// Converts an engine snapshot to plugin output. Errors stay what they are in both: an `Error` badge.
///
/// The plugin shape has no field for a meter's `detail`, a breakdown's source note, variants and
/// unpriced model names, or the engine's cache hints, so those stay behind.
pub fn plugin_output(
    snapshot: ProviderSnapshot,
    instance_id: &str,
    display_name: &str,
    icon_url: &str,
) -> PluginOutput {
    let warnings: Vec<String> = [snapshot.warning, snapshot.history_warning]
        .into_iter()
        .flatten()
        .collect();
    PluginOutput {
        provider_id: instance_id.to_string(),
        display_name: display_name.to_string(),
        plan: snapshot.plan,
        warning: (!warnings.is_empty()).then(|| warnings.join(" ")),
        lines: snapshot.lines.into_iter().map(metric_line).collect(),
        icon_url: icon_url.to_string(),
    }
}

fn metric_line(line: model::MetricLine) -> MetricLine {
    match line {
        model::MetricLine::Text {
            label,
            value,
            color_hex,
            subtitle,
        } => MetricLine::Text {
            label,
            value,
            color: color_hex,
            subtitle,
            usage: None,
            model_breakdown: None,
            status_dot: None,
            expiry_tooltip: None,
            reset_credit_expiries: None,
        },
        model::MetricLine::Values {
            label,
            values,
            color_hex,
            expiries_at,
            model_breakdown,
            ..
        } => {
            let expiries: Vec<String> = expiries_at.into_iter().filter_map(iso_time).collect();
            MetricLine::Text {
                label,
                value: values
                    .iter()
                    .map(value_text)
                    .collect::<Vec<_>>()
                    .join(" · "),
                color: color_hex,
                subtitle: None,
                usage: usage_measurement(&values),
                model_breakdown: model_breakdown.and_then(model_rows),
                status_dot: None,
                expiry_tooltip: None,
                reset_credit_expiries: (!expiries.is_empty()).then_some(expiries),
            }
        }
        model::MetricLine::Progress {
            label,
            used,
            limit,
            format,
            resets_at,
            period_duration_ms,
            color_hex,
            ..
        } => {
            MetricLine::Progress {
                label,
                used,
                limit,
                format: match format {
                    model::ProgressFormat::Percent => ProgressFormat::Percent,
                    model::ProgressFormat::Dollars => ProgressFormat::Dollars,
                    // Plugin meters know only US dollars, so name any other currency as the unit.
                    model::ProgressFormat::Currency(suffix)
                    | model::ProgressFormat::Count(suffix) => ProgressFormat::Count { suffix },
                },
                resets_at: resets_at.and_then(iso_time),
                period_duration_ms: period_duration_ms.and_then(|ms| u64::try_from(ms).ok()),
                color: color_hex,
                session_start_signal: None,
            }
        }
        model::MetricLine::Badge {
            label,
            text,
            color_hex,
            subtitle,
        } => MetricLine::Badge {
            label,
            text,
            color: color_hex,
            subtitle,
        },
        model::MetricLine::Chart {
            label,
            points,
            note,
        } => MetricLine::BarChart {
            label,
            points: points.into_iter().map(chart_point).collect(),
            note,
            color: None,
        },
    }
}

/// `~` marks an estimate or a period still in progress, and `≥` an amount known to be too low.
fn value_text(value: &MetricValue) -> String {
    let mark = if value.is_lower_bound == Some(true) || value.token_count_saturated == Some(true) {
        "≥"
    } else if value.estimated || value.is_partial == Some(true) {
        "~"
    } else {
        ""
    };
    let number = value.number;
    let amount = match (value.kind, &value.currency_code) {
        (MetricKind::Dollars, None) => format!("${number:.2}"),
        (MetricKind::Dollars, Some(code)) => format!("{number:.2} {code}"),
        (MetricKind::Percent, _) => format!("{}%", format_count_row(number)),
        (MetricKind::Count, _) => format_count_row(number),
    };
    match &value.label {
        Some(label) => format!("{mark}{amount} {label}"),
        None => format!("{mark}{amount}"),
    }
}

/// The exact amounts behind a spend row's rounded text, for Total Spend.
fn usage_measurement(values: &[MetricValue]) -> Option<UsageMeasurement> {
    let tokens = values.iter().find(|value| {
        value.kind == MetricKind::Count && value.label.as_deref() == Some("tokens")
    })?;
    let cost = values
        .iter()
        .find(|value| value.kind == MetricKind::Dollars && value.currency_code.is_none());
    Some(UsageMeasurement {
        tokens: tokens.number as u64,
        cost_usd: cost.map(|cost| cost.number),
        cost_incomplete: match cost {
            Some(cost) => cost.is_partial == Some(true) || cost.is_lower_bound == Some(true),
            None => tokens.number > 0.0,
        },
    })
}

fn model_rows(breakdown: ModelUsageBreakdown) -> Option<Vec<ModelSpendBreakdown>> {
    let total = breakdown.total_tokens as f64;
    let rows: Vec<_> = breakdown
        .models
        .into_iter()
        .map(|entry| ModelSpendBreakdown {
            tokens: u64::try_from(entry.total_tokens).unwrap_or(0),
            cost_usd: entry.cost_usd,
            cost_incomplete: entry.has_incomplete_cost(),
            percent: if total > 0.0 {
                (entry.total_tokens as f64 / total * 1000.0).round() / 10.0
            } else {
                0.0
            },
            model: entry.model,
        })
        .collect();
    (!rows.is_empty()).then_some(rows)
}

fn chart_point(point: MetricChartPoint) -> BarChartPoint {
    let cost = point.cost_usd.filter(|cost| *cost > 0.0).map(|cost| {
        format!(
            "{}${cost:.2}",
            if point.cost_is_lower_bound == Some(true) {
                "≥"
            } else {
                ""
            }
        )
    });
    let parts: Vec<String> = cost.into_iter().chain(point.value_label).collect();
    BarChartPoint {
        label: point.label,
        value: point.value,
        value_label: (!parts.is_empty()).then(|| parts.join(" · ")),
    }
}

fn iso_time(at: Timestamp) -> Option<String> {
    chrono::DateTime::from_timestamp_millis((at * 1000.0).round() as i64)
        .map(|time| time.to_rfc3339_opts(chrono::SecondsFormat::Millis, true))
}

#[cfg(test)]
#[path = "engine_bridge/fixture_support.rs"]
mod fixture_support;

#[cfg(test)]
#[path = "engine_bridge/provider_test_support.rs"]
mod provider_test_support;

#[cfg(test)]
#[path = "engine_bridge/hermes_fixtures_tests.rs"]
mod hermes_fixtures_tests;

#[cfg(test)]
#[path = "engine_bridge/openrouter_fixtures_tests.rs"]
mod openrouter_fixtures_tests;

#[cfg(test)]
#[path = "engine_bridge/openrouter_dispatch_tests.rs"]
mod openrouter_dispatch_tests;

#[cfg(test)]
#[path = "engine_bridge/zai_dispatch_support.rs"]
mod zai_dispatch_support;
#[cfg(test)]
#[path = "engine_bridge/zai_dispatch_tests.rs"]
mod zai_dispatch_tests;

#[cfg(test)]
#[path = "engine_bridge/zai_fixtures_tests.rs"]
mod zai_fixtures_tests;

#[cfg(test)]
#[path = "engine_bridge/zai_rollout_tests.rs"]
mod zai_rollout_tests;

#[cfg(test)]
#[path = "engine_bridge/openrouter_rollout_tests.rs"]
mod openrouter_rollout_tests;

#[cfg(test)]
#[path = "engine_bridge/hermes_rollout_tests.rs"]
mod hermes_rollout_tests;

#[cfg(test)]
#[path = "engine_bridge/copilot_fixtures_tests.rs"]
mod copilot_fixtures_tests;

#[cfg(test)]
#[path = "engine_bridge/copilot_dispatch_tests.rs"]
mod copilot_dispatch_tests;

#[cfg(test)]
#[path = "engine_bridge/copilot_rollout_tests.rs"]
mod copilot_rollout_tests;

#[cfg(test)]
#[path = "engine_bridge_tests.rs"]
mod tests;

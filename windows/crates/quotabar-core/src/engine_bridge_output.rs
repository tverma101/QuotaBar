//! Engine snapshot to Windows plugin-output conversion.

use crate::plugin_engine::runtime::{
    BarChartPoint, MetricLine, ModelSpendBreakdown, PluginOutput, ProgressFormat, UsageMeasurement,
};
use quotabar_engine::accounting::format_count_row;
use quotabar_engine::model::{
    self, MetricChartPoint, MetricKind, MetricValue, ModelUsageBreakdown, ProviderSnapshot,
    Timestamp,
};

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
    // Public builds hide live Antigravity quota meters and their warning. History stays visible.
    let hide_antigravity_quota =
        crate::google_terms::blocks(crate::google_terms::is_antigravity_plugin(instance_id));
    let warnings: Vec<String> = if hide_antigravity_quota {
        snapshot.history_warning.into_iter().collect()
    } else {
        [snapshot.warning, snapshot.history_warning]
            .into_iter()
            .flatten()
            .collect()
    };
    let plan = if hide_antigravity_quota { None } else { snapshot.plan };
    let lines = if hide_antigravity_quota {
        snapshot
            .lines
            .into_iter()
            .filter(|line| !matches!(line, model::MetricLine::Progress { .. }))
            .map(metric_line)
            .collect()
    } else {
        snapshot.lines.into_iter().map(metric_line).collect()
    };
    PluginOutput {
        provider_id: instance_id.to_string(),
        display_name: display_name.to_string(),
        plan,
        warning: (!warnings.is_empty()).then(|| warnings.join(" ")),
        lines,
        icon_url: icon_url.to_string(),
    }
}

pub(super) fn metric_line(line: model::MetricLine) -> MetricLine {
    match line {
        model::MetricLine::Text { label, value, color_hex, subtitle } => MetricLine::Text {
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
        model::MetricLine::Values { label, values, color_hex, expiries_at, model_breakdown, .. } => {
            let expiries: Vec<String> = expiries_at.into_iter().filter_map(iso_time).collect();
            MetricLine::Text {
                label,
                value: values.iter().map(value_text).collect::<Vec<_>>().join(" · "),
                color: color_hex,
                subtitle: None,
                usage: usage_measurement(&values),
                model_breakdown: model_breakdown.and_then(model_rows),
                status_dot: None,
                expiry_tooltip: None,
                reset_credit_expiries: (!expiries.is_empty()).then_some(expiries),
            }
        }
        model::MetricLine::Progress { label, used, limit, format, resets_at, period_duration_ms, color_hex, .. } => {
            MetricLine::Progress {
                label,
                used,
                limit,
                format: match format {
                    model::ProgressFormat::Percent => ProgressFormat::Percent,
                    model::ProgressFormat::Dollars => ProgressFormat::Dollars,
                    // Plugin meters know only US dollars, so name any other currency as the unit.
                    model::ProgressFormat::Currency(suffix) | model::ProgressFormat::Count(suffix) => {
                        ProgressFormat::Count { suffix }
                    }
                },
                resets_at: resets_at.and_then(iso_time),
                period_duration_ms: period_duration_ms.and_then(|ms| u64::try_from(ms).ok()),
                color: color_hex,
                session_start_signal: None,
            }
        }
        model::MetricLine::Badge { label, text, color_hex, subtitle } => {
            MetricLine::Badge { label, text, color: color_hex, subtitle }
        }
        model::MetricLine::Chart { label, points, note } => MetricLine::BarChart {
            label,
            points: points.into_iter().map(chart_point).collect(),
            note,
            color: None,
        },
    }
}

/// `~` marks an estimate or a period still in progress, and `≥` an amount known to be too low.
pub(super) fn value_text(value: &MetricValue) -> String {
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
    let tokens = values
        .iter()
        .find(|value| value.kind == MetricKind::Count && value.label.as_deref() == Some("tokens"))?;
    let cost = values.iter().find(|value| value.kind == MetricKind::Dollars && value.currency_code.is_none());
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
            percent: if total > 0.0 { (entry.total_tokens as f64 / total * 1000.0).round() / 10.0 } else { 0.0 },
            model: entry.model,
        })
        .collect();
    (!rows.is_empty()).then_some(rows)
}

fn chart_point(point: MetricChartPoint) -> BarChartPoint {
    let cost = point.cost_usd.filter(|cost| *cost > 0.0).map(|cost| {
        format!("{}${cost:.2}", if point.cost_is_lower_bound == Some(true) { "≥" } else { "" })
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

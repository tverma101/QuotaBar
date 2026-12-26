//! Shared metric labels and formatting for the official agy quota command.

use crate::model::{MetricLine, ProgressFormat};

pub const SESSION_LABEL: &str = "Session";
pub const WEEKLY_LABEL: &str = "Weekly";
pub const CLAUDE_LABEL: &str = "Claude";
pub const CLAUDE_WEEKLY_LABEL: &str = "Claude Weekly";
pub const SESSION_MS: i64 = 18_000_000;
pub const WEEK_MS: i64 = 604_800_000;

pub fn line(label: &str, fraction: f64, reset_time: Option<f64>, period_ms: i64) -> MetricLine {
    let clamped = fraction.clamp(0.0, 1.0);
    let used = (1.0 - clamped) * 100.0;
    MetricLine::Progress {
        label: label.to_string(),
        used,
        limit: 100.0,
        format: ProgressFormat::Percent,
        resets_at: reset_time,
        period_duration_ms: Some(period_ms),
        color_hex: None,
        detail: None,
    }
}

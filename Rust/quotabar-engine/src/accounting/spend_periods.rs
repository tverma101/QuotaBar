//! Configurable dashboard spend periods (Swift `SpendPeriodSettings`).
//!
//! The engine produces the spend rows once, in the provider's snapshot. When a caller supplies
//! `spendPeriods` in the refresh / refreshBatch provider config, the accounting layer emits only the
//! requested periods, in `first`, `middle`, `last` order. When the key is absent it emits the legacy
//! Today / Yesterday / Last 30 Days rows so an older host keeps rendering unchanged.
//!
//! This module only reads a preference value. It never touches credentials or the network.

use super::day::{format_day, DayZone};
use crate::model::Timestamp;
use crate::qlog;
use chrono::Days;
use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeSet;

/// Swift `SpendPeriodSettings.Selection.dayRange`. The upper bound is the retained local history
/// window (`UsageHistoryWindow.lifetimeDays`), so a custom period can never outlive its data.
pub const MIN_CUSTOM_DAYS: i64 = 1;
pub const MAX_CUSTOM_DAYS: i64 = 3653;

/// Swift `SpendPeriodSettings.Preset` raw values.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
pub enum Preset {
    #[serde(rename = "Today")]
    Today,
    #[serde(rename = "Yesterday")]
    Yesterday,
    #[serde(rename = "Last 7 Days")]
    Week,
    #[serde(rename = "Last 30 Days")]
    Month,
    #[serde(rename = "Custom")]
    Custom,
}

fn default_custom_days() -> i64 {
    14
}

fn default_first() -> Selection {
    Selection {
        preset: Preset::Today,
        custom_days: default_custom_days(),
    }
}

fn default_middle() -> Selection {
    Selection {
        preset: Preset::Week,
        custom_days: default_custom_days(),
    }
}

fn default_last() -> Selection {
    Selection {
        preset: Preset::Month,
        custom_days: default_custom_days(),
    }
}

/// Swift `SpendPeriodSettings.Selection`, decoded from the same `preset` / `customDays` keys its
/// synthesized `Codable` writes.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Selection {
    pub preset: Preset,
    #[serde(default = "default_custom_days")]
    pub custom_days: i64,
}

impl Selection {
    /// Swift `Selection.days`: presets are fixed; a custom length is clamped into `dayRange`, which
    /// makes a negative or oversized value deterministic instead of reversing the window.
    pub fn days(&self) -> i64 {
        match self.preset {
            Preset::Today | Preset::Yesterday => 1,
            Preset::Week => 7,
            Preset::Month => 30,
            Preset::Custom => self.custom_days.clamp(MIN_CUSTOM_DAYS, MAX_CUSTOM_DAYS),
        }
    }

    /// Swift `Selection.legacyLineLabel` / `title`.
    pub fn title(&self) -> String {
        match self.preset {
            Preset::Yesterday => "Yesterday".to_string(),
            Preset::Today => "Today".to_string(),
            Preset::Week => "Last 7 Days".to_string(),
            Preset::Month => "Last 30 Days".to_string(),
            Preset::Custom => match self.days() {
                1 => "Today".to_string(),
                30 => "Last 30 Days".to_string(),
                days => format!("Last {days} Days"),
            },
        }
    }

    /// Swift `Selection.dayKeys(through:calendar:)`: a `days`-long inclusive window ending today,
    /// or ending yesterday for the Yesterday preset.
    pub fn day_keys(&self, now: Timestamp, zone: DayZone) -> BTreeSet<String> {
        let Some(end) = zone.local_date(now).and_then(|date| {
            if self.preset == Preset::Yesterday {
                date.checked_sub_days(Days::new(1))
            } else {
                Some(date)
            }
        }) else {
            return BTreeSet::new();
        };
        (0..self.days() as u64)
            .filter_map(|offset| end.checked_sub_days(Days::new(offset)))
            .map(format_day)
            .collect()
    }
}

/// Swift `SpendPeriodSettings`. All three selections have host defaults, so a config that supplies
/// only one slot still yields a complete, deterministic set of periods.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpendPeriodSettings {
    #[serde(default = "default_first")]
    pub first: Selection,
    #[serde(default = "default_middle")]
    pub middle: Selection,
    #[serde(default = "default_last")]
    pub last: Selection,
}

impl SpendPeriodSettings {
    /// Decode the optional `spendPeriods` entry of a refresh / refreshBatch provider config.
    /// `None` (absent, null, or malformed) is deliberately the legacy path; a malformed preset is
    /// logged loudly rather than silently replaced with defaults.
    pub fn from_config(config: Option<&Value>) -> Option<Self> {
        let Some(map) = config.and_then(Value::as_object) else {
            return None;
        };
        let Some(value) = map.get("spendPeriods").filter(|value| !value.is_null()) else {
            return None;
        };
        // A host may forward the `AppStorage` JSON as a string instead of an object.
        let decoded = if let Some(text) = value.as_str() {
            serde_json::from_str::<Self>(text)
        } else {
            serde_json::from_value::<Self>(value.clone())
        };
        match decoded {
            Ok(settings) => Some(settings),
            Err(error) => {
                qlog!(
                    Error,
                    "spend-periods",
                    "invalid spendPeriods config ({error}); keeping legacy spend periods"
                );
                None
            }
        }
    }

    /// The distinct labels to emit, in the host's requested order. Overlapping windows are fine:
    /// each label carries its own day set. Two selections that resolve to the same label (for
    /// example Today and Custom 1 Day) collapse to the first occurrence, never a duplicate row.
    pub fn periods(&self, now: Timestamp, zone: DayZone) -> Vec<SpendPeriod> {
        let mut seen = BTreeSet::new();
        let mut periods = Vec::new();
        for selection in [&self.first, &self.middle, &self.last] {
            let day_keys = selection.day_keys(now, zone);
            if day_keys.is_empty() {
                continue;
            }
            let label = selection.title();
            if !seen.insert(label.clone()) {
                continue;
            }
            periods.push(SpendPeriod { label, day_keys });
        }
        periods
    }
}

/// One requested spend row: its display label and the exact day keys summed into it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpendPeriod {
    pub label: String,
    pub day_keys: BTreeSet<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounting::tests::day;
    use serde_json::json;

    fn config(value: Value) -> Option<SpendPeriodSettings> {
        SpendPeriodSettings::from_config(Some(&value))
    }

    #[test]
    fn decodes_the_swift_codable_shape() {
        let settings = config(json!({
            "spendPeriods": {
                "first": { "preset": "Today", "customDays": 14 },
                "middle": { "preset": "Custom", "customDays": 45 },
                "last": { "preset": "Yesterday", "customDays": 14 }
            }
        }))
        .expect("settings");
        assert_eq!(settings.first.preset, Preset::Today);
        assert_eq!(settings.middle.preset, Preset::Custom);
        assert_eq!(settings.middle.custom_days, 45);
        assert_eq!(settings.last.preset, Preset::Yesterday);
    }

    #[test]
    fn absent_or_null_is_legacy() {
        assert!(SpendPeriodSettings::from_config(None).is_none());
        assert!(config(json!({})).is_none());
        assert!(config(json!({ "spendPeriods": null })).is_none());
    }

    #[test]
    fn unknown_preset_is_rejected_loudly() {
        // The malformed value is logged by `from_config`; it must not silently become a default.
        assert!(config(json!({
            "spendPeriods": {
                "first": { "preset": "Last 13 Days", "customDays": 14 }
            }
        }))
        .is_none());
    }

    #[test]
    fn custom_days_are_clamped_into_the_history_window() {
        let settings = config(json!({
            "spendPeriods": {
                "first": { "preset": "Custom", "customDays": -5 },
                "middle": { "preset": "Custom", "customDays": 0 },
                "last": { "preset": "Custom", "customDays": 99_999 }
            }
        }))
        .expect("settings");
        assert_eq!(settings.first.days(), MIN_CUSTOM_DAYS);
        assert_eq!(settings.first.title(), "Today");
        assert_eq!(settings.middle.days(), MIN_CUSTOM_DAYS);
        assert_eq!(settings.last.days(), MAX_CUSTOM_DAYS);
        assert_eq!(settings.last.title(), "Last 3653 Days");
    }

    #[test]
    fn presets_resolve_to_the_right_day_windows() {
        let now = day(2026, 11, 25);
        let zone = DayZone::utc();
        let today = Selection {
            preset: Preset::Today,
            custom_days: 14,
        };
        assert_eq!(
            today.day_keys(now, zone),
            BTreeSet::from(["2026-11-25".to_string()])
        );
        assert_eq!(today.title(), "Today");

        let yesterday = Selection {
            preset: Preset::Yesterday,
            custom_days: 14,
        };
        assert_eq!(
            yesterday.day_keys(now, zone),
            BTreeSet::from(["2026-11-24".to_string()])
        );
        assert_eq!(yesterday.title(), "Yesterday");

        let custom = Selection {
            preset: Preset::Custom,
            custom_days: 3,
        };
        assert_eq!(
            custom.day_keys(now, zone),
            BTreeSet::from([
                "2026-11-25".to_string(),
                "2026-11-24".to_string(),
                "2026-11-23".to_string()
            ])
        );
        assert_eq!(custom.title(), "Last 3 Days");
    }

    #[test]
    fn periods_dedupe_labels_and_preserve_requested_order() {
        let settings = config(json!({
            "spendPeriods": {
                "first": { "preset": "Custom", "customDays": 2 },
                "middle": { "preset": "Custom", "customDays": 2 },
                "last": { "preset": "Custom", "customDays": 1 }
            }
        }))
        .expect("settings");
        let periods = settings.periods(day(2026, 11, 25), DayZone::utc());
        assert_eq!(
            periods.iter().map(|p| p.label.as_str()).collect::<Vec<_>>(),
            vec!["Last 2 Days", "Today"]
        );
        assert_eq!(periods[0].day_keys.len(), 2);
        assert_eq!(periods[1].day_keys.len(), 1);
    }

    #[test]
    fn overlapping_windows_keep_separate_labels() {
        let settings = config(json!({
            "spendPeriods": {
                "first": { "preset": "Custom", "customDays": 3 },
                "middle": { "preset": "Custom", "customDays": 2 },
                "last": { "preset": "Today" }
            }
        }))
        .expect("settings");
        let periods = settings.periods(day(2026, 11, 25), DayZone::utc());
        assert_eq!(
            periods.iter().map(|p| p.label.as_str()).collect::<Vec<_>>(),
            vec!["Last 3 Days", "Last 2 Days", "Today"]
        );
        assert!(periods[1].day_keys.is_subset(&periods[0].day_keys));
    }
}

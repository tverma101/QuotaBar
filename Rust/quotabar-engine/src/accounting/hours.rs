//! How a day's usage was spread over the day (Swift `HourlyUsage`), for charting a single day.
//!
//! Best effort: a source that only knows the day places nothing here, so the hours can add up to less
//! than the day's total.

use super::{adding_finite_cost, adding_saturating, DayZone};
use crate::model::{HourAmount, HourlyUsage, Timestamp};
use std::collections::BTreeMap;

/// Mixed into the fingerprints of saved totals, so totals folded before days carried hours are folded
/// once more. Change it whenever a saved total gains something only a new fold can supply.
pub(crate) const SAVED_TOTALS_LAYOUT: &str = "hours-1";

/// Hours are kept for today and yesterday only. Nothing charts an older day by the hour, and a lifetime
/// of hours would bloat every saved history.
const KEPT_DAYS: usize = 2;

#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub(super) struct HoursByDay(BTreeMap<String, HourlyUsage>);

impl HoursByDay {
    /// Whether `day` is still among the newest days seen, so callers can skip work for older rows.
    fn keeps(&self, day: &str) -> bool {
        self.0.len() < KEPT_DAYS
            || self
                .0
                .first_key_value()
                .is_none_or(|(oldest, _)| oldest.as_str() <= day)
    }

    pub(super) fn get(&self, day: &str) -> Option<&HourlyUsage> {
        self.0.get(day)
    }

    /// Add one row in the hour it happened, counted in whole hours since the day began. That stays
    /// correct on days that gain or lose an hour.
    pub(super) fn place(
        &mut self,
        day: &str,
        timestamp: Timestamp,
        zone: DayZone,
        amount: HourAmount,
    ) {
        if !self.keeps(day) {
            return;
        }
        let Some(start) = zone.start_of_day(timestamp) else {
            return;
        };
        let hour = ((timestamp - start) / 3600.0).floor().clamp(0.0, 24.0) as u8;
        add(self.slot(day), hour, &amount);
        self.trim();
    }

    /// Carry an already-built day's hours along.
    pub(super) fn merge(&mut self, day: &str, hours: &HourlyUsage) {
        if !self.keeps(day) {
            return;
        }
        let slot = self.slot(day);
        for (hour, amount) in &hours.by_hour {
            add(slot, *hour, amount);
        }
        self.trim();
    }

    pub(super) fn merge_all(&mut self, other: &Self) {
        for (day, hours) in &other.0 {
            self.merge(day, hours);
        }
    }

    fn slot(&mut self, day: &str) -> &mut HourlyUsage {
        if !self.0.contains_key(day) {
            self.0.insert(day.to_string(), HourlyUsage::default());
        }
        self.0.get_mut(day).expect("day was just inserted")
    }

    /// Day keys are zero-padded, so the first key is the oldest day.
    fn trim(&mut self) {
        while self.0.len() > KEPT_DAYS {
            self.0.pop_first();
        }
    }
}

fn add(usage: &mut HourlyUsage, hour: u8, amount: &HourAmount) {
    if amount.tokens <= 0 && amount.cost_usd.unwrap_or(0.0) <= 0.0 {
        return;
    }
    let Some(total) = usage.by_hour.get_mut(&hour) else {
        usage.by_hour.insert(hour, amount.clone());
        return;
    };
    total.tokens = adding_saturating(total.tokens, amount.tokens);
    if let Some(cost) = amount.cost_usd {
        match adding_finite_cost(total.cost_usd, cost) {
            Some(sum) => total.cost_usd = Some(sum),
            None => total.cost_is_complete = false,
        }
    }
    total.cost_is_complete &= amount.cost_is_complete;
}

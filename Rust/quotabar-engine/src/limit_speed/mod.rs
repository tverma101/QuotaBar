//! Local quota movement per unit of comparable, observed workload.

mod store;
pub(crate) mod t3;

pub use store::{Report, Store};

use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

pub const LOOKBACK: f64 = 48.0 * 3600.0;
pub const SETTLE: f64 = 10.0 * 60.0;
pub const MAX_EVENTS: usize = 12_000;
const MAX_GAP: f64 = 45.0 * 60.0;
const MAX_EPISODE: f64 = 90.0 * 60.0;
const MIN_ADVANCE: f64 = 5.0;
const METER_ERROR: f64 = 1.0;
const BASE_COUNT: usize = 6;
const RECENT_COUNT: usize = 3;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Source {
    Live,
    Cached,
    Rollout,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Reading {
    pub at: f64,
    pub used: f64,
    pub reset: Option<f64>,
    pub plan: Option<String>,
    pub window: String,
    pub source: Source,
    /// A change denotes a sleep/wall-clock discontinuity or a process restart.
    pub clock_epoch: Option<String>,
    pub period_seconds: Option<f64>,
}

impl Reading {
    pub(crate) fn valid(&self) -> bool {
        self.at.is_finite()
            && self.at > 0.0
            && (0.0..=100.0).contains(&self.used)
            && self.reset.is_none_or(f64::is_finite)
            && self
                .period_seconds
                .is_none_or(|period| period.is_finite() && period > 0.0)
            && self.plan.as_ref().is_none_or(|plan| plan.len() <= 80)
            && self.window.len() <= 40
    }

    fn comparable_to(&self, previous: &Self) -> bool {
        self.source != Source::Cached
            && self.source == previous.source
            && self.clock_epoch == previous.clock_epoch
            && self.plan.is_some()
            && self.plan == previous.plan
            && self.window == previous.window
            && self.period_seconds == previous.period_seconds
            && self.reset.is_some_and(|reset| reset > self.at)
            && same_reset(self.reset, previous.reset)
            && previous.used > 0.0
            && self.used < 100.0
            && self.used >= previous.used
            && self.at > previous.at
            && self.at - previous.at <= MAX_GAP
    }
}

/// Codex reports the same window's reset a few seconds apart between responses. Real windows
/// are hours apart, so a minute of drift is still the same window.
pub(crate) fn same_reset(a: Option<f64>, b: Option<f64>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => (a - b).abs() <= 60.0,
        (None, None) => true,
        _ => false,
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
pub struct Tokens {
    pub input: i64,
    pub output: i64,
    pub cache_read: i64,
    pub cache_write: i64,
    pub reasoning: i64,
}

impl Tokens {
    pub(crate) fn sum(self) -> i64 {
        [
            self.input,
            self.output,
            self.cache_read,
            self.cache_write,
            self.reasoning,
        ]
        .into_iter()
        .fold(0, i64::saturating_add)
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Workload {
    /// Exact billing model, effort, speed tier and applicable price rates.
    pub mix: String,
    pub weight: f64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Activity {
    pub at: f64,
    pub uncovered_since: Option<f64>,
    pub tokens: Tokens,
    /// Unknown or ambiguous workload still invalidates an interval.
    pub workload: Option<Workload>,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub enum Direction {
    Faster,
    Slower,
    Normal,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Finding {
    pub direction: Direction,
    pub ratio: f64,
    pub at: f64,
}

impl Finding {
    pub fn detail(self) -> String {
        match self.direction {
            Direction::Faster => format!(
                "~{:.1}× faster · Moderate evidence\nOther usage may contribute.",
                self.ratio
            ),
            Direction::Slower => format!(
                "~{:.1}× as fast · Moderate evidence\nCompared with similar local use.",
                self.ratio
            ),
            Direction::Normal => {
                "Back near usual · Moderate evidence\nCompared with similar local use.".into()
            }
        }
    }
}

#[derive(Clone, Debug)]
struct Pair<'a> {
    at: f64,
    advance: f64,
    weight: f64,
    mix: &'a str,
}

struct Sequence<'a> {
    pairs: VecDeque<Pair<'a>>,
    suffix_after_gap: usize,
    previous: Option<Finding>,
    plan: Option<&'a str>,
}

impl<'a> Sequence<'a> {
    fn gap(&mut self) {
        self.suffix_after_gap = 0;
        self.previous = None;
    }

    fn add(&mut self, pair: Pair<'a>) {
        if self.pairs.len() == 96 {
            self.pairs.pop_front();
        }
        self.pairs.push_back(pair);
        self.suffix_after_gap += 1;
    }

    fn finding(&mut self) -> Option<Finding> {
        if self.suffix_after_gap < RECENT_COUNT || self.pairs.len() < BASE_COUNT + RECENT_COUNT {
            return None;
        }
        let last = self.pairs.back()?;
        let recent = self.pairs.iter().rev().take(RECENT_COUNT);
        if recent.clone().any(|sample| sample.mix != last.mix) {
            return None;
        }
        let baseline: Vec<_> = self
            .pairs
            .iter()
            .rev()
            .skip(RECENT_COUNT)
            .filter(|sample| sample.mix == last.mix)
            .collect();
        // Keep a stable reference during a sustained change.
        let baseline: Vec<_> = baseline.into_iter().rev().take(BASE_COUNT).collect();
        if baseline.len() < BASE_COUNT {
            return None;
        }
        let typical = median(baseline.iter().map(|s| s.advance / s.weight).collect());
        let low = median(
            baseline
                .iter()
                .map(|s| (s.advance - METER_ERROR) / s.weight)
                .collect(),
        );
        let high = median(
            baseline
                .iter()
                .map(|s| (s.advance + METER_ERROR) / s.weight)
                .collect(),
        );
        if baseline.iter().any(|s| {
            (s.advance - METER_ERROR) / s.weight > typical * 1.25
                || (s.advance + METER_ERROR) / s.weight < typical * 0.80
        }) {
            return None;
        }
        let (advance, weight) = recent
            .clone()
            .fold((0.0, 0.0), |(a, w), s| (a + s.advance, w + s.weight));
        // Pairs can straddle resets or intervening quiescence, so allow one point per pair.
        let error = METER_ERROR * RECENT_COUNT as f64;
        let ratio = advance / weight / typical;
        let faster = ratio >= 1.30
            && (advance - error) / weight > high * 1.07
            && recent
                .clone()
                .all(|s| (s.advance - METER_ERROR) / s.weight > typical * 1.10);
        let slower = ratio <= 0.77
            && (advance + error) / weight < low / 1.07
            && recent
                .clone()
                .all(|s| (s.advance + METER_ERROR) / s.weight < typical / 1.10);
        let direction = if faster {
            Direction::Faster
        } else if slower {
            Direction::Slower
        } else if self.previous.is_some()
            && recent.clone().all(|s| {
                (s.advance - METER_ERROR) / s.weight <= typical
                    && (s.advance + METER_ERROR) / s.weight >= typical
            })
        {
            Direction::Normal
        } else {
            return None;
        };
        let result = Finding {
            direction,
            ratio,
            at: last.at,
        };
        self.previous = (direction != Direction::Normal).then_some(result);
        Some(result)
    }
}

fn median(mut values: Vec<f64>) -> f64 {
    values.sort_by(f64::total_cmp);
    (values[(values.len() - 1) / 2] + values[values.len() / 2]) / 2.0
}

/// Supplies one account and one window. Each activity vector must be sorted, deduplicated and
/// complete for the supplied time range. A bad span drops its anchor and its recent evidence.
pub fn evaluate(
    readings: &[Reading],
    activity: &[Activity],
    settled_through: f64,
) -> Option<Finding> {
    let mut sequence = Sequence {
        pairs: VecDeque::new(),
        suffix_after_gap: 0,
        previous: None,
        plan: None,
    };
    let mut anchor: Option<&Reading> = None;
    let mut prior: Option<&Reading> = None;
    let mut latest = None;
    let mut spans: Vec<_> = activity
        .iter()
        .filter_map(|event| event.uncovered_since.map(|start| (start, event.at)))
        .collect();
    spans.sort_by(|a, b| a.0.total_cmp(&b.0));
    let mut merged: Vec<(f64, f64)> = Vec::new();
    for (start, end) in spans {
        match merged.last_mut() {
            Some(last) if start <= last.1 => last.1 = last.1.max(end),
            _ => merged.push((start, end)),
        }
    }
    for reading in readings
        .iter()
        .filter(|r| r.valid() && r.at <= settled_through)
    {
        let plan = reading.plan.as_deref();
        if sequence.plan != plan {
            sequence.pairs.clear();
            sequence.plan = plan;
        }
        let previous = prior.replace(reading);
        let Some(previous) = previous.filter(|p| reading.comparable_to(p)) else {
            // A new quota cycle can use earlier learning, but cannot extend its recent run.
            sequence.gap();
            latest = None;
            anchor = Some(reading);
            continue;
        };
        let start = *anchor.get_or_insert(previous);
        let begin = activity.partition_point(|event| event.at <= start.at);
        let end = activity.partition_point(|event| event.at <= reading.at);
        let slice = &activity[begin..end];
        let earlier_end = activity.partition_point(|event| event.at <= previous.at);
        let unexplained_jump = reading.used - previous.used > METER_ERROR && earlier_end == end;
        let workload = combine(slice);
        let first_possible_overlap = merged.partition_point(|(_, end)| *end <= start.at);
        let unobserved_overlap = merged
            .get(first_possible_overlap)
            .is_some_and(|(from, _)| *from <= reading.at);
        if unexplained_jump
            || unobserved_overlap
            || reading.at - start.at > MAX_EPISODE
            || (!slice.is_empty() && workload.is_none())
        {
            sequence.gap();
            latest = None;
            anchor = Some(reading);
            continue;
        }
        let advance = reading.used - start.used;
        if advance < MIN_ADVANCE {
            continue;
        }
        if let Some((mix, weight)) = workload {
            sequence.add(Pair {
                at: reading.at,
                advance,
                weight,
                mix,
            });
            // Retain the recovery line briefly while the next episode accumulates.
            latest = sequence.finding().or_else(|| {
                latest.filter(|prior: &Finding| {
                    prior.direction == Direction::Normal && reading.at - prior.at <= MAX_EPISODE
                })
            });
        } else {
            sequence.gap();
            latest = None;
        }
        anchor = Some(reading);
    }
    latest.filter(|finding| settled_through - finding.at <= MAX_EPISODE)
}

fn combine(activity: &[Activity]) -> Option<(&str, f64)> {
    let mix = activity.first()?.workload.as_ref()?.mix.as_str();
    let mut weight = 0.0;
    for event in activity {
        let workload = event.workload.as_ref()?;
        if workload.mix != mix
            || event.tokens.sum() <= 0
            || !workload.weight.is_finite()
            || workload.weight <= 0.0
        {
            return None;
        }
        weight += workload.weight;
    }
    weight.is_finite().then_some((mix, weight))
}

#[cfg(test)]
mod tests;

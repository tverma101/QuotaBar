use super::event::Event;
use super::mapper::{SESSION_MS, WEEK_MS};
use super::router::RouterEvent;
use crate::http::Response;
use crate::limit_speed::Report;
use crate::limit_speed::{self, Reading, Source, Store};
use crate::model::{MetricLine, ProgressFormat};
use crate::pricing::ModelPricing;
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

mod workload;
#[cfg(test)]
use crate::limit_speed::Tokens;
#[cfg(test)]
use workload::codex_tokens;
use workload::workload;

pub(super) fn recent_events<'a, T: Clone + 'a>(
    events: impl Iterator<Item = &'a T>,
    now: f64,
    timestamp: impl Fn(&T) -> f64,
) -> Option<Arc<Vec<T>>> {
    let events: Vec<_> = events
        .filter(|event| (now - limit_speed::LOOKBACK..=now).contains(&timestamp(event)))
        .take(limit_speed::MAX_EVENTS + 1)
        .cloned()
        .collect();
    (events.len() <= limit_speed::MAX_EVENTS).then(|| Arc::new(events))
}

struct Clock {
    started: String,
    last_wall: f64,
    last_tick: Instant,
    generation: u32,
}

fn clock_epoch(now: f64) -> String {
    static CLOCK: OnceLock<Mutex<Clock>> = OnceLock::new();
    let tick = Instant::now();
    let mut clock = CLOCK
        .get_or_init(|| {
            Mutex::new(Clock {
                started: format!("{:x}-{}", now.to_bits(), std::process::id()),
                last_wall: now,
                last_tick: tick,
                generation: 0,
            })
        })
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    if tick >= clock.last_tick {
        let elapsed = tick.duration_since(clock.last_tick).as_secs_f64();
        if ((now - clock.last_wall) - elapsed).abs() > 30.0 {
            clock.generation = clock.generation.wrapping_add(1);
        }
        clock.last_wall = now;
        clock.last_tick = tick;
    }
    format!("{}-{}", clock.started, clock.generation)
}

fn storage() -> Store {
    Store::new(crate::paths::cache_dir("limit-speed"))
}

pub(super) fn annotate(
    account: &str,
    response: &Response,
    measured_at: f64,
    plan: Option<&str>,
    lines: &mut [MetricLine],
) {
    let epoch = clock_epoch(measured_at);
    let source = sample_source(response, measured_at);
    let readings = lines
        .iter()
        .filter_map(|line| {
            let MetricLine::Progress {
                label,
                used,
                limit,
                format: ProgressFormat::Percent,
                resets_at,
                period_duration_ms,
                ..
            } = line
            else {
                return None;
            };
            if *limit != 100.0 || !matches!(label.as_str(), "Session" | "Weekly") {
                return None;
            }
            Some(Reading {
                at: measured_at,
                used: *used,
                reset: *resets_at,
                plan: plan.map(str::to_ascii_lowercase),
                window: label.clone(),
                source,
                clock_epoch: Some(epoch.clone()),
                period_seconds: period_duration_ms.map(|ms| ms as f64 / 1000.0),
            })
        })
        .collect::<Vec<_>>();
    if readings.is_empty() {
        return;
    }
    let reports = storage().update("codex", account, |state| {
        readings
            .into_iter()
            .map(|reading| {
                let label = reading.window.clone();
                state.record(reading.clone());
                let report = state.report_for(&reading);
                (label, report)
            })
            .collect::<Vec<_>>()
    });
    for (label, finding) in reports.into_iter().flatten() {
        if let Some(finding) = finding {
            for line in lines.iter_mut().filter(|line| line.label() == label) {
                if let MetricLine::Progress { detail, .. } = line {
                    if detail.is_none() {
                        *detail = Some(finding.detail());
                    }
                }
            }
        }
    }
}

fn sample_source(response: &Response, now: f64) -> Source {
    let cache_hit = ["cf-cache-status", "x-cache", "x-vercel-cache"]
        .into_iter()
        .filter_map(|name| response.header(name))
        .flat_map(|value| value.split_ascii_whitespace())
        .any(|status| status.eq_ignore_ascii_case("hit") || status.eq_ignore_ascii_case("stale"));
    let stale_age = response
        .header("age")
        .is_some_and(|age| age.parse::<u64>().map_or(true, |age| age > 0));
    let stale_date = response.header("date").is_some_and(|date| {
        chrono::DateTime::parse_from_rfc2822(date)
            .map_or(true, |date| (now - date.timestamp() as f64).abs() > 120.0)
    });
    if cache_hit || stale_age || stale_date {
        Source::Cached
    } else {
        Source::Live
    }
}

pub(super) fn learn(
    account: &str,
    home: &Path,
    now: f64,
    native: Option<&[Event]>,
    router: Option<&[RouterEvent]>,
    pricing: &ModelPricing,
    external_sources: bool,
) {
    let t3 = crate::limit_speed::t3::codex_turns(
        &home.join(".t3/userdata/statev2.sqlite"),
        now - limit_speed::LOOKBACK,
        now,
    );
    let workload = match (native, router, t3) {
        (Some(native), Some(router), Some(t3)) if !external_sources => {
            Some(workload(account, native, router, &t3, pricing))
        }
        _ => None,
    };
    let historical = native
        .map(|native| historical_readings(account, native))
        .unwrap_or_default();
    storage().update("codex", account, |state| {
        // Preserve genuine embedded observations as historical evidence. Repeated cached meter
        // values in rollouts lack server freshness and are never substituted for live readings.
        state.backfill(historical);
        state.reports.clear();
        let Some(workload) = workload else { return };
        let cutoff = now - limit_speed::SETTLE;
        for window in ["Session", "Weekly"] {
            let readings: Vec<_> = state
                .readings
                .iter()
                .filter(|reading| reading.window == window && reading.source != Source::Rollout)
                .cloned()
                .collect();
            let Some(latest) = readings
                .last()
                .filter(|reading| reading.source == Source::Live)
            else {
                continue;
            };
            let Some(settled) = readings
                .iter()
                .rev()
                .find(|reading| reading.at <= cutoff)
                .filter(|settled| same_window(latest, settled))
            else {
                continue;
            };
            let Some(finding) = limit_speed::evaluate(&readings, &workload.events, settled.at)
            else {
                continue;
            };
            if let (Some(reset), Some(plan)) = (settled.reset, settled.plan.clone()) {
                state.reports.insert(
                    window.to_string(),
                    Report {
                        reset,
                        plan,
                        clock_epoch: settled.clock_epoch.clone(),
                        finding,
                    },
                );
            }
        }
    });
}

fn same_window(a: &Reading, b: &Reading) -> bool {
    limit_speed::same_reset(a.reset, b.reset)
        && a.plan == b.plan
        && a.clock_epoch == b.clock_epoch
        && a.period_seconds == b.period_seconds
}

pub(super) fn historical_readings(account: &str, native: &[Event]) -> Vec<Reading> {
    let mut readings = Vec::new();
    for event in native {
        let Some(evidence) = event.quota.as_ref() else {
            continue;
        };
        if !evidence.context.native || evidence.context.account.as_deref() != Some(account) {
            continue;
        }
        let Some(v) = &evidence.limits else { continue };
        for (period, window, value) in [
            (SESSION_MS, "Session", v.session),
            (WEEK_MS, "Weekly", v.weekly),
        ] {
            if let Some(value) = value {
                readings.push(Reading {
                    at: event.timestamp,
                    used: value.used,
                    reset: value.reset,
                    plan: v.plan.as_deref().map(str::to_ascii_lowercase),
                    window: window.to_string(),
                    source: Source::Rollout,
                    clock_epoch: None,
                    period_seconds: Some(period as f64 / 1000.0),
                });
            }
        }
    }
    readings.sort_by(|a, b| a.at.total_cmp(&b.at));
    readings.dedup();
    readings
}

#[cfg(test)]
mod tests;

pub(super) fn recent_external(scan: &crate::accounting::LogUsageScan, now: f64) -> bool {
    let since = crate::accounting::day_key(now - limit_speed::LOOKBACK);
    scan.series
        .daily
        .iter()
        .any(|day| day.date >= since && day.total_tokens > 0)
}

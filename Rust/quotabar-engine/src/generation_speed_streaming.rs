//! Streaming-speed estimate for sources that only time whole calls, prompt reading included.
//!
//! Freebuff records when each manager call started and finished, its input tokens (and how many
//! were cached), and its output tokens, but not when the first token arrived. A call's time is
//! modelled as `start + uncached·a + cached·b + output·c`: a fixed start-up delay, prompt reading
//! that scales with each kind of input, and writing that scales with output. Fitting `c` across
//! many calls separates the writing rate (`1/c`) from the time spent before writing began.
//!
//! Queueing and network stalls only ever add time, so an ordinary least-squares fit would be pulled
//! up by them. The fit instead tracks the lower quartile of call times (quantile regression solved
//! by iteratively reweighted least squares), which follows the calls that were not held up.

use super::ScanWindow;
use serde::Serialize;

/// Fewer calls than this leave the fit too loose to show: resampling real Freebuff history, 44
/// calls spread from 75 to 120 tok/s, while 109 calls stayed within 105–113.
pub(super) const MIN_CALLS: usize = 80;
const QUANTILE: f64 = 0.25;
const ITERATIONS: usize = 60;
/// Output sizes must vary this much (coefficient of variation) for writing time to be separable.
const MIN_OUTPUT_SPREAD: f64 = 0.2;

#[derive(Clone, Copy, Debug)]
pub(super) struct Call {
    pub finished_ms: i64,
    pub duration_ms: i64,
    pub uncached_input: i64,
    pub cached_input: i64,
    pub output: i64,
}

#[derive(Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Periods {
    pub today: Option<Estimate>,
    pub yesterday: Option<Estimate>,
    pub week: Option<Estimate>,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Estimate {
    /// Output tokens per second once writing has started.
    pub tokens_per_second: f64,
    /// Typical delay before writing starts, excluding prompt reading.
    pub start_seconds: f64,
    pub calls: usize,
}

/// Estimates for each period, or `None` when no period has enough calls.
pub(super) fn estimate_periods(calls: &[Call], window: ScanWindow) -> Option<Periods> {
    let usable: Vec<&Call> = calls
        .iter()
        .filter(|call| {
            (window.week_ms..=window.now_ms).contains(&call.finished_ms)
                && (200..=300_000).contains(&call.duration_ms)
                && call.output > 0
                && call.uncached_input >= 0
                && call.cached_input >= 0
        })
        .collect();
    let within = |from: i64, to: i64| -> Vec<&Call> {
        usable
            .iter()
            .copied()
            .filter(|call| call.finished_ms >= from && call.finished_ms < to)
            .collect()
    };
    let periods = Periods {
        today: estimate(&within(window.today_ms, i64::MAX)),
        yesterday: estimate(&within(window.yesterday_ms, window.today_ms)),
        week: estimate(&usable),
    };
    (periods != Periods::default()).then_some(periods)
}

pub(super) fn estimate(calls: &[&Call]) -> Option<Estimate> {
    if calls.len() < MIN_CALLS {
        return None;
    }
    let outputs: Vec<f64> = calls.iter().map(|call| call.output as f64).collect();
    let mean = outputs.iter().sum::<f64>() / outputs.len() as f64;
    let variance = outputs.iter().map(|x| (x - mean).powi(2)).sum::<f64>() / outputs.len() as f64;
    if mean <= 0.0 || variance.sqrt() / mean < MIN_OUTPUT_SPREAD {
        return None;
    }
    // Thousands of tokens keep the normal equations well conditioned.
    let rows: Vec<[f64; 4]> = calls
        .iter()
        .map(|call| {
            [
                1.0,
                call.uncached_input as f64 / 1000.0,
                call.cached_input as f64 / 1000.0,
                call.output as f64 / 1000.0,
            ]
        })
        .collect();
    let seconds: Vec<f64> = calls
        .iter()
        .map(|call| call.duration_ms as f64 / 1000.0)
        .collect();
    let mut weights = vec![1.0; rows.len()];
    let mut beta = weighted_fit(&rows, &seconds, &weights)?;
    for _ in 0..ITERATIONS {
        for ((row, y), weight) in rows.iter().zip(&seconds).zip(weights.iter_mut()) {
            let residual = y - dot(&beta, row);
            let side = if residual > 0.0 {
                QUANTILE
            } else {
                1.0 - QUANTILE
            };
            *weight = side / residual.abs().max(1e-4);
        }
        beta = weighted_fit(&rows, &seconds, &weights)?;
    }
    let seconds_per_thousand = beta[3];
    if !seconds_per_thousand.is_finite() || seconds_per_thousand <= 0.0 {
        return None;
    }
    let tokens_per_second = 1000.0 / seconds_per_thousand;
    // Writing can never be slower than the whole call; a fit that says so does not describe it.
    let end_to_end = outputs.iter().sum::<f64>() / seconds.iter().sum::<f64>();
    if !(1.0..=10_000.0).contains(&tokens_per_second) || tokens_per_second < end_to_end {
        return None;
    }
    Some(Estimate {
        tokens_per_second,
        start_seconds: beta[0].max(0.0),
        calls: calls.len(),
    })
}

fn dot(beta: &[f64; 4], row: &[f64; 4]) -> f64 {
    beta.iter().zip(row).map(|(b, x)| b * x).sum()
}

/// Weighted least squares through the 4×4 normal equations (Gaussian elimination, partial pivot).
fn weighted_fit(rows: &[[f64; 4]], y: &[f64], weights: &[f64]) -> Option<[f64; 4]> {
    let mut m = [[0.0; 5]; 4];
    for ((row, &target), &weight) in rows.iter().zip(y).zip(weights) {
        for a in 0..4 {
            for b in 0..4 {
                m[a][b] += weight * row[a] * row[b];
            }
            m[a][4] += weight * row[a] * target;
        }
    }
    // A negligible ridge keeps a feature that never varies (no cached input at all) solvable.
    for (a, equation) in m.iter_mut().enumerate().skip(1) {
        equation[a] += 1e-9;
    }
    for col in 0..4 {
        let pivot = (col..4).max_by(|&a, &b| m[a][col].abs().total_cmp(&m[b][col].abs()))?;
        m.swap(col, pivot);
        let scale = m[col][col];
        if scale.abs() < 1e-12 {
            return None;
        }
        for row in 0..4 {
            if row != col {
                let factor = m[row][col] / scale;
                for k in col..5 {
                    m[row][k] -= factor * m[col][k];
                }
            }
        }
    }
    let solution = [
        m[0][4] / m[0][0],
        m[1][4] / m[1][1],
        m[2][4] / m[2][2],
        m[3][4] / m[3][3],
    ];
    solution.iter().all(|x| x.is_finite()).then_some(solution)
}

#[cfg(test)]
mod tests {
    use super::*;

    const DAY: i64 = 86_400_000;

    fn window() -> ScanWindow {
        let today_ms = 100 * DAY;
        ScanWindow {
            now_ms: today_ms + DAY / 2,
            today_ms,
            yesterday_ms: today_ms - DAY,
            week_ms: today_ms - 6 * DAY,
            history_ms: None,
        }
    }

    /// Calls written at `rate` tok/s after `start` s, with prompt reading and, for one call in
    /// three, a queue delay of up to 20 s on top.
    fn calls(count: usize, rate: f64, start: f64, finished_ms: i64) -> Vec<Call> {
        let mut seed: u64 = 42;
        let mut next = move || {
            seed = seed
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            (seed >> 33) as f64 / (1u64 << 31) as f64
        };
        (0..count)
            .map(|_| {
                let output = 200 + (next() * 3_000.0) as i64;
                let cached = (next() * 150_000.0) as i64;
                let uncached = (next() * 20_000.0) as i64;
                let queue = if next() < 0.33 { next() * 20.0 } else { 0.0 };
                let jitter = next() * 0.2;
                let seconds = start
                    + uncached as f64 / 40_000.0
                    + cached as f64 / 500_000.0
                    + output as f64 / rate
                    + queue
                    + jitter;
                Call {
                    finished_ms,
                    duration_ms: (seconds * 1000.0) as i64,
                    uncached_input: uncached,
                    cached_input: cached,
                    output,
                }
            })
            .collect()
    }

    #[test]
    fn recovers_the_writing_rate_despite_prompt_reading_and_queueing() {
        let window = window();
        let mut all = calls(200, 110.0, 1.5, window.today_ms + 1_000);
        all.extend(calls(100, 80.0, 1.0, window.yesterday_ms + 1_000));
        let periods = estimate_periods(&all, window).unwrap();
        let today = periods.today.unwrap();
        assert!(
            (today.tokens_per_second - 110.0).abs() < 110.0 * 0.05,
            "{today:?}"
        );
        assert!((today.start_seconds - 1.5).abs() < 0.5, "{today:?}");
        assert_eq!(today.calls, 200);
        let yesterday = periods.yesterday.unwrap();
        assert!(
            (yesterday.tokens_per_second - 80.0).abs() < 80.0 * 0.05,
            "{yesterday:?}"
        );
        assert_eq!(periods.week.unwrap().calls, 300);

        // The plain end-to-end rate of the same calls is far lower.
        let tokens: i64 = all.iter().take(200).map(|call| call.output).sum();
        let seconds: i64 = all.iter().take(200).map(|call| call.duration_ms).sum();
        assert!(tokens as f64 * 1000.0 / (seconds as f64) < today.tokens_per_second * 0.85);
    }

    #[test]
    fn shows_nothing_without_enough_varied_calls() {
        let window = window();
        let few = calls(MIN_CALLS - 1, 110.0, 1.5, window.today_ms + 1_000);
        assert_eq!(estimate_periods(&few, window), None);

        let mut same_size = calls(100, 110.0, 1.5, window.today_ms + 1_000);
        for call in &mut same_size {
            call.output = 1_000;
        }
        assert_eq!(estimate_periods(&same_size, window), None);
    }

    #[test]
    fn a_source_without_cached_input_still_fits() {
        let window = window();
        let mut uncached_only = calls(100, 90.0, 2.0, window.today_ms + 1_000);
        for call in &mut uncached_only {
            call.cached_input = 0;
        }
        let today = estimate_periods(&uncached_only, window)
            .unwrap()
            .today
            .unwrap();
        assert!(
            (today.tokens_per_second - 90.0).abs() < 90.0 * 0.05,
            "{today:?}"
        );
    }
}

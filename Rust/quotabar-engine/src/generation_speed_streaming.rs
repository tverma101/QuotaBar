//! Writing speed for sources that only time whole replies, waiting and prompt reading included.
//!
//! Freebuff, Capy and Claude record when a reply was requested and finished, its input tokens (and how
//! many were cached), and its output tokens, but not when the first token arrived. A reply's time is
//! modelled as `start + uncached·a + cached·b + output·c`: a fixed start-up delay, prompt reading
//! that scales with each kind of input, and writing that scales with output. Fitting that across a
//! model's replies gives the wait before each one, which is then taken off its recorded time.
//!
//! Queueing and network stalls only ever add time, so an ordinary least-squares fit would be pulled
//! up by them. The fit instead tracks the lower quartile of reply times (quantile regression solved
//! by iteratively reweighted least squares), which follows the replies that were not held up. That
//! makes `1/c` the speed of a fast reply, so it only bounds the result: the reported speed is the
//! typical one, from every reply's own writing time.

use super::{Prompt, Reading};
use serde::Serialize;

/// Fewer replies than this leave the fit too loose to show: resampling real Freebuff history, 44
/// calls spread from 75 to 120 tok/s, while 109 calls stayed within 105–113.
const MIN_CALLS: usize = 80;
/// A model's fit settles long before this many, so more would only cost time.
const MAX_CALLS: usize = 4_000;
const QUANTILE: f64 = 0.25;
const ITERATIONS: usize = 60;
/// Output sizes must vary this much (coefficient of variation) for writing time to be separable.
const MIN_OUTPUT_SPREAD: f64 = 0.2;
/// A short reply's writing time is a small remainder of its total, so an overestimated wait could make
/// it look absurdly fast. No reply counts as faster than this many times the fitted speed.
const MAX_SPEEDUP: f64 = 1.5;

#[derive(Clone, Copy, Debug)]
struct Call {
    duration_ms: i64,
    prompt: Prompt,
    output: i64,
}

/// How one model's replies split into waiting and writing.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Estimate {
    /// Typical output tokens per second once writing has started: half of all tokens were written
    /// at least this fast.
    pub tokens_per_second: f64,
    /// Typical delay before writing starts, excluding prompt reading.
    pub start_seconds: f64,
    pub calls: usize,
}

/// Replaces each reply's writing time with an estimate that leaves out the wait, for every model with
/// enough replies. Other models keep their whole recorded time and get no estimate.
pub(super) fn separate_waiting(reading: &mut Reading) {
    for model in 0..reading.point_models.len() {
        let replies: Vec<(usize, Call)> = reading
            .points
            .iter()
            .zip(&reading.prompts)
            .enumerate()
            .filter(|(_, (point, _))| point[3] == model as i64)
            .filter_map(|(index, (point, prompt))| {
                let call = Call {
                    duration_ms: point[1],
                    prompt: (*prompt)?,
                    output: point[2],
                };
                Some((index, call))
            })
            .collect();
        // A reply without an input count has no wait to take off, and would mix two kinds of speed.
        let total = reading
            .points
            .iter()
            .filter(|point| point[3] == model as i64)
            .count();
        if replies.len() != total {
            continue;
        }
        let stride = replies.len().div_ceil(MAX_CALLS).max(1);
        let fitted: Vec<Call> = replies
            .iter()
            .step_by(stride)
            .map(|(_, call)| *call)
            .collect();
        let Some(beta) = fit(&fitted) else { continue };
        let mut speeds = Vec::with_capacity(replies.len());
        for (index, call) in &replies {
            let writing = writing_ms(call, &beta);
            reading.points[*index][4] = writing;
            speeds.push((call.output as f64 * 1000.0 / writing as f64, call.output));
        }
        reading.writing.insert(
            reading.point_models[model].clone(),
            Estimate {
                tokens_per_second: typical_speed(speeds),
                start_seconds: beta[0],
                calls: replies.len(),
            },
        );
    }
}

fn writing_ms(call: &Call, beta: &[f64; 4]) -> i64 {
    let [_, uncached, cached, output] = row(call);
    let wait = beta[0] + beta[1] * uncached + beta[2] * cached;
    let shortest = output * beta[3] / MAX_SPEEDUP;
    let writing = (call.duration_ms as f64 / 1000.0 - wait).max(shortest) * 1000.0;
    (writing.round() as i64).clamp(1, call.duration_ms)
}

/// The median speed weighted by output, so the many short replies whose timing is mostly waiting
/// can't outvote the text that was actually written.
fn typical_speed(mut speeds: Vec<(f64, i64)>) -> f64 {
    speeds.sort_by(|a, b| a.0.total_cmp(&b.0));
    let half = speeds.iter().map(|(_, tokens)| *tokens as f64).sum::<f64>() / 2.0;
    let mut covered = 0.0;
    for (speed, tokens) in &speeds {
        covered += *tokens as f64;
        if covered >= half {
            return *speed;
        }
    }
    0.0
}

/// Thousands of tokens keep the normal equations well conditioned.
fn row(call: &Call) -> [f64; 4] {
    [
        1.0,
        call.prompt.uncached as f64 / 1000.0,
        call.prompt.cached as f64 / 1000.0,
        call.output as f64 / 1000.0,
    ]
}

/// Seconds of start-up, and seconds per thousand uncached, cached and output tokens.
fn fit(calls: &[Call]) -> Option<[f64; 4]> {
    if calls.len() < MIN_CALLS {
        return None;
    }
    let outputs: Vec<f64> = calls.iter().map(|call| call.output as f64).collect();
    let mean = outputs.iter().sum::<f64>() / outputs.len() as f64;
    let variance = outputs.iter().map(|x| (x - mean).powi(2)).sum::<f64>() / outputs.len() as f64;
    if mean <= 0.0 || variance.sqrt() / mean < MIN_OUTPUT_SPREAD {
        return None;
    }
    let seconds: Vec<f64> = calls
        .iter()
        .map(|call| call.duration_ms as f64 / 1000.0)
        .collect();
    // No part of the wait can be negative. When a fit says so, that part is not separable in these
    // replies, so it is left out and the rest fitted again.
    let mut used = [true; 4];
    let beta = loop {
        let rows: Vec<[f64; 4]> = calls
            .iter()
            .map(|call| {
                let mut row = row(call);
                for (value, used) in row.iter_mut().zip(used) {
                    *value = if used { *value } else { 0.0 };
                }
                row
            })
            .collect();
        let mut beta = quantile_fit(&rows, &seconds)?;
        let negative = (0..3).filter(|&part| used[part] && beta[part] < 0.0);
        match negative.min_by(|&a, &b| beta[a].total_cmp(&beta[b])) {
            Some(part) => used[part] = false,
            None => {
                for (value, used) in beta.iter_mut().zip(used) {
                    *value = if used { *value } else { 0.0 };
                }
                break beta;
            }
        }
    };
    if !beta[3].is_finite() || beta[3] <= 0.0 {
        return None;
    }
    let tokens_per_second = 1000.0 / beta[3];
    // Writing can never be slower than the whole reply; a fit that says so does not describe it.
    let end_to_end = outputs.iter().sum::<f64>() / seconds.iter().sum::<f64>();
    ((1.0..=10_000.0).contains(&tokens_per_second) && tokens_per_second >= end_to_end)
        .then_some(beta)
}

fn quantile_fit(rows: &[[f64; 4]], seconds: &[f64]) -> Option<[f64; 4]> {
    let mut weights = vec![1.0; rows.len()];
    let mut beta = weighted_fit(rows, seconds, &weights)?;
    for _ in 0..ITERATIONS {
        for ((row, y), weight) in rows.iter().zip(seconds).zip(weights.iter_mut()) {
            let residual = y - dot(&beta, row);
            let side = if residual > 0.0 {
                QUANTILE
            } else {
                1.0 - QUANTILE
            };
            *weight = side / residual.abs().max(1e-4);
        }
        beta = weighted_fit(rows, seconds, &weights)?;
    }
    Some(beta)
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
    // A negligible ridge keeps a feature that never varies (no cached input at all, or a part left out) solvable.
    for (a, equation) in m.iter_mut().enumerate() {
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
    use super::super::{Sample, ScanWindow};
    use super::*;

    const DAY: i64 = 86_400_000;
    const NOW: i64 = 100 * DAY + DAY / 2;

    fn window() -> ScanWindow {
        let today_ms = 100 * DAY;
        ScanWindow {
            now_ms: NOW,
            today_ms,
            yesterday_ms: today_ms - DAY,
            week_ms: today_ms - 6 * DAY,
            history_ms: None,
        }
    }

    /// Replies written at `rate` tok/s after `start` s, with prompt reading and, for one in three, a
    /// queue delay of up to 20 s on top.
    fn samples(count: usize, model: &str, rate: f64, start: f64) -> Vec<Sample> {
        let mut seed: u64 = 42;
        let mut next = move || {
            seed = seed
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            (seed >> 33) as f64 / (1u64 << 31) as f64
        };
        (0..count)
            .map(|_| {
                let output = 50 + (next() * 3_000.0) as i64;
                let cached = (next() * 150_000.0) as i64;
                let uncached = (next() * 20_000.0) as i64;
                let queue = if next() < 0.33 { next() * 20.0 } else { 0.0 };
                let seconds = start
                    + uncached as f64 / 40_000.0
                    + cached as f64 / 500_000.0
                    + output as f64 / rate
                    + queue
                    + next() * 0.2;
                Sample {
                    finished_ms: NOW - 1_000,
                    duration_ms: (seconds * 1000.0) as i64,
                    output_tokens: output,
                    model: Some(model.to_owned()),
                    prompt: Some(Prompt { uncached, cached }),
                }
            })
            .collect()
    }

    fn separated(samples: &[Sample]) -> Reading {
        let mut reading = Reading::default();
        for sample in samples {
            reading.add(sample, window());
        }
        separate_waiting(&mut reading);
        reading
    }

    #[test]
    fn each_model_gets_its_own_writing_speed_without_the_wait() {
        let mut all = samples(300, "fast", 280.0, 2.0);
        all.extend(samples(300, "slow", 90.0, 1.0));
        let reading = separated(&all);
        for (model, rate, start) in [("fast", 280.0, 2.0), ("slow", 90.0, 1.0)] {
            let estimate = reading.writing[model];
            // Queued replies stay slower, so the typical speed sits a little under the true one.
            assert!(
                (rate * 0.8..=rate * 1.03).contains(&estimate.tokens_per_second),
                "{model}: {estimate:?}"
            );
            assert!((estimate.start_seconds - start).abs() < 0.5, "{estimate:?}");
            assert_eq!(estimate.calls, 300);
        }
        // The measured end-to-end speed of the same replies is far lower.
        let fast = &reading.models.today["fast"];
        assert!(fast.tokens / fast.seconds < 280.0 * 0.6);
        // Only writing time changes; the recorded time still says how long a reply took.
        assert_eq!(reading.points[0][1], all[0].duration_ms);
        assert!(reading.points[0][4] < reading.points[0][1]);
    }

    #[test]
    fn a_short_reply_never_looks_absurdly_fast() {
        let mut all = samples(300, "m", 100.0, 2.0);
        // Finished sooner than the usual wait alone.
        all.push(Sample {
            duration_ms: 1_000,
            output_tokens: 90,
            ..all[0].clone()
        });
        let reading = separated(&all);
        let point = reading.points.last().unwrap();
        let speed = point[2] as f64 * 1000.0 / point[4] as f64;
        assert!((120.0..=160.0).contains(&speed), "{speed}");
    }

    #[test]
    fn a_wait_that_grows_backwards_is_not_taken_off() {
        let mut all = samples(200, "m", 100.0, 0.0);
        for sample in &mut all {
            // Larger prompts that finish sooner would otherwise fit as a negative reading time.
            let prompt = sample.prompt.unwrap();
            sample.duration_ms = (sample.output_tokens * 10 + 4_000 - prompt.cached / 50).max(200);
        }
        let reading = separated(&all);
        assert!(reading.writing["m"].start_seconds >= 0.0);
        assert!(reading.points.iter().all(|point| point[4] <= point[1]));
    }

    #[test]
    fn replies_keep_their_recorded_time_without_enough_varied_ones() {
        let untouched = |samples: &[Sample]| {
            let reading = separated(samples);
            reading.writing.is_empty() && reading.points.iter().all(|point| point[4] == point[1])
        };
        assert!(untouched(&samples(MIN_CALLS - 1, "m", 110.0, 1.5)));

        let mut same_size = samples(100, "m", 110.0, 1.5);
        same_size
            .iter_mut()
            .for_each(|sample| sample.output_tokens = 1_000);
        assert!(untouched(&same_size));

        let mut one_without_input = samples(100, "m", 110.0, 1.5);
        one_without_input[0].prompt = None;
        assert!(untouched(&one_without_input));
    }

    #[test]
    fn a_source_without_cached_input_still_fits() {
        let mut all = samples(200, "m", 90.0, 2.0);
        for sample in &mut all {
            let cached = sample.prompt.unwrap().cached;
            sample.duration_ms -= cached / 500;
            sample.prompt.as_mut().unwrap().cached = 0;
        }
        let speed = separated(&all).writing["m"].tokens_per_second;
        assert!((90.0 * 0.8..=90.0 * 1.03).contains(&speed), "{speed}");
    }
}

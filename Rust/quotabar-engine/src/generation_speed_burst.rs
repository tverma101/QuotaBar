//! Leaves out replies whose recorded writing time covers only part of the writing.
//!
//! Codex, OpenCode, ZCode and custom providers time a reply from its first output. Some services
//! write for a while and then send everything at once, so a reply of 900 tokens can look written in
//! 0.2 s. Its real time was never recorded, so it is left out rather than guessed. The limit comes
//! from the model's own longer replies, where a burst cannot hide much of the time.

use super::{Reading, Sample, ScanWindow};
use std::collections::HashMap;

/// Long enough that the interval is mostly writing.
const SUSTAINED_MS: i64 = 5_000;
/// With fewer long replies there is nothing to judge a model by, so all of its replies stay.
const MIN_SUSTAINED: usize = 10;
/// Near the top rather than the very top, so one bad record cannot raise the limit.
const QUANTILE: f64 = 0.99;
/// Short replies can honestly run faster than long ones.
const HEADROOM: f64 = 1.5;

/// The fastest believable tokens per second for each model that has enough long replies.
pub(super) type Limits = HashMap<String, f64>;

pub(super) fn limits(reading: &Reading) -> Limits {
    let mut sustained: HashMap<i64, Vec<f64>> = HashMap::new();
    for &[_, duration_ms, tokens, model, _] in &reading.points {
        if duration_ms >= SUSTAINED_MS {
            sustained
                .entry(model)
                .or_default()
                .push(rate(tokens, duration_ms));
        }
    }
    sustained
        .into_iter()
        .filter(|(_, rates)| rates.len() >= MIN_SUSTAINED)
        .map(|(model, mut rates)| {
            rates.sort_by(f64::total_cmp);
            // Rounds down, so ten replies already set their fastest one aside.
            let index = ((rates.len() - 1) as f64 * QUANTILE) as usize;
            (
                reading.point_models[model as usize].clone(),
                rates[index] * HEADROOM,
            )
        })
        .collect()
}

pub(super) fn leave_out(reading: &mut Reading, limits: &Limits, window: ScanWindow) {
    let believable = |&[_, duration_ms, tokens, model, _]: &[i64; 5]| {
        limits
            .get(&reading.point_models[model as usize])
            .is_none_or(|&limit| rate(tokens, duration_ms) <= limit)
    };
    if reading.points.iter().all(believable) {
        return;
    }
    let mut kept = Reading {
        issue: reading.issue,
        files: reading.files.take(),
        databases: reading.databases.take(),
        ..Default::default()
    };
    for (point, prompt) in reading.points.iter().zip(&reading.prompts) {
        if !believable(point) {
            continue;
        }
        let &[finished_ms, duration_ms, output_tokens, model, _] = point;
        let model = &reading.point_models[model as usize];
        kept.add(
            &Sample {
                finished_ms,
                duration_ms,
                output_tokens,
                model: (!model.is_empty()).then(|| model.clone()),
                prompt: *prompt,
            },
            window,
        );
    }
    *reading = kept;
}

fn rate(tokens: i64, duration_ms: i64) -> f64 {
    tokens as f64 * 1_000.0 / duration_ms as f64
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_800_000_000_000;

    fn window() -> ScanWindow {
        ScanWindow {
            now_ms: NOW,
            today_ms: NOW - 3_600_000,
            yesterday_ms: NOW - 90_000_000,
            week_ms: NOW - 600_000_000,
            history_ms: None,
        }
    }

    fn reading(replies: &[(&str, i64, i64)]) -> Reading {
        let mut reading = Reading::default();
        for &(model, duration_ms, output_tokens) in replies {
            let sample = Sample {
                finished_ms: NOW - 1_000,
                duration_ms,
                output_tokens,
                model: Some(model.to_owned()),
                prompt: None,
            };
            reading.add(&sample, window());
        }
        reading
    }

    fn filtered(replies: &[(&str, i64, i64)]) -> Reading {
        let mut reading = reading(replies);
        let limits = limits(&reading);
        leave_out(&mut reading, &limits, window());
        reading
    }

    #[test]
    fn a_reply_sent_in_one_burst_is_left_out_of_every_total() {
        let mut replies = vec![("steady", 10_000, 1_000); 20];
        // Quick but believable, then 900 tokens that arrived together after a long silence.
        replies.extend([("steady", 1_000, 140), ("steady", 204, 900)]);
        let reading = filtered(&replies);
        assert_eq!(reading.today.samples, 21);
        assert_eq!(reading.today.tokens, 20_140.0);
        assert_eq!(reading.week, reading.today);
        assert_eq!(reading.models.today["steady"], reading.today);
        assert_eq!(reading.points.len(), 21);
    }

    #[test]
    fn one_impossible_long_record_does_not_raise_the_limit() {
        let mut replies = vec![("steady", 10_000, 1_000); 9];
        replies.push(("steady", 7_000, 41_000));
        assert_eq!(filtered(&replies).today.samples, 9);
    }

    #[test]
    fn each_model_is_judged_by_its_own_long_replies() {
        let mut replies = vec![("slow", 10_000, 500); 20];
        replies.extend([("fast", 10_000, 5_000); 20]);
        // Fine for the fast model, impossible for the slow one, unknown for the new one.
        replies.extend([
            ("slow", 1_000, 600),
            ("fast", 1_000, 600),
            ("new", 1_000, 600),
        ]);
        let reading = filtered(&replies);
        assert_eq!(reading.models.today["slow"].samples, 20);
        assert_eq!(reading.models.today["fast"].samples, 21);
        assert_eq!(reading.models.today["new"].samples, 1);
    }
}

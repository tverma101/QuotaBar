//! Codex-specific spend math (upstream OpenUsage 0.7.6 #995).

use crate::log_usage_types::TokenBreakdown;
use crate::model_pricing::{ModelPricing, ModelRates};
use chrono::{DateTime, Utc};

pub struct CodexCostInput<'a> {
    pub model: &'a str,
    pub input: i32,
    pub cached: i32,
    pub output: i32,
    pub reasoning: i32,
    pub is_fast: bool,
    /// Codex Ultrafast service tier, priced above the 2x fast tier on the models that offer it.
    pub is_ultrafast: bool,
}

fn all_ascii_digits(bytes: &[u8]) -> bool {
    bytes.iter().all(u8::is_ascii_digit)
}

/// Trim a trailing `-YYYY-MM-DD` or `-YYYYMMDD` release date without allocating
/// or compiling a regex on every priced event.
fn strip_dated_suffix(model: &str) -> &str {
    let bytes = model.as_bytes();
    let mut end = bytes.len();
    if end >= 11
        && bytes[end - 11] == b'-'
        && all_ascii_digits(&bytes[end - 10..end - 6])
        && bytes[end - 6] == b'-'
        && all_ascii_digits(&bytes[end - 5..end - 3])
        && bytes[end - 3] == b'-'
        && all_ascii_digits(&bytes[end - 2..end])
    {
        end -= 11;
    }
    if end >= 9 && bytes[end - 9] == b'-' && all_ascii_digits(&bytes[end - 8..end]) {
        end -= 9;
    }
    &model[..end]
}

fn codex_priority_multiplier(model: &str, rates: &ModelRates) -> f64 {
    match strip_dated_suffix(model) {
        "gpt-5.5" | "gpt-5.5-pro" => 2.5,
        "gpt-5.4" | "gpt-5.4-pro" | "gpt-5.6-sol" | "gpt-5.6-terra" | "gpt-5.6-luna"
        | "gpt-6-astra" | "gpt-6.1-sol" | "gpt-6-sol" | "gpt-6-luna" => 2.0,
        _ if (rates.fast_multiplier - 1.0).abs() < f64::EPSILON => 2.0,
        _ => rates.fast_multiplier,
    }
}

/// GPT-6.2's promotional Ultrafast price ends when March 1, 2027 starts in Pacific time.
const GPT62_ULTRAFAST_PROMOTION_END: i64 = 1_803_888_000;

/// Ultrafast multipliers from https://developers.openai.com/api/docs/pricing. Rows without a
/// timestamp use the price in force today.
fn codex_ultrafast_multiplier(model: &str, timestamp: Option<DateTime<Utc>>) -> Option<f64> {
    match strip_dated_suffix(model) {
        "gpt-6.1-sol" | "gpt-6-astra" => Some(6.0),
        "gpt-6.2-sol" | "gpt-6.2-astra" => {
            let at = timestamp.unwrap_or_else(Utc::now).timestamp();
            Some(if at < GPT62_ULTRAFAST_PROMOTION_END { 3.0 } else { 6.0 })
        }
        _ => None,
    }
}

fn codex_model_has_no_cache_discount(model: &str) -> bool {
    matches!(
        strip_dated_suffix(model),
        "gpt-5.4-pro" | "gpt-5.5-pro"
    )
}

fn codex_long_context_rates(model: &str) -> Option<(f64, f64, f64)> {
    match strip_dated_suffix(model) {
        "gpt-5.4" => Some((5.0, 22.5, 0.5)),
        "gpt-5.4-pro" => Some((60.0, 270.0, 60.0)),
        "gpt-5.5" => Some((10.0, 45.0, 1.0)),
        "gpt-5.5-pro" => Some((60.0, 270.0, 60.0)),
        "gpt-5.6-sol" => Some((10.0, 45.0, 1.0)),
        "gpt-5.6-terra" => Some((4.0, 18.0, 0.4)),
        "gpt-5.6-luna" => Some((0.4, 1.8, 0.04)),
        // Above 272k: 2x input and cache, 1.5x output.
        "gpt-6-astra" => Some((20.0, 75.0, 2.0)),
        "gpt-6.1-sol" => Some((4.0, 15.0, 0.2)),
        "gpt-6-sol" => Some((4.0, 15.0, 0.4)),
        "gpt-6-luna" => Some((0.2, 0.75, 0.02)),
        _ => None,
    }
}

/// Non-cached input + explicit cache-read (or full input), output+reasoning, 272k tier, priority mult.
#[cfg(test)]
fn estimated_cost_dollars(pricing: &ModelPricing, event: &CodexCostInput<'_>) -> Option<f64> {
    estimated_cost_dollars_at(pricing, event, None)
}

pub fn estimated_cost_dollars_at(
    pricing: &ModelPricing,
    event: &CodexCostInput<'_>,
    timestamp: Option<DateTime<Utc>>,
) -> Option<f64> {
    let trimmed = event.model.trim();
    if trimmed.is_empty() {
        return None;
    }
    let canonical = pricing
        .canonical_name(trimmed)
        .unwrap_or_else(|| trimmed.to_string());
    let is_fast_alias = canonical.ends_with("-fast");
    let rate_model = if is_fast_alias {
        canonical.trim_end_matches("-fast").to_string()
    } else {
        canonical
    };
    let base_rates = pricing.resolve(&rate_model);
    let mut rates = base_rates.clone().or_else(|| pricing.resolve(trimmed))?;
    let applies_codex_fast = if is_fast_alias {
        base_rates.is_some()
    } else {
        event.is_fast || event.is_ultrafast
    };

    if let Some((input, output, cache_read)) = codex_long_context_rates(&rate_model) {
        rates.input_above_200k = Some(input);
        rates.output_above_200k = Some(output);
        rates.cache_read_above_200k = Some(cache_read);
        rates.long_context_threshold_tokens = 272_000;
    }
    if codex_model_has_no_cache_discount(&rate_model) || !rates.cache_read_is_explicit {
        rates.cache_read_per_million = rates.input_per_million;
        rates.cache_read_above_200k = rates.input_above_200k;
    }
    let ultrafast = if event.is_ultrafast {
        codex_ultrafast_multiplier(&rate_model, timestamp)
    } else {
        None
    };
    rates.fast_multiplier = ultrafast.unwrap_or_else(|| codex_priority_multiplier(&rate_model, &rates));

    let non_cached = event.input.saturating_sub(event.cached).max(0);
    let tokens = TokenBreakdown {
        input: non_cached,
        cache_write5m: 0,
        cache_write1h: 0,
        cache_read: event.cached.max(0),
        output: event.output.saturating_add(event.reasoning),
        is_fast: applies_codex_fast,
    };
    Some(rates.cost_dollars_at(&tokens, timestamp, true))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model_pricing::ModelPricing;

    #[test]
    fn dated_model_suffixes_strip_like_the_previous_regexes() {
        assert_eq!(strip_dated_suffix("gpt-5.4-2026-03-05"), "gpt-5.4");
        assert_eq!(strip_dated_suffix("gpt-5.4-20260305"), "gpt-5.4");
        assert_eq!(strip_dated_suffix("gpt-5.4"), "gpt-5.4");
        assert_eq!(strip_dated_suffix("gpt-5.4-2026-03-0"), "gpt-5.4-2026-03-0");
        assert_eq!(
            strip_dated_suffix("gpt-5.4-2026-03-05-20260306"),
            "gpt-5.4-2026-03-05"
        );
    }

    #[test]
    fn fast_alias_unwraps_base_rates() {
        let pricing = ModelPricing::from_bundled();
        let cost = estimated_cost_dollars(
            &pricing,
            &CodexCostInput {
                model: "gpt-5.5-fast",
                input: 1_000,
                cached: 0,
                output: 100,
                reasoning: 0,
                is_fast: false,
                is_ultrafast: false,
            },
        );
        assert!(cost.is_some());
    }

    #[test]
    fn extreme_token_counts_saturate_without_panicking() {
        let pricing = ModelPricing::from_bundled();
        let cost = estimated_cost_dollars(
            &pricing,
            &CodexCostInput {
                model: "gpt-5.5",
                input: i32::MAX,
                cached: i32::MAX,
                output: i32::MAX,
                reasoning: i32::MAX,
                is_fast: false,
                is_ultrafast: false,
            },
        );
        assert!(cost.is_some());
    }

    #[test]
    fn ultrafast_astra_uses_six_times_priority() {
        let pricing = ModelPricing::from_bundled();
        let base = estimated_cost_dollars(
            &pricing,
            &CodexCostInput {
                model: "gpt-6-astra",
                input: 1_000_000,
                cached: 0,
                output: 0,
                reasoning: 0,
                is_fast: false,
                is_ultrafast: false,
            },
        )
        .expect("base");
        let ultra = estimated_cost_dollars(
            &pricing,
            &CodexCostInput {
                model: "gpt-6-astra",
                input: 1_000_000,
                cached: 0,
                output: 0,
                reasoning: 0,
                is_fast: false,
                is_ultrafast: true,
            },
        )
        .expect("ultra");
        assert!((ultra / base - 6.0).abs() < 0.01, "ultra {ultra} base {base}");
    }

    #[test]
    fn ultrafast_multipliers_follow_the_published_schedule() {
        let at = |seconds| DateTime::from_timestamp(seconds, 0);
        let end = GPT62_ULTRAFAST_PROMOTION_END;
        assert_eq!(codex_ultrafast_multiplier("gpt-6.1-sol", at(end - 1)), Some(6.0));
        assert_eq!(codex_ultrafast_multiplier("gpt-6.2-astra", at(end - 1)), Some(3.0));
        assert_eq!(codex_ultrafast_multiplier("gpt-6.2-sol", at(end)), Some(6.0));
        assert_eq!(codex_ultrafast_multiplier("gpt-6.1-terra", at(end)), None);
    }

    #[test]
    fn sol_long_context_is_two_times_input_and_1_5_output() {
        let pricing = ModelPricing::from_bundled();
        let short = estimated_cost_dollars(
            &pricing,
            &CodexCostInput {
                model: "gpt-5.6-sol",
                input: 100_000,
                cached: 0,
                output: 100_000,
                reasoning: 0,
                is_fast: false,
                is_ultrafast: false,
            },
        )
        .expect("short");
        // Base 5 / 30: 100k in + 100k out = $3.50
        assert!((short - 3.5).abs() < 0.01, "short {short}");

        let long = estimated_cost_dollars(
            &pricing,
            &CodexCostInput {
                model: "gpt-5.6-sol",
                input: 273_000,
                cached: 0,
                output: 273_000,
                reasoning: 0,
                is_fast: false,
                is_ultrafast: false,
            },
        )
        .expect("long");
        // Above 272k: 2x input (10) and 1.5x output (45)
        let expected = 273_000.0 * (10.0 + 45.0) / 1_000_000.0;
        assert!((long - expected).abs() < 0.01, "long {long} expected {expected}");
    }
}

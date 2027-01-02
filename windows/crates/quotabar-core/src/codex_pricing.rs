//! Windows Codex cost adapter over the shared engine's Codex pricing rules.

use crate::log_usage_types::TokenBreakdown;
use crate::model_pricing::{ModelPricing, pricing_tokens};
use chrono::{DateTime, Utc};
#[cfg(test)]
use quotabar_engine::providers::codex::pricing::dated_base_model;
use quotabar_engine::providers::codex::{
    pricing::{codex_priority_multiplier, cost_dollars},
    service_tier::codex_service_tier_multiplier,
};

pub struct CodexCostInput<'a> {
    pub model: &'a str,
    pub input: i32,
    pub cached: i32,
    pub output: i32,
    pub is_fast: bool,
    /// Normalized service tier from the rollout; absent for older and Pi records.
    pub service_tier: Option<&'a str>,
}

/// Non-cached input + explicit cache-read (or full input), output (including reasoning), 272k tier, priority mult.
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
    let applies_codex_fast = if is_fast_alias {
        base_rates.is_some()
    } else {
        event.is_fast
    };
    let rates = base_rates.or_else(|| pricing.resolve(trimmed))?;

    let service_multiplier = codex_service_tier_multiplier(
        &rate_model,
        event.service_tier,
        timestamp.unwrap_or_else(Utc::now).timestamp() as f64,
    );
    let multiplier =
        service_multiplier.unwrap_or_else(|| codex_priority_multiplier(&rate_model, &rates));

    let non_cached = event.input.saturating_sub(event.cached).max(0);
    let tokens = pricing_tokens(&TokenBreakdown {
        input: non_cached,
        cache_write5m: 0,
        cache_write1h: 0,
        cache_read: event.cached.max(0),
        output: event.output,
        is_fast: service_multiplier.is_some() || applies_codex_fast,
    });
    Some(cost_dollars(
        &rates,
        &rate_model,
        &tokens,
        multiplier,
        timestamp.map(|at| at.timestamp() as f64),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model_pricing::ModelPricing;

    #[test]
    fn dated_model_suffixes_strip_like_the_previous_regexes() {
        assert_eq!(dated_base_model("gpt-5.4-2026-03-05"), "gpt-5.4");
        assert_eq!(dated_base_model("gpt-5.4-20260305"), "gpt-5.4");
        assert_eq!(dated_base_model("gpt-5.4"), "gpt-5.4");
        assert_eq!(dated_base_model("gpt-5.4-2026-03-0"), "gpt-5.4-2026-03-0");
        assert_eq!(
            dated_base_model("gpt-5.4-2026-03-05-20260306"),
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
                is_fast: false,
                service_tier: None,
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
                is_fast: false,
                service_tier: None,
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
                is_fast: false,
                service_tier: None,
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
                is_fast: false,
                service_tier: Some("ultrafast"),
            },
        )
        .expect("ultra");
        assert!(
            (ultra / base - 6.0).abs() < 0.01,
            "ultra {ultra} base {base}"
        );
    }

    #[test]
    fn ultrafast_multipliers_follow_the_published_schedule() {
        let at = |seconds| seconds as f64;
        let end = 1_803_888_000_i64;
        let multiplier = |model, at| codex_service_tier_multiplier(model, Some("ultrafast"), at);
        assert_eq!(multiplier("gpt-6.1-sol", at(end - 1)), Some(6.0));
        assert_eq!(multiplier("gpt-6.2-astra", at(end - 1)), Some(3.0));
        assert_eq!(multiplier("gpt-6.2-sol", at(end)), Some(6.0));
        assert_eq!(multiplier("gpt-6.1-terra", at(end)), None);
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
                is_fast: false,
                service_tier: None,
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
                is_fast: false,
                service_tier: None,
            },
        )
        .expect("long");
        // Above 272k: 2x input (10) and 1.5x output (45)
        let expected = 273_000.0 * (10.0 + 45.0) / 1_000_000.0;
        assert!(
            (long - expected).abs() < 0.01,
            "long {long} expected {expected}"
        );
    }
}

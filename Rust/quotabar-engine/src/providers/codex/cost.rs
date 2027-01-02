//! Codex model-name normalization, published rate overrides and request cost math shared by the
//! engine and Windows.

use crate::pricing::{ModelRates, TokenBreakdown};

/// Trim one trailing `-YYYY-MM-DD` or `-YYYYMMDD` release date without allocating.
pub(super) fn dated_base_model(model: &str) -> &str {
    strip_dated_suffix(model, true)
        .or_else(|| strip_dated_suffix(model, false))
        .unwrap_or(model)
}

fn strip_dated_suffix(model: &str, separated: bool) -> Option<&str> {
    let bytes = model.as_bytes();
    let suffix_len = if separated { 11 } else { 9 };
    if bytes.len() < suffix_len {
        return None;
    }
    let start = bytes.len() - suffix_len;
    if bytes[start] != b'-' {
        return None;
    }
    if separated {
        for offset in 1..=10 {
            if offset == 5 || offset == 8 {
                if bytes[start + offset] != b'-' {
                    return None;
                }
            } else if !bytes[start + offset].is_ascii_digit() {
                return None;
            }
        }
    } else if !(1..=8).all(|offset| bytes[start + offset].is_ascii_digit()) {
        return None;
    }
    Some(&model[..start])
}

/// Priority/fast multiplier when no service-tier override applies.
pub fn codex_priority_multiplier(model: &str, rates: &ModelRates) -> f64 {
    match dated_base_model(model) {
        "gpt-5.5" | "gpt-5.5-pro" => 2.5,
        "gpt-5.4" | "gpt-5.4-pro" | "gpt-5.6-sol" | "gpt-5.6-terra" | "gpt-5.6-luna"
        | "gpt-6-sol" | "gpt-6-terra" | "gpt-6-luna" | "gpt-6-astra" | "gpt-6.1-sol" => 2.0,
        _ if (rates.fast_multiplier - 1.0).abs() < f64::EPSILON => 2.0,
        _ => rates.fast_multiplier,
    }
}

fn codex_model_has_no_cache_discount(model: &str) -> bool {
    matches!(dated_base_model(model), "gpt-5.4-pro" | "gpt-5.5-pro")
}

/// Published long-context input, output and cache-read rates above 272k tokens.
fn codex_long_context_rates(model: &str) -> Option<(f64, f64, f64)> {
    match dated_base_model(model) {
        "gpt-5.4" => Some((5.0, 22.5, 0.5)),
        "gpt-5.4-pro" => Some((60.0, 270.0, 60.0)),
        "gpt-5.5" => Some((10.0, 45.0, 1.0)),
        "gpt-5.5-pro" => Some((60.0, 270.0, 60.0)),
        "gpt-5.6-sol" => Some((10.0, 45.0, 1.0)),
        "gpt-5.6-terra" | "gpt-6-terra" => Some((4.0, 18.0, 0.4)),
        "gpt-5.6-luna" => Some((0.4, 1.8, 0.04)),
        // Above 272k: 2x input and cache, 1.5x output.
        "gpt-6-astra" => Some((20.0, 75.0, 2.0)),
        "gpt-6.1-sol" => Some((4.0, 15.0, 0.2)),
        "gpt-6-sol" => Some((4.0, 15.0, 0.4)),
        "gpt-6-luna" => Some((0.2, 0.75, 0.02)),
        _ => None,
    }
}

/// Dollar cost of one Codex request with its published long-context, cache-discount and fast rules.
pub fn cost_dollars(
    rates: &ModelRates,
    model: &str,
    tokens: &TokenBreakdown,
    fast_multiplier: f64,
    timestamp: Option<f64>,
) -> f64 {
    let mut effective = rates.clone();
    if let Some((input, output, cache_read)) = codex_long_context_rates(model) {
        effective.input_above_200k_per_million = Some(input);
        effective.output_above_200k_per_million = Some(output);
        effective.cache_read_above_200k_per_million = Some(cache_read);
        effective.long_context_threshold_tokens = 272_000;
    }
    if codex_model_has_no_cache_discount(model) || !rates.cache_read_is_explicit {
        effective.cache_read_per_million = effective.input_per_million;
        effective.cache_read_above_200k_per_million = effective.input_above_200k_per_million;
    }
    effective.fast_multiplier = fast_multiplier;
    effective.cost_dollars(tokens, timestamp, true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dated_base_model_trims_release_suffixes() {
        assert_eq!(dated_base_model("gpt-5.4-2026-03-05"), "gpt-5.4");
        assert_eq!(dated_base_model("gpt-5.4-20260305"), "gpt-5.4");
        assert_eq!(dated_base_model("gpt-5.4"), "gpt-5.4");
        assert_eq!(dated_base_model("gpt-5.4-2026-03-0"), "gpt-5.4-2026-03-0");
        assert_eq!(
            dated_base_model("gpt-5.4-2026-03-05-20260306"),
            "gpt-5.4-2026-03-05"
        );
        assert_eq!(
            dated_base_model("gpt-5.4-20260305-2026-03-05"),
            "gpt-5.4-20260305"
        );
    }

    #[test]
    fn long_context_and_cache_rules_cover_both_platform_lists() {
        assert_eq!(
            codex_long_context_rates("gpt-5.4-2025-08-07"),
            Some((5.0, 22.5, 0.5))
        );
        assert_eq!(
            codex_long_context_rates("gpt-6.1-sol"),
            Some((4.0, 15.0, 0.2))
        );
        assert_eq!(
            codex_long_context_rates("gpt-6-terra"),
            Some((4.0, 18.0, 0.4))
        );
        assert_eq!(codex_long_context_rates("gpt-4.1"), None);
        assert!(codex_model_has_no_cache_discount("gpt-5.5-pro-2025-01-01"));
        assert!(codex_model_has_no_cache_discount("gpt-5.4-pro"));
        assert!(!codex_model_has_no_cache_discount("gpt-5.4"));
    }

    #[test]
    fn priority_multiplier_uses_published_models_then_rates() {
        let mut rates = ModelRates::new(2.0, 10.0, 2.5, 0.2);
        assert_eq!(codex_priority_multiplier("gpt-5.5", &rates), 2.5);
        assert_eq!(codex_priority_multiplier("gpt-6.1-sol", &rates), 2.0);
        assert_eq!(codex_priority_multiplier("gpt-6-terra", &rates), 2.0);
        assert_eq!(codex_priority_multiplier("unknown-model", &rates), 2.0);
        rates.fast_multiplier = 1.5;
        assert_eq!(codex_priority_multiplier("unknown-model", &rates), 1.5);
    }

    #[test]
    fn cost_dollars_applies_long_context_tier_and_cache_rules() {
        let rates = ModelRates::new(5.0, 30.0, 6.25, 50.0);
        let long = TokenBreakdown {
            input: 273_000,
            ..Default::default()
        };
        let cost = cost_dollars(&rates, "gpt-5.6-sol", &long, 1.0, None);
        assert!((cost - 273_000.0 * 10.0 / 1_000_000.0).abs() < 1e-12);

        let no_cache = ModelRates::new(2.0, 12.0, 2.5, 0.2);
        let cached = TokenBreakdown {
            cache_read: 1_000,
            ..Default::default()
        };
        let cost = cost_dollars(&no_cache, "gpt-5.4-pro", &cached, 1.0, None);
        assert!((cost - 1_000.0 * 2.0 / 1_000_000.0).abs() < 1e-12);

        let fast_tokens = TokenBreakdown {
            is_fast: true,
            ..long
        };
        let fast = cost_dollars(&rates, "gpt-5.6-sol", &fast_tokens, 2.0, None);
        assert!((fast - 2.0 * 273_000.0 * 10.0 / 1_000_000.0).abs() < 1e-12);
    }
}

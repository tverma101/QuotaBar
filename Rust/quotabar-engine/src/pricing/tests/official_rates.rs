//! Rates checked against the vendors' own price pages on 2026-12-13. Mirrors Swift
//! `OfficialPriceRatesTests`.

use super::bundled::{pricing, r};
use super::*;

fn per_million(model: &str, at: f64) -> [f64; 3] {
    let rates = r(model).unwrap_or_else(|| panic!("{model} must price"));
    let at_time = |t: TokenBreakdown| rates.cost_dollars(&t, Some(at), false);
    let tokens = TokenBreakdown::default;
    [
        at_time(TokenBreakdown {
            input: 1_000_000,
            ..tokens()
        }),
        at_time(TokenBreakdown {
            cache_read: 1_000_000,
            ..tokens()
        }),
        at_time(TokenBreakdown {
            output: 1_000_000,
            ..tokens()
        }),
    ]
}

fn assert_rates(model: &str, at: f64, want: [f64; 3]) {
    for (actual, expected) in per_million(model, at).into_iter().zip(want) {
        assert_close(actual, expected, 1e-9, model);
    }
}

// 2026-12-14 was a Monday, 2026-12-12 a Saturday.
const MONDAY_0200: f64 = 1_797_213_600.0;
const MONDAY_0500: f64 = MONDAY_0200 + 3.0 * 3600.0;
const SATURDAY_0200: f64 = MONDAY_0200 - 2.0 * 86_400.0;

#[test]
fn current_models_match_their_vendor_price_pages() {
    for (model, want) in [
        ("muse-ember-1.1", [0.07, 0.002, 0.35]),
        ("meta/muse-ember-1.1", [0.07, 0.002, 0.35]),
        ("muse-ember-1.1-high", [0.07, 0.002, 0.35]),
        ("muse-ember-1.0", [0.1, 0.004, 0.5]),
        ("gpt-5.6-sol", [5.0, 0.5, 30.0]),
        ("gpt-6.1-sol", [2.0, 0.1, 10.0]),
        ("openai/gpt-6.2-sol-high", [2.0, 0.1, 10.0]),
        ("gpt-6.2-sol-high-fast", [4.0, 0.2, 20.0]),
        ("gpt-6.1-terra", [1.0, 0.05, 5.0]),
        ("gpt-6.2-astra", [8.0, 0.4, 40.0]),
        ("gpt-6.3-astra-fast", [16.0, 0.8, 80.0]),
        ("claude-fable-5-2", [8.0, 0.2, 40.0]),
        ("kimi-k3.1-pro", [2.0, 0.2, 10.0]),
        ("moonshotai/kimi-k3p1-pro-highspeed", [4.0, 0.2, 20.0]),
        ("gemini-pro-orchestrator", [4.0, 0.2, 20.0]),
        ("gemini-pro-orchestrator-neon", [3.0, 0.15, 15.0]),
        ("gemini-flash-worker-agy", [1.5, 0.075, 7.5]),
        ("Gemini 4 Hydrogen (Orchestrator)", [1.5, 0.075, 7.5]),
        (
            "cursor-subscription/claude-opus-4-8-0123456789ab",
            [5.0, 0.5, 25.0],
        ),
    ] {
        assert_rates(model, SATURDAY_0200, want);
    }
}

#[test]
fn long_prompts_use_the_published_tier_for_the_whole_request() {
    for (model, threshold, short, long) in [
        ("muse-ember-1.0", 200_000, 0.1, 0.3),
        ("gpt-5.6-sol", 272_000, 5.0, 10.0),
        ("gpt-6.1-sol", 272_000, 2.0, 4.0),
        ("gpt-6.2-astra", 272_000, 8.0, 16.0),
    ] {
        let rates = r(model).unwrap();
        let cost = |input: i64| rates.cost_dollars(&input_tokens(input), None, true);
        let want = |input: i64, rate: f64| input as f64 * rate / 1e6;
        assert_close(cost(threshold), want(threshold, short), 1e-9, model);
        assert_close(cost(threshold + 1), want(threshold + 1, long), 1e-9, model);
    }
}

#[test]
fn deepseek_costs_double_in_weekday_peak_hours() {
    for model in [
        "deepseek-v4.1-flash-1017",
        "deepseek-flash",
        "deepseek/deepseek-v4.1-flash-1214",
    ] {
        assert_rates(model, MONDAY_0200, [0.3, 0.006, 1.2]);
        assert_rates(model, MONDAY_0500, [0.15, 0.003, 0.6]);
        assert_rates(model, SATURDAY_0200, [0.15, 0.003, 0.6]);
    }
    assert_rates("deepseek-v4-pro", MONDAY_0200, [1.32, 0.044, 3.96]);
    assert_rates("deepseek-v4-pro", MONDAY_0500, [0.66, 0.022, 1.98]);
    assert!(pricing().supplement.pricing["deepseek-v4-pro"]
        .utc_price_overrides
        .is_some());
}

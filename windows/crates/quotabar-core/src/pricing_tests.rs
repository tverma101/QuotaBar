use super::*;
use crate::log_usage_types::TokenBreakdown as LogTokenBreakdown;
use quotabar_engine::pricing::{
    ModelPricing as EngineModelPricing, ModelRates as EngineModelRates, PricingCatalog,
    PricingStore, PricingSupplement, StoreConfig, TokenBreakdown as EngineTokenBreakdown, codecs,
    migrate_legacy_windows_caches,
};
use serde_json::json;
use std::collections::HashMap;
use std::sync::Arc;

fn snapshot_pricing(snapshot: EngineModelPricing) -> ModelPricing {
    ModelPricing {
        source: super::Source::Snapshot(Arc::new(snapshot)),
    }
}

fn compact(json: &str) -> PricingCatalog {
    codecs::catalog_from_compact(json.as_bytes()).expect("compact pricing fixture decodes")
}

fn log_tokens(
    input: i32,
    cache_write5m: i32,
    cache_write1h: i32,
    cache_read: i32,
    output: i32,
    is_fast: bool,
) -> LogTokenBreakdown {
    LogTokenBreakdown {
        input,
        cache_write5m,
        cache_write1h,
        cache_read,
        output,
        is_fast,
    }
}

fn engine_tokens(input: i64) -> EngineTokenBreakdown {
    EngineTokenBreakdown {
        input,
        ..Default::default()
    }
}

#[test]
fn pricing_memoizes_repeated_hits_and_misses() {
    let pricing = ModelPricing::from_bundled();
    assert!(pricing.can_price("claude-sonnet-4-20250514"));
    assert!(!pricing.can_price("unlisted-catalog-fixture"));
    for _ in 0..100 {
        assert!(pricing.can_price("claude-sonnet-4-20250514"));
        assert!(!pricing.can_price("unlisted-catalog-fixture"));
    }
}

#[test]
fn canonical_name_is_stable_across_cache_clears() {
    let pricing = ModelPricing::from_bundled();
    assert_eq!(pricing.canonical_name("grok-proxy").as_deref(), Some("grok-build-0.1"));
    pricing.current_snapshot().clear_caches();
    assert_eq!(pricing.canonical_name("grok-proxy").as_deref(), Some("grok-build-0.1"));
}

#[test]
fn models_dev_is_an_exact_fallback_and_honors_conflict_tombstones() {
    let primary = compact(
        r#"{"models":{
        "priority-model":{"i":1,"o":2,"cw":1,"cr":1},
        "vendor/priority-model-v2":{"i":2,"o":2,"cw":2,"cr":2}
    }}"#,
    );
    let secondary = compact(
        r#"{"models":{
        "priority-model":{"i":3,"o":2,"cw":3,"cr":3},
        "priority-model-v2":{"i":4,"o":2,"cw":4,"cr":4},
        "secondary-only":{"i":5,"o":2,"cw":5,"cr":5},
        "conflict":{"i":6,"o":2,"cw":6,"cr":6}
    },"retired":["conflict"]}"#,
    );
    let pricing = snapshot_pricing(EngineModelPricing::new(
        PricingSupplement::default(),
        primary,
        secondary,
        PricingCatalog::default(),
        None,
    ));

    assert_eq!(pricing.resolve("priority-model").unwrap().input_per_million, 1.0);
    assert_eq!(pricing.resolve("priority-model-v2").unwrap().input_per_million, 2.0);
    assert_eq!(pricing.resolve("secondary-only").unwrap().input_per_million, 5.0);
    assert!(!pricing.can_price("secondary-only-extra"));
    assert!(!pricing.can_price("conflict"));
    assert!(ModelPricing::from_bundled().can_price("@cf/aisingapore/gemma-sea-lion-v4-27b-it"));
}

#[test]
fn lite_llm_fuzzy_match_requires_boundaries_and_cannot_price_unverified_variants() {
    let primary = compact(
        r#"{"models":{
        "vendor/example-4":{"i":1,"o":2,"cw":1,"cr":1},
        "space-bunny":{"i":3,"o":2,"cw":3,"cr":3}
    }}"#,
    );
    let pricing = snapshot_pricing(EngineModelPricing::new(
        PricingSupplement::default(),
        primary,
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    ));

    assert!(pricing.can_price("vendor/example-4-20250514"));
    assert!(pricing.can_price("space bunny"));
    for unknown in ["vendor/example-4.5", "notexample-4", "example-4-fast", "example-4-free"] {
        assert!(!pricing.can_price(unknown), "{unknown} was incorrectly priced");
    }
}

#[test]
fn compact_prompt_tiers_apply_to_the_entire_request_including_cache_writes() {
    let entries = compact(
        r#"{"models":{"example":{
        "i":1,"o":2,"cw":3,"cr":4,"cw1":5,"tiers":[
            {"threshold_prompt_tokens":100,"input_per_million":7},
            {"threshold_prompt_tokens":200,"includes_threshold":true,
             "output_per_million":8,"cache_write_1h_per_million":9}
        ]
    }}}"#,
    );
    let rates = &entries.entries["example"];
    let mut tokens = EngineTokenBreakdown {
        input: 90,
        output: 10,
        cache_write_5m: 0,
        cache_write_1h: 10,
        cache_read: 0,
        is_fast: false,
    };
    let check = |actual: f64, expected: f64| assert!((actual * 1_000_000.0 - expected).abs() < 1e-9);
    check(rates.cost_dollars(&tokens, None, true), 160.0);
    tokens.input = 91;
    check(rates.cost_dollars(&tokens, None, true), 707.0);
    tokens.input = 190;
    check(rates.cost_dollars(&tokens, None, true), 360.0);
    check(rates.cost_dollars(&tokens, None, false), 260.0);
    check(rates.scaled(2.0).cost_dollars(&tokens, None, true), 720.0);
}

#[test]
fn bundled_pricing_resolves_claude_sonnet() {
    let p = ModelPricing::from_bundled();
    assert!(p.can_price("claude-sonnet-4-20250514"));
}

#[test]
fn opus_fast_override_from_supplement() {
    let p = ModelPricing::from_bundled();
    let rates = p.resolve("claude-opus-4-7-fast").expect("opus fast");
    assert!((rates.input_per_million - 30.0).abs() < 0.01);
}

#[test]
fn gpt_5_6_aliases_resolve() {
    let p = ModelPricing::from_bundled();
    assert!(p.can_price("gpt-5.6-sol"));
    assert!(p.can_price("gpt-5.6-terra-fast"));
    assert!(p.can_price("gpt-5.6-luna"));
}

#[test]
fn grok_4_5_and_kimi_k2_7_aliases() {
    let p = ModelPricing::from_bundled();
    let grok = p.resolve("grok-4.5-fast-high").expect("grok fast high");
    let grok_fast = p.resolve("grok-4.5-fast").expect("grok fast");
    assert!((grok.input_per_million - grok_fast.input_per_million).abs() < 0.01);
    // Shared supplement rate (docs.x.ai/developers/pricing): fast output is 3x the $6/M base.
    assert!((grok_fast.output_per_million - 18.0).abs() < 0.01);
    assert!(p.can_price("cursor-grok-4.5-fast-xhigh"));
    assert!(p.can_price("kimi-k2.7-code"));
    assert!(p.can_price("kimi-k2p7"));
}

#[test]
fn v078_v079_pricing_aliases() {
    let p = ModelPricing::from_bundled();
    let k3 = p.resolve("kimi-k3").expect("kimi k3");
    assert!((k3.input_per_million - 3.0).abs() < 0.01);
    let grok46 = p.resolve("cursor-grok-4.6-fast-high").expect("grok 4.6");
    assert!((grok46.input_per_million - 4.0).abs() < 0.01);
    let opus5 = p.resolve("claude-opus-5").expect("opus 5");
    assert!((opus5.input_per_million - 5.0).abs() < 0.01);
    assert!(p.can_price("daybreak-blue-latest"));
    let router = p.resolve("Opus 5 (Auto Balanced)").expect("cursor router");
    assert!((router.input_per_million - 5.0).abs() < 0.01);
}

#[test]
fn v0710_pricing_aliases_and_rates() {
    let p = ModelPricing::from_bundled();
    let glm = p.resolve("glm-5.3-high").expect("glm 5.3");
    assert!((glm.input_per_million - 1.4).abs() < 0.01);
    assert!((glm.output_per_million - 4.4).abs() < 0.01);
    assert!(p.can_price("gemini-3.7-flash"));
    assert!(p.can_price("gemini-3.6-flash"));
    assert_eq!(p.canonical_name("grok-proxy").as_deref(), Some("grok-build-0.1"));
    assert!(p.can_price("grok-4-6"));
    assert!(p.can_price("cursor-grok-4-6-fast"));
    let luna = p.resolve("gpt-5.6-luna").expect("luna");
    assert!((luna.input_per_million - 0.2).abs() < 0.01);
    assert!((luna.output_per_million - 1.2).abs() < 0.01);
    let luna_fast = p.resolve("gpt-5.6-luna-fast").expect("luna fast");
    assert!((luna_fast.input_per_million - 0.4).abs() < 0.01);
    assert!((luna_fast.output_per_million - 2.4).abs() < 0.01);
}

#[test]
fn v0711_v0712_pricing_aliases_and_rates() {
    let p = ModelPricing::from_bundled();
    assert!(p.can_price("muse-spark-1.3"));
    assert!(p.can_price("muse-spark-1.3-high"));
    assert!(p.can_price("gpt-6-astra"));
    assert!(p.can_price("gpt-6-astra-fast"));
    assert!(p.can_price("gemini-3.8-flash"));
    assert!(p.can_price("claude-fable-5.1"));
    let astra = p.resolve("gpt-6-astra").expect("astra");
    assert!(astra.input_per_million > 0.0);
    let spark = p.resolve("muse-spark-1.3-xhigh").expect("spark");
    assert!((spark.input_per_million - 1.25).abs() < 0.01);
}

/// Rates checked against the vendors' price pages on 2026-12-13.
#[test]
fn official_rates_tiers_and_peak_hours_resolve_from_the_bundle() {
    let p = ModelPricing::from_bundled();
    for (model, input, cache_read, output) in [
        ("muse-ember-1.1", 0.07, 0.002, 0.35),
        ("meta/muse-ember-1.1", 0.07, 0.002, 0.35),
        ("muse-ember-1.0", 0.1, 0.004, 0.5),
        ("gpt-5.6-sol", 5.0, 0.5, 30.0),
        ("gpt-6.2-sol-high", 2.0, 0.1, 10.0),
        ("gpt-6.3-astra-fast", 16.0, 0.8, 80.0),
        ("kimi-k3.1-pro", 2.0, 0.2, 10.0),
        ("claude-sonnet-5-5", 2.0, 0.1, 10.0),
        ("deepseek-v4-pro", 0.66, 0.022, 1.98),
    ] {
        let rates = p.resolve(model).unwrap_or_else(|| panic!("{model} must price"));
        for (actual, want) in [
            (rates.input_per_million, input),
            (rates.cache_read_per_million, cache_read),
            (rates.output_per_million, output),
        ] {
            assert!((actual - want).abs() < 1e-9, "{model}: {actual} != {want}");
        }
    }
    let ember = p.resolve("muse-ember-1.0").unwrap();
    assert!((ember.cost_dollars(&engine_tokens(200_000), None, true) - 0.02).abs() < 1e-9);
    assert!((ember.cost_dollars(&engine_tokens(200_001), None, true) - 0.060_000_3).abs() < 1e-9);
    // Monday 2026-12-14: 02:00 UTC is a DeepSeek peak hour, 05:00 is not.
    let flash = p.resolve("deepseek-v4.1-flash-1017").unwrap();
    assert!((flash.cost_dollars(&engine_tokens(1_000_000), Some(1_797_213_600.0), true) - 0.3).abs() < 1e-9);
    assert!((flash.cost_dollars(&engine_tokens(1_000_000), Some(1_797_224_400.0), true) - 0.15).abs() < 1e-9);
}

#[test]
fn v0715_gemini_none_shorthand_aliases() {
    let p = ModelPricing::from_bundled();
    assert_eq!(p.canonical_name("gemini-2.5-flash-n").as_deref(), Some("gemini-2.5-flash"));
    assert_eq!(p.canonical_name("gemini-3-flash-n").as_deref(), Some("gemini-3-flash-preview"));
    assert_eq!(p.canonical_name("gemini-3.5-flash-n").as_deref(), Some("gemini-3.5-flash"));
    assert_eq!(p.canonical_name("gemini-3.6-flash-n").as_deref(), Some("gemini-3.6-flash"));
    assert_eq!(p.canonical_name("gemini-3.7-flash-n").as_deref(), Some("gemini-3.7-flash"));
    assert_eq!(p.canonical_name("gemini-3.8-flash-n").as_deref(), Some("gemini-3.8-flash"));
    assert_eq!(p.canonical_name("gemini-3-pro-n").as_deref(), Some("gemini-3-pro-preview"));
    assert_eq!(p.canonical_name("gemini-3-pro-none").as_deref(), Some("gemini-3-pro-preview"));
    assert_eq!(p.canonical_name("gemini-3-pro"), None);
    assert_eq!(p.canonical_name("gemini-3.1-pro-n").as_deref(), Some("gemini-3.1-pro-preview"));
}

#[test]
fn cursor_scoped_aliases_price_cursor_labels_and_slugs() {
    let p = ModelPricing::from_bundled();
    let lane = |model: &str| {
        let r = p
            .resolve_cursor(model)
            .unwrap_or_else(|| panic!("{model} must price"));
        [r.input_per_million, r.output_per_million]
    };
    assert_eq!(lane("Grok 4.5 Fast (Auto Balanced)"), [4.0, 18.0]);
    assert_eq!(lane("grok-4.5-fast-high"), [4.0, 18.0]);
    assert_eq!(lane("grok-4.6-fast-high"), [4.0, 12.0]);
    assert_eq!(lane("Cursor Grok 4.6 (Auto Balanced)"), [2.0, 6.0]);
    assert_eq!(lane("Grok 4.7 Fast (Auto Balanced)"), lane("grok-4.7-fast"));
    // Cursor-only slugs (effort before -fast) still resolve through the cursor path.
    assert_eq!(lane("grok-4.6-high-fast"), [4.0, 12.0]);
    assert!(p.resolve_cursor("grok-4.5-fast-high").is_some());
}

#[test]
fn request_wide_long_context_uses_higher_tier_for_all_fields() {
    let mut rates = EngineModelRates::new(1.0, 2.0, 1.0, 0.1);
    rates.input_above_200k_per_million = Some(10.0);
    rates.output_above_200k_per_million = Some(20.0);
    rates.cache_write_above_200k_per_million = Some(10.0);
    rates.cache_read_above_200k_per_million = Some(1.0);
    let tokens = EngineTokenBreakdown {
        input: 150_000,
        output: 1_000,
        cache_write_5m: 40_000,
        cache_write_1h: 0,
        cache_read: 20_000,
        is_fast: false,
    };
    // prompt = 210k → whole request at long-context rates
    let cost = rates.cost_dollars(&tokens, None, true);
    let expected = 150_000.0 * 10.0 / 1e6
        + 1_000.0 * 20.0 / 1e6
        + 40_000.0 * 10.0 / 1e6
        + 20_000.0 * 1.0 / 1e6;
    assert!((cost - expected).abs() < 1e-9);
    let short = rates.cost_dollars(
        &EngineTokenBreakdown {
            input: 1_000,
            output: 1_000,
            ..Default::default()
        },
        None,
        true,
    );
    assert!((short - 1_000.0 * 1.0 / 1e6 - 1_000.0 * 2.0 / 1e6).abs() < 1e-9);
}

#[test]
fn new_model_prices_from_open_router_under_its_own_spelling() {
    let open_router = compact(
        r#"{"models":{
        "claude-next-7.8":{"i":4,"o":20,"cw":5,"cr":0.2}
    }}"#,
    );
    let pricing = snapshot_pricing(EngineModelPricing::new(
        PricingSupplement::default(),
        PricingCatalog::default(),
        PricingCatalog::default(),
        open_router,
        None,
    ));
    assert_eq!(pricing.resolve("claude-next-7-8").unwrap().input_per_million, 4.0);
    assert_eq!(pricing.resolve("claude-next-7-8-20261221").unwrap().input_per_million, 4.0);
    assert!(!pricing.can_price("claude-next-7-9"));

    let open_router = compact(
        r#"{"models":{
        "claude-next-7.8":{"i":4,"o":20,"cw":5,"cr":0.2,"fast":2}
    }}"#,
    );
    let pricing = snapshot_pricing(EngineModelPricing::new(
        PricingSupplement::default(),
        PricingCatalog::default(),
        PricingCatalog::default(),
        open_router,
        None,
    ));
    assert_eq!(pricing.resolve("claude-next-7-8-fast").unwrap().input_per_million, 8.0);
}

#[test]
fn restored_legacy_aliases_and_router_labels_resolve() {
    let p = ModelPricing::from_bundled();
    for (model, canonical) in [
        ("claude-fable-5.1-high", "claude-fable-5-1"),
        ("claude-fable-5.1[1m]-high", "claude-fable-5-1"),
        ("claude-opus-5-5[1m]-high", "claude-opus-5-5"),
        ("claude-5-5-opus-high", "claude-opus-5-5"),
        ("claude-5-5-opus-thinking-fast", "claude-opus-5-5-fast"),
        ("claude-sonnet-5-5[1m]", "claude-sonnet-5-5"),
        ("claude-opus-4-6-high", "claude-opus-4-6"),
        ("Opus 4.6 (Auto)", "claude-opus-4-6"),
        ("claude-sonnet-4-6-high", "claude-sonnet-4-6"),
        ("Sonnet 4.6 (Auto)", "claude-sonnet-4-6"),
        ("grok-4.7[500k]-high", "grok-4.7-500k"),
        ("grok-4.7-500k-fast", "grok-4.7-500k-fast"),
        ("grok-4.7-slow", "grok-4.7"),
        ("Grok 4.7 500k Fast (Auto)", "grok-4.7-500k-fast"),
        ("GLM 5.3 (Auto)", "glm-5.3"),
        ("GPT-6.1 Sol (Auto)", "gpt-6.1-sol"),
        ("gpt-6-astra-ultra", "gpt-6-astra"),
        ("gpt-6-astra-ultra-fast", "gpt-6-astra-fast"),
        ("gpt-6-luna-ultra", "gpt-6-luna"),
        ("gpt-6-luna-ultra-fast", "gpt-6-luna-fast"),
        ("Gemini 3.1 Pro", "gemini-3.1-pro-preview"),
        ("Gemini 3.5 Flash", "gemini-3.5-flash"),
        ("Gemini 3.6 Flash", "gemini-3.6-flash"),
        ("Gemini 3.7 Flash", "gemini-3.7-flash"),
        ("Gemini 3.8 Flash", "gemini-3.8-flash"),
    ] {
        assert_eq!(p.canonical_name(model).as_deref(), Some(canonical), "{model}");
        assert!(p.can_price(model), "{model} must price");
    }
    for (variant, canonical) in [
        ("gpt-6-astra-ultra", "gpt-6-astra"),
        ("gpt-6-astra-ultra-fast", "gpt-6-astra-fast"),
        ("gpt-6-luna-ultra", "gpt-6-luna"),
        ("gpt-6-luna-ultra-fast", "gpt-6-luna-fast"),
    ] {
        assert_eq!(
            p.resolve(variant).unwrap().input_per_million,
            p.resolve(canonical).unwrap().input_per_million,
            "{variant}"
        );
    }
    assert!(p.canonical_name("grok-4.7-fast").is_none());
    assert!(!p.can_price("grok-4.7-fast"));
    assert_eq!(
        p.cursor_canonical_name("grok-4.7-fast").as_deref(),
        Some("grok-4.7-fast")
    );
    assert!(p.resolve_cursor("grok-4.7-fast").is_some());
    assert_eq!(
        p.cursor_canonical_name("grok-4.7-fast-slow").as_deref(),
        Some("grok-4.7-fast")
    );
    for model in [
        "grok-4.7[500k]-high",
        "grok-4.7-fast-slow",
        "Grok 4.7 500k Fast (Auto)",
    ] {
        assert!(p.resolve_cursor(model).is_some(), "{model}");
    }
    assert!(p.canonical_name("grok-bot-cua").is_none());
    assert!(!p.can_price("grok-bot-cua"));
}

#[test]
fn windows_adapter_matches_shared_engine_resolution_and_cost() {
    let shared = EngineModelPricing::from_bundled();
    let windows = ModelPricing::from_bundled();
    let models = [
        "claude-sonnet-4-20250514",
        "claude-opus-4-7-fast",
        "grok-4.5-fast-high",
        "gpt-5.6-sol-ultra-fast",
        "deepseek-v4.1-flash-1017",
        "muse-ember-1.0",
        "kimi-k3.1-pro",
        "grok-4.7-fast",
        "Grok 4.7 500k Fast (Auto)",
        "grok-bot-cua",
        "unlisted-catalog-fixture",
    ];
    let shapes = [
        log_tokens(1_000_000, 0, 0, 0, 0, false),
        log_tokens(150_000, 40_000, 10_000, 20_000, 1_000, false),
        log_tokens(100_000, 0, 0, 50_000, 20_000, true),
    ];
    let timestamps = [
        "2026-12-14T02:00:00Z".parse::<DateTime<Utc>>().unwrap(),
        "2026-12-14T05:00:00Z".parse::<DateTime<Utc>>().unwrap(),
    ];
    for model in models {
        assert_eq!(
            windows.canonical_name(model),
            shared.canonical_name(model),
            "{model} canonical name"
        );
        assert_eq!(windows.resolve(model), shared.resolve(model), "{model} rates");
        assert_eq!(
            windows.resolve_cursor(model),
            shared.resolve_cursor(model),
            "{model} cursor rates"
        );
        for tokens in &shapes {
            let shared_tokens = pricing_tokens(tokens);
            assert_eq!(
                windows.estimated_cost_dollars(model, tokens),
                shared.estimated_cost_dollars(model, &shared_tokens, None, true),
                "{model} flat cost"
            );
            for at in timestamps {
                assert_eq!(
                    windows.estimated_cost_dollars_at(model, tokens, at),
                    shared.estimated_cost_dollars(
                        model,
                        &shared_tokens,
                        Some(at.timestamp() as f64),
                        true
                    ),
                    "{model} timed cost at {at}"
                );
            }
        }
    }
}

#[test]
fn adapter_token_conversion_revision_and_peak_hour_cost_match_snapshot() {
    let tokens = log_tokens(-1, 2, 3, 4, 5, true);
    let converted = pricing_tokens(&tokens);
    assert_eq!(converted.input, -1);
    assert_eq!(converted.cache_write_5m, 2);
    assert_eq!(converted.cache_write_1h, 3);
    assert_eq!(converted.cache_read, 4);
    assert_eq!(converted.output, 5);
    assert!(converted.is_fast);

    let pricing = ModelPricing::from_bundled();
    let peak: DateTime<Utc> = "2026-12-14T02:00:00Z".parse().unwrap();
    let off_peak: DateTime<Utc> = "2026-12-14T05:00:00Z".parse().unwrap();
    let tokens = log_tokens(1_000_000, 0, 0, 0, 0, false);
    let peak_cost = pricing
        .estimated_cost_dollars_at("deepseek-v4.1-flash-1017", &tokens, peak)
        .unwrap();
    let off_peak_cost = pricing
        .estimated_cost_dollars_at("deepseek-v4.1-flash-1017", &tokens, off_peak)
        .unwrap();
    assert!(peak_cost > off_peak_cost);

    let first = snapshot_pricing(EngineModelPricing::new(
        PricingSupplement::default(),
        compact(r#"{"models":{"fixture/revision":{"i":1,"o":2,"cw":1,"cr":1}}}"#),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    ));
    let same = snapshot_pricing(EngineModelPricing::new(
        PricingSupplement::default(),
        compact(r#"{"models":{"fixture/revision":{"i":1,"o":2,"cw":1,"cr":1}}}"#),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    ));
    let changed = snapshot_pricing(EngineModelPricing::new(
        PricingSupplement::default(),
        compact(r#"{"models":{"fixture/revision":{"i":2,"o":2,"cw":1,"cr":1}}}"#),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    ));
    assert_eq!(first.revision(), first.revision());
    assert_eq!(first.revision(), same.revision());
    assert_ne!(first.revision(), changed.revision());
}

#[test]
fn windows_adapter_reads_shared_store_caches_and_merges_feeds() {
    let dir = tempfile::tempdir().unwrap();
    let cache = dir.path();
    let supplement = json!({
        "updated_at": "2030-01-01T00:00:00Z",
        "pricing": {
            "fixture/shared-feed": {
                "input_per_million": 2.0,
                "output_per_million": 4.0,
                "cache_read_per_million": 0.5
            }
        },
        "fast_multipliers": {"fixture/shared-feed": 2.0},
        "alias_rules": [
            {"pattern": "^fixture-windows-alias$", "canonical": "fixture/shared-feed"}
        ],
        "cursor_alias_rules": [
            {"pattern": "^Fixture Cursor Alias$", "canonical": "fixture/shared-feed"}
        ]
    });
    std::fs::write(cache.join("supplement.json"), serde_json::to_vec(&supplement).unwrap())
        .unwrap();

    let mut litellm = codecs::catalog_from_litellm(
        br#"{"fixture/cached-model":{"input_cost_per_token":0.000003,"output_cost_per_token":0.000006,"cache_read_input_token_cost":0.0000003,"input_cost_per_token_above_272k_tokens":0.000006}}"#,
    )
    .unwrap();
    litellm.retrieved_at = Some("2030-01-01T00:00:00Z".into());
    std::fs::write(cache.join("litellm.json"), codecs::compact_data(&litellm)).unwrap();

    let mut models_dev = codecs::catalog_from_models_dev(
        br#"{"provider-a":{"models":{"fixture/models-dev-only":{"cost":{"input":5,"output":10,"cache_read":1}}}}}"#,
    )
    .unwrap();
    models_dev.retrieved_at = Some("2030-01-01T00:00:00Z".into());
    std::fs::write(cache.join("models_dev.json"), codecs::compact_data(&models_dev)).unwrap();

    let open_router = PricingCatalog::from_entries(HashMap::from([(
        "fixture/openrouter-model".to_string(),
        EngineModelRates::new(7.0, 14.0, 7.0, 7.0),
    )]));
    std::fs::write(cache.join("openrouter.json"), codecs::compact_data(&open_router)).unwrap();

    let store = PricingStore::new(StoreConfig {
        cache_dir: Some(cache.to_path_buf()),
        source_urls: HashMap::new(),
        ..StoreConfig::default()
    });
    let pricing = ModelPricing {
        source: super::Source::Store(store),
    };

    assert_eq!(
        pricing.canonical_name("fixture-windows-alias").as_deref(),
        Some("fixture/shared-feed")
    );
    let shared = pricing.resolve("fixture/shared-feed").expect("supplement feed");
    assert_eq!(shared.input_per_million, 2.0);
    assert_eq!(shared.output_per_million, 4.0);
    assert_eq!(shared.cache_read_per_million, 0.5);
    assert_eq!(pricing.resolve("fixture/shared-feed-fast").unwrap().input_per_million, 4.0);
    assert_eq!(pricing.resolve_cursor("Fixture Cursor Alias").unwrap().input_per_million, 2.0);
    assert!(
        pricing
            .cursor_canonical_name("Grok 4.7 (Auto Balanced)")
            .is_some(),
        "bundled cursor rules must survive a cached supplement"
    );

    let cached = pricing.resolve("fixture/cached-model").expect("LiteLLM cache");
    assert_eq!(cached.input_per_million, 3.0);
    assert_eq!(cached.output_per_million, 6.0);
    assert_eq!(cached.cache_read_per_million, 0.3);
    assert_eq!(cached.prompt_rate_tiers[0].threshold_prompt_tokens, 272_000);
    assert_eq!(pricing.resolve("fixture/models-dev-only").unwrap().input_per_million, 5.0);
    assert_eq!(pricing.resolve("fixture/openrouter-model").unwrap().input_per_million, 7.0);
    assert!(pricing.can_price("claude-sonnet-4-20250514"));
    assert!(!pricing.can_price("fixture/unknown-model"));
    assert_eq!(
        pricing.estimated_cost_dollars(
            "fixture/shared-feed",
            &log_tokens(1_000_000, 0, 0, 0, 0, false)
        ),
        Some(2.0)
    );
}

#[test]
fn legacy_windows_caches_migrate_into_the_shared_store() {
    let dir = tempfile::tempdir().unwrap();
    let cache = dir.path();
    let retrieved_ms = "2030-01-01T00:00:00Z"
        .parse::<DateTime<Utc>>()
        .unwrap()
        .timestamp_millis();
    let envelope = |body: serde_json::Value| {
        json!({
            "retrieved_ms": retrieved_ms,
            "etag": "\"legacy\"",
            "body": body
        })
    };

    std::fs::write(
        cache.join("windows-litellm-v1.json"),
        serde_json::to_vec(&envelope(json!({
            "fixture/legacy-litellm": {
                "input_cost_per_token": 0.000002,
                "output_cost_per_token": 0.000004
            }
        })))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(
        cache.join("windows-models-dev-v1.json"),
        serde_json::to_vec(&envelope(json!({
            "provider-a": {"models": {
                "fixture/legacy-models-dev": {"cost": {"input": 5, "output": 10}}
            }}
        })))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(
        cache.join("windows-supplement-v1.json"),
        serde_json::to_vec(&envelope(json!({
            "updated_at": "2030-01-01T00:00:00Z",
            "pricing": {
                "fixture/legacy-supplement": {
                    "input_per_million": 3.0,
                    "output_per_million": 6.0
                }
            },
            "fast_multipliers": {},
            "alias_rules": []
        })))
        .unwrap(),
    )
    .unwrap();
    std::fs::write(
        cache.join("windows-openrouter-v1.json"),
        serde_json::to_vec(&json!({
            "fixture/legacy-openrouter": {
                "input_per_million": 9.0,
                "output_per_million": 18.0,
                "cache_write_per_million": 9.0,
                "cache_read_per_million": 9.0,
                "cache_write_1h_per_million": null,
                "prompt_rate_tiers": [],
                "utc_rate_overrides": [],
                "input_above_200k": null,
                "output_above_200k": null,
                "cache_write_above_200k": null,
                "cache_read_above_200k": null,
                "cache_read_is_explicit": false,
                "long_context_threshold_tokens": 200000,
                "fast_multiplier": 1.0
            }
        }))
        .unwrap(),
    )
    .unwrap();

    migrate_legacy_windows_caches(cache);
    for name in [
        "litellm.json",
        "models_dev.json",
        "supplement.json",
        "openrouter.json",
        "state.json",
    ] {
        assert!(cache.join(name).exists(), "{name} should be migrated");
    }
    let state: serde_json::Value =
        serde_json::from_slice(&std::fs::read(cache.join("state.json")).unwrap()).unwrap();
    let state = state.as_array().unwrap();
    assert!(state.iter().any(|value| value.as_str() == Some("litellm")));
    assert!(state.iter().any(|value| {
        value.get("etag").and_then(serde_json::Value::as_str) == Some("\"legacy\"")
    }));

    let store = PricingStore::new(StoreConfig {
        cache_dir: Some(cache.to_path_buf()),
        source_urls: HashMap::new(),
        ..StoreConfig::default()
    });
    let pricing = ModelPricing {
        source: super::Source::Store(store),
    };
    assert_eq!(pricing.resolve("fixture/legacy-litellm").unwrap().input_per_million, 2.0);
    assert_eq!(
        pricing.resolve("fixture/legacy-models-dev").unwrap().input_per_million,
        5.0
    );
    assert_eq!(
        pricing.resolve("fixture/legacy-supplement").unwrap().input_per_million,
        3.0
    );
    let open_router = pricing.resolve("fixture/legacy-openrouter").unwrap();
    assert_eq!(open_router.input_per_million, 9.0);
    assert_eq!(open_router.output_per_million, 18.0);
}

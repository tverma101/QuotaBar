//! Fixed-clock tier transitions run through the Windows parser and daily cost fold.

use super::*;
use serde_json::{Value, json};

const NOW: i64 = 1_784_115_000;

fn rollout(model: &str, updates: &[Value], start: i64) -> Vec<CodexEvent> {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("rollout-service-tier.jsonl");
    let mut lines = vec![json!({"type": "turn_context", "payload": {"model": model}}).to_string()];
    for (index, update) in updates.iter().enumerate() {
        let mut payload = update.as_object().unwrap().clone();
        payload.insert("type".into(), json!("thread_settings_applied"));
        lines.push(json!({"type": "event_msg", "payload": payload}).to_string());
        let at = DateTime::from_timestamp(start + index as i64, 0).unwrap();
        lines.push(
            json!({
                "timestamp": at.to_rfc3339(), "type": "event_msg",
                "payload": {"type": "token_count", "info": {"last_token_usage": {
                    "input_tokens": 1000, "cached_input_tokens": 200,
                    "output_tokens": 100, "reasoning_output_tokens": 20, "total_tokens": 1100
                }}}
            })
            .to_string(),
        );
    }
    fs::write(&path, lines.join("\n")).unwrap();
    parse_file(&path)
}

fn cost(event: &CodexEvent, pricing: &ModelPricing) -> Option<f64> {
    let rows = aggregate([event], event.timestamp, pricing);
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].total_tokens, 1100);
    rows[0].total_cost
}

#[test]
fn invalid_updates_clear_the_old_tier_keep_tokens_and_withhold_cost_until_recovered() {
    for invalid in [
        json!({"service_tier": null}),
        json!({"service_tier": ""}),
        json!({"service_tier": "  "}),
        json!({"service_tier": "future-tier"}),
        json!({"service_tier": 7}),
        json!({"service_tier": false}),
        json!({"service_tier": []}),
        json!({"thread_settings": null}),
        json!({"thread_settings": "bad settings"}),
        json!({"thread_settings": {"service_tier": null}, "service_tier": "default"}),
    ] {
        let events = rollout(
            "gpt-6.1-sol",
            &[
                json!({"service_tier": "fast"}),
                invalid.clone(),
                json!({}),
                json!({"service_tier": "default"}),
            ],
            NOW,
        );
        assert_eq!(events.len(), 4, "{invalid}");
        assert_eq!(events[0].service_tier.as_deref(), Some("fast"));
        assert!(events[0].service_tier_is_valid);
        for event in &events[1..3] {
            assert!(event.service_tier.is_none(), "{invalid}");
            assert!(!event.service_tier_is_valid, "{invalid}");
        }
        assert_eq!(events[3].service_tier.as_deref(), Some("default"));
        assert!(events[3].service_tier_is_valid);
        let pricing = ModelPricing::from_bundled();
        assert!(cost(&events[1], &pricing).is_none());
        assert!(cost(&events[2], &pricing).is_none());
        let standard = cost(&events[3], &pricing).unwrap();
        assert!((cost(&events[0], &pricing).unwrap() - 2.0 * standard).abs() < 1e-10);
        let rows = aggregate(&events, events[0].timestamp, &pricing);
        assert_eq!(rows[0].total_tokens, 4400);
        assert!(rows[0].models["gpt-6.1-sol"].cost_incomplete);
        assert!((rows[0].total_cost.unwrap() - 3.0 * standard).abs() < 1e-10);
    }
}

#[test]
fn absent_keys_preserve_the_tier_and_valid_updates_are_normalized() {
    let events = rollout(
        "gpt-6.1-sol",
        &[
            json!({}),
            json!({"service_tier": "  PrIoRiTy  "}),
            json!({}),
            json!({"thread_settings": {}}),
            json!({"thread_settings": {"service_tier": " BATCH "}, "service_tier": "fast"}),
            json!({"service_tier": "auto"}),
        ],
        NOW,
    );
    assert_eq!(events.len(), 6);
    assert!(events.iter().all(|event| event.service_tier_is_valid));
    assert_eq!(events[0].service_tier, None);
    for event in &events[1..4] {
        assert_eq!(event.service_tier.as_deref(), Some("priority"));
    }
    assert_eq!(events[4].service_tier.as_deref(), Some("batch"));
    let pricing = ModelPricing::from_bundled();
    let standard = cost(&events[0], &pricing).unwrap();
    for event in &events[1..4] {
        assert!((cost(event, &pricing).unwrap() - 2.0 * standard).abs() < 1e-10);
    }
    assert!((cost(&events[4], &pricing).unwrap() - 0.5 * standard).abs() < 1e-10);
    assert!((cost(&events[5], &pricing).unwrap() - standard).abs() < 1e-10);
}

#[test]
fn flex_and_batch_are_half_price_for_supported_models_and_keep_cache_and_reasoning() {
    let pricing = ModelPricing::from_bundled();
    for model in ["gpt-6.1-sol", "gpt-6.2-sol", "gpt-6-astra", "gpt-6.2-astra"] {
        let events = rollout(
            model,
            &[
                json!({"service_tier": "standard"}),
                json!({"service_tier": "flex"}),
                json!({"service_tier": "batch"}),
                json!({"service_tier": "fast"}),
            ],
            NOW,
        );
        assert_eq!(events.len(), 4);
        let standard = cost(&events[0], &pricing).unwrap();
        assert!(standard > 0.0, "{model}");
        for event in &events[1..3] {
            assert!(
                (cost(event, &pricing).unwrap() - 0.5 * standard).abs() < 1e-10,
                "{model}"
            );
        }
        assert!(
            (cost(&events[3], &pricing).unwrap() - 2.0 * standard).abs() < 1e-10,
            "{model}"
        );
    }
    // A known tier does not invent a published discount for an unsupported model.
    let events = rollout(
        "gpt-5.5",
        &[
            json!({"service_tier": "standard"}),
            json!({"service_tier": "flex"}),
        ],
        NOW,
    );
    assert_eq!(cost(&events[0], &pricing), cost(&events[1], &pricing));
}

#[test]
fn ultrafast_uses_the_recorded_timestamp_at_the_promotion_boundary() {
    let pricing = ModelPricing::from_bundled();
    let end = 1_803_888_000;
    for model in ["gpt-6.2-sol", "gpt-6.2-astra"] {
        let events = rollout(
            model,
            &[
                json!({"service_tier": "ultrafast"}),
                json!({"service_tier": "ultrafast"}),
                json!({"service_tier": "standard"}),
            ],
            end - 1,
        );
        let standard = cost(&events[2], &pricing).unwrap();
        assert!(
            (cost(&events[0], &pricing).unwrap() - 3.0 * standard).abs() < 1e-10,
            "{model}"
        );
        assert!(
            (cost(&events[1], &pricing).unwrap() - 6.0 * standard).abs() < 1e-10,
            "{model}"
        );
    }
}

//! Shared accounting/pricing fixture parity. The Windows adapter test reads the same JSON file.

use crate::accounting::history::{
    canonicalize_history_rows, merge_daily_observation, normalize_history_day_key,
    normalize_history_identity, retention_day_cutoff, validate_model_breakdown,
    HistoryDailyObservation, HistoryDailyRow, ModelBreakdownError,
};
use crate::pricing::{ModelPricing, TokenBreakdown};
use serde_json::Value;
use std::path::PathBuf;

fn fixture() -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../fixtures/accounting/history_parity.json");
    serde_json::from_slice(&std::fs::read(path).expect("read accounting fixture"))
        .expect("decode accounting fixture")
}

#[test]
fn canonical_history_rows_match_the_shared_fixture() {
    let fixture = fixture();
    let rows: Vec<HistoryDailyRow> = serde_json::from_value(fixture["rows"].clone()).unwrap();
    let expected: Vec<HistoryDailyRow> =
        serde_json::from_value(fixture["expected"].clone()).unwrap();
    assert_eq!(canonicalize_history_rows(&rows), expected);
}

#[test]
fn model_breakdown_validation_matches_the_shared_fixture() {
    let fixture = fixture();
    for case in fixture["modelCases"].as_array().unwrap() {
        let result = validate_model_breakdown(&case["raw"], case["total"].as_i64());
        match case["error"].as_str() {
            Some("invalidTokenCount") => {
                assert_eq!(result, Err(ModelBreakdownError::InvalidTokenCount))
            }
            Some("inconsistentTotal") => {
                assert_eq!(result, Err(ModelBreakdownError::InconsistentTotal))
            }
            Some(other) => panic!("unknown fixture error {other}"),
            None => {
                let models = result.expect("valid breakdown");
                let actual = serde_json::to_value(&models).unwrap();
                assert_eq!(actual, case["expected"], "{}", case["name"]);
            }
        }
    }
}

#[test]
fn day_key_retention_and_identity_rules_match_the_shared_fixture() {
    let fixture = fixture();
    for case in fixture["dayCases"].as_array().unwrap() {
        assert_eq!(
            normalize_history_day_key(case["raw"].as_str().unwrap()),
            case["expected"].as_str().map(str::to_string),
            "{case}"
        );
    }
    for case in fixture["retentionCases"].as_array().unwrap() {
        let today: chrono::NaiveDate = case["today"].as_str().unwrap().parse().unwrap();
        assert_eq!(
            retention_day_cutoff(case["days"].as_u64().unwrap() as u32, today),
            case["expected"].as_str().map(str::to_string),
            "{case}"
        );
    }
    for case in fixture["identityCases"].as_array().unwrap() {
        assert_eq!(
            normalize_history_identity(
                case["family"].as_str().unwrap(),
                case["key"].as_str().unwrap()
            ),
            case["expected"].as_str().map(str::to_string),
            "{case}"
        );
    }
}

#[test]
fn daily_merge_rules_match_the_shared_fixture() {
    let fixture = fixture();
    for case in fixture["mergeCases"].as_array().unwrap() {
        let existing: Option<HistoryDailyObservation> = if case["existing"].is_null() {
            None
        } else {
            Some(serde_json::from_value(case["existing"].clone()).unwrap())
        };
        let incoming: HistoryDailyObservation =
            serde_json::from_value(case["incoming"].clone()).unwrap();
        let expected: HistoryDailyObservation =
            serde_json::from_value(case["expected"].clone()).unwrap();
        let merged = merge_daily_observation(existing.as_ref(), &incoming);
        assert_eq!(
            merged.changed,
            case["changed"].as_bool().unwrap(),
            "{}",
            case["name"]
        );
        assert_eq!(merged.row, expected, "{}", case["name"]);
    }
}

#[test]
fn bundled_pricing_matches_the_shared_fixture() {
    let fixture = fixture();
    let pricing = ModelPricing::from_bundled();
    for case in fixture["pricingCases"].as_array().unwrap() {
        let tokens = &case["tokens"];
        let tokens = TokenBreakdown {
            input: tokens["input"].as_i64().unwrap(),
            output: tokens["output"].as_i64().unwrap(),
            cache_read: tokens["cacheRead"].as_i64().unwrap(),
            cache_write_5m: tokens["cacheWrite"].as_i64().unwrap(),
            cache_write_1h: 0,
            is_fast: tokens["isFast"].as_bool().unwrap(),
        };
        let actual = pricing.estimated_cost_dollars(
            case["model"].as_str().unwrap(),
            &tokens,
            None,
            case["applyLongContext"].as_bool().unwrap(),
        );
        match case["expectedCostUsd"].as_f64() {
            Some(expected) => {
                let actual = actual.expect("priced");
                assert!(
                    (actual - expected).abs() < 1e-9,
                    "{}: expected {expected}, got {actual}",
                    case["model"]
                );
            }
            None => assert_eq!(actual, None, "{case}"),
        }
    }
}

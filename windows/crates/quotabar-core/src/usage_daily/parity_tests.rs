//! Runs the shared accounting/pricing fixture through the Windows adapter and SQLite read path.

use super::*;
use quotabar_engine::accounting::{HistoryDailyRow, canonicalize_history_rows};
use quotabar_engine::pricing::{ModelPricing, TokenBreakdown};
use serde_json::Value;
use std::path::PathBuf;

fn fixture() -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/accounting/history_parity.json");
    serde_json::from_slice(&std::fs::read(path).expect("read accounting fixture"))
        .expect("decode accounting fixture")
}

fn to_engine_row(row: &UsageDailyRow) -> HistoryDailyRow {
    HistoryDailyRow {
        instance_id: row.instance_id.clone(),
        day_key: row.day_key.clone(),
        display_name: row.display_name.clone(),
        total_tokens: row.total_tokens,
        input_tokens: row.input_tokens,
        output_tokens: row.output_tokens,
        cost_usd: row.cost_usd,
        source: row.source.clone(),
        ingested_at_ms: row.ingested_at_ms,
        cost_incomplete: row.cost_incomplete,
    }
}

#[test]
fn windows_sqlite_projection_matches_engine_and_shared_fixture() {
    let fixture = fixture();
    let input: Vec<HistoryDailyRow> = serde_json::from_value(fixture["rows"].clone()).unwrap();
    let expected: Vec<HistoryDailyRow> =
        serde_json::from_value(fixture["expected"].clone()).unwrap();
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("settings.json"),
        r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":0}"#,
    )
    .unwrap();
    let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
    init_schema(&conn).unwrap();
    for row in &input {
        conn.execute(
            "INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, input_tokens,
                output_tokens, cost_usd, source, ingested_at_ms, cost_incomplete) VALUES
                (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                row.instance_id,
                row.day_key,
                row.display_name,
                row.total_tokens,
                row.input_tokens,
                row.output_tokens,
                row.cost_usd,
                row.source,
                row.ingested_at_ms,
                row.cost_incomplete,
            ],
        )
        .unwrap();
    }
    let actual: Vec<HistoryDailyRow> = list_all(dir.path())
        .unwrap()
        .iter()
        .map(to_engine_row)
        .collect();
    assert_eq!(actual, expected);
    assert_eq!(canonicalize_history_rows(&input), expected);
}

#[test]
fn windows_model_validation_matches_the_shared_fixture() {
    let fixture = fixture();
    for case in fixture["modelCases"].as_array().unwrap() {
        let result = models::validated(&case["raw"], case["total"].as_i64());
        match case["error"].as_str() {
            Some(_) => assert!(result.is_empty(), "{}", case["name"]),
            None => assert_eq!(
                serde_json::to_value(&result).unwrap(),
                case["expected"],
                "{}",
                case["name"]
            ),
        }
    }
}

#[test]
fn windows_day_validation_matches_the_shared_fixture() {
    let fixture = fixture();
    for case in fixture["dayCases"].as_array().unwrap() {
        assert_eq!(
            normalize_day_key(case["raw"].as_str().unwrap()),
            case["expected"].as_str().map(str::to_string),
            "{case}"
        );
    }
}

#[test]
fn windows_daily_merge_matches_the_shared_fixture() {
    use quotabar_engine::accounting::{HistoryDailyObservation, merge_daily_observation};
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
fn windows_prices_through_the_shared_engine_fixture() {
    let fixture = fixture();
    let pricing = ModelPricing::from_bundled();
    for case in fixture["pricingCases"].as_array().unwrap() {
        let raw = &case["tokens"];
        let tokens = TokenBreakdown {
            input: raw["input"].as_i64().unwrap(),
            output: raw["output"].as_i64().unwrap(),
            cache_read: raw["cacheRead"].as_i64().unwrap(),
            cache_write_5m: raw["cacheWrite"].as_i64().unwrap(),
            cache_write_1h: 0,
            is_fast: raw["isFast"].as_bool().unwrap(),
        };
        let actual = pricing.estimated_cost_dollars(
            case["model"].as_str().unwrap(),
            &tokens,
            None,
            case["applyLongContext"].as_bool().unwrap(),
        );
        match case["expectedCostUsd"].as_f64() {
            Some(expected) => assert!((actual.unwrap() - expected).abs() < 1e-9, "{case}"),
            None => assert_eq!(actual, None, "{case}"),
        }
    }
}

use super::*;
use crate::model_pricing::ModelPricing;
use rusqlite::Connection;
use std::fs;
use std::path::Path;

const ENTITLEMENT_KEY: &str = "zcode:usage-entitlement:subscription-v2:account:";

fn pricing() -> std::sync::Arc<EngineModelPricing> {
    ModelPricing::from_bundled().engine_snapshot()
}

fn scan_paths(sqlite_path: &Path, leveldb_dir: &Path) -> Value {
    let cache_dir = sqlite_path
        .parent()
        .expect("sqlite parent")
        .join("engine-cache");
    let scanner = ZCodeUsageScanner::new(sqlite_path.to_path_buf(), leveldb_dir.to_path_buf())
        .with_cache_dir(cache_dir);
    scan_result(&scanner, &pricing())
}

fn write_leveldb(dir: &Path, name: &str, cached_at: i64, level: &str) {
    fs::write(
        dir.join(name),
        format!(
            "binary\0{ENTITLEMENT_KEY}example\0{{\"cachedAt\":{cached_at},\"snapshot\":{{\"quota\":{{\"level\":\"{level}\",\"limits\":[{{\"planId\":\"p\",\"period\":\"one_time\",\"unit\":100,\"usage\":5,\"remaining\":95}}]}},\"subscription\":{{\"details\":[{{\"productId\":\"p\",\"productName\":\"Weekend Build\",\"billingCycle\":\"one_time\",\"entitlements\":[{{\"effectiveTime\":\"2026-11-09T15:00:00.000Z\"}}],\"ignored\":true}}]}},\"ignored\":true}}}}tail"
        ),
    )
    .unwrap();
}

#[test]
fn renders_plugin_shape_with_priced_history_and_public_entitlement() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    let db = Connection::open(&db_path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, provider_id, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 12, 4, 'account:zai:coding-plan', 'glm-5'),
             (1770206400000, 'invalid', 5, NULL, 'glm-5');",
    )
    .unwrap();
    drop(db);
    let leveldb = dir.path().join("leveldb");
    fs::create_dir_all(&leveldb).unwrap();
    write_leveldb(&leveldb, "001.log", 11, "pro");

    let value = scan_paths(&db_path, &leveldb);

    assert_eq!(value["damagedRows"], 1);
    assert_eq!(value["plan"], "Coding Plan");
    assert_eq!(value["daily"].as_array().unwrap().len(), 1);
    assert_eq!(value["daily"][0]["totalTokens"], 16);
    assert!(value["daily"][0]["totalCost"].is_number());
    assert_eq!(value["entitlement"]["quota"]["level"], "pro");
    assert_eq!(value["entitlement"]["quota"]["limits"][0]["planId"], "p");
    assert!(
        value["entitlement"]["subscription"]["details"][0]
            .get("ignored")
            .is_none()
    );
    assert_eq!(
        value["entitlement"]["subscription"]["details"][0]["entitlements"][0]["effectiveTime"],
        "2026-11-09T15:00:00.000Z"
    );
}

#[test]
fn keeps_oldest_first_days_and_nulls_incomplete_cost() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    let db = Connection::open(&db_path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, model_id);
         INSERT INTO model_usage VALUES
             (1770206400000, 5, 1, 'glm-5'),
             (1770292800000, 7, 2, 'unlisted-model-xyz');",
    )
    .unwrap();
    drop(db);

    let value = scan_paths(&db_path, &dir.path().join("missing-leveldb"));

    let daily = value["daily"].as_array().unwrap();
    assert_eq!(daily.len(), 2);
    let first_day = daily[0]["date"].as_str().unwrap();
    let second_day = daily[1]["date"].as_str().unwrap();
    assert!(first_day < second_day);
    assert!(daily[0]["totalCost"].is_number());
    assert_eq!(daily[1]["totalTokens"], 9);
    assert!(daily[1]["totalCost"].is_null());
}

#[test]
fn returns_empty_scan_for_absent_sources_and_unreadable_sqlite() {
    let dir = tempfile::tempdir().unwrap();
    let missing = dir.path().join("missing.sqlite");
    let empty = scan_paths(&missing, &dir.path().join("missing-leveldb"));
    assert_eq!(
        empty,
        json!({ "daily": [], "plan": null, "damagedRows": 0, "entitlement": null })
    );

    let broken = dir.path().join("broken.sqlite");
    fs::write(&broken, b"not a database").unwrap();
    let broken_result = scan_paths(&broken, &dir.path().join("missing-leveldb"));
    assert!(broken_result["daily"].as_array().unwrap().is_empty());
    assert!(broken_result["entitlement"].is_null());
}

#[test]
fn reads_legacy_history_and_entitlement_without_provider_column() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("db.sqlite");
    let db = Connection::open(&db_path).unwrap();
    db.execute_batch(
        "CREATE TABLE model_usage(started_at, input_tokens, output_tokens, model_id);
         INSERT INTO model_usage VALUES (1770206400000, 3, 1, NULL);",
    )
    .unwrap();
    drop(db);
    let leveldb = dir.path().join("leveldb");
    fs::create_dir_all(&leveldb).unwrap();
    write_leveldb(&leveldb, "001.log", 11, "start");

    let value = scan_paths(&db_path, &leveldb);

    assert_eq!(value["daily"][0]["totalTokens"], 4);
    assert!(value["daily"][0]["totalCost"].is_null());
    assert_eq!(value["plan"], "Start Plan");
    assert_eq!(value["entitlement"]["quota"]["level"], "start");
}

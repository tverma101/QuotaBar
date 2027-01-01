use super::*;
use serde_json::{Value, json};

fn history() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("settings.json"),
        r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":0}"#,
    )
    .unwrap();
    dir
}

fn ingest(dir: &Path, tokens: i64, flags: Value) -> bool {
    let mut day = json!({"date":"2026-07-15","totalTokens":tokens,"costUsd":0.5});
    day.as_object_mut()
        .unwrap()
        .extend(flags.as_object().unwrap().clone());
    ingest_json(
        dir,
        "hermes",
        &json!({"source":"local_logs","daily":[day]}).to_string(),
    )
    .unwrap()
}

fn row(dir: &Path) -> Value {
    serde_json::to_value(list_all(dir).unwrap().pop().unwrap()).unwrap()
}

#[test]
fn model_free_flags_survive_omitted_metadata_and_smaller_rescans() {
    let dir = history();
    let flags = json!({"costIncomplete":true,"isPartial":true,"tokenCountSaturated":true});
    assert!(ingest(dir.path(), 100, flags.clone()));
    let first = row(dir.path());
    assert_eq!(first["costIncomplete"], true);
    assert_eq!(first["isPartial"], true);
    assert_eq!(first["tokenCountSaturated"], true);
    assert!(!ingest(dir.path(), 100, flags));
    assert!(!ingest(dir.path(), 100, json!({})));
    assert!(!ingest(
        dir.path(),
        90,
        json!({
            "costIncomplete":false,"isPartial":false,"tokenCountSaturated":false
        })
    ));
    assert_eq!(row(dir.path()), first);
    let export = list_all_export(dir.path()).unwrap();
    let raw = serde_json::to_value(&export.original[0]).unwrap();
    assert_eq!(raw["totalTokens"], "100");
    for key in ["costIncomplete", "isPartial", "tokenCountSaturated"] {
        assert_eq!(raw[key], true);
    }
}

#[test]
fn equal_measurements_can_explicitly_correct_each_flag() {
    let dir = history();
    ingest(
        dir.path(),
        100,
        json!({
            "costIncomplete":true,"isPartial":true,"tokenCountSaturated":true
        }),
    );
    assert!(ingest(
        dir.path(),
        100,
        json!({
            "costIncomplete":false,"isPartial":false,"tokenCountSaturated":false
        })
    ));
    let corrected = row(dir.path());
    assert!(corrected.get("costIncomplete").is_none());
    assert_eq!(corrected["isPartial"], false);
    assert_eq!(corrected["tokenCountSaturated"], false);
    assert!(!ingest(dir.path(), 100, json!({})));
    assert_eq!(row(dir.path()), corrected);
}

#[test]
fn legacy_rows_migrate_with_unknown_optional_flags() {
    let dir = history();
    let db = Connection::open(usage_history_db_path(dir.path())).unwrap();
    db.execute_batch(
        "CREATE TABLE usage_daily (
        instance_id TEXT NOT NULL, day_key TEXT NOT NULL, display_name TEXT NOT NULL,
        total_tokens INTEGER, input_tokens INTEGER, output_tokens INTEGER,
        cost_usd REAL, ingested_at_ms INTEGER NOT NULL, PRIMARY KEY(instance_id,day_key));
        INSERT INTO usage_daily VALUES ('hermes','2026-07-15','Hermes',100,NULL,NULL,0.5,1);",
    )
    .unwrap();
    let legacy = row(dir.path());
    assert!(legacy.get("isPartial").is_none());
    assert!(legacy.get("tokenCountSaturated").is_none());
    assert_eq!(legacy["totalTokens"], 100);
    assert!(ingest(dir.path(), 100, json!({"costIncomplete":true})));
    assert_eq!(row(dir.path())["costIncomplete"], true);
}

#[test]
fn unknown_coverage_cannot_clear_qualifications_or_relabel_a_saved_cost() {
    let dir = history();
    ingest(dir.path(), 100, json!({"costIncomplete":true}));
    assert!(ingest(dir.path(), 200, json!({})));
    assert_eq!(row(dir.path())["costIncomplete"], true);
    let no_cost = json!({"daily":[{
        "date":"2026-07-15","totalTokens":200,"costIncomplete":false
    }]});
    assert!(!ingest_json(dir.path(), "hermes", &no_cost.to_string()).unwrap());
    assert_eq!(row(dir.path())["costIncomplete"], true);
    assert!(ingest(dir.path(), 200, json!({"costIncomplete":false})));
    assert!(row(dir.path()).get("costIncomplete").is_none());
}

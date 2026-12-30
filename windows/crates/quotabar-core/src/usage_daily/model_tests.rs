use super::*;
use crate::usage_history::prune_by_retention;
use serde_json::json;

fn history() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("settings.json"),
        r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":0}"#,
    )
    .unwrap();
    dir
}

const SCAN: &str = r#"{"displayName":"Codex","daily":[{"date":"2026-05-01","totalTokens":4000000000,
    "totalCost":3.25,"models":{
        "vendor/fast":{"totalTokens":3000000000,"totalCost":3.25,"session":"discard-me"},
        "unlisted":{"totalTokens":1000000000}
    }}]}"#;

#[test]
fn legacy_totals_migrate_without_requiring_a_new_scan_and_only_desktop_reads_models() {
    let dir = history();
    let db = Connection::open(usage_history_db_path(dir.path())).unwrap();
    db.execute_batch(
        "CREATE TABLE usage_daily (
        instance_id TEXT NOT NULL, day_key TEXT NOT NULL, display_name TEXT NOT NULL,
        total_tokens INTEGER, input_tokens INTEGER, output_tokens INTEGER,
        cost_usd REAL, ingested_at_ms INTEGER NOT NULL, PRIMARY KEY(instance_id, day_key));
        INSERT INTO usage_daily VALUES ('codex','2026-05-01','Codex',4000000000,NULL,NULL,3.25,1);",
    )
    .unwrap();
    let old = list_all(dir.path()).unwrap().pop().unwrap();
    assert_eq!(old.source, "ccusage");
    assert_eq!(old.total_tokens, Some(4_000_000_000));
    assert!(old.models.is_empty());

    assert!(ingest_json(dir.path(), "codex", SCAN).unwrap());
    assert!(!ingest_json(dir.path(), "codex", SCAN).unwrap());
    let current = list_all(dir.path()).unwrap().pop().unwrap();
    assert_eq!(current.models.len(), 2);
    let model = current
        .models
        .iter()
        .find(|m| m.name == "vendor/fast")
        .unwrap();
    assert_eq!(model.total_tokens, 3_000_000_000);
    assert_eq!(model.cost_usd, Some(3.25));
    assert!(current.cost_incomplete);
    let stored: String = db
        .query_row("SELECT models_json FROM usage_daily", [], |row| row.get(0))
        .unwrap();
    assert!(!stored.contains("discard-me"));
    for filter in [None, Some("codex")] {
        let external = json!(list_recent(dir.path(), 10, filter).unwrap());
        assert_eq!(external[0]["totalTokens"], 4_000_000_000_i64);
        assert!(external[0].get("models").is_none());
        assert!(external[0].get("costIncomplete").is_none());
    }
    assert!(list_recent_days(dir.path(), 1).unwrap()[0]
        .models
        .is_empty());
}

#[test]
fn rotated_scans_and_missing_metadata_keep_the_best_breakdown_until_a_correction() {
    let dir = history();
    let write = |raw| ingest_json(dir.path(), "codex", raw).unwrap();
    let read = || list_all(dir.path()).unwrap().pop().unwrap();
    write(SCAN);
    assert!(!write(
        r#"{"daily":[{"date":"20260501","totalTokens":1,"costUsd":1,
        "models":{"wrong":{"totalTokens":1,"totalCost":1}}}]}"#
    ));
    assert_eq!(read().models.len(), 2);
    write(r#"{"daily":[{"date":"2026/05/01","totalTokens":4000000000,"costUSD":3.25}]}"#);
    assert!(read().cost_incomplete);
    assert_eq!(read().models.len(), 2);
    write(
        r#"{"daily":[{"date":"2026-05-01","totalTokens":4000000000,"costUsd":2,
        "models":{"corrected":{"totalTokens":4000000000,"costUsd":2}}}]}"#,
    );
    assert_eq!(read().models[0].name, "corrected");
    assert!(!read().cost_incomplete);
    assert_eq!(read().cost_usd, Some(2.0));
    write(r#"{"daily":[{"date":"2026-05-01","totalTokens":4100000000}]}"#);
    assert!(read().models.is_empty());
    assert!(read().cost_incomplete);
    assert_eq!(read().cost_usd, Some(2.0));
}

#[test]
fn invalid_breakdown_does_not_hide_a_measured_day_or_allow_double_counting() {
    let dir = history();
    for detail in [
        json!({"a":{"totalTokens":-1}}),
        json!({"a":{"totalTokens":50},"b":{"totalTokens":51}}),
        json!({("x".repeat(513)):{"totalTokens":100}}),
        json!({"\n":{"totalTokens":100}}),
    ] {
        let payload = json!({"daily":[
            {"date":"2026-05-01","totalTokens":100,"models":detail},
            {"date":"2026-02-31","totalTokens":99},
            {"date":"2026-05-0🙃","totalTokens":99}
        ]});
        ingest_json(dir.path(), "codex", &payload.to_string()).unwrap();
        let days = list_all(dir.path()).unwrap();
        assert_eq!(days.len(), 1);
        assert_eq!(days[0].total_tokens, Some(100));
        assert!(days[0].models.is_empty());
    }
}

#[test]
fn one_failed_day_rolls_back_all_dates_and_details_in_the_scan() {
    let dir = history();
    ingest_json(dir.path(), "codex", SCAN).unwrap();
    let db = Connection::open(usage_history_db_path(dir.path())).unwrap();
    db.execute_batch(
        "CREATE TRIGGER fail_insert BEFORE INSERT ON usage_daily
        WHEN NEW.day_key='2026-05-02' BEGIN SELECT RAISE(ABORT, 'test failure'); END;",
    )
    .unwrap();
    assert!(ingest_json(
        dir.path(),
        "codex",
        r#"{"daily":[
        {"date":"2026-05-01","totalTokens":5000000000},{"date":"2026-05-02","totalTokens":2}]}"#
    )
    .is_err());
    let days = list_all(dir.path()).unwrap();
    assert_eq!(days.len(), 1);
    assert_eq!(days[0].total_tokens, Some(4_000_000_000));
    assert_eq!(days[0].models.len(), 2);
}

#[test]
fn account_rows_are_isolated_and_retention_cannot_be_undone_by_a_rescan() {
    let dir = history();
    let old = SCAN.replace("2026-05-01", "2000-01-01");
    for id in ["codex", "codex:work"] {
        assert!(ingest_json(dir.path(), id, &old).unwrap());
    }
    assert_eq!(list_all(dir.path()).unwrap().len(), 2);
    std::fs::write(
        dir.path().join("settings.json"),
        r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":1}"#,
    )
    .unwrap();
    prune_by_retention(dir.path()).unwrap();
    assert!(!ingest_json(dir.path(), "codex", &old).unwrap());
    assert!(list_all(dir.path()).unwrap().is_empty());
    let today = chrono::Local::now().date_naive().to_string();
    assert!(ingest_json(dir.path(), "codex", &old.replace("2000-01-01", &today)).unwrap());
    clear_all(dir.path()).unwrap();
    assert!(list_all(dir.path()).unwrap().is_empty());
}

#[test]
fn freebuff_history_resolves_saved_catalog_display_names_without_rewriting_recorded_ids() {
    let dir = history();
    let legacy = "deepseek/deepseek-v4-flash";
    std::fs::write(
        dir.path().join("freebuff-model-identities.json"),
        json!({
            "entries": [{
                "key": "m-096e75164d",
                "displayName": "DeepSeek V4.1 Flash Fast",
                "legacyDigests": [crate::freebuff_model_catalog::legacy_digest(legacy)]
            }]
        })
        .to_string(),
    )
    .unwrap();
    let payload = json!({
        "displayName": "Freebuff",
        "daily": [{
            "date": "2026-05-01",
            "totalTokens": 500,
            "models": { (legacy): { "totalTokens": 500 } }
        }]
    })
    .to_string();
    ingest_json(dir.path(), "freebuff", &payload).unwrap();
    ingest_json(dir.path(), "codex", &payload).unwrap();
    let rows = list_all(dir.path()).unwrap();
    let freebuff = rows.iter().find(|r| r.instance_id == "freebuff").unwrap();
    assert_eq!(freebuff.models[0].name, legacy);
    assert_eq!(
        freebuff.models[0].display_name.as_deref(),
        Some("DeepSeek V4.1 Flash")
    );
    let codex = rows.iter().find(|r| r.instance_id == "codex").unwrap();
    assert_eq!(codex.models[0].display_name, None);
}

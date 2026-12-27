use super::*;
use crate::plugin_engine::runtime::{MetricLine, ProgressFormat};

fn write_settings(dir: &Path, persist: bool) {
    let json = format!(r#"{{"persistUsageHistory":{persist}}}"#);
    std::fs::write(dir.join("settings.json"), json).unwrap();
}

fn sample_output(id: &str) -> PluginOutput {
    PluginOutput {
        provider_id: id.into(),
        display_name: "Test".into(),
        plan: Some("pro".into()),
        warning: None,
        icon_url: String::new(),
        lines: vec![MetricLine::Progress {
            label: "Usage".into(),
            used: 40.0,
            limit: 100.0,
            format: ProgressFormat::Percent,
            resets_at: None,
            period_duration_ms: None,
            color: None,
            session_start_signal: None,
        }],
    }
}

#[test]
fn append_list_clear_roundtrip() {
    let dir = tempfile::tempdir().expect("tempdir");
    write_settings(dir.path(), true);
    let out = sample_output("cursor");
    append_probe_snapshot(dir.path(), &out).unwrap();
    let rows = list_recent(dir.path(), 10).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].instance_id, "cursor");

    clear_all(dir.path()).unwrap();
    let rows2 = list_recent(dir.path(), 10).unwrap();
    assert!(rows2.is_empty());
}

#[test]
fn full_export_is_not_limited_to_the_recent_preview() {
    let dir = tempfile::tempdir().expect("tempdir");
    let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
    init_schema(&conn).unwrap();
    conn.execute(
        "WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM seq WHERE x < 501)
         INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
         SELECT 'test', x, 'Test', 50 FROM seq",
        [],
    )
    .unwrap();
    assert_eq!(list_recent(dir.path(), 500).unwrap().len(), 500);
    let retained = list_all(dir.path()).unwrap();
    assert_eq!(retained.len(), 501);
    assert_eq!(retained.last().unwrap().captured_at_ms, 1);
}

#[test]
fn insights_include_quiet_providers_and_use_latest_same_timestamp_row() {
    let dir = tempfile::tempdir().unwrap();
    write_settings(dir.path(), true);
    let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
    init_schema(&conn).unwrap();
    conn.execute_batch(
        "INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
         VALUES ('quiet', 1, 'Quiet', 25), ('quiet', 1, 'Quiet', 98);
         WITH RECURSIVE seq(x) AS (SELECT 2 UNION ALL SELECT x+1 FROM seq WHERE x < 502)
         INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
         SELECT 'frequent', x, 'Frequent', 30 FROM seq",
    )
    .unwrap();

    let summary = insights_summary(dir.path(), 1).unwrap();
    assert_eq!(summary.tightest[0].instance_id, "quiet");
    assert_eq!(summary.tightest[0].remaining_percent, 2.0);
}

#[test]
fn clear_usage_history_removes_snapshots_and_daily_rows() {
    let dir = tempfile::tempdir().expect("tempdir");
    let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
    init_schema(&conn).unwrap();
    conn.execute(
        "INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
         VALUES ('test', 1, 'Test', 50)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO usage_daily (instance_id, day_key, display_name, ingested_at_ms)
         VALUES ('test', '2026-01-01', 'Test', 1)",
        [],
    )
    .unwrap();
    clear_all(dir.path()).unwrap();
    assert!(list_all(dir.path()).unwrap().is_empty());
    assert!(crate::usage_daily::list_all(dir.path()).unwrap().is_empty());
}

#[test]
fn debounce_skips_second_write_immediately() {
    let dir = tempfile::tempdir().expect("tempdir");
    write_settings(dir.path(), true);
    let out = sample_output("debounce_test_instance");
    append_probe_snapshot(dir.path(), &out).unwrap();
    append_probe_snapshot(dir.path(), &out).unwrap();
    let rows = list_recent(dir.path(), 10).unwrap();
    assert_eq!(
        rows.len(),
        1,
        "second append within debounce window should skip"
    );
}

#[test]
fn snapshot_debounce_is_scoped_to_its_storage_directory() {
    let first = tempfile::tempdir().unwrap();
    let second = tempfile::tempdir().unwrap();
    let output = sample_output("same-provider-different-profile");
    for dir in [&first, &second] {
        write_settings(dir.path(), true);
        append_probe_snapshot(dir.path(), &output).unwrap();
        assert_eq!(list_all(dir.path()).unwrap().len(), 1);
    }
}

#[test]
fn failed_snapshot_write_can_be_retried_immediately() {
    let dir = tempfile::tempdir().unwrap();
    write_settings(dir.path(), true);
    let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
    init_schema(&conn).unwrap();
    conn.execute_batch(
        "CREATE TRIGGER reject_snapshot BEFORE INSERT ON usage_history
         BEGIN SELECT RAISE(ABORT, 'fixture refuses snapshot'); END;",
    )
    .unwrap();

    let output = sample_output("snapshot-retry");
    assert!(append_probe_snapshot(dir.path(), &output).is_err());
    conn.execute_batch("DROP TRIGGER reject_snapshot").unwrap();
    append_probe_snapshot(dir.path(), &output).unwrap();
    assert_eq!(list_all(dir.path()).unwrap().len(), 1);
}

fn write_settings_with_retention(dir: &Path, persist: bool, retention_days: u32) {
    let json = format!(
        r#"{{"persistUsageHistory":{persist},"usageHistoryRetentionDays":{retention_days}}}"#
    );
    std::fs::write(dir.join("settings.json"), json).unwrap();
}

#[test]
fn prune_by_retention_drops_old_rows() {
    let dir = tempfile::tempdir().expect("tempdir");
    write_settings_with_retention(dir.path(), true, 7);
    let path = usage_history_db_path(dir.path());
    let conn = Connection::open(&path).unwrap();
    init_schema(&conn).unwrap();
    let old_ms = chrono::Utc::now().timestamp_millis() - 10 * 86_400_000;
    conn.execute(
        "INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
         VALUES ('cursor', ?1, 'Cursor', 50.0)",
        [old_ms],
    )
    .unwrap();
    prune_by_retention(dir.path()).unwrap();
    let n: i64 = conn
        .query_row("SELECT COUNT(*) FROM usage_history", [], |r| r.get(0))
        .unwrap();
    assert_eq!(n, 0);
}

#[test]
fn retention_rolls_back_both_tables_if_daily_pruning_fails() {
    let dir = tempfile::tempdir().unwrap();
    write_settings_with_retention(dir.path(), true, 7);
    let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
    init_schema(&conn).unwrap();
    conn.execute_batch(
        "INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
         VALUES ('test', 1, 'Test', 50);
         INSERT INTO usage_daily (instance_id, day_key, display_name, ingested_at_ms)
         VALUES ('test', '2000-01-01', 'Test', 1);
         CREATE TRIGGER reject_daily_delete BEFORE DELETE ON usage_daily
         BEGIN SELECT RAISE(ABORT, 'fixture refuses daily prune'); END;",
    )
    .unwrap();

    assert!(prune_by_retention(dir.path()).is_err());
    assert_eq!(list_all(dir.path()).unwrap().len(), 1);
    assert_eq!(crate::usage_daily::list_all(dir.path()).unwrap().len(), 1);
}

#[test]
fn migrates_legacy_daily_rows_once_and_keeps_their_source_default() {
    let dir = tempfile::tempdir().unwrap();
    let path = usage_history_db_path(dir.path());
    let conn = Connection::open(&path).unwrap();
    conn.execute_batch(
        "CREATE TABLE usage_daily (
             instance_id TEXT NOT NULL, day_key TEXT NOT NULL, display_name TEXT NOT NULL,
             total_tokens INTEGER, input_tokens INTEGER, output_tokens INTEGER, cost_usd REAL,
             ingested_at_ms INTEGER NOT NULL, PRIMARY KEY (instance_id, day_key)
         );
         CREATE INDEX idx_usage_daily_instance_day ON usage_daily(instance_id, day_key DESC);
         INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, ingested_at_ms)
         VALUES ('codex', '2026-05-01', 'Codex', 25, 1);",
    )
    .unwrap();
    init_schema(&conn).unwrap();

    let rows = crate::usage_daily::list_all(dir.path()).unwrap();
    assert_eq!(rows[0].total_tokens, Some(25));
    assert_eq!(rows[0].source, "ccusage");
    let read_only =
        Connection::open_with_flags(&path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let version: i64 = read_only
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .unwrap();
    assert_eq!(version, SCHEMA_VERSION);
    init_schema(&read_only).unwrap();
    let index_names: Vec<String> = read_only
        .prepare("SELECT name FROM pragma_index_list('usage_daily') ORDER BY name")
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    assert_eq!(
        index_names,
        [
            "idx_usage_daily_day_instance",
            "sqlite_autoindex_usage_daily_1"
        ]
    );
}

#[test]
fn cap_keeps_the_newest_ids_when_snapshot_times_tie() {
    let dir = tempfile::tempdir().unwrap();
    let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
    init_schema(&conn).unwrap();
    conn.execute(
        "WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM seq WHERE x < ?1)
         INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
         SELECT 'test', 1, 'Test', 50 FROM seq",
        [MAX_ROWS + 1],
    )
    .unwrap();
    trim_old_rows(&conn).unwrap();
    trim_old_rows(&conn).unwrap();
    let (count, oldest_id): (i64, i64) = conn
        .query_row("SELECT count(*), min(id) FROM usage_history", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .unwrap();
    assert_eq!((count, oldest_id), (MAX_ROWS, 2));
}

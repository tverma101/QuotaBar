//! Daily token rows ingested from native local CLI log scanners. Same SQLite DB as usage history.

use std::path::Path;

use rusqlite::{params, Connection};
use serde::Deserialize;

use crate::log_usage_types::parse_compact_local_date;
use crate::usage_history::{
    daily_retention_cutoff, history_settings, init_schema, usage_history_db_path,
};

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageDailyRow {
    pub instance_id: String,
    pub day_key: String,
    pub display_name: String,
    pub total_tokens: Option<i64>,
    pub input_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
    pub cost_usd: Option<f64>,
    pub source: String,
    /// When the stored row's source and display label were last accepted.
    pub ingested_at_ms: i64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct IngestPayload {
    display_name: Option<String>,
    source: Option<String>,
    daily: Vec<DailyEntry>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DailyEntry {
    date: String,
    total_tokens: Option<i64>,
    input_tokens: Option<i64>,
    output_tokens: Option<i64>,
    cost_usd: Option<f64>,
    total_cost: Option<f64>,
}

fn normalize_day_key(raw: &str) -> Option<String> {
    let s = raw.trim();
    let date = if s.as_bytes().get(4) == Some(&b'-') {
        chrono::NaiveDate::parse_from_str(s.get(..10)?, "%Y-%m-%d").ok()?
    } else {
        parse_compact_local_date(s)?
    };
    Some(date.format("%Y-%m-%d").to_string())
}

fn entry_cost(entry: &DailyEntry) -> Option<f64> {
    entry
        .cost_usd
        .or(entry.total_cost)
        .filter(|v| v.is_finite())
}

/// Plugins call via `host.usageDaily.ingest` after a successful local log scan.
pub fn ingest_json(app_data_dir: &Path, instance_id: &str, payload_json: &str) -> rusqlite::Result<()> {
    let settings = history_settings(app_data_dir);
    if !settings.persist {
        return Ok(());
    }

    let mut payload: IngestPayload = match serde_json::from_str(payload_json) {
        Ok(v) => v,
        Err(e) => {
            log::warn!(
                "[plugin:{}] usageDaily.ingest invalid JSON: {}",
                instance_id,
                e
            );
            return Ok(());
        }
    };

    let today = chrono::Local::now().date_naive();
    let cutoff = daily_retention_cutoff(settings.retention_days, today);
    let mut invalid_days = 0;
    payload.daily.retain_mut(|entry| {
        let Some(day_key) = normalize_day_key(&entry.date) else {
            invalid_days += 1;
            return false;
        };
        if cutoff.as_ref().is_some_and(|cutoff| day_key < *cutoff) {
            return false;
        }
        entry.date = day_key;
        true
    });
    if invalid_days > 0 {
        log::warn!("[plugin:{instance_id}] usageDaily.ingest skipped {invalid_days} invalid dates");
    }
    if payload.daily.is_empty() {
        return Ok(());
    }

    let display_name = payload
        .display_name
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| instance_id.to_string());
    let source = payload
        .source
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "local_logs".to_string());

    let path = usage_history_db_path(app_data_dir);
    let mut conn = Connection::open(&path)?;
    init_schema(&conn)?;

    let now_ms: i64 = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0);

    // Merge contract: a projection measuring fewer token fields only fills gaps; it cannot
    // shrink or erase measured values. NULL means "not measured here", never a retraction,
    // so it never overwrites a stored value.
    //
    // A local log scan that counts fewer tokens for a day also only fills gaps: the logs were
    // rotated or deleted, and the usage still happened. An equal or larger count replaces the
    // row, so repricing may move cost down. Cursor billing is re-read from the server, so an
    // equally complete billing row is a correction and may move a day down.
    //
    // Cursor emits transcript estimates before it tries the dashboard export.
    // Both export kinds (and legacy exports whose provenance is unknown) survive a
    // transcript-only refresh. Equally complete new exports can correct the tokens.
    let replaces = "((excluded.total_tokens IS NOT NULL) + (excluded.input_tokens IS NOT NULL) + (excluded.output_tokens IS NOT NULL)
            >= (usage_daily.total_tokens IS NOT NULL) + (usage_daily.input_tokens IS NOT NULL) + (usage_daily.output_tokens IS NOT NULL)
        AND (excluded.source IN ('cursor_billing', 'cursor_billing_csv', 'cursor_events')
            OR COALESCE(excluded.total_tokens, 0) >= COALESCE(usage_daily.total_tokens, 0)))";
    let value = |column: &str| {
        format!(
            "CASE WHEN {replaces}
                THEN COALESCE(excluded.{column}, usage_daily.{column})
                ELSE COALESCE(usage_daily.{column}, excluded.{column}) END"
        )
    };
    let label = |column: &str| {
        format!(
            "CASE WHEN {replaces}
                AND (excluded.cost_usd IS NOT NULL) >= (usage_daily.cost_usd IS NOT NULL)
                THEN excluded.{column} ELSE usage_daily.{column} END"
        )
    };
    // Once a day has a recorded charge, only another priced CSV can revise that charge.
    // Token counts can still advance when the events endpoint becomes available again.
    let takes_cost = format!(
        "(excluded.cost_usd IS NOT NULL AND (
            usage_daily.cost_usd IS NULL
            OR ({replaces} AND (
                usage_daily.source != 'cursor_billing_csv' OR excluded.source = 'cursor_billing_csv'
            ))
        ))"
    );
    let cost = format!(
        "CASE WHEN {takes_cost} THEN excluded.cost_usd ELSE usage_daily.cost_usd END"
    );
    let cost_source = format!(
        "CASE
            WHEN {takes_cost} THEN excluded.source
            WHEN usage_daily.cost_usd IS NOT NULL THEN usage_daily.source
            WHEN {replaces} THEN excluded.source
            ELSE usage_daily.source END"
    );
    let merged_fields = [
        ("display_name", label("display_name")),
        ("total_tokens", value("total_tokens")),
        ("input_tokens", value("input_tokens")),
        ("output_tokens", value("output_tokens")),
        ("cost_usd", cost),
        ("source", cost_source),
    ];
    let timestamp = label("ingested_at_ms");
    let assignments = merged_fields
        .iter()
        .map(|(column, expression)| format!("{column} = {expression}"))
        .collect::<Vec<_>>()
        .join(", ");
    // Compare the merged values null-safely. Reobserving an identical row does not change the
    // stored accounting or its timestamp, even if the incoming projection includes extra gaps.
    let changed = merged_fields
        .iter()
        .map(|(column, expression)| format!("usage_daily.{column} IS NOT ({expression})"))
        .collect::<Vec<_>>()
        .join(" OR ");
    let upsert = format!(
        "INSERT INTO usage_daily (
            instance_id, day_key, display_name, total_tokens, input_tokens,
            output_tokens, cost_usd, source, ingested_at_ms
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
        ON CONFLICT(instance_id, day_key) DO UPDATE
        SET {assignments}, ingested_at_ms = {timestamp}
        WHERE (usage_daily.source NOT IN ('cursor_billing', 'cursor_billing_csv', 'cursor_events')
               OR excluded.source != 'cursor_transcripts')
          AND ({changed})"
    );

    let transaction = conn.transaction()?;
    {
        let mut write_day = transaction.prepare(&upsert)?;
        for entry in &payload.daily {
            write_day.execute(params![
                instance_id,
                entry.date,
                display_name,
                entry.total_tokens,
                entry.input_tokens,
                entry.output_tokens,
                entry_cost(entry),
                source,
                now_ms,
            ])?;
        }
    }

    transaction.commit()
}

pub fn list_recent(
    app_data_dir: &Path,
    limit: u32,
    instance_id: Option<&str>,
) -> rusqlite::Result<Vec<UsageDailyRow>> {
    list_rows(app_data_dir, i64::from(limit.clamp(1, 500)), instance_id)
}

/// Read every provider's rows from the newest `days` recorded days, so many providers
/// cannot push whole days out of a summary the way a row limit can.
pub fn list_recent_days(app_data_dir: &Path, days: u32) -> rusqlite::Result<Vec<UsageDailyRow>> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(vec![]);
    }
    let conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let mut stmt = conn.prepare_cached(
        "SELECT instance_id, day_key, display_name, total_tokens, input_tokens,
                output_tokens, cost_usd, source, ingested_at_ms
         FROM usage_daily WHERE day_key IN (
             SELECT DISTINCT day_key FROM usage_daily ORDER BY day_key DESC LIMIT ?1
         )
         ORDER BY day_key DESC, instance_id ASC",
    )?;
    let rows = stmt.query_map([days], map_daily_row)?;
    rows.collect()
}

/// Read retained daily totals for the dedicated History screen.
pub fn list_all(app_data_dir: &Path) -> rusqlite::Result<Vec<UsageDailyRow>> {
    // SQLite treats a negative LIMIT as unbounded.
    list_rows(app_data_dir, -1, None)
}

fn list_rows(
    app_data_dir: &Path,
    limit: i64,
    instance_id: Option<&str>,
) -> rusqlite::Result<Vec<UsageDailyRow>> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(vec![]);
    }
    let conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let mut out = Vec::new();
    if let Some(id) = instance_id {
        let mut stmt = conn.prepare_cached(
            "SELECT instance_id, day_key, display_name, total_tokens, input_tokens,
                    output_tokens, cost_usd, source, ingested_at_ms
             FROM usage_daily WHERE instance_id = ?1
             ORDER BY day_key DESC LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![id, limit], map_daily_row)?;
        for row in rows {
            out.push(row?);
        }
    } else {
        let mut stmt = conn.prepare_cached(
            "SELECT instance_id, day_key, display_name, total_tokens, input_tokens,
                    output_tokens, cost_usd, source, ingested_at_ms
             FROM usage_daily ORDER BY day_key DESC, instance_id ASC LIMIT ?1",
        )?;
        let rows = stmt.query_map([limit], map_daily_row)?;
        for row in rows {
            out.push(row?);
        }
    }
    Ok(out)
}

fn map_daily_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<UsageDailyRow> {
    Ok(UsageDailyRow {
        instance_id: r.get(0)?,
        day_key: r.get(1)?,
        display_name: r.get(2)?,
        total_tokens: r.get(3)?,
        input_tokens: r.get(4)?,
        output_tokens: r.get(5)?,
        cost_usd: r.get(6)?,
        source: r.get(7)?,
        ingested_at_ms: r.get(8)?,
    })
}

pub fn clear_all(app_data_dir: &Path) -> rusqlite::Result<()> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(());
    }
    let conn = Connection::open(&path)?;
    conn.execute("DELETE FROM usage_daily", [])?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_settings(dir: &Path, persist: bool) {
        let json = format!(r#"{{"persistUsageHistory":{persist},"usageHistoryRetentionDays":0}}"#);
        std::fs::write(dir.join("settings.json"), json).unwrap();
    }

    #[test]
    fn scanner_backfills_do_not_restore_expired_days() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("settings.json"),
            r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":7}"#,
        )
        .unwrap();
        let today = chrono::Local::now().date_naive();
        let recent = today - chrono::Days::new(6);
        let expired = today - chrono::Days::new(9);
        let expired_only = serde_json::json!({
            "daily": [{"date": expired.to_string(), "totalTokens": 10}]
        });
        ingest_json(dir.path(), "codex", &expired_only.to_string()).unwrap();
        assert!(!usage_history_db_path(dir.path()).exists());
        let payload = serde_json::json!({
            "daily": [
                {"date": expired.to_string(), "totalTokens": 10},
                {"date": recent.to_string(), "totalTokens": 20}
            ]
        });
        for _ in 0..2 {
            ingest_json(dir.path(), "codex", &payload.to_string()).unwrap();
            let rows = list_all(dir.path()).unwrap();
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0].day_key, recent.to_string());
        }
    }

    #[test]
    fn ingest_skips_invalid_dates_without_losing_valid_days() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let payload = r#"{"daily":[
            {"date":"2026-02-雪","totalTokens":10},
            {"date":"2026-02-30","totalTokens":20},
            {"date":"20260231","totalTokens":30},
            {"date":"2024-02-29T18:00:00Z","totalTokens":40},
            {"date":"20260301","totalTokens":50},
            {"date":"2026/03/02","totalTokens":60}
        ]}"#;
        ingest_json(dir.path(), "codex", payload).unwrap();
        let days: Vec<_> = list_all(dir.path())
            .unwrap()
            .into_iter()
            .map(|row| (row.day_key, row.total_tokens))
            .collect();
        assert_eq!(
            days,
            [
                ("2026-03-02".into(), Some(60)),
                ("2026-03-01".into(), Some(50)),
                ("2024-02-29".into(), Some(40)),
            ],
        );
    }

    #[test]
    fn ingest_only_updates_days_with_changed_merged_values() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let initial = r#"{"daily":[
            {"date":"2026-05-01","totalTokens":100,"inputTokens":80,"outputTokens":20},
            {"date":"2026-05-02","totalTokens":50,"costUsd":1.25}
        ]}"#;
        ingest_json(dir.path(), "codex", initial).unwrap();
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        conn.execute_batch(
            "CREATE TABLE updated_days (day_key TEXT NOT NULL);
             CREATE TRIGGER observe_update AFTER UPDATE ON usage_daily BEGIN
                 INSERT INTO updated_days VALUES (NEW.day_key);
             END;",
        )
        .unwrap();

        ingest_json(dir.path(), "codex", initial).unwrap();
        let later = r#"{"daily":[
            {"date":"2026-05-01","totalTokens":80},
            {"date":"2026-05-02","totalTokens":50,"costUsd":0}
        ]}"#;
        ingest_json(dir.path(), "codex", later).unwrap();

        let mut select = conn.prepare("SELECT day_key FROM updated_days").unwrap();
        let changed_days: Vec<String> = select
            .query_map([], |row| row.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(changed_days, ["2026-05-02"]);
        let rows = list_all(dir.path()).unwrap();
        assert_eq!(rows[0].cost_usd, Some(0.0));
        assert_eq!(rows[1].total_tokens, Some(100));
        assert_eq!(rows[1].cost_usd, None);
    }

    #[test]
    fn ingest_skipped_when_persist_disabled() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), false);
        let payload = r#"{"displayName":"Claude","daily":[{"date":"2026-05-01","totalTokens":100}]}"#;
        ingest_json(dir.path(), "claude", payload).unwrap();
        let rows = list_recent(dir.path(), 10, None).unwrap();
        assert!(rows.is_empty());
    }

    #[test]
    fn history_reads_only_saved_daily_rows_and_leaves_external_files_untouched() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let external = dir.path().join("external-usage.json");
        let external_payload = r#"{ "displayName": "Other Device", "daily": [{ "date": "2026-05-01", "totalTokens": 9999 }] }"#;
        std::fs::write(&external, external_payload).unwrap();
        let local = r#"{ "displayName": "Claude", "source": "local_logs", "daily": [{ "date": "2026-05-01", "totalTokens": 100 }] }"#;
        ingest_json(dir.path(), "claude", local).unwrap();

        for rows in [
            list_all(dir.path()).unwrap(),
            list_recent_days(dir.path(), 10).unwrap(),
            list_recent(dir.path(), 10, None).unwrap(),
        ] {
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0].instance_id, "claude");
            assert_eq!(rows[0].total_tokens, Some(100));
            assert_eq!(rows[0].source, "local_logs");
        }
        assert_eq!(std::fs::read_to_string(&external).unwrap(), external_payload);
    }

    #[test]
    fn dedicated_history_includes_rows_beyond_recent_limit() {
        let dir = tempfile::tempdir().expect("tempdir");
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        init_schema(&conn).unwrap();
        conn.execute_batch(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 501)
             INSERT INTO usage_daily (instance_id, day_key, display_name, ingested_at_ms)
             SELECT 'fixture-' || i, '2026-05-01', 'Fixture', 0 FROM n;",
        )
        .unwrap();

        assert_eq!(list_recent(dir.path(), 501, None).unwrap().len(), 500);
        assert_eq!(list_all(dir.path()).unwrap().len(), 501);
    }

    #[test]
    fn ingest_upserts_daily_rows() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let payload = r#"{
            "displayName":"Claude",
            "daily":[
                {"date":"2026-05-01","totalTokens":100,"inputTokens":40,"outputTokens":60,"totalCost":1.5},
                {"date":"20260502","totalTokens":200,"costUSD":2.0}
            ]
        }"#;
        ingest_json(dir.path(), "claude", payload).unwrap();
        let rows = list_recent(dir.path(), 10, None).unwrap();
        assert_eq!(rows.len(), 2);
        let may1 = rows.iter().find(|r| r.day_key == "2026-05-01").expect("may1");
        assert_eq!(may1.total_tokens, Some(100));
        assert!((may1.cost_usd.unwrap() - 1.5).abs() < f64::EPSILON);

        let payload2 = r#"{"daily":[{"date":"2026-05-01","totalTokens":150,"inputTokens":50,"outputTokens":100,"totalCost":2.0}]}"#;
        ingest_json(dir.path(), "claude", payload2).unwrap();
        let rows2 = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows2.len(), 2);
        let updated = rows2.iter().find(|r| r.day_key == "2026-05-01").expect("updated");
        assert_eq!(updated.total_tokens, Some(150));
        assert_eq!(updated.input_tokens, Some(50));
        assert_eq!(updated.output_tokens, Some(100));
        assert!((updated.cost_usd.unwrap() - 2.0).abs() < f64::EPSILON);
    }

    #[test]
    fn partial_projection_does_not_replace_complete_row() {
        // Cursor shape: a complete billing row, then a later total-only
        // transcript estimate for the same day (the billing query failing
        // for one probe must not erase the billed split and cost).
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let billing = r#"{"displayName":"Cursor","source":"cursor_billing","daily":[{"date":"2026-05-01","totalTokens":1000,"inputTokens":600,"outputTokens":400,"costUsd":2.5}]}"#;
        ingest_json(dir.path(), "cursor", billing).unwrap();
        let transcripts = r#"{"displayName":"Cursor","source":"cursor_transcripts","daily":[{"date":"2026-05-01","totalTokens":300}]}"#;
        ingest_json(dir.path(), "cursor", transcripts).unwrap();

        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, Some(1000));
        assert_eq!(rows[0].input_tokens, Some(600));
        assert_eq!(rows[0].output_tokens, Some(400));
        assert!((rows[0].cost_usd.unwrap() - 2.5).abs() < f64::EPSILON);
        assert_eq!(rows[0].source, "cursor_billing");
    }

    #[test]
    fn partial_projection_with_cost_cannot_rewrite_complete_days_cost() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let complete = r#"{"daily":[{"date":"2026-05-01","totalTokens":1000,"inputTokens":600,"outputTokens":400,"totalCost":2.5}]}"#;
        ingest_json(dir.path(), "claude", complete).unwrap();
        let partial = r#"{"daily":[{"date":"2026-05-01","totalTokens":300,"totalCost":9.9}]}"#;
        ingest_json(dir.path(), "claude", partial).unwrap();

        let rows = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, Some(1000));
        assert_eq!(rows[0].input_tokens, Some(600));
        assert_eq!(rows[0].output_tokens, Some(400));
        assert!((rows[0].cost_usd.unwrap() - 2.5).abs() < f64::EPSILON);
    }

    #[test]
    fn partial_projection_with_cost_fills_missing_cost() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let complete_without_cost = r#"{"daily":[{"date":"2026-05-01","totalTokens":1000,"inputTokens":600,"outputTokens":400}]}"#;
        ingest_json(dir.path(), "claude", complete_without_cost).unwrap();
        let partial_with_cost = r#"{"daily":[{"date":"2026-05-01","totalTokens":300,"totalCost":2.5}]}"#;
        ingest_json(dir.path(), "claude", partial_with_cost).unwrap();

        let rows = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, Some(1000));
        assert_eq!(rows[0].input_tokens, Some(600));
        assert_eq!(rows[0].output_tokens, Some(400));
        assert!((rows[0].cost_usd.unwrap() - 2.5).abs() < f64::EPSILON);
    }

    #[test]
    fn shorter_log_scan_keeps_the_saved_day() {
        // Rotated or deleted logs make an equally complete rescan count less.
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let first = r#"{"daily":[{"date":"2026-05-01","totalTokens":100,"inputTokens":40,"outputTokens":60,"totalCost":1.5}]}"#;
        ingest_json(dir.path(), "claude", first).unwrap();
        let shorter = r#"{"daily":[{"date":"2026-05-01","totalTokens":80,"inputTokens":30,"outputTokens":50,"totalCost":1.0}]}"#;
        ingest_json(dir.path(), "claude", shorter).unwrap();

        let rows = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows[0].total_tokens, Some(100));
        assert_eq!(rows[0].input_tokens, Some(40));
        assert_eq!(rows[0].output_tokens, Some(60));
        assert_eq!(rows[0].cost_usd, Some(1.5));
    }

    #[test]
    fn repricing_the_same_tokens_can_lower_cost() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let first = r#"{"daily":[{"date":"2026-05-01","totalTokens":100,"inputTokens":40,"outputTokens":60,"totalCost":1.5}]}"#;
        ingest_json(dir.path(), "claude", first).unwrap();
        let repriced = r#"{"daily":[{"date":"2026-05-01","totalTokens":100,"inputTokens":40,"outputTokens":60,"totalCost":1.0}]}"#;
        ingest_json(dir.path(), "claude", repriced).unwrap();

        let rows = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows[0].cost_usd, Some(1.0));
    }

    #[test]
    fn billing_replaces_a_larger_transcript_estimate() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let estimate = r#"{"source":"cursor_transcripts","daily":[{"date":"2026-05-01","totalTokens":3000}]}"#;
        ingest_json(dir.path(), "cursor", estimate).unwrap();
        let billing = r#"{"source":"cursor_billing","daily":[{"date":"2026-05-01","totalTokens":1000,"inputTokens":600,"outputTokens":400,"costUsd":2.5}]}"#;
        ingest_json(dir.path(), "cursor", billing).unwrap();

        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].total_tokens, Some(1000));
        assert_eq!(rows[0].source, "cursor_billing");
    }

    #[test]
    fn recent_days_keep_every_provider() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let daily: Vec<_> = (1..=20)
            .map(|day| format!(r#"{{"date":"2026-05-{day:02}","totalTokens":1}}"#))
            .collect();
        let payload = format!(r#"{{"daily":[{}]}}"#, daily.join(","));
        for provider in 0..10 {
            ingest_json(dir.path(), &format!("p{provider}"), &payload).unwrap();
        }

        assert_eq!(list_recent(dir.path(), 120, None).unwrap().len(), 120);
        let rows = list_recent_days(dir.path(), 14).unwrap();
        assert_eq!(rows.len(), 140);
        assert_eq!(rows.last().unwrap().day_key, "2026-05-07");
    }

    #[test]
    fn missing_cost_does_not_erase_stored_cost() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let first = r#"{"daily":[{"date":"2026-05-01","totalTokens":100,"inputTokens":40,"outputTokens":60,"totalCost":1.5}]}"#;
        ingest_json(dir.path(), "claude", first).unwrap();
        let unpriced = r#"{"daily":[{"date":"2026-05-01","totalTokens":120,"inputTokens":50,"outputTokens":70}]}"#;
        ingest_json(dir.path(), "claude", unpriced).unwrap();

        let rows = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows[0].total_tokens, Some(120));
        assert!((rows[0].cost_usd.unwrap() - 1.5).abs() < f64::EPSILON);
    }

    #[test]
    fn partial_projection_fills_missing_fields() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let total_only = r#"{"daily":[{"date":"2026-05-01","totalTokens":100}]}"#;
        ingest_json(dir.path(), "claude", total_only).unwrap();
        let split_only = r#"{"daily":[{"date":"2026-05-01","inputTokens":40,"outputTokens":60,"totalCost":1.5}]}"#;
        ingest_json(dir.path(), "claude", split_only).unwrap();

        let rows = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows[0].total_tokens, Some(100));
        assert_eq!(rows[0].input_tokens, Some(40));
        assert_eq!(rows[0].output_tokens, Some(60));
        assert!((rows[0].cost_usd.unwrap() - 1.5).abs() < f64::EPSILON);
    }

    #[test]
    fn cursor_transcript_estimate_cannot_replace_a_billed_day() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let transcripts = r#"{"source":"cursor_transcripts","daily":[{"date":"2026-05-01","totalTokens":300}]}"#;
        let billing = r#"{"source":"cursor_billing","daily":[{"date":"2026-05-01","totalTokens":1000,"inputTokens":600,"outputTokens":400,"costUsd":2.5}]}"#;
        ingest_json(dir.path(), "cursor", transcripts).unwrap();
        ingest_json(dir.path(), "cursor", billing).unwrap();
        ingest_json(dir.path(), "cursor", transcripts).unwrap();

        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, Some(1000));
        assert_eq!(rows[0].input_tokens, Some(600));
        assert_eq!(rows[0].output_tokens, Some(400));
        assert_eq!(rows[0].cost_usd, Some(2.5));
        assert_eq!(rows[0].source, "cursor_billing");

        let corrected = r#"{"source":"cursor_billing","daily":[{"date":"2026-05-01","totalTokens":900,"inputTokens":500,"outputTokens":400,"costUsd":2.0}]}"#;
        ingest_json(dir.path(), "cursor", corrected).unwrap();
        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].total_tokens, Some(900));
        assert_eq!(rows[0].cost_usd, Some(2.0));
    }
    #[test]
    fn cursor_export_source_follows_the_surviving_cost() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let estimated = r#"{"source":"cursor_events","daily":[{"date":"2026-05-01","totalTokens":1000,"inputTokens":600,"outputTokens":400,"costUsd":2.5}]}"#;
        let unpriced_csv = r#"{"source":"cursor_billing_csv","daily":[{"date":"2026-05-01","totalTokens":900,"inputTokens":500,"outputTokens":400}]}"#;
        let billed = r#"{"source":"cursor_billing_csv","daily":[{"date":"2026-05-01","totalTokens":900,"inputTokens":500,"outputTokens":400,"costUsd":0.0}]}"#;
        let transcripts = r#"{"source":"cursor_transcripts","daily":[{"date":"2026-05-01","totalTokens":4000}]}"#;
        ingest_json(dir.path(), "cursor", estimated).unwrap();
        ingest_json(dir.path(), "cursor", unpriced_csv).unwrap();
        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].cost_usd, Some(2.5));
        assert_eq!(rows[0].source, "cursor_events");

        ingest_json(dir.path(), "cursor", billed).unwrap();
        ingest_json(dir.path(), "cursor", transcripts).unwrap();
        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].source, "cursor_billing_csv");
        assert_eq!(rows[0].cost_usd, Some(0.0));
        assert_eq!(rows[0].total_tokens, Some(900));

        ingest_json(dir.path(), "cursor", estimated).unwrap();
        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].source, "cursor_billing_csv");
        assert_eq!(rows[0].cost_usd, Some(0.0));
        ingest_json(dir.path(), "cursor", transcripts).unwrap();
        assert_eq!(list_recent(dir.path(), 10, Some("cursor")).unwrap()[0].source, "cursor_billing_csv");
    }

    #[test]
    fn estimate_filling_unpriced_csv_does_not_inherit_billing_source() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let unpriced_csv = r#"{"source":"cursor_billing_csv","daily":[{"date":"2026-05-01","totalTokens":1000,"inputTokens":600,"outputTokens":400}]}"#;
        let partial_estimate = r#"{"source":"cursor_events","daily":[{"date":"2026-05-01","totalTokens":50,"costUsd":1.5}]}"#;
        ingest_json(dir.path(), "cursor", unpriced_csv).unwrap();
        ingest_json(dir.path(), "cursor", partial_estimate).unwrap();
        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].source, "cursor_events");
        assert_eq!(rows[0].cost_usd, Some(1.5));
        assert_eq!(rows[0].total_tokens, Some(1000));
    }

    #[test]
    fn cursor_estimate_does_not_replace_a_recorded_charge() {
        let dir = tempfile::tempdir().unwrap();
        write_settings(dir.path(), true);
        let recorded = r#"{"source":"cursor_billing_csv","daily":[{"date":"2026-05-01","totalTokens":100,"costUsd":0.0}]}"#;
        let estimated = r#"{"source":"cursor_events","daily":[{"date":"2026-05-01","totalTokens":120,"costUsd":1.5}]}"#;
        ingest_json(dir.path(), "cursor", recorded).unwrap();
        ingest_json(dir.path(), "cursor", estimated).unwrap();

        let rows = list_all(dir.path()).unwrap();
        assert_eq!(rows[0].source, "cursor_billing_csv");
        assert_eq!(rows[0].cost_usd, Some(0.0));
        assert_eq!(rows[0].total_tokens, Some(120));

        let correction = recorded.replace("0.0", "0.25");
        ingest_json(dir.path(), "cursor", &correction).unwrap();
        let rows = list_all(dir.path()).unwrap();
        assert_eq!(rows[0].source, "cursor_billing_csv");
        assert_eq!(rows[0].cost_usd, Some(0.25));
    }

    #[test]
    fn confirmed_export_updates_provenance_even_when_totals_match() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let estimated = r#"{"source":"cursor_events","daily":[{"date":"2026-05-01","totalTokens":1000,"costUsd":2.5}]}"#;
        let recorded = estimated.replace("cursor_events", "cursor_billing_csv");
        ingest_json(dir.path(), "cursor", estimated).unwrap();
        ingest_json(dir.path(), "cursor", &recorded).unwrap();
        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].source, "cursor_billing_csv");
        assert_eq!(rows[0].cost_usd, Some(2.5));
        assert_eq!(rows[0].total_tokens, Some(1000));
    }

}

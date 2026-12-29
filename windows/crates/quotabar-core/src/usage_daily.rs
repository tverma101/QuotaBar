//! Daily token rows ingested from native local CLI log scanners. Same SQLite DB as usage history.

use std::path::Path;

use rusqlite::{params, Connection};
use serde::Deserialize;

use crate::usage_history::{init_schema, persist_usage_history_enabled, usage_history_db_path};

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
    use chrono::{DateTime, NaiveDate, NaiveDateTime};
    let s = raw.trim();
    // Accept complete, explicit calendar dates rather than collecting unrelated
    // digits from a malformed plugin result. Keep legacy compact/slash dates.
    for format in ["%Y-%m-%d", "%Y%m%d", "%Y/%m/%d"] {
        if let Ok(date) = NaiveDate::parse_from_str(s, format)
            && date.format(format).to_string() == s
        {
            return Some(date.format("%Y-%m-%d").to_string());
        }
    }

    // Timestamp-shaped daily input retains its written calendar day, as before.
    // Validate the whole timestamp and use a checked UTF-8 slice for the prefix.
    let prefix = s.get(..10)?;
    let date = NaiveDate::parse_from_str(prefix, "%Y-%m-%d").ok()?;
    if date.format("%Y-%m-%d").to_string() != prefix {
        return None;
    }
    let valid_timestamp = DateTime::parse_from_rfc3339(s)
        .is_ok_and(|timestamp| timestamp.date_naive() == date)
        || ["%Y-%m-%dT%H:%M:%S%.f", "%Y-%m-%d %H:%M:%S%.f"]
            .iter()
            .any(|format| NaiveDateTime::parse_from_str(s, format)
                .is_ok_and(|timestamp| timestamp.date() == date));
    valid_timestamp.then(|| prefix.to_string())
}

fn entry_cost(entry: &DailyEntry) -> Option<f64> {
    entry
        .cost_usd
        .or(entry.total_cost)
        .filter(|v| v.is_finite())
}

/// Plugins call via `host.usageDaily.ingest` after a successful local log scan.
pub fn ingest_json(app_data_dir: &Path, instance_id: &str, payload_json: &str) -> rusqlite::Result<()> {
    if !persist_usage_history_enabled(app_data_dir) {
        return Ok(());
    }

    let payload: IngestPayload = match serde_json::from_str(payload_json) {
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
    let conn = Connection::open(&path)?;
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
    // Cursor emits transcript estimates before it tries the billing export.
    // A billed day always stays intact when only an estimate arrives.
    let replaces = "((excluded.total_tokens IS NOT NULL) + (excluded.input_tokens IS NOT NULL) + (excluded.output_tokens IS NOT NULL)
            >= (usage_daily.total_tokens IS NOT NULL) + (usage_daily.input_tokens IS NOT NULL) + (usage_daily.output_tokens IS NOT NULL)
        AND (excluded.source = 'cursor_billing'
            OR COALESCE(excluded.total_tokens, 0) >= COALESCE(usage_daily.total_tokens, 0)))";
    let value = |column: &str| {
        format!(
            "{column} = CASE WHEN {replaces}
                THEN COALESCE(excluded.{column}, usage_daily.{column})
                ELSE COALESCE(usage_daily.{column}, excluded.{column}) END"
        )
    };
    let label = |column: &str| {
        format!(
            "{column} = CASE WHEN {replaces}
                AND (excluded.cost_usd IS NOT NULL) >= (usage_daily.cost_usd IS NOT NULL)
                THEN excluded.{column} ELSE usage_daily.{column} END"
        )
    };
    let upsert = format!(
        "INSERT INTO usage_daily (
            instance_id, day_key, display_name, total_tokens, input_tokens,
            output_tokens, cost_usd, source, ingested_at_ms
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
        ON CONFLICT(instance_id, day_key) DO UPDATE SET {}
        WHERE usage_daily.source != 'cursor_billing'
           OR excluded.source != 'cursor_transcripts'",
        [
            label("display_name"),
            value("total_tokens"),
            value("input_tokens"),
            value("output_tokens"),
            value("cost_usd"),
            label("source"),
            label("ingested_at_ms"),
        ]
        .join(", ")
    );

    for entry in &payload.daily {
        let Some(day_key) = normalize_day_key(&entry.date) else {
            continue;
        };
        conn.execute(
            &upsert,
            params![
                instance_id,
                day_key,
                display_name,
                entry.total_tokens,
                entry.input_tokens,
                entry.output_tokens,
                entry_cost(entry),
                source,
                now_ms,
            ],
        )?;
    }

    Ok(())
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
        let json = format!(r#"{{"persistUsageHistory":{persist}}}"#);
        std::fs::write(dir.join("settings.json"), json).unwrap();
    }

    #[test]
    fn ingest_validates_calendar_dates_without_inventing_dates_from_prose() {
        let dir = tempfile::tempdir().unwrap();
        write_settings(dir.path(), true);
        let payload = r#"{"displayName":"Fixture","daily":[
            {"date":"2024-02-29","totalTokens":10},
            {"date":"20241231","totalTokens":20},
            {"date":"2026-03-01T23:30:00-08:00","totalTokens":30},
            {"date":"2026/03/02","totalTokens":40},
            {"date":"2026-03-03 00:15:30","totalTokens":50},
            {"date":"2026-03-04T00:15:30.123","totalTokens":60},
            {"date":"2026-03-05T99:99:99","totalTokens":900},
            {"date":"2026-02-29","totalTokens":900},
            {"date":"2026-04-31","totalTokens":900},
            {"date":"2026-13-01","totalTokens":900},
            {"date":"year2026 month05 day01","totalTokens":900},
            {"date":"2026-05-03junk","totalTokens":900}
        ]}"#;
        ingest_json(dir.path(), "fixture", payload).unwrap();
        let rows = list_all(dir.path()).unwrap();
        let dates_and_tokens: Vec<_> = rows.iter().map(|r| (r.day_key.as_str(), r.total_tokens)).collect();
        assert_eq!(dates_and_tokens, [
            ("2026-03-04", Some(60)),
            ("2026-03-03", Some(50)),
            ("2026-03-02", Some(40)),
            ("2026-03-01", Some(30)),
            ("2024-12-31", Some(20)),
            ("2024-02-29", Some(10)),
        ]);
    }

    #[test]
    fn malformed_unicode_day_cannot_abort_valid_sibling_ingestion() {
        let dir = tempfile::tempdir().unwrap();
        write_settings(dir.path(), true);
        let payload = r#"{"displayName":"Fixture","daily":[
            {"date":"2026-12-0é","totalTokens":900},
            {"date":"2026-12-03","totalTokens":10}
        ]}"#;
        ingest_json(dir.path(), "fixture", payload).unwrap();
        let rows = list_all(dir.path()).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].day_key, "2026-12-03");
        assert_eq!(rows[0].total_tokens, Some(10));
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
}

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
    #[serde(alias = "costUSD")]
    cost_usd: Option<f64>,
    total_cost: Option<f64>,
}

fn normalize_day_key(raw: &str) -> Option<String> {
    let s = raw.trim();
    let date = if s.as_bytes().get(4) == Some(&b'-') {
        chrono::NaiveDate::parse_from_str(s.get(..10)?, "%Y-%m-%d")
    } else {
        let digits: String = s.chars().filter(char::is_ascii_digit).take(8).collect();
        chrono::NaiveDate::parse_from_str(digits.get(..8)?, "%Y%m%d")
    };
    date.ok().map(|day| day.to_string())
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
    let mut conn = Connection::open(&path)?;
    init_schema(&conn)?;

    let now_ms: i64 = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0);

    let tx = conn.transaction()?;
    let mut retained_days = 0;
    let mut invalid_days = 0;
    {
        // A scan can see fewer receipts when logs rotate or an export is shortened. Keep the
        // entire saved row in that case so token counts, their breakdown and costs stay aligned.
        // Cursor's local transcripts are a separate estimate and cannot supersede its usage export.
        // A sparse refresh of the same source and total cannot erase an already measured detail.
        let mut upsert = tx.prepare_cached(
            r"INSERT INTO usage_daily (
                instance_id, day_key, display_name, total_tokens, input_tokens,
                output_tokens, cost_usd, source, ingested_at_ms
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            ON CONFLICT(instance_id, day_key) DO UPDATE SET
                display_name = excluded.display_name,
                total_tokens = excluded.total_tokens,
                input_tokens = CASE WHEN usage_daily.source = excluded.source
                    AND usage_daily.total_tokens IS excluded.total_tokens
                    THEN COALESCE(excluded.input_tokens, usage_daily.input_tokens)
                    ELSE excluded.input_tokens END,
                output_tokens = CASE WHEN usage_daily.source = excluded.source
                    AND usage_daily.total_tokens IS excluded.total_tokens
                    THEN COALESCE(excluded.output_tokens, usage_daily.output_tokens)
                    ELSE excluded.output_tokens END,
                cost_usd = CASE WHEN usage_daily.source = excluded.source
                    AND usage_daily.total_tokens IS excluded.total_tokens
                    THEN COALESCE(excluded.cost_usd, usage_daily.cost_usd)
                    ELSE excluded.cost_usd END,
                source = excluded.source,
                ingested_at_ms = excluded.ingested_at_ms
            WHERE CASE
                WHEN usage_daily.source IN ('cursor_billing', 'cursor_csv', 'cursor_events')
                    AND excluded.source = 'cursor_transcripts'
                    THEN 0
                WHEN usage_daily.source = 'cursor_transcripts'
                    AND excluded.source IN ('cursor_billing', 'cursor_csv', 'cursor_events')
                    THEN excluded.total_tokens IS NOT NULL
                WHEN usage_daily.source = 'cursor_csv' AND excluded.source IN ('cursor_billing', 'cursor_events')
                    AND usage_daily.total_tokens IS excluded.total_tokens
                    THEN 0
                ELSE COALESCE(usage_daily.total_tokens, 0) <= COALESCE(excluded.total_tokens, 0)
            END",
        )?;
        for entry in &payload.daily {
            let Some(day_key) = normalize_day_key(&entry.date) else {
                invalid_days += 1;
                continue;
            };
            let updated = upsert.execute(params![
                instance_id,
                day_key,
                display_name,
                entry.total_tokens,
                entry.input_tokens,
                entry.output_tokens,
                entry_cost(entry),
                source,
                now_ms,
            ])?;
            if updated == 0 {
                retained_days += 1;
            }
        }
    }
    tx.commit()?;
    if retained_days > 0 {
        log::debug!("[plugin:{instance_id}] retained saved token totals for {retained_days} days");
    }
    if invalid_days > 0 {
        log::warn!("[plugin:{instance_id}] ignored {invalid_days} usage rows with invalid calendar dates");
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

/// Read retained daily totals for the dedicated History screen.
pub fn list_all(app_data_dir: &Path) -> rusqlite::Result<Vec<UsageDailyRow>> {
    // SQLite treats a negative LIMIT as unbounded.
    list_rows(app_data_dir, -1, None)
}

/// Read every provider row in the requested inclusive calendar window.
pub fn list_window(
    app_data_dir: &Path,
    first_day: chrono::NaiveDate,
    last_day: chrono::NaiveDate,
) -> rusqlite::Result<Vec<UsageDailyRow>> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(vec![]);
    }
    let conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let mut stmt = conn.prepare_cached(
        "SELECT instance_id, day_key, display_name, total_tokens, input_tokens,
                output_tokens, cost_usd, source, ingested_at_ms
         FROM usage_daily WHERE day_key BETWEEN ?1 AND ?2
         ORDER BY day_key DESC, instance_id ASC",
    )?;
    let rows = stmt.query_map(params![first_day.to_string(), last_day.to_string()], map_daily_row)?;
    rows.collect()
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
    fn ingest_skipped_when_persist_disabled() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), false);
        let payload = r#"{"displayName":"Claude","daily":[{"date":"2026-05-01","totalTokens":100}]}"#;
        ingest_json(dir.path(), "claude", payload).unwrap();
        let rows = list_recent(dir.path(), 10, None).unwrap();
        assert!(rows.is_empty());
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
    fn rollup_window_includes_all_accounts_and_only_its_calendar_days() {
        let dir = tempfile::tempdir().unwrap();
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        init_schema(&conn).unwrap();
        conn.execute_batch(
            "WITH RECURSIVE accounts(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM accounts WHERE i < 12),
                 days(d) AS (SELECT '2026-05-01' UNION ALL SELECT date(d, '+1 day') FROM days WHERE d < '2026-07-02')
             INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, ingested_at_ms)
             SELECT 'account-' || i, d, 'Fixture', 100, 0 FROM accounts CROSS JOIN days;",
        ).unwrap();

        let rows = list_window(dir.path(), "2026-05-02".parse().unwrap(), "2026-06-30".parse().unwrap()).unwrap();
        assert_eq!(rows.len(), 60 * 12);
        assert_eq!(rows[0].day_key, "2026-06-30");
        assert_eq!(rows.last().unwrap().day_key, "2026-05-02");
        let june_tokens: i64 = rows.iter()
            .filter(|row| row.day_key.as_str() >= "2026-06-01")
            .map(|row| row.total_tokens.unwrap())
            .sum();
        assert_eq!(june_tokens, 30 * 12 * 100);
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

        let payload2 = r#"{"daily":[{"date":"2026-05-01","totalTokens":150}]}"#;
        ingest_json(dir.path(), "claude", payload2).unwrap();
        let rows2 = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows2.len(), 2);
        let updated = rows2.iter().find(|r| r.day_key == "2026-05-01").expect("updated");
        assert_eq!(updated.total_tokens, Some(150));
    }

    #[test]
    fn short_scan_preserves_recorded_tokens_and_saves_new_days() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let first = r#"{"daily":[
            {"date":"2026-05-01","totalTokens":100,"inputTokens":40,"outputTokens":60,"costUSD":1.5},
            {"date":"2026-05-02","totalTokens":200,"costUSD":2},
            {"date":"2026-05-03","totalTokens":300,"costUSD":3}
        ]}"#;
        ingest_json(dir.path(), "claude", first).unwrap();
        let shorter = r#"{"daily":[
            {"date":"2026-05-01","totalTokens":10,"inputTokens":5,"outputTokens":5,"costUSD":0.1},
            {"date":"2026-05-02","costUSD":0.2},
            {"date":"2026-05-04","totalTokens":400,"costUSD":4}
        ]}"#;
        ingest_json(dir.path(), "claude", shorter).unwrap();

        let rows = list_all(dir.path()).unwrap();
        let tokens: Vec<_> = rows.iter().map(|row| row.total_tokens).collect();
        assert_eq!(tokens, vec![Some(400), Some(300), Some(200), Some(100)]);
        assert_eq!(rows[3].input_tokens, Some(40));
        assert_eq!(rows[3].output_tokens, Some(60));
        assert_eq!(rows[3].cost_usd, Some(1.5));
        assert_eq!(rows[2].cost_usd, Some(2.0));

        let repriced = r#"{"daily":[{"date":"2026-05-01","totalTokens":100,"costUSD":2.5}]}"#;
        ingest_json(dir.path(), "claude", repriced).unwrap();
        assert_eq!(list_all(dir.path()).unwrap()[3].cost_usd, Some(2.5));
        clear_all(dir.path()).unwrap();
        assert!(list_all(dir.path()).unwrap().is_empty());
    }

    #[test]
    fn cursor_export_rows_take_precedence_over_local_transcript_estimates() {
        let dir = tempfile::tempdir().unwrap();
        write_settings(dir.path(), true);
        let transcripts = r#"{"source":"cursor_transcripts","daily":[
            {"date":"2026-05-01","totalTokens":900}, {"date":"2026-05-02","totalTokens":100}
        ]}"#;
        let export = r#"{"source":"cursor_csv","daily":[
            {"date":"2026-05-01","totalTokens":600,"costUsd":3.25}
        ]}"#;
        let priced_events = r#"{"source":"cursor_events","daily":[
            {"date":"2026-05-01","totalTokens":600,"costUsd":12.95}
        ]}"#;
        for payload in [transcripts, export, transcripts, priced_events] {
            ingest_json(dir.path(), "cursor", payload).unwrap();
        }

        let rows = list_all(dir.path()).unwrap();
        assert_eq!(rows[0].source, "cursor_transcripts");
        assert_eq!(rows[0].total_tokens, Some(100));
        assert_eq!(rows[1].source, "cursor_csv");
        assert_eq!(rows[1].total_tokens, Some(600));
        assert_eq!(rows[1].cost_usd, Some(3.25));
    }

    #[test]
    fn same_provider_total_keeps_cost_and_breakdown_when_refresh_omits_them() {
        let dir = tempfile::tempdir().unwrap();
        write_settings(dir.path(), true);
        let save = |daily: &str| {
            ingest_json(dir.path(), "cursor", &format!(r#"{{"source":"cursor_billing","daily":[{daily}]}}"#)).unwrap();
            list_all(dir.path()).unwrap().pop().unwrap()
        };
        save(r#"{"date":"2026-05-01","totalTokens":100,"inputTokens":40,"outputTokens":60,"costUSD":1.5}"#);
        let sparse = save(r#"{"date":"2026-05-01","totalTokens":100}"#);
        assert_eq!((sparse.input_tokens, sparse.output_tokens, sparse.cost_usd), (Some(40), Some(60), Some(1.5)));

        let corrected = save(r#"{"date":"2026-05-01","totalTokens":100,"inputTokens":50,"outputTokens":50,"costUsd":0}"#);
        assert_eq!((corrected.input_tokens, corrected.output_tokens, corrected.cost_usd), (Some(50), Some(50), Some(0.0)));
    }

    #[test]
    fn history_rejects_dates_that_are_not_calendar_days() {
        let dir = tempfile::tempdir().unwrap();
        write_settings(dir.path(), true);
        let payload = r#"{"daily":[
            {"date":"2026-02-30","totalTokens":900},
            {"date":"2026-02-28T13:15:00Z","totalTokens":100}
        ]}"#;
        ingest_json(dir.path(), "codex", payload).unwrap();

        let rows = list_all(dir.path()).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].day_key, "2026-02-28");
        assert_eq!(rows[0].total_tokens, Some(100));
    }
}

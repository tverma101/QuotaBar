//! Local SQLite snapshots after successful probes (desktop app). CLI uses separate JSONL.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

use chrono::{Days, Local, NaiveDate};
use rusqlite::{Connection, Transaction, TransactionBehavior, params};
use serde::Serialize;

use crate::plugin_engine::runtime::PluginOutput;
use crate::usage_metrics::{NormalizedMetrics, NormalizedMetricsMapper};

const DEBOUNCE_PER_INSTANCE: Duration = Duration::from_secs(32);
const MAX_ROWS: i64 = 12_000;
const SCHEMA_VERSION: i64 = 1;

type SnapshotKey = (PathBuf, String);
static DEBOUNCE_LAST: LazyLock<Mutex<HashMap<SnapshotKey, Instant>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn reserve_snapshot(key: &SnapshotKey) -> Option<Instant> {
    let mut recent = DEBOUNCE_LAST
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let now = Instant::now();
    recent.retain(|_, last| now.duration_since(*last) < DEBOUNCE_PER_INSTANCE);
    if recent.contains_key(key) {
        return None;
    }
    recent.insert(key.clone(), now);
    Some(now)
}

pub fn usage_history_db_path(app_data_dir: &Path) -> PathBuf {
    app_data_dir.join("usage_history.sqlite3")
}

pub(crate) struct HistorySettings {
    pub(crate) persist: bool,
    pub(crate) retention_days: u32,
}

pub(crate) fn history_settings(app_data_dir: &Path) -> HistorySettings {
    let path = app_data_dir.join("settings.json");
    let settings: Option<serde_json::Value> = std::fs::read_to_string(path)
        .ok()
        .and_then(|data| serde_json::from_str(&data).ok());
    let setting = |key: &str| settings.as_ref().and_then(|value| value.get(key));
    HistorySettings {
        persist: setting("persistUsageHistory")
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false),
        retention_days: setting("usageHistoryRetentionDays")
            .and_then(serde_json::Value::as_u64)
            .map(|days| days.min(3650) as u32)
            .unwrap_or(90),
    }
}

/// Reads Tauri `settings.json` in app data (same file as the desktop settings store).
pub fn persist_usage_history_enabled(app_data_dir: &Path) -> bool {
    history_settings(app_data_dir).persist
}

/// Days to keep history rows (`0` = no age-based prune; row cap still applies).
pub fn usage_history_retention_days(app_data_dir: &Path) -> u32 {
    history_settings(app_data_dir).retention_days
}

pub(crate) fn daily_retention_cutoff(days: u32, today: NaiveDate) -> Option<String> {
    if days == 0 {
        return None;
    }
    today
        .checked_sub_days(Days::new(u64::from(days)))
        .map(|date| date.format("%Y-%m-%d").to_string())
}

pub fn prune_by_retention(app_data_dir: &Path) -> rusqlite::Result<()> {
    let days = usage_history_retention_days(app_data_dir);
    if days == 0 {
        return Ok(());
    }
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(());
    }
    let mut conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let transaction = conn.transaction()?;
    prune_expired(&transaction, days, Local::now())?;
    transaction.commit()
}

fn prune_expired(
    conn: &Connection,
    days: u32,
    now: chrono::DateTime<Local>,
) -> rusqlite::Result<()> {
    if days == 0 {
        return Ok(());
    }
    let cutoff_ms = now.timestamp_millis() - i64::from(days) * 86_400_000;
    conn.execute(
        "DELETE FROM usage_history WHERE captured_at_ms < ?1",
        [cutoff_ms],
    )?;
    if let Some(cutoff_day) = daily_retention_cutoff(days, now.date_naive()) {
        conn.execute("DELETE FROM usage_daily WHERE day_key < ?1", [cutoff_day])?;
    }
    Ok(())
}

pub fn init_schema(conn: &Connection) -> rusqlite::Result<()> {
    let version =
        |db: &Connection| db.pragma_query_value(None, "user_version", |row| row.get::<_, i64>(0));
    if version(conn)? >= SCHEMA_VERSION {
        return Ok(());
    }
    let transaction = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    if version(&transaction)? >= SCHEMA_VERSION {
        return transaction.commit();
    }
    transaction.execute_batch(
        r"
        CREATE TABLE IF NOT EXISTS usage_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
            instance_id TEXT NOT NULL,
            captured_at_ms INTEGER NOT NULL,
            display_name TEXT NOT NULL,
            plan TEXT,
            primary_percent REAL NOT NULL,
            input_tokens INTEGER,
            output_tokens INTEGER,
            cost REAL,
            reset_time TEXT,
            quota_summary TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_usage_hist_instance_time
            ON usage_history(instance_id, captured_at_ms DESC);
        CREATE INDEX IF NOT EXISTS idx_usage_hist_time
            ON usage_history(captured_at_ms DESC, id DESC);
        CREATE TABLE IF NOT EXISTS usage_daily (
            instance_id TEXT NOT NULL,
            day_key TEXT NOT NULL,
            display_name TEXT NOT NULL,
            total_tokens INTEGER,
            input_tokens INTEGER,
            output_tokens INTEGER,
            cost_usd REAL,
            source TEXT NOT NULL DEFAULT 'ccusage',
            ingested_at_ms INTEGER NOT NULL,
            PRIMARY KEY (instance_id, day_key)
        );
        CREATE INDEX IF NOT EXISTS idx_usage_daily_day_instance
            ON usage_daily(day_key DESC, instance_id);
        DROP INDEX IF EXISTS idx_usage_daily_instance_day;
        ",
    )?;
    let has_source = transaction.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('usage_daily') WHERE name = 'source')",
        [],
        |row| row.get::<_, bool>(0),
    )?;
    if !has_source {
        transaction.execute(
            "ALTER TABLE usage_daily ADD COLUMN source TEXT NOT NULL DEFAULT 'ccusage'",
            [],
        )?;
    }
    transaction.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    transaction.commit()
}

/// Append one normalized row after a successful probe. Skips if debounce window not elapsed.
pub fn append_probe_snapshot(app_data_dir: &Path, output: &PluginOutput) -> rusqlite::Result<()> {
    let settings = history_settings(app_data_dir);
    if !settings.persist {
        return Ok(());
    }
    let key = (
        usage_history_db_path(app_data_dir),
        output.provider_id.clone(),
    );
    let Some(reservation) = reserve_snapshot(&key) else {
        return Ok(());
    };
    let result = write_snapshot(&key.0, output, settings.retention_days);
    if result.is_err() {
        // A failed attempt must not suppress a retry or release a newer reservation.
        let mut recent = DEBOUNCE_LAST
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if recent.get(&key) == Some(&reservation) {
            recent.remove(&key);
        }
    }
    result
}

fn write_snapshot(path: &Path, output: &PluginOutput, retention_days: u32) -> rusqlite::Result<()> {
    let mut conn = Connection::open(path)?;
    init_schema(&conn)?;

    let m = NormalizedMetricsMapper::from_output(output);
    let now = Local::now();
    let transaction = conn.transaction()?;
    insert_row(&transaction, output, &m, now.timestamp_millis())?;
    prune_expired(&transaction, retention_days, now)?;
    trim_old_rows(&transaction)?;
    transaction.commit()
}

fn insert_row(
    conn: &Connection,
    output: &PluginOutput,
    m: &NormalizedMetrics,
    captured_at_ms: i64,
) -> rusqlite::Result<()> {
    conn.execute(
        r"INSERT INTO usage_history (
            instance_id, captured_at_ms, display_name, plan, primary_percent,
            input_tokens, output_tokens, cost, reset_time, quota_summary
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
        params![
            output.provider_id.as_str(),
            captured_at_ms,
            output.display_name.as_str(),
            output.plan.as_deref(),
            m.primary_percent,
            m.input_tokens.map(|n| n as i64),
            m.output_tokens.map(|n| n as i64),
            m.cost,
            m.reset_time.as_deref(),
            m.list_quota_summary.as_deref(),
        ],
    )?;
    Ok(())
}

fn trim_old_rows(conn: &Connection) -> rusqlite::Result<()> {
    // The timestamp/ID index also serves history reads. An empty cutoff means the table fits.
    conn.execute(
        "DELETE FROM usage_history WHERE (captured_at_ms, id) <= (
            SELECT captured_at_ms, id FROM usage_history
            ORDER BY captured_at_ms DESC, id DESC LIMIT 1 OFFSET ?1
        )",
        [MAX_ROWS],
    )?;
    Ok(())
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageHistoryRow {
    pub id: i64,
    pub instance_id: String,
    pub captured_at_ms: i64,
    pub display_name: String,
    pub plan: Option<String>,
    pub primary_percent: f64,
    pub input_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
    pub cost: Option<f64>,
    pub reset_time: Option<String>,
    pub quota_summary: Option<String>,
}

pub fn list_recent(app_data_dir: &Path, limit: u32) -> rusqlite::Result<Vec<UsageHistoryRow>> {
    list_rows(app_data_dir, i64::from(limit.clamp(1, 500)))
}

pub fn list_all(app_data_dir: &Path) -> rusqlite::Result<Vec<UsageHistoryRow>> {
    // Negative SQLite LIMIT means no limit. Retention controls the number of stored snapshots.
    list_rows(app_data_dir, -1)
}

fn list_rows(app_data_dir: &Path, limit: i64) -> rusqlite::Result<Vec<UsageHistoryRow>> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(vec![]);
    }
    let conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let mut stmt = conn.prepare_cached(
        "SELECT id, instance_id, captured_at_ms, display_name, plan, primary_percent,
                input_tokens, output_tokens, cost, reset_time, quota_summary
         FROM usage_history ORDER BY captured_at_ms DESC, id DESC LIMIT ?1",
    )?;
    let rows = stmt.query_map([limit], |r| {
        Ok(UsageHistoryRow {
            id: r.get(0)?,
            instance_id: r.get(1)?,
            captured_at_ms: r.get(2)?,
            display_name: r.get(3)?,
            plan: r.get(4)?,
            primary_percent: r.get(5)?,
            input_tokens: r.get(6)?,
            output_tokens: r.get(7)?,
            cost: r.get(8)?,
            reset_time: r.get(9)?,
            quota_summary: r.get(10)?,
        })
    })?;
    let mut out = Vec::new();
    for row in rows {
        out.push(row?);
    }
    Ok(out)
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryInsightTightest {
    pub instance_id: String,
    pub display_name: String,
    /// Usage percent on primary line (0–100).
    pub primary_percent: f64,
    pub remaining_percent: f64,
    pub captured_at_ms: i64,
    pub reset_time: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryInsightsSummary {
    pub generated_at_ms: i64,
    pub retention_days: u32,
    pub tightest: Vec<HistoryInsightTightest>,
}

pub fn insights_summary(
    app_data_dir: &Path,
    limit: u32,
) -> rusqlite::Result<HistoryInsightsSummary> {
    let generated_at_ms = chrono::Utc::now().timestamp_millis();
    let settings = history_settings(app_data_dir);
    let retention_days = settings.retention_days;
    let path = usage_history_db_path(app_data_dir);
    if !settings.persist || !path.exists() {
        return Ok(HistoryInsightsSummary {
            generated_at_ms,
            retention_days,
            tightest: vec![],
        });
    }
    let conn = Connection::open(path)?;
    init_schema(&conn)?;
    let mut stmt = conn.prepare(
        "SELECT latest.instance_id, latest.display_name, latest.primary_percent,
                latest.captured_at_ms, latest.reset_time
         FROM (SELECT DISTINCT instance_id FROM usage_history) AS providers
         JOIN usage_history AS latest ON latest.id = (
             SELECT id FROM usage_history WHERE instance_id = providers.instance_id
             ORDER BY captured_at_ms DESC, id DESC LIMIT 1
         )
         ORDER BY latest.primary_percent DESC, latest.instance_id LIMIT ?1",
    )?;
    let rows = stmt.query_map([limit.clamp(1, 20)], |row| {
        let primary_percent: f64 = row.get(2)?;
        Ok(HistoryInsightTightest {
            instance_id: row.get(0)?,
            display_name: row.get(1)?,
            primary_percent,
            remaining_percent: (100.0 - primary_percent).clamp(0.0, 100.0),
            captured_at_ms: row.get(3)?,
            reset_time: row.get(4)?,
        })
    })?;
    let tightest = rows.collect::<rusqlite::Result<_>>()?;
    Ok(HistoryInsightsSummary {
        generated_at_ms,
        retention_days,
        tightest,
    })
}

pub fn clear_all(app_data_dir: &Path) -> rusqlite::Result<()> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(());
    }
    let mut conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let transaction = conn.transaction()?;
    transaction.execute("DELETE FROM usage_history", [])?;
    transaction.execute("DELETE FROM usage_daily", [])?;
    transaction.commit()
}

#[cfg(test)]
mod tests;

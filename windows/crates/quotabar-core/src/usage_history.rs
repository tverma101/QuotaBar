//! Local SQLite snapshots after successful probes (desktop app). CLI uses separate JSONL.
//!
//! Storage stays Windows-owned; retention boundaries and verified history-identity validation
//! come from the shared engine accounting rules.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

use rusqlite::{Connection, params};
use serde::Serialize;

use crate::plugin_engine::runtime::PluginOutput;
use crate::usage_metrics::{NormalizedMetrics, NormalizedMetricsMapper};

const DEBOUNCE_PER_INSTANCE: Duration = Duration::from_secs(32);
const MAX_ROWS: i64 = 12_000;

// Keep a bounded process-local cache even if many account IDs are used over
// time. Never evict an active writer; only old completed entries can be retired.
const MAX_DEBOUNCE_ENTRIES: usize = 1024;
type DebounceKey = (PathBuf, String);

enum DebounceEntry {
    Pending(Arc<()>),
    Recorded(Instant),
}

#[derive(Default)]
struct DebounceTracker {
    entries: HashMap<DebounceKey, DebounceEntry>,
}

impl DebounceTracker {
    fn reserve(&mut self, key: DebounceKey, now: Instant) -> Option<Arc<()>> {
        self.entries.retain(|_, entry| match entry {
            DebounceEntry::Pending(_) => true,
            DebounceEntry::Recorded(at) => {
                now.saturating_duration_since(*at) < DEBOUNCE_PER_INSTANCE
            }
        });
        if self.entries.contains_key(&key) {
            return None;
        }
        if self.entries.len() >= MAX_DEBOUNCE_ENTRIES {
            // Record the new account rather than losing its snapshot. If the
            // cache is full, evict the oldest completed reservation only.
            let oldest = self
                .entries
                .iter()
                .filter_map(|(key, entry)| match entry {
                    DebounceEntry::Recorded(at) => Some((key, at)),
                    DebounceEntry::Pending(_) => None,
                })
                .min_by_key(|(_, at)| *at)
                .map(|(key, _)| key.clone())?;
            self.entries.remove(&oldest);
        }
        let generation = Arc::new(());
        self.entries
            .insert(key, DebounceEntry::Pending(generation.clone()));
        Some(generation)
    }

    fn finish(&mut self, key: &DebounceKey, generation: &Arc<()>, recorded_at: Option<Instant>) {
        let Some(DebounceEntry::Pending(current)) = self.entries.get(key) else {
            return;
        };
        if !Arc::ptr_eq(current, generation) {
            return;
        }
        match recorded_at {
            Some(at) => {
                self.entries
                    .insert(key.clone(), DebounceEntry::Recorded(at));
            }
            None => {
                self.entries.remove(key);
            }
        }
    }
}

static DEBOUNCE_LAST: LazyLock<Mutex<DebounceTracker>> = LazyLock::new(Mutex::default);

/// An exclusive reservation for an account's snapshot. Its generation prevents
/// an obsolete failure from removing a newer reservation. Dropping on any
/// error or unwind permits the next probe to retry.
struct DebounceReservation {
    key: DebounceKey,
    generation: Arc<()>,
    recorded_at: Option<Instant>,
}

impl DebounceReservation {
    fn reserve(app_data_dir: &Path, instance_id: &str) -> Option<Self> {
        let key = (app_data_dir.to_path_buf(), instance_id.to_owned());
        let generation = DEBOUNCE_LAST
            .lock()
            .expect("usage history debounce mutex poisoned")
            .reserve(key.clone(), Instant::now())?;
        Some(Self {
            key,
            generation,
            recorded_at: None,
        })
    }

    fn record_success(&mut self) {
        self.recorded_at = Some(Instant::now());
    }
}

impl Drop for DebounceReservation {
    fn drop(&mut self) {
        // A panic during I/O cannot leave a permanent pending entry.
        DEBOUNCE_LAST
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .finish(&self.key, &self.generation, self.recorded_at);
    }
}

pub fn usage_history_db_path(app_data_dir: &Path) -> PathBuf {
    app_data_dir.join("usage_history.sqlite3")
}

fn read_settings_json(app_data_dir: &Path) -> Option<serde_json::Value> {
    let bytes = crate::usage_snapshot::read_valid_settings_bytes(app_data_dir).ok()??;
    serde_json::from_slice(&bytes).ok()
}

/// Reads Tauri `settings.json` in app data (same file as the desktop settings store).
pub fn persist_usage_history_enabled(app_data_dir: &Path) -> bool {
    read_settings_json(app_data_dir)
        .and_then(|v| v.get("persistUsageHistory").and_then(|x| x.as_bool()))
        .unwrap_or(false)
}

fn retention_days_from_settings(settings: Option<&serde_json::Value>) -> u32 {
    settings
        .and_then(|v| v.get("usageHistoryRetentionDays").and_then(|x| x.as_u64()))
        .map(|n| n.min(3650) as u32)
        .unwrap_or(90)
}

/// Days to keep history rows (`0` = no age-based prune; row cap still applies).
pub fn usage_history_retention_days(app_data_dir: &Path) -> u32 {
    retention_days_from_settings(read_settings_json(app_data_dir).as_ref())
}

fn prune_with_conn(conn: &Connection, days: u32) -> rusqlite::Result<()> {
    prune_with_conn_at(conn, days, chrono::Local::now())
}

fn prune_with_conn_at<Tz: chrono::TimeZone>(
    conn: &Connection,
    days: u32,
    now: chrono::DateTime<Tz>,
) -> rusqlite::Result<()> {
    if days == 0 {
        return Ok(());
    }
    let cutoff_ms = now.timestamp_millis() - i64::from(days) * 86_400_000;
    conn.execute(
        "DELETE FROM usage_history WHERE captured_at_ms < ?1",
        [cutoff_ms],
    )?;
    if let Some(cutoff) = daily_cutoff_at(days, now.date_naive()) {
        conn.execute("DELETE FROM usage_daily WHERE day_key < ?1", [cutoff])?;
    }
    Ok(())
}

pub fn prune_by_retention(app_data_dir: &Path) -> rusqlite::Result<()> {
    prune_by_retention_at(app_data_dir, chrono::Local::now())
}

fn prune_by_retention_at<Tz: chrono::TimeZone>(
    app_data_dir: &Path,
    now: chrono::DateTime<Tz>,
) -> rusqlite::Result<()> {
    let days = usage_history_retention_days(app_data_dir);
    if days == 0 {
        return Ok(());
    }
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(());
    }
    let conn = Connection::open(&path)?;
    init_schema(&conn)?;
    prune_with_conn_at(&conn, days, now)
}

/// Scanners store local calendar days, including over daylight saving transitions.
pub(crate) fn daily_cutoff(days: u32) -> Option<String> {
    daily_cutoff_at(days, chrono::Local::now().date_naive())
}

fn daily_cutoff_at(days: u32, today: chrono::NaiveDate) -> Option<String> {
    quotabar_engine::accounting::retention_day_cutoff(days, today)
}

pub fn init_schema(conn: &Connection) -> rusqlite::Result<()> {
    conn.busy_timeout(Duration::from_secs(5))?;
    conn.execute_batch(
        r"
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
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
        CREATE TABLE IF NOT EXISTS usage_daily (
            instance_id TEXT NOT NULL,
            day_key TEXT NOT NULL,
            display_name TEXT NOT NULL,
            total_tokens INTEGER,
            input_tokens INTEGER,
            output_tokens INTEGER,
            cost_usd REAL,
            source TEXT NOT NULL DEFAULT 'ccusage',
            models_json TEXT,
            cost_incomplete INTEGER NOT NULL DEFAULT 0,
            ingested_at_ms INTEGER NOT NULL,
            PRIMARY KEY (instance_id, day_key)
        );
        CREATE INDEX IF NOT EXISTS idx_usage_daily_instance_day
            ON usage_daily(instance_id, day_key DESC);
        CREATE INDEX IF NOT EXISTS idx_usage_daily_day_instance
            ON usage_daily(day_key DESC, instance_id);
        ",
    )?;
    // Old installations keep their daily totals. Only take a write lock for
    // migration, then recheck in case a concurrent reader migrated first.
    let columns = || -> rusqlite::Result<Vec<String>> {
        let mut stmt = conn.prepare("PRAGMA table_info(usage_daily)")?;
        stmt.query_map([], |row| row.get(1))?.collect()
    };
    let additions = [
        ("source", "TEXT NOT NULL DEFAULT 'ccusage'"),
        ("models_json", "TEXT"),
        ("cost_incomplete", "INTEGER NOT NULL DEFAULT 0"),
    ];
    let existing = columns()?;
    if additions
        .iter()
        .any(|(name, _)| !existing.iter().any(|col| col == name))
    {
        let tx =
            rusqlite::Transaction::new_unchecked(conn, rusqlite::TransactionBehavior::Immediate)?;
        let existing = columns()?;
        for (name, kind) in additions {
            if !existing.iter().any(|col| col == name) {
                tx.execute(
                    &format!("ALTER TABLE usage_daily ADD COLUMN {name} {kind}"),
                    [],
                )?;
            }
        }
        tx.commit()?;
    }
    Ok(())
}

/// Append one normalized row after a successful probe. Skips if debounce window not elapsed.
pub fn append_probe_snapshot(app_data_dir: &Path, output: &PluginOutput) -> rusqlite::Result<()> {
    let settings = read_settings_json(app_data_dir);
    let enabled = settings
        .as_ref()
        .and_then(|v| v.get("persistUsageHistory").and_then(|x| x.as_bool()))
        .unwrap_or(false);
    if !enabled {
        return Ok(());
    }
    // A registered Codex home can still supply measured tokens after sign-in
    // expires. It has no live limit. Recording zero here would invent 100%
    // remaining quota and debounce the first successful sign-in.
    if output.provider_id.split(':').next() == Some("codex")
        && output.warning.is_some()
        && !output.lines.iter().any(|line| {
            matches!(
                line,
                crate::plugin_engine::runtime::MetricLine::Progress { .. }
            )
        })
    {
        return Ok(());
    }
    let Some(mut reservation) = DebounceReservation::reserve(app_data_dir, &output.provider_id)
    else {
        return Ok(());
    };

    let path = usage_history_db_path(app_data_dir);
    let mut conn = Connection::open(&path)?;
    init_schema(&conn)?;

    let m = NormalizedMetricsMapper::from_output(output);
    let now_ms: i64 = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0);

    // The row and row-cap trim are one commit. Otherwise a failed trim
    // could leave an inserted row behind and a subsequent retry duplicate it.
    let transaction = conn.transaction()?;
    insert_row(&transaction, output, &m, now_ms)?;
    trim_old_rows(&transaction)?;
    transaction.commit()?;
    reservation.record_success();
    drop(reservation);
    let _ = prune_with_conn(&conn, retention_days_from_settings(settings.as_ref()));
    Ok(())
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
    let n: i64 = conn.query_row("SELECT COUNT(*) FROM usage_history", [], |r| r.get(0))?;
    if n <= MAX_ROWS {
        return Ok(());
    }
    let delete_n = n - MAX_ROWS;
    conn.execute(
        "DELETE FROM usage_history WHERE id IN (
            SELECT id FROM usage_history ORDER BY captured_at_ms ASC LIMIT ?1
        )",
        [delete_n],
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
    let retention_days = usage_history_retention_days(app_data_dir);
    if !persist_usage_history_enabled(app_data_dir) {
        return Ok(HistoryInsightsSummary {
            generated_at_ms,
            retention_days,
            tightest: vec![],
        });
    }
    let rows = list_recent(app_data_dir, 500)?;
    let mut latest_by_instance: std::collections::HashMap<String, UsageHistoryRow> =
        std::collections::HashMap::new();
    for row in rows {
        latest_by_instance
            .entry(row.instance_id.clone())
            .and_modify(|prev| {
                if row.captured_at_ms > prev.captured_at_ms {
                    *prev = row.clone();
                }
            })
            .or_insert(row);
    }
    let mut tightest: Vec<HistoryInsightTightest> = latest_by_instance
        .into_values()
        .map(|r| HistoryInsightTightest {
            remaining_percent: (100.0 - r.primary_percent).clamp(0.0, 100.0),
            instance_id: r.instance_id,
            display_name: r.display_name,
            primary_percent: r.primary_percent,
            captured_at_ms: r.captured_at_ms,
            reset_time: r.reset_time,
        })
        .collect();
    tightest.sort_by(|a, b| {
        a.primary_percent
            .partial_cmp(&b.primary_percent)
            .unwrap_or(std::cmp::Ordering::Equal)
            .reverse()
    });
    tightest.truncate(limit.max(1).min(20) as usize);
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
mod tests {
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
    fn expired_codex_home_does_not_record_fake_limits_or_debounce_sign_in() {
        let dir = tempfile::tempdir().unwrap();
        write_settings(dir.path(), true);
        let online = sample_output("codex:signin-test");
        let mut local = online.clone();
        local.lines.clear();
        local.warning = Some("Local history only".into());
        append_probe_snapshot(dir.path(), &local).unwrap();
        assert!(list_recent(dir.path(), 10).unwrap().is_empty());
        append_probe_snapshot(dir.path(), &online).unwrap();
        let rows = list_recent(dir.path(), 10).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].primary_percent, 40.0);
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
    fn failed_snapshot_write_does_not_consume_debounce_window() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let out = sample_output("fixture-retry-instance");
        let path = usage_history_db_path(dir.path());
        std::fs::create_dir(&path).unwrap();
        assert!(append_probe_snapshot(dir.path(), &out).is_err());
        std::fs::remove_dir(&path).unwrap();
        append_probe_snapshot(dir.path(), &out).unwrap();
        assert_eq!(list_recent(dir.path(), 10).unwrap().len(), 1);
    }

    #[test]
    fn independent_app_data_directories_do_not_share_debounce() {
        let first = tempfile::tempdir().expect("tempdir");
        let second = tempfile::tempdir().expect("tempdir");
        write_settings(first.path(), true);
        write_settings(second.path(), true);
        let out = sample_output("fixture-same-instance");
        append_probe_snapshot(first.path(), &out).unwrap();
        append_probe_snapshot(second.path(), &out).unwrap();
        assert_eq!(list_recent(first.path(), 10).unwrap().len(), 1);
        assert_eq!(list_recent(second.path(), 10).unwrap().len(), 1);
    }

    #[test]
    fn failed_row_cap_trim_rolls_back_new_snapshot_before_retry() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        init_schema(&conn).unwrap();
        let now = chrono::Utc::now().timestamp_millis();
        conn.execute(
            "WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM seq WHERE x < ?1)
             INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
             SELECT 'fixture-old', ?2, 'Test', 50 FROM seq",
            params![MAX_ROWS, now - 1],
        )
        .unwrap();
        conn.execute_batch(
            "CREATE TRIGGER fixture_trim_failure BEFORE DELETE ON usage_history
             BEGIN SELECT RAISE(FAIL, 'synthetic trim failure'); END;",
        )
        .unwrap();
        let out = sample_output("fixture-trim-retry");
        assert!(append_probe_snapshot(dir.path(), &out).is_err());
        let count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM usage_history WHERE instance_id = 'fixture-trim-retry'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 0, "failed trim must not leave a committed snapshot");
        conn.execute_batch("DROP TRIGGER fixture_trim_failure")
            .unwrap();
        append_probe_snapshot(dir.path(), &out).unwrap();
        let count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM usage_history WHERE instance_id = 'fixture-trim-retry'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 1);
        let total: i64 = conn
            .query_row("SELECT COUNT(*) FROM usage_history", [], |r| r.get(0))
            .unwrap();
        assert_eq!(total, MAX_ROWS);
    }

    #[test]
    fn debounce_reservation_excludes_concurrent_writers_and_ignores_stale_completion() {
        let mut tracker = DebounceTracker::default();
        let now = Instant::now();
        let key = (PathBuf::from("fixture-data"), "fixture-account".to_string());
        let first = tracker.reserve(key.clone(), now).unwrap();
        let later = now + DEBOUNCE_PER_INSTANCE * 2;
        // A slow SQLite write remains exclusive even after the regular interval.
        assert!(tracker.reserve(key.clone(), later).is_none());
        tracker.finish(&key, &first, None);
        let second = tracker.reserve(key.clone(), later).unwrap();
        tracker.finish(&key, &first, None);
        assert!(tracker.reserve(key.clone(), later).is_none());
        tracker.finish(&key, &second, Some(later));
        assert!(tracker.reserve(key.clone(), later).is_none());
        assert!(
            tracker
                .reserve(key, later + DEBOUNCE_PER_INSTANCE)
                .is_some()
        );
    }

    #[test]
    fn debounce_cache_is_bounded_without_evicting_pending_writes() {
        let mut tracker = DebounceTracker::default();
        let now = Instant::now();
        let pending = (PathBuf::from("fixture-data"), "fixture-active".to_string());
        let _active = tracker.reserve(pending.clone(), now).unwrap();
        for i in 0..MAX_DEBOUNCE_ENTRIES * 2 {
            let key = (PathBuf::from("fixture-data"), format!("fixture-{i}"));
            let token = tracker.reserve(key.clone(), now).unwrap();
            tracker.finish(&key, &token, Some(now));
        }
        assert_eq!(tracker.entries.len(), MAX_DEBOUNCE_ENTRIES);
        assert!(
            tracker
                .reserve(pending, now + DEBOUNCE_PER_INSTANCE * 2)
                .is_none()
        );
        assert_eq!(
            tracker.entries.len(),
            1,
            "expired completed entries are pruned"
        );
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
    fn daily_retention_uses_local_calendar_boundary_not_utc_day() {
        // Local December 28 is a different UTC date in each case.
        for stamp in ["2026-12-28T20:00:00-08:00", "2026-12-28T04:00:00+09:00"] {
            let now = chrono::DateTime::parse_from_rfc3339(stamp).unwrap();
            let dir = tempfile::tempdir().unwrap();
            write_settings_with_retention(dir.path(), true, 1);
            let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
            init_schema(&conn).unwrap();
            for day in ["2026-12-26", "2026-12-27", "2026-12-28"] {
                conn.execute(
                    "INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, ingested_at_ms)
                     VALUES ('fixture-local', ?1, 'Test', 42, 0)",
                    [day],
                )
                .unwrap();
            }
            let instant_cutoff = now.timestamp_millis() - 86_400_000;
            for stamp in [instant_cutoff - 1, instant_cutoff] {
                conn.execute(
                    "INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
                     VALUES ('fixture-local', ?1, 'Test', 50)",
                    [stamp],
                )
                .unwrap();
            }
            prune_by_retention_at(dir.path(), now).unwrap();
            let days: Vec<_> = crate::usage_daily::list_all(dir.path())
                .unwrap()
                .into_iter()
                .map(|row| row.day_key)
                .collect();
            assert_eq!(days, ["2026-12-28", "2026-12-27"], "{stamp}");
            let snapshots = list_recent(dir.path(), 10).unwrap();
            assert_eq!(
                snapshots.len(),
                1,
                "snapshot cutoff remains exact elapsed time"
            );
            assert_eq!(snapshots[0].captured_at_ms, instant_cutoff);
        }
    }

    #[test]
    fn legacy_schema_migrates_rows_without_data_loss() {
        let dir = tempfile::tempdir().unwrap();
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        conn.execute_batch(
            "CREATE TABLE usage_daily (
                instance_id TEXT NOT NULL, day_key TEXT NOT NULL, display_name TEXT NOT NULL,
                total_tokens INTEGER, input_tokens INTEGER, output_tokens INTEGER,
                cost_usd REAL, ingested_at_ms INTEGER NOT NULL,
                PRIMARY KEY(instance_id, day_key));
             INSERT INTO usage_daily VALUES
                ('codex','2026-05-01','Codex',9007199254740993,600,400,3.25,1);",
        )
        .unwrap();
        init_schema(&conn).unwrap();
        init_schema(&conn).unwrap();
        let rows = crate::usage_daily::list_all(dir.path()).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].total_tokens, Some(9_007_199_254_740_993));
        assert_eq!(rows[0].cost_usd, Some(3.25));
        assert_eq!(rows[0].source, "ccusage");
        assert!(!rows[0].cost_incomplete);
        let raw = crate::usage_daily::list_all_raw(dir.path()).unwrap();
        assert_eq!(raw[0].total_tokens.as_deref(), Some("9007199254740993"));
        assert_eq!(raw[0].ingested_at_ms, "1");
    }

    #[test]
    fn history_settings_fall_back_to_a_valid_backup() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("settings.json"), b"{broken").unwrap();
        std::fs::write(
            dir.path().join("settings.json.bak"),
            r#"{"persistUsageHistory":true,"usageHistoryRetentionDays":7}"#,
        )
        .unwrap();
        assert!(persist_usage_history_enabled(dir.path()));
        assert_eq!(usage_history_retention_days(dir.path()), 7);
    }

    #[test]
    fn zero_retention_keeps_old_daily_rows_and_snapshots() {
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-28T20:00:00-08:00").unwrap();
        let dir = tempfile::tempdir().unwrap();
        write_settings_with_retention(dir.path(), true, 0);
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        init_schema(&conn).unwrap();
        conn.execute(
            "INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, ingested_at_ms)
             VALUES ('fixture-local', '2025-01-01', 'Test', 42, 0)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO usage_history (instance_id, captured_at_ms, display_name, primary_percent)
             VALUES ('fixture-local', 0, 'Test', 50)",
            [],
        )
        .unwrap();
        prune_by_retention_at(dir.path(), now).unwrap();
        assert_eq!(crate::usage_daily::list_all(dir.path()).unwrap().len(), 1);
        assert_eq!(list_recent(dir.path(), 10).unwrap().len(), 1);
    }
}

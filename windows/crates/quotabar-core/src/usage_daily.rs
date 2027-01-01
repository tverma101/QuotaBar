//! Daily token rows ingested from native local CLI log scanners. Same SQLite DB as usage history.
//!
//! This is a thin SQLite adapter: day-key normalization, retention cutoffs, model breakdown
//! validation, and daily merge semantics live in `quotabar_engine::accounting` (`history`).
//! The SQL projection is an indexed read optimization; `usage_daily::parity_tests` proves it
//! matches the shared engine `canonicalize_history_rows` fixture.

use std::path::Path;

use rusqlite::{Connection, OptionalExtension, params};
use serde::Deserialize;

use crate::usage_history::{
    daily_cutoff, init_schema, persist_usage_history_enabled, usage_history_db_path,
    usage_history_retention_days,
};

#[cfg(test)]
mod model_tests;
mod models;
#[cfg(test)]
mod parity_tests;
pub use models::DailyModel;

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
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub cost_incomplete: bool,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<DailyModel>,
    pub source: String,
    pub ingested_at_ms: i64,
}

/// Raw export crosses a JavaScript boundary; decimal strings preserve every stored i64,
/// including values outside Number.MAX_SAFE_INTEGER. Ordinary dashboard rows remain unchanged.
#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RawUsageDailyRow {
    pub instance_id: String,
    pub day_key: String,
    pub display_name: String,
    pub total_tokens: Option<String>,
    pub input_tokens: Option<String>,
    pub output_tokens: Option<String>,
    pub cost_usd: Option<f64>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub cost_incomplete: bool,
    pub source: String,
    pub ingested_at_ms: String,
}

impl From<UsageDailyRow> for RawUsageDailyRow {
    fn from(row: UsageDailyRow) -> Self {
        Self {
            instance_id: row.instance_id,
            day_key: row.day_key,
            display_name: row.display_name,
            total_tokens: row.total_tokens.map(|n| n.to_string()),
            input_tokens: row.input_tokens.map(|n| n.to_string()),
            output_tokens: row.output_tokens.map(|n| n.to_string()),
            cost_usd: row.cost_usd,
            cost_incomplete: row.cost_incomplete,
            source: row.source,
            ingested_at_ms: row.ingested_at_ms.to_string(),
        }
    }
}

#[derive(Debug, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageDailyExport {
    pub projected: Vec<UsageDailyRow>,
    pub original: Vec<RawUsageDailyRow>,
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
    #[serde(rename = "costUSD")]
    legacy_cost_usd: Option<f64>,
    total_cost: Option<f64>,
    #[serde(default)]
    cost_incomplete: Option<bool>,
    #[serde(default)]
    models: serde_json::Value,
}

fn normalize_day_key(raw: &str) -> Option<String> {
    quotabar_engine::accounting::normalize_history_day_key(raw)
}

fn entry_cost(entry: &DailyEntry) -> Option<f64> {
    [entry.cost_usd, entry.legacy_cost_usd, entry.total_cost]
        .into_iter()
        .flatten()
        .find(|v| v.is_finite() && *v >= 0.0)
}

/// Plugins call via `host.usageDaily.ingest` after a successful local log scan.
pub fn ingest_json(
    app_data_dir: &Path,
    instance_id: &str,
    payload_json: &str,
) -> rusqlite::Result<bool> {
    if !persist_usage_history_enabled(app_data_dir) {
        return Ok(false);
    }

    let payload: IngestPayload = match serde_json::from_str(payload_json) {
        Ok(v) => v,
        Err(e) => {
            log::warn!(
                "[plugin:{}] usageDaily.ingest invalid JSON: {}",
                instance_id,
                e
            );
            return Ok(false);
        }
    };

    if payload.daily.is_empty() {
        return Ok(false);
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

    let cutoff = daily_cutoff(usage_history_retention_days(app_data_dir));
    let now_ms: i64 = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0);

    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let mut read = tx.prepare_cached(
        "SELECT display_name, total_tokens, input_tokens, output_tokens, cost_usd, source,
                ingested_at_ms, models_json, cost_incomplete
         FROM usage_daily WHERE instance_id = ?1 AND day_key = ?2",
    )?;
    let mut insert = tx.prepare_cached(
        "INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, input_tokens,
            output_tokens, cost_usd, source, ingested_at_ms, models_json, cost_incomplete)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
    )?;
    let mut update = tx.prepare_cached(
        "UPDATE usage_daily SET display_name = ?1, total_tokens = ?2, input_tokens = ?3,
            output_tokens = ?4, cost_usd = ?5, source = ?6, ingested_at_ms = ?7,
            models_json = ?8, cost_incomplete = ?9 WHERE instance_id = ?10 AND day_key = ?11",
    )?;
    let mut changed = false;
    for entry in &payload.daily {
        let Some(day_key) = normalize_day_key(&entry.date) else {
            continue;
        };
        if cutoff.as_ref().is_some_and(|first| day_key < *first) {
            continue;
        }
        let detail = models::validated(&entry.models, entry.total_tokens);
        let incomplete = entry.cost_incomplete.unwrap_or(false)
            || detail.iter().any(|model| model.cost_incomplete);
        let json = if detail.is_empty() {
            None
        } else {
            Some(
                serde_json::to_string(&detail)
                    .map_err(|err| rusqlite::Error::ToSqlConversionFailure(Box::new(err)))?,
            )
        };
        let existing = read
            .query_row(params![instance_id, day_key], |row| {
                Ok(quotabar_engine::accounting::HistoryDailyObservation {
                    display_name: row.get(0)?,
                    total_tokens: row.get(1)?,
                    input_tokens: row.get(2)?,
                    output_tokens: row.get(3)?,
                    cost_usd: row.get(4)?,
                    source: row.get(5)?,
                    ingested_at_ms: row.get(6)?,
                    models_json: row.get(7)?,
                    cost_incomplete: row.get(8)?,
                })
            })
            .optional()?;
        let incoming = quotabar_engine::accounting::HistoryDailyObservation {
            display_name: display_name.clone(),
            total_tokens: entry.total_tokens,
            input_tokens: entry.input_tokens,
            output_tokens: entry.output_tokens,
            cost_usd: entry_cost(entry),
            source: source.clone(),
            ingested_at_ms: now_ms,
            models_json: json,
            cost_incomplete: incomplete,
        };
        let merged =
            quotabar_engine::accounting::merge_daily_observation(existing.as_ref(), &incoming);
        if !merged.changed {
            continue;
        }
        let row = merged.row;
        if existing.is_some() {
            update.execute(params![
                row.display_name,
                row.total_tokens,
                row.input_tokens,
                row.output_tokens,
                row.cost_usd,
                row.source,
                row.ingested_at_ms,
                row.models_json,
                row.cost_incomplete,
                instance_id,
                day_key,
            ])?;
        } else {
            insert.execute(params![
                instance_id,
                day_key,
                row.display_name,
                row.total_tokens,
                row.input_tokens,
                row.output_tokens,
                row.cost_usd,
                row.source,
                row.ingested_at_ms,
                row.models_json,
                row.cost_incomplete,
            ])?;
        }
        changed = true;
    }
    drop(read);
    drop(insert);
    drop(update);
    tx.commit()?;
    Ok(changed)
}

pub fn list_recent(
    app_data_dir: &Path,
    limit: u32,
    instance_id: Option<&str>,
) -> rusqlite::Result<Vec<UsageDailyRow>> {
    list_rows(app_data_dir, i64::from(limit.clamp(1, 500)), instance_id)
}

// The two bundled Antigravity cards historically scanned the same machine-local roots.
// Keep original rows intact. For a given day choose one coherent measured observation, not
// an addition of overlapping aggregates. A disagreement cannot establish the union of receipts;
// the largest measured observation is a lower bound, and retains its original split and cost.
static CANONICAL_DAILY_CTE: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
    format!(
        r"
WITH antigravity_local AS (
    SELECT * FROM usage_daily
    WHERE instance_id IN ('antigravity', 'antigravity-cli')
       OR (source = 'local_logs' AND (
           substr(instance_id, 1, 16) = 'antigravity-cli:'
           OR substr(instance_id, 1, 12) = 'antigravity:'
       ))
), ranked_antigravity AS (
    SELECT *, ROW_NUMBER() OVER (
        PARTITION BY day_key
        ORDER BY total_tokens DESC NULLS LAST, ingested_at_ms DESC, instance_id ASC
    ) AS rank,
    CASE WHEN MIN(total_tokens) OVER day_partition IS NOT MAX(total_tokens) OVER day_partition
          OR COUNT(total_tokens) OVER day_partition NOT IN (0, COUNT(*) OVER day_partition)
          OR MIN(input_tokens) OVER day_partition IS NOT MAX(input_tokens) OVER day_partition
          OR COUNT(input_tokens) OVER day_partition NOT IN (0, COUNT(*) OVER day_partition)
          OR MIN(output_tokens) OVER day_partition IS NOT MAX(output_tokens) OVER day_partition
          OR COUNT(output_tokens) OVER day_partition NOT IN (0, COUNT(*) OVER day_partition)
          OR MIN(cost_usd) OVER day_partition IS NOT MAX(cost_usd) OVER day_partition
          OR COUNT(cost_usd) OVER day_partition NOT IN (0, COUNT(*) OVER day_partition)
          OR MIN(source) OVER day_partition IS NOT MAX(source) OVER day_partition THEN 1 ELSE 0 END AS differs
    FROM antigravity_local WINDOW day_partition AS (PARTITION BY day_key)
), projected_daily AS (
    SELECT 'antigravity' AS instance_id, a.day_key, 'Antigravity' AS display_name,
           a.total_tokens, a.input_tokens, a.output_tokens, a.cost_usd,
           CASE WHEN a.differs THEN '{overlap}' ELSE a.source END AS source,
           a.ingested_at_ms, a.cost_incomplete, a.models_json
    FROM ranked_antigravity a WHERE a.rank = 1
    UNION ALL
    SELECT instance_id, day_key, display_name, total_tokens, input_tokens,
           output_tokens, cost_usd, source, ingested_at_ms, cost_incomplete, models_json
    FROM usage_daily
    WHERE NOT (instance_id IN ('antigravity', 'antigravity-cli')
        OR (source = 'local_logs' AND (
           substr(instance_id, 1, 16) = 'antigravity-cli:'
           OR substr(instance_id, 1, 12) = 'antigravity:'
       )))
)
",
        overlap = quotabar_engine::accounting::ANTIGRAVITY_LEGACY_OVERLAP_SOURCE
    )
});

const DAILY_COLUMNS: &str = "instance_id, day_key, display_name, total_tokens, input_tokens,
                             output_tokens, cost_usd, source, ingested_at_ms";

/// Read every provider's rows from the newest `days` recorded days, so many providers
/// cannot push whole days out of a summary the way a row limit can.
pub fn list_recent_days(app_data_dir: &Path, days: u32) -> rusqlite::Result<Vec<UsageDailyRow>> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(vec![]);
    }
    let conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let sql = format!(
        "{} SELECT {DAILY_COLUMNS}, cost_incomplete, NULL
         FROM projected_daily WHERE day_key IN (
             SELECT DISTINCT day_key FROM projected_daily ORDER BY day_key DESC LIMIT ?1
         )
         ORDER BY day_key DESC, instance_id ASC",
        CANONICAL_DAILY_CTE.as_str(),
    );
    let mut stmt = conn.prepare_cached(&sql)?;
    let rows = stmt.query_map([days], map_daily_row)?;
    rows.collect()
}

/// Read retained daily totals for the dedicated History screen.
pub fn list_all(app_data_dir: &Path) -> rusqlite::Result<Vec<UsageDailyRow>> {
    // SQLite treats a negative LIMIT as unbounded.
    let mut rows = list_rows(app_data_dir, -1, None)?;
    resolve_freebuff_names(app_data_dir, &mut rows);
    Ok(rows)
}

fn resolve_freebuff_names(app_data_dir: &Path, rows: &mut [UsageDailyRow]) {
    let has_freebuff_models = rows.iter().any(|row| {
        (row.instance_id == "freebuff" || row.instance_id.starts_with("freebuff:"))
            && !row.models.is_empty()
    });
    if has_freebuff_models {
        let catalog = crate::freebuff_model_catalog::FreebuffModelCatalog::load(app_data_dir);
        if !catalog.is_empty() {
            for row in rows {
                if row.instance_id == "freebuff" || row.instance_id.starts_with("freebuff:") {
                    for model in &mut row.models {
                        model.display_name = catalog.resolve(&model.name);
                    }
                }
            }
        }
    }
}

/// Read original stored observations for a lossless export, without the display projection.
pub fn list_all_raw(app_data_dir: &Path) -> rusqlite::Result<Vec<RawUsageDailyRow>> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(vec![]);
    }
    let conn = Connection::open(&path)?;
    init_schema(&conn)?;
    read_raw_rows(&conn)
}

fn read_raw_rows(conn: &Connection) -> rusqlite::Result<Vec<RawUsageDailyRow>> {
    let sql = format!(
        "SELECT {DAILY_COLUMNS}, cost_incomplete, NULL FROM usage_daily ORDER BY day_key DESC, instance_id ASC"
    );
    let mut stmt = conn.prepare_cached(&sql)?;
    let rows = stmt.query_map([], |row| map_daily_row(row).map(RawUsageDailyRow::from))?;
    rows.collect()
}

/// Both daily exports use the same read transaction, even if a refresh writes between queries.
pub fn list_all_export(app_data_dir: &Path) -> rusqlite::Result<UsageDailyExport> {
    let path = usage_history_db_path(app_data_dir);
    if !path.exists() {
        return Ok(UsageDailyExport {
            projected: vec![],
            original: vec![],
        });
    }
    let mut conn = Connection::open(&path)?;
    init_schema(&conn)?;
    let tx = conn.transaction()?;
    let mut projected = {
        let sql = format!(
            "{} SELECT {DAILY_COLUMNS}, cost_incomplete, models_json
                          FROM projected_daily ORDER BY day_key DESC, instance_id ASC",
            CANONICAL_DAILY_CTE.as_str()
        );
        let mut stmt = tx.prepare_cached(&sql)?;
        let rows = stmt.query_map([], map_daily_row)?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let original = read_raw_rows(&tx)?;
    tx.commit()?;
    resolve_freebuff_names(app_data_dir, &mut projected);
    Ok(UsageDailyExport {
        projected,
        original,
    })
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
        // The retired base CLI ID remains a compatibility alias.
        let id = if id == "antigravity-cli" {
            "antigravity"
        } else {
            id
        };
        let sql = format!(
            "{} SELECT {DAILY_COLUMNS}, 0, NULL
             FROM projected_daily WHERE instance_id = ?1
             ORDER BY day_key DESC LIMIT ?2",
            CANONICAL_DAILY_CTE.as_str(),
        );
        let mut stmt = conn.prepare_cached(&sql)?;
        let rows = stmt.query_map(params![id, limit], map_daily_row)?;
        for row in rows {
            out.push(row?);
        }
    } else {
        // Only the desktop History view requests detail. The loopback API
        // continues to serve the original aggregate-only response.
        let detail = if limit < 0 {
            "cost_incomplete, models_json"
        } else {
            "0, NULL"
        };
        let sql = format!(
            "{} SELECT {DAILY_COLUMNS}, {detail}
             FROM projected_daily ORDER BY day_key DESC, instance_id ASC LIMIT ?1",
            CANONICAL_DAILY_CTE.as_str(),
        );
        let mut stmt = conn.prepare_cached(&sql)?;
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
        cost_incomplete: r.get(9)?,
        models: models::decode(r.get_ref(10)?.as_str_or_null().map_err(|err| {
            rusqlite::Error::FromSqlConversionFailure(
                10,
                rusqlite::types::Type::Text,
                Box::new(err),
            )
        })?),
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
    fn antigravity_read_projection_deduplicates_without_rewriting_observations() {
        let dir = tempfile::tempdir().unwrap();
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        init_schema(&conn).unwrap();
        conn.execute_batch(
            "INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, input_tokens,
             output_tokens, cost_usd, source, ingested_at_ms) VALUES
             ('antigravity', '2026-12-29', 'Antigravity', 255, 200, 50, 0.12, 'local_logs', 1),
             ('antigravity-cli', '2026-12-29', 'Antigravity CLI', 255, 200, 50, 0.12, 'local_logs', 2),
             ('antigravity-cli:work', '2026-12-29', 'CLI work', 255, 200, 50, 0.12, 'local_logs', 3),
             ('antigravity:work', '2026-12-29', 'App work', 255, 200, 50, 0.12, 'local_logs', 3),
             ('antigravity', '2026-12-28', 'Antigravity', 200, 100, 100, 0.9, 'local_logs', 4),
             ('antigravity-cli', '2026-12-28', 'Antigravity CLI', 255, 200, 50, 0.12, 'local_logs', 3),
             ('antigravity-cli', '2026-12-27', 'Antigravity CLI', 99, 50, 49, 0.03, 'local_logs', 2),
             ('claude', '2026-12-29', 'Claude', 10, 5, 5, 1, 'local_logs', 1),
             ('antigravity-cli:other', '2026-12-29', 'Other source', 20, 10, 10, 0.5, 'other', 1);",
        ).unwrap();
        for _ in 0..2 {
            let all = list_all(dir.path()).unwrap();
            assert_eq!(all.len(), 5);
            let same = &all[0];
            assert_eq!(same.instance_id, "antigravity");
            assert_eq!(same.total_tokens, Some(255));
            assert_eq!(same.source, "local_logs");
            let differing = &all[3];
            assert_eq!(differing.instance_id, "antigravity");
            assert_eq!(differing.total_tokens, Some(255));
            assert_eq!(differing.input_tokens, Some(200));
            assert_eq!(differing.output_tokens, Some(50));
            assert_eq!(differing.cost_usd, Some(0.12));
            assert_eq!(differing.source, "antigravity_legacy_overlap");
            assert_eq!(all[4].total_tokens, Some(99));
            assert_eq!(list_recent(dir.path(), 1, None).unwrap().len(), 1);
            assert_eq!(
                list_recent(dir.path(), 50, Some("antigravity-cli"))
                    .unwrap()
                    .len(),
                3
            );
            assert_eq!(list_recent_days(dir.path(), 1).unwrap().len(), 3);
            let exported = list_all_export(dir.path()).unwrap();
            assert_eq!(exported.projected.len(), all.len());
            assert_eq!(exported.projected[0].total_tokens, all[0].total_tokens);
            let raw = exported.original;
            assert_eq!(raw.len(), 9);
            assert!(raw.iter().any(|row| row.instance_id == "antigravity:work"));
            assert!(
                raw.iter()
                    .any(|row| row.instance_id == "antigravity-cli" && row.day_key == "2026-12-29")
            );
            assert!(
                raw.iter()
                    .any(|row| row.instance_id == "antigravity-cli:other" && row.source == "other")
            );
        }
    }

    #[test]
    fn antigravity_mixed_sources_do_not_create_duplicate_canonical_days_or_invent_cost() {
        let dir = tempfile::tempdir().unwrap();
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        init_schema(&conn).unwrap();
        conn.execute_batch(
            "INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, input_tokens,
             output_tokens, cost_usd, source, ingested_at_ms) VALUES
             ('antigravity', '2026-12-29', 'Antigravity', 500, 400, 100, NULL, 'old_source', 1),
             ('antigravity-cli', '2026-12-29', 'Antigravity CLI', 255, 200, 50, 0.12, 'local_logs', 2),
             ('antigravity', '2026-12-28', 'Antigravity', 200, 150, 50, NULL, 'local_logs', 3),
             ('antigravity-cli', '2026-12-28', 'Antigravity CLI', 200, 100, 100, 0, 'local_logs', 4),
             ('antigravity-cli', '2026-12-27', 'Antigravity CLI', 99, 50, 49, 0.03, 'old_source', 2);",
        ).unwrap();
        let all = list_all(dir.path()).unwrap();
        assert_eq!(all.len(), 3);
        assert_eq!(all[0].total_tokens, Some(500));
        assert_eq!(all[0].cost_usd, None);
        assert_eq!(all[0].source, "antigravity_legacy_overlap");
        assert_eq!(all[1].total_tokens, Some(200));
        assert_eq!(all[1].input_tokens, Some(100));
        assert_eq!(all[1].cost_usd, Some(0.0));
        assert_eq!(all[1].source, "antigravity_legacy_overlap");
        assert_eq!(all[2].instance_id, "antigravity");
        assert_eq!(all[2].source, "old_source");
        assert_eq!(list_all_raw(dir.path()).unwrap().len(), 5);
    }

    #[test]
    fn raw_export_serializes_exact_wide_decimal_integers_and_nulls() {
        let dir = tempfile::tempdir().unwrap();
        let conn = Connection::open(usage_history_db_path(dir.path())).unwrap();
        init_schema(&conn).unwrap();
        conn.execute_batch("INSERT INTO usage_daily (instance_id, day_key, display_name, total_tokens, input_tokens,
             output_tokens, cost_usd, source, ingested_at_ms) VALUES
            ('antigravity-cli', '2026-12-29', 'Antigravity CLI', 9007199254740993,
             9007199254740992, NULL, 0, 'local_logs', 9007199254740995);").unwrap();
        let raw = list_all_raw(dir.path()).unwrap();
        let wire = serde_json::to_value(&raw[0]).unwrap();
        assert_eq!(wire["totalTokens"], "9007199254740993");
        assert_eq!(wire["inputTokens"], "9007199254740992");
        assert!(wire["outputTokens"].is_null());
        assert_eq!(wire["costUsd"], 0.0);
        assert_eq!(wire["ingestedAtMs"], "9007199254740995");
        assert_eq!(wire["instanceId"], "antigravity-cli");
        println!("RAW_FIXTURE: {}", serde_json::to_string(&raw[0]).unwrap());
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
        let dates_and_tokens: Vec<_> = rows
            .iter()
            .map(|r| (r.day_key.as_str(), r.total_tokens))
            .collect();
        assert_eq!(
            dates_and_tokens,
            [
                ("2026-03-04", Some(60)),
                ("2026-03-03", Some(50)),
                ("2026-03-02", Some(40)),
                ("2026-03-01", Some(30)),
                ("2024-12-31", Some(20)),
                ("2024-02-29", Some(10)),
            ]
        );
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
        let payload =
            r#"{"displayName":"Claude","daily":[{"date":"2026-05-01","totalTokens":100}]}"#;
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
        assert_eq!(
            std::fs::read_to_string(&external).unwrap(),
            external_payload
        );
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
    fn day_key_normalization_rejects_malformed_without_panicking() {
        assert_eq!(
            normalize_day_key(" 2026-05-01T12:00:00Z "),
            Some("2026-05-01".into())
        );
        assert_eq!(normalize_day_key("20260502"), Some("2026-05-02".into()));
        // Byte 10 falls inside the two-byte 'é'; slicing without the ASCII
        // check used to panic while parsing a plugin date.
        assert_eq!(normalize_day_key("2026-05-0é"), None);
        assert_eq!(normalize_day_key("2026/05/01"), Some("2026-05-01".into()));
        assert_eq!(normalize_day_key("not a date"), None);
        // Impossible calendar dates are rejected instead of polluting history.
        assert_eq!(normalize_day_key("2026-99-99"), None);
        assert_eq!(normalize_day_key("20260230"), None);
    }

    #[test]
    fn malformed_plugin_date_is_skipped_while_valid_days_ingest() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let payload = r#"{"daily":[{"date":"2026-05-0é","totalTokens":50},{"date":"2026-05-01","totalTokens":100}]}"#;
        ingest_json(dir.path(), "claude", payload).unwrap();
        let rows = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].day_key, "2026-05-01");
        assert_eq!(rows[0].total_tokens, Some(100));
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
        let may1 = rows
            .iter()
            .find(|r| r.day_key == "2026-05-01")
            .expect("may1");
        assert_eq!(may1.total_tokens, Some(100));
        assert!((may1.cost_usd.unwrap() - 1.5).abs() < f64::EPSILON);

        let payload2 = r#"{"daily":[{"date":"2026-05-01","totalTokens":150,"inputTokens":50,"outputTokens":100,"totalCost":2.0}]}"#;
        ingest_json(dir.path(), "claude", payload2).unwrap();
        let rows2 = list_recent(dir.path(), 10, Some("claude")).unwrap();
        assert_eq!(rows2.len(), 2);
        let updated = rows2
            .iter()
            .find(|r| r.day_key == "2026-05-01")
            .expect("updated");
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
        let partial_with_cost =
            r#"{"daily":[{"date":"2026-05-01","totalTokens":300,"totalCost":2.5}]}"#;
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
        let estimate =
            r#"{"source":"cursor_transcripts","daily":[{"date":"2026-05-01","totalTokens":3000}]}"#;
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
        let transcripts =
            r#"{"source":"cursor_transcripts","daily":[{"date":"2026-05-01","totalTokens":300}]}"#;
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
        let transcripts =
            r#"{"source":"cursor_transcripts","daily":[{"date":"2026-05-01","totalTokens":4000}]}"#;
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

        // A subsequent complete event projection may replace the day's value,
        // but it must never keep the prior billing attribution.
        ingest_json(dir.path(), "cursor", estimated).unwrap();
        let rows = list_recent(dir.path(), 10, Some("cursor")).unwrap();
        assert_eq!(rows[0].source, "cursor_events");
        assert_eq!(rows[0].cost_usd, Some(2.5));
        ingest_json(dir.path(), "cursor", transcripts).unwrap();
        assert_eq!(
            list_recent(dir.path(), 10, Some("cursor")).unwrap()[0].source,
            "cursor_events"
        );
    }

    #[test]
    fn daily_cost_incomplete_flag_is_persisted_and_merged() {
        let dir = tempfile::tempdir().expect("tempdir");
        write_settings(dir.path(), true);
        let incomplete = r#"{"daily":[{"date":"2026-05-01","totalTokens":100,"costIncomplete":true}]}"#;
        ingest_json(dir.path(), "claude", incomplete).unwrap();
        let rows = list_all(dir.path()).unwrap();
        assert!(rows[0].cost_incomplete);

        let complete = r#"{"daily":[{"date":"2026-05-01","totalTokens":150,"inputTokens":60,"outputTokens":90,"costUsd":2.0}]}"#;
        ingest_json(dir.path(), "claude", complete).unwrap();
        let rows = list_all(dir.path()).unwrap();
        assert!(!rows[0].cost_incomplete);
        assert_eq!(rows[0].input_tokens, Some(60));
        assert_eq!(rows[0].output_tokens, Some(90));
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
}

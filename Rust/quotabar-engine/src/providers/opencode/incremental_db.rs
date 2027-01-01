//! Persistent frozen-prefix + mutable-tail incremental SQLite fold for OpenCode's `session_message`
//! table.
//!
//! OpenCode stores full assistant message bodies (`data.content`, often several megabytes per row)
//! in `session_message.data`, so `opencode.db` routinely exceeds 2 GB. Every new message mutates
//! `opencode.db-wal` and invalidates the whole-database `FoldCheckpoint`. Without incremental
//! state, each WAL change forced a full-table scan across hundreds of megabytes of SQLite overflow
//! pages.
//!
//! This module keeps one compact per-database state in `ScanStore`:
//! - **Frozen prefix** (`rowid <= frozen_watermark`): pre-folded daily totals, 30-day rate totals,
//!   Go costs, anchor timestamp, and max row timestamp, verified via a single B-tree-only aggregate
//!   (`COUNT`, `SUM(rowid)`, split 31-bit `SUM(time_updated)` / `SUM(time_created)`, and their
//!   maxima) that never reads `data` overflow pages.
//! - **Mutable tail** (`rowid > frozen_watermark`, compacted whenever it exceeds 4,000 rows): exact
//!   `(rowid, time_updated, time_created)` triples plus compact decoded entries so appends and
//!   in-place streaming updates only read the changed rows. Pre-cutoff Go rows in the tail keep
//!   their own anchor entry so editing or deleting one cannot leave a stale minimum.
//! - The fold assumes OpenCode bumps `time_updated` (or `time_created`) when it mutates an assistant
//!   message; content-only edits that leave both timestamps untouched are not detected here.
//! - Any prefix mutation, schema mismatch, or raw decode trip returns `IncrementalOutcome::Fallback`
//!   so the caller runs the exact legacy query path.

use super::scanner::{
    accumulate_rate_total, decode_raw_row_with_anchor, parse_anchor_value, Row, RowStrings, Schema,
    GO_PROVIDER_ID,
};
use crate::accounting::{DailyUsageAccumulator, DayZone, RowOptions};
use crate::context::CancelToken;
use crate::providers::claude::util::zone_signature;
use crate::scan::ScanStore;
use crate::sqlite;
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;
use std::time::Duration;

const TAIL_KEEP_ROWS: i64 = 2_000;
const TAIL_COMPACT_THRESHOLD: i64 = 4_000;
const IN_CLAUSE_CHUNK: usize = 500;
const QUERY_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum DbFoldKind {
    Full,
    Incremental,
    Verified,
}

pub(super) struct IncrementalDbResult {
    pub accumulator: DailyUsageAccumulator,
    pub rate_totals: HashMap<(String, String), (f64, f64)>,
    pub go_costs: Vec<(f64, f64)>,
    pub anchor_ms: Option<f64>,
    pub max_row_ms: Option<f64>,
    #[allow(dead_code)]
    pub kind: DbFoldKind,
}

pub(super) enum IncrementalOutcome {
    Ready(IncrementalDbResult),
    /// Schema is incompatible or a row tripped raw decode; fall back to the existing full path.
    #[allow(dead_code)]
    Fallback(&'static str),
    Cancelled,
    Unreadable(String),
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct StoredRow {
    ms: f64,
    day: String,
    cost: Option<f64>,
    tokens: i64,
    saturated: bool,
    model: String,
    provider: String,
}

impl StoredRow {
    fn from_row(row: &Row) -> Self {
        Self {
            ms: row.ms,
            day: row.day.to_string(),
            cost: row.cost,
            tokens: row.tokens,
            saturated: row.saturated,
            model: row.model.to_string(),
            provider: row.provider.to_string(),
        }
    }

    fn to_row(&self, strings: &mut RowStrings) -> Row {
        Row {
            id: None,
            ms: self.ms,
            day: strings.name(&self.day),
            cost: self.cost,
            tokens: self.tokens,
            saturated: self.saturated,
            model: strings.name(&self.model),
            provider: strings.name(&self.provider),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct TailEntry {
    row: Option<StoredRow>,
    go_anchor_ms: Option<f64>,
}

#[derive(Clone, Serialize, Deserialize)]
struct IncrementalDbState {
    schema_version: u32,
    frozen_watermark: i64,
    frozen_count: i64,
    frozen_rowid_sum: i64,
    frozen_tu_lo_sum: i64,
    frozen_tu_hi_sum: i64,
    frozen_max_tu: i64,
    frozen_tc_lo_sum: i64,
    frozen_tc_hi_sum: i64,
    frozen_max_tc: i64,
    frozen_accumulator: DailyUsageAccumulator,
    frozen_rate_totals: Vec<((String, String), f64, f64)>,
    frozen_go_costs: Vec<(f64, f64)>,
    frozen_anchor_ms: Option<f64>,
    frozen_max_row_ms: Option<f64>,
    tail_watermark: i64,
    tail_count: i64,
    tail_rowid_sum: i64,
    tail_tu_lo_sum: i64,
    tail_tu_hi_sum: i64,
    tail_max_tu: i64,
    tail_tc_lo_sum: i64,
    tail_tc_hi_sum: i64,
    tail_max_tc: i64,
    /// Every `(rowid, time_updated, time_created)` in `session_message` with
    /// `rowid > frozen_watermark`, sorted by `rowid`. Bounded by `TAIL_COMPACT_THRESHOLD`.
    tail_row_timestamps: Vec<(i64, i64, i64)>,
    tail_entries: BTreeMap<i64, TailEntry>,
}

const STATE_SCHEMA_VERSION: u32 = 2;

struct TableAgg {
    total_count: i64,
    min_rowid: i64,
    max_rowid: i64,
    null_id_count: i64,
    non_int_tu_count: i64,
    frozen_count: i64,
    frozen_rowid_sum: i64,
    frozen_tu_lo_sum: i64,
    frozen_tu_hi_sum: i64,
    frozen_max_tu: i64,
    frozen_tc_lo_sum: i64,
    frozen_tc_hi_sum: i64,
    frozen_max_tc: i64,
    tail_prefix_count: i64,
    tail_prefix_rowid_sum: i64,
    tail_prefix_tu_lo_sum: i64,
    tail_prefix_tu_hi_sum: i64,
    tail_prefix_max_tu: i64,
    tail_prefix_tc_lo_sum: i64,
    tail_prefix_tc_hi_sum: i64,
    tail_prefix_max_tc: i64,
}

fn state_store_key(path: &Path) -> String {
    let mut hasher = Sha256::new();
    let bytes = path.as_os_str().as_encoded_bytes();
    hasher.update(bytes.len().to_le_bytes());
    hasher.update(bytes);
    format!("opencode-db-inc-v1:{:x}", hasher.finalize())
}

fn state_fingerprint(
    since: f64,
    tile_since: f64,
    now: f64,
    extra_providers: &[String],
    file_identity: Option<(u64, u64)>,
) -> Option<Vec<u8>> {
    serde_json::to_vec(&(
        STATE_SCHEMA_VERSION,
        since,
        tile_since,
        zone_signature(since, now),
        extra_providers,
        file_identity,
    ))
    .ok()
}

/// Device and inode of the database file. SQLite appends keep the same identity, while a replaced
/// or recreated database forces a fresh fold instead of reusing state keyed by the old file.
#[cfg(unix)]
fn database_file_identity(path: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    let metadata = std::fs::metadata(path).ok()?;
    Some((metadata.dev(), metadata.ino()))
}

#[cfg(not(unix))]
fn database_file_identity(_path: &Path) -> Option<(u64, u64)> {
    Some((0, 0))
}

pub(super) fn fold_database_incremental(
    path: &Path,
    schema: Schema,
    since: f64,
    tile_since: f64,
    now: f64,
    extra_providers: &[String],
    store: Option<&ScanStore>,
    cancel: &CancelToken,
) -> IncrementalOutcome {
    if !schema.reads_v2() {
        return IncrementalOutcome::Fallback("non-v2 schema");
    }
    if cancel.is_cancelled() {
        return IncrementalOutcome::Cancelled;
    }
    let key = state_store_key(path);
    let Some(fp) = state_fingerprint(
        since,
        tile_since,
        now,
        extra_providers,
        database_file_identity(path),
    ) else {
        return IncrementalOutcome::Fallback("fingerprint encode failed");
    };
    let prior = store.and_then(|s| {
        let bytes = s.load_result(&key, &fp)?;
        let state: IncrementalDbState = serde_json::from_slice(&bytes).ok()?;
        (state.schema_version == STATE_SCHEMA_VERSION).then_some(state)
    });

    let conn = match sqlite::open_read_only_for_scan(path, true, QUERY_TIMEOUT) {
        Ok(Some(conn)) => conn,
        Ok(None) => return IncrementalOutcome::Unreadable("database file vanished".into()),
        Err(error) => return IncrementalOutcome::Unreadable(error.to_string()),
    };
    if let Err(error) = conn.execute_batch("BEGIN DEFERRED TRANSACTION") {
        return IncrementalOutcome::Unreadable(error.to_string());
    }
    let outcome = run_in_transaction(
        &conn,
        schema,
        since,
        tile_since,
        extra_providers,
        prior,
        cancel,
    );
    let _ = match &outcome {
        Ok(_) => conn.execute_batch("COMMIT"),
        Err(_) => conn.execute_batch("ROLLBACK"),
    };
    match outcome {
        Ok((state, legacy_rows, legacy_anchor, kind, state_changed)) => {
            if cancel.is_cancelled() {
                return IncrementalOutcome::Cancelled;
            }
            // The state was built inside a single SQLite read transaction and is self-verifying
            // against live table aggregates on the next scan, so persist it even if OpenCode
            // appended to the WAL concurrently while this scan was running.
            if state_changed {
                if let Some(store) = store {
                    if let Ok(bytes) = serde_json::to_vec(&state) {
                        store.store_result(&key, &fp, &bytes);
                    }
                }
            }
            IncrementalOutcome::Ready(assemble_result(
                &state,
                &legacy_rows,
                legacy_anchor,
                since,
                tile_since,
                kind,
            ))
        }
        Err(TxError::Fallback(reason)) => IncrementalOutcome::Fallback(reason),
        Err(TxError::Cancelled) => IncrementalOutcome::Cancelled,
        Err(TxError::Unreadable(message)) => IncrementalOutcome::Unreadable(message),
    }
}

enum TxError {
    Fallback(&'static str),
    Cancelled,
    Unreadable(String),
}

fn run_in_transaction(
    conn: &Connection,
    schema: Schema,
    since: f64,
    tile_since: f64,
    extra_providers: &[String],
    prior: Option<IncrementalDbState>,
    cancel: &CancelToken,
) -> Result<(IncrementalDbState, Vec<Row>, Option<f64>, DbFoldKind, bool), TxError> {
    if cancel.is_cancelled() {
        return Err(TxError::Cancelled);
    }
    if !v2_schema_supports_incremental(conn)? {
        return Err(TxError::Fallback(
            "session_message lacks incremental columns",
        ));
    }
    let frozen_wm = prior.as_ref().map_or(0, |p| p.frozen_watermark);
    let tail_wm = prior.as_ref().map_or(0, |p| p.tail_watermark);
    let agg = query_table_agg(conn, frozen_wm, tail_wm)?;
    if cancel.is_cancelled() {
        return Err(TxError::Cancelled);
    }
    if agg.null_id_count > 0 || agg.non_int_tu_count > 0 || agg.min_rowid <= 0 {
        return Err(TxError::Fallback(
            "null id, non-positive rowid, or invalid time_updated",
        ));
    }

    let cutoff_ms = (since * 1000.0).floor() as i64;
    let providers_sql = super::sources::provider_list_sql(extra_providers);
    let mut strings = RowStrings::default();

    let (mut state, kind, mut state_changed) = match prior {
        Some(mut prior) if frozen_matches(&prior, &agg) => {
            if tail_prefix_matches(&prior, &agg) {
                let tail_unchanged = agg.total_count == prior.frozen_count + prior.tail_count
                    && agg.tail_prefix_tu_lo_sum == prior.tail_tu_lo_sum
                    && agg.tail_prefix_tu_hi_sum == prior.tail_tu_hi_sum
                    && agg.tail_prefix_max_tu == prior.tail_max_tu
                    && agg.tail_prefix_tc_lo_sum == prior.tail_tc_lo_sum
                    && agg.tail_prefix_tc_hi_sum == prior.tail_tc_hi_sum
                    && agg.tail_prefix_max_tc == prior.tail_max_tc;
                if tail_unchanged {
                    (prior, DbFoldKind::Verified, false)
                } else {
                    let prefix_tu_changed = agg.tail_prefix_tu_lo_sum != prior.tail_tu_lo_sum
                        || agg.tail_prefix_tu_hi_sum != prior.tail_tu_hi_sum
                        || agg.tail_prefix_max_tu != prior.tail_max_tu
                        || agg.tail_prefix_tc_lo_sum != prior.tail_tc_lo_sum
                        || agg.tail_prefix_tc_hi_sum != prior.tail_tc_hi_sum
                        || agg.tail_prefix_max_tc != prior.tail_max_tc;
                    if prefix_tu_changed {
                        let current_prefix_ts = query_tail_timestamps(
                            conn,
                            prior.frozen_watermark,
                            Some(prior.tail_watermark),
                        )?;
                        let modified_rowids =
                            diff_modified_rowids(&prior.tail_row_timestamps, &current_prefix_ts);
                        for rid in &modified_rowids {
                            prior.tail_entries.remove(rid);
                        }
                        if !modified_rowids.is_empty() {
                            fetch_v2_rows_by_ids(
                                conn,
                                &modified_rowids,
                                cutoff_ms,
                                &providers_sql,
                                extra_providers,
                                &mut strings,
                                &mut prior.tail_entries,
                                cancel,
                            )?;
                        }
                        prior.tail_row_timestamps = current_prefix_ts;
                    }
                    if agg.max_rowid > prior.tail_watermark {
                        let appended_ts = query_tail_timestamps(conn, prior.tail_watermark, None)?;
                        prior.tail_row_timestamps.extend(appended_ts);
                        fetch_v2_rows_after(
                            conn,
                            prior.tail_watermark,
                            cutoff_ms,
                            &providers_sql,
                            extra_providers,
                            &mut strings,
                            &mut prior.tail_entries,
                            cancel,
                        )?;
                    }
                    refresh_tail_stats(&mut prior);
                    (prior, DbFoldKind::Incremental, true)
                }
            } else {
                // Frozen prefix is intact, but one or more tail rows were deleted/replaced.
                // Re-read only the bounded tail instead of the whole database.
                prior.tail_entries.clear();
                prior.tail_row_timestamps =
                    query_tail_timestamps(conn, prior.frozen_watermark, None)?;
                fetch_v2_rows_after(
                    conn,
                    prior.frozen_watermark,
                    cutoff_ms,
                    &providers_sql,
                    extra_providers,
                    &mut strings,
                    &mut prior.tail_entries,
                    cancel,
                )?;
                refresh_tail_stats(&mut prior);
                (prior, DbFoldKind::Incremental, true)
            }
        }
        _ => {
            let state = build_full_v2_state(
                conn,
                &agg,
                cutoff_ms,
                since,
                tile_since,
                &providers_sql,
                extra_providers,
                &mut strings,
                cancel,
            )?;
            (state, DbFoldKind::Full, true)
        }
    };

    if cancel.is_cancelled() {
        return Err(TxError::Cancelled);
    }
    if state.tail_count > TAIL_COMPACT_THRESHOLD {
        compact_tail(conn, &mut state, since, tile_since)?;
        state_changed = true;
    }

    let (legacy_rows, legacy_anchor) = if schema == Schema::Mixed {
        query_legacy_mixed(
            conn,
            cutoff_ms,
            &providers_sql,
            extra_providers,
            &mut strings,
            cancel,
        )?
    } else {
        (Vec::new(), None)
    };

    Ok((state, legacy_rows, legacy_anchor, kind, state_changed))
}

fn v2_schema_supports_incremental(conn: &Connection) -> Result<bool, TxError> {
    let mut stmt = conn
        .prepare("PRAGMA table_info(session_message)")
        .map_err(|e| TxError::Unreadable(e.to_string()))?;
    let mut rows = stmt
        .query([])
        .map_err(|e| TxError::Unreadable(e.to_string()))?;
    let mut has_id_pk = false;
    let mut pk_columns = 0usize;
    let mut has_type = false;
    let mut has_created = false;
    let mut has_updated = false;
    let mut has_data = false;
    while let Some(row) = rows
        .next()
        .map_err(|e| TxError::Unreadable(e.to_string()))?
    {
        let name: String = row.get(1).map_err(|e| TxError::Unreadable(e.to_string()))?;
        let pk: i64 = row.get(5).map_err(|e| TxError::Unreadable(e.to_string()))?;
        if pk > 0 {
            pk_columns += 1;
            if name == "id" {
                has_id_pk = true;
            }
        }
        match name.as_str() {
            "type" => has_type = true,
            "time_created" => has_created = true,
            "time_updated" => has_updated = true,
            "data" => has_data = true,
            _ => {}
        }
    }
    if !(has_id_pk && pk_columns == 1 && has_type && has_created && has_updated && has_data) {
        return Ok(false);
    }
    // Confirm the table actually exposes an integer `rowid` (not `WITHOUT ROWID`).
    Ok(conn
        .prepare("SELECT rowid FROM session_message LIMIT 1")
        .is_ok())
}

fn query_table_agg(conn: &Connection, frozen_wm: i64, tail_wm: i64) -> Result<TableAgg, TxError> {
    let sql = "SELECT \
        COUNT(*), \
        COALESCE(MIN(rowid), 1), \
        COALESCE(MAX(rowid), 0), \
        COALESCE(SUM(CASE WHEN id IS NULL THEN 1 ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN typeof(time_updated) != 'integer' OR time_updated < 0 OR time_updated > 4611686018427387903 THEN 1 ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid <= ?1 THEN 1 ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid <= ?1 THEN rowid ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid <= ?1 THEN (time_updated & 2147483647) ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid <= ?1 THEN ((time_updated >> 31) & 2147483647) ELSE 0 END), 0), \
        COALESCE(MAX(CASE WHEN rowid <= ?1 THEN time_updated ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid <= ?1 THEN (time_created & 2147483647) ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid <= ?1 THEN ((time_created >> 31) & 2147483647) ELSE 0 END), 0), \
        COALESCE(MAX(CASE WHEN rowid <= ?1 THEN time_created ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN 1 ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN rowid ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN (time_updated & 2147483647) ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN ((time_updated >> 31) & 2147483647) ELSE 0 END), 0), \
        COALESCE(MAX(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN time_updated ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN (time_created & 2147483647) ELSE 0 END), 0), \
        COALESCE(SUM(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN ((time_created >> 31) & 2147483647) ELSE 0 END), 0), \
        COALESCE(MAX(CASE WHEN rowid > ?1 AND rowid <= ?2 THEN time_created ELSE 0 END), 0) \
        FROM session_message";
    conn.query_row(sql, params![frozen_wm, tail_wm], |row| {
        Ok(TableAgg {
            total_count: row.get(0)?,
            min_rowid: row.get(1)?,
            max_rowid: row.get(2)?,
            null_id_count: row.get(3)?,
            non_int_tu_count: row.get(4)?,
            frozen_count: row.get(5)?,
            frozen_rowid_sum: row.get(6)?,
            frozen_tu_lo_sum: row.get(7)?,
            frozen_tu_hi_sum: row.get(8)?,
            frozen_max_tu: row.get(9)?,
            frozen_tc_lo_sum: row.get(10)?,
            frozen_tc_hi_sum: row.get(11)?,
            frozen_max_tc: row.get(12)?,
            tail_prefix_count: row.get(13)?,
            tail_prefix_rowid_sum: row.get(14)?,
            tail_prefix_tu_lo_sum: row.get(15)?,
            tail_prefix_tu_hi_sum: row.get(16)?,
            tail_prefix_max_tu: row.get(17)?,
            tail_prefix_tc_lo_sum: row.get(18)?,
            tail_prefix_tc_hi_sum: row.get(19)?,
            tail_prefix_max_tc: row.get(20)?,
        })
    })
    .map_err(|error| {
        if matches!(error, rusqlite::Error::InvalidColumnType(..)) {
            TxError::Fallback("aggregate overflow")
        } else {
            TxError::Unreadable(error.to_string())
        }
    })
}

fn frozen_matches(prior: &IncrementalDbState, agg: &TableAgg) -> bool {
    agg.frozen_count == prior.frozen_count
        && agg.frozen_rowid_sum == prior.frozen_rowid_sum
        && agg.frozen_tu_lo_sum == prior.frozen_tu_lo_sum
        && agg.frozen_tu_hi_sum == prior.frozen_tu_hi_sum
        && agg.frozen_max_tu == prior.frozen_max_tu
        && agg.frozen_tc_lo_sum == prior.frozen_tc_lo_sum
        && agg.frozen_tc_hi_sum == prior.frozen_tc_hi_sum
        && agg.frozen_max_tc == prior.frozen_max_tc
}

fn tail_prefix_matches(prior: &IncrementalDbState, agg: &TableAgg) -> bool {
    agg.tail_prefix_count == prior.tail_count
        && agg.tail_prefix_rowid_sum == prior.tail_rowid_sum
        && agg.tail_prefix_tc_lo_sum == prior.tail_tc_lo_sum
        && agg.tail_prefix_tc_hi_sum == prior.tail_tc_hi_sum
        && agg.tail_prefix_max_tc == prior.tail_max_tc
}

fn query_tail_timestamps(
    conn: &Connection,
    after_rowid: i64,
    through_rowid: Option<i64>,
) -> Result<Vec<(i64, i64, i64)>, TxError> {
    let mut out = Vec::new();
    match through_rowid {
        Some(upper) => {
            let mut stmt = conn
                .prepare(
                    "SELECT rowid, time_updated, time_created FROM session_message \
                     WHERE rowid > ?1 AND rowid <= ?2 ORDER BY rowid",
                )
                .map_err(|e| TxError::Unreadable(e.to_string()))?;
            let mut rows = stmt
                .query(params![after_rowid, upper])
                .map_err(|e| TxError::Unreadable(e.to_string()))?;
            while let Some(row) = rows
                .next()
                .map_err(|e| TxError::Unreadable(e.to_string()))?
            {
                let rid: i64 = row.get(0).map_err(|e| TxError::Unreadable(e.to_string()))?;
                let tu: i64 = row.get(1).map_err(|e| TxError::Unreadable(e.to_string()))?;
                let tc: i64 = row.get(2).map_err(|e| TxError::Unreadable(e.to_string()))?;
                out.push((rid, tu, tc));
            }
        }
        None => {
            let mut stmt = conn
                .prepare(
                    "SELECT rowid, time_updated, time_created FROM session_message \
                     WHERE rowid > ?1 ORDER BY rowid",
                )
                .map_err(|e| TxError::Unreadable(e.to_string()))?;
            let mut rows = stmt
                .query(params![after_rowid])
                .map_err(|e| TxError::Unreadable(e.to_string()))?;
            while let Some(row) = rows
                .next()
                .map_err(|e| TxError::Unreadable(e.to_string()))?
            {
                let rid: i64 = row.get(0).map_err(|e| TxError::Unreadable(e.to_string()))?;
                let tu: i64 = row.get(1).map_err(|e| TxError::Unreadable(e.to_string()))?;
                let tc: i64 = row.get(2).map_err(|e| TxError::Unreadable(e.to_string()))?;
                out.push((rid, tu, tc));
            }
        }
    }
    Ok(out)
}

fn diff_modified_rowids(previous: &[(i64, i64, i64)], current: &[(i64, i64, i64)]) -> Vec<i64> {
    let mut changed = Vec::new();
    let mut i = 0;
    let mut j = 0;
    while i < previous.len() && j < current.len() {
        let (pr, pt, pc) = previous[i];
        let (cr, ct, cc) = current[j];
        if pr == cr {
            if pt != ct || pc != cc {
                changed.push(cr);
            }
            i += 1;
            j += 1;
        } else if pr < cr {
            changed.push(pr);
            i += 1;
        } else {
            changed.push(cr);
            j += 1;
        }
    }
    while i < previous.len() {
        changed.push(previous[i].0);
        i += 1;
    }
    while j < current.len() {
        changed.push(current[j].0);
        j += 1;
    }
    changed
}

fn refresh_tail_stats(state: &mut IncrementalDbState) {
    state.tail_count = state.tail_row_timestamps.len() as i64;
    state.tail_watermark = state
        .tail_row_timestamps
        .last()
        .map_or(state.frozen_watermark, |(rid, _, _)| *rid);
    let mut rid_sum = 0i64;
    let mut lo_sum = 0i64;
    let mut hi_sum = 0i64;
    let mut max_tu = 0i64;
    let mut tc_lo_sum = 0i64;
    let mut tc_hi_sum = 0i64;
    let mut max_tc = 0i64;
    for &(rid, tu, tc) in &state.tail_row_timestamps {
        rid_sum = rid_sum.wrapping_add(rid);
        lo_sum = lo_sum.wrapping_add(tu & 0x7FFF_FFFF);
        hi_sum = hi_sum.wrapping_add((tu >> 31) & 0x7FFF_FFFF);
        if tu > max_tu {
            max_tu = tu;
        }
        tc_lo_sum = tc_lo_sum.wrapping_add(tc & 0x7FFF_FFFF);
        tc_hi_sum = tc_hi_sum.wrapping_add((tc >> 31) & 0x7FFF_FFFF);
        if tc > max_tc {
            max_tc = tc;
        }
    }
    state.tail_rowid_sum = rid_sum;
    state.tail_tu_lo_sum = lo_sum;
    state.tail_tu_hi_sum = hi_sum;
    state.tail_max_tu = max_tu;
    state.tail_tc_lo_sum = tc_lo_sum;
    state.tail_tc_hi_sum = tc_hi_sum;
    state.tail_max_tc = max_tc;
}

#[allow(clippy::too_many_arguments)]
fn fetch_v2_rows_by_ids(
    conn: &Connection,
    rowids: &[i64],
    cutoff_ms: i64,
    providers_sql: &str,
    extra_providers: &[String],
    strings: &mut RowStrings,
    entries: &mut BTreeMap<i64, TailEntry>,
    cancel: &CancelToken,
) -> Result<(), TxError> {
    for chunk in rowids.chunks(IN_CLAUSE_CHUNK) {
        if cancel.is_cancelled() {
            return Err(TxError::Cancelled);
        }
        let in_list = chunk
            .iter()
            .map(i64::to_string)
            .collect::<Vec<_>>()
            .join(",");
        let sql = format!(
            "SELECT rowid, time_created, data, \
             CASE WHEN time_created < ?1 THEN 1 ELSE 0 END \
             FROM session_message \
             WHERE rowid IN ({in_list}) AND type = 'assistant' \
             AND ( \
               (time_created >= ?1 \
                AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) IN {providers_sql}) \
               OR \
               (time_created < ?1 \
                AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) = 'opencode-go' \
                AND json_type(data,'$.cost') IN ('integer','real')) \
             )"
        );
        collect_v2_entries(
            conn,
            &sql,
            params![cutoff_ms],
            extra_providers,
            strings,
            entries,
            cancel,
        )?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn fetch_v2_rows_after(
    conn: &Connection,
    after_rowid: i64,
    cutoff_ms: i64,
    providers_sql: &str,
    extra_providers: &[String],
    strings: &mut RowStrings,
    entries: &mut BTreeMap<i64, TailEntry>,
    cancel: &CancelToken,
) -> Result<(), TxError> {
    let sql = format!(
        "SELECT rowid, time_created, data, \
         CASE WHEN time_created < ?2 THEN 1 ELSE 0 END \
         FROM session_message \
         WHERE rowid > ?1 AND type = 'assistant' \
         AND ( \
           (time_created >= ?2 \
            AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) IN {providers_sql}) \
           OR \
           (time_created < ?2 \
            AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) = 'opencode-go' \
            AND json_type(data,'$.cost') IN ('integer','real')) \
         )"
    );
    collect_v2_entries(
        conn,
        &sql,
        params![after_rowid, cutoff_ms],
        extra_providers,
        strings,
        entries,
        cancel,
    )
}

fn collect_v2_entries<P: rusqlite::Params>(
    conn: &Connection,
    sql: &str,
    params: P,
    extra_providers: &[String],
    strings: &mut RowStrings,
    entries: &mut BTreeMap<i64, TailEntry>,
    cancel: &CancelToken,
) -> Result<(), TxError> {
    let mut stmt = conn
        .prepare(sql)
        .map_err(|_| TxError::Fallback("v2 delta prepare failed"))?;
    let mut rows = stmt
        .query(params)
        .map_err(|_| TxError::Fallback("v2 delta query failed"))?;
    while let Some(row) = rows
        .next()
        .map_err(|_| TxError::Fallback("v2 delta row failed"))?
    {
        if cancel.is_cancelled() {
            return Err(TxError::Cancelled);
        }
        let rid: i64 = row
            .get(0)
            .map_err(|_| TxError::Fallback("v2 delta rowid missing"))?;
        let timestamp = row
            .get_ref(1)
            .map_err(|_| TxError::Fallback("v2 delta timestamp missing"))?;
        let pre_cutoff_anchor: i64 = row
            .get(3)
            .map_err(|_| TxError::Fallback("v2 delta flag missing"))?;
        if pre_cutoff_anchor != 0 {
            if let Some(anchor) = parse_anchor_value(timestamp).filter(|v| v.is_finite()) {
                entries.insert(
                    rid,
                    TailEntry {
                        row: None,
                        go_anchor_ms: Some(anchor),
                    },
                );
            }
            continue;
        }
        let data = row
            .get_ref(2)
            .map_err(|_| TxError::Fallback("v2 delta data missing"))?;
        let (parsed, go_anchor_ms) =
            decode_raw_row_with_anchor(true, timestamp, data, extra_providers, strings)
                .map_err(TxError::Fallback)?;
        if parsed.is_some() || go_anchor_ms.is_some() {
            entries.insert(
                rid,
                TailEntry {
                    row: parsed.as_ref().map(StoredRow::from_row),
                    go_anchor_ms,
                },
            );
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn build_full_v2_state(
    conn: &Connection,
    agg: &TableAgg,
    cutoff_ms: i64,
    since: f64,
    tile_since: f64,
    providers_sql: &str,
    extra_providers: &[String],
    strings: &mut RowStrings,
    cancel: &CancelToken,
) -> Result<IncrementalDbState, TxError> {
    let frozen_watermark = if agg.total_count > TAIL_KEEP_ROWS {
        conn.query_row(
            "SELECT COALESCE(MIN(rowid) - 1, 0) FROM (\
             SELECT rowid FROM session_message ORDER BY rowid DESC LIMIT ?1\
             )",
            params![TAIL_KEEP_ROWS],
            |row| row.get::<_, i64>(0),
        )
        .map_err(|e| TxError::Unreadable(e.to_string()))?
    } else {
        0
    };
    let frozen_agg = query_table_agg(conn, frozen_watermark, agg.max_rowid)?;
    if cancel.is_cancelled() {
        return Err(TxError::Cancelled);
    }

    // Indexed pre-cutoff anchor check over the frozen prefix only. Rows in the mutable tail keep
    // their own anchor entries below, so updating or deleting one cannot leave a stale minimum.
    let pre_cutoff_anchor: Option<f64> = conn
        .query_row(
            "SELECT MIN(time_created) FROM session_message \
             WHERE type = 'assistant' AND time_created < ?1 AND rowid <= ?2 \
             AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) = 'opencode-go' \
             AND json_type(data,'$.cost') IN ('integer','real')",
            params![cutoff_ms, frozen_watermark],
            |row| Ok(parse_anchor_value(row.get_ref(0)?)),
        )
        .map_err(|_| TxError::Fallback("pre-cutoff anchor query failed"))?;

    let mut frozen_accumulator = DailyUsageAccumulator::new();
    let mut frozen_rate_totals: HashMap<(String, String), (f64, f64)> = HashMap::new();
    let mut frozen_go_costs: Vec<(f64, f64)> = Vec::new();
    let mut frozen_anchor_ms = pre_cutoff_anchor.filter(|v| v.is_finite());
    let mut frozen_max_row_ms: Option<f64> = None;
    let mut tail_entries: BTreeMap<i64, TailEntry> = BTreeMap::new();

    let sql = format!(
        "SELECT rowid, time_created, data, \
         CASE WHEN time_created < ?1 THEN 1 ELSE 0 END \
         FROM session_message \
         WHERE type = 'assistant' AND ( \
           (time_created >= ?1 \
            AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) IN {providers_sql}) \
           OR \
           (time_created < ?1 AND rowid > ?2 \
            AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) = 'opencode-go' \
            AND json_type(data,'$.cost') IN ('integer','real')) \
         )"
    );
    let mut stmt = conn
        .prepare(&sql)
        .map_err(|_| TxError::Fallback("v2 full prepare failed"))?;
    let mut rows = stmt
        .query(params![cutoff_ms, frozen_watermark])
        .map_err(|_| TxError::Fallback("v2 full query failed"))?;
    while let Some(row) = rows
        .next()
        .map_err(|_| TxError::Fallback("v2 full row failed"))?
    {
        if cancel.is_cancelled() {
            return Err(TxError::Cancelled);
        }
        let rid: i64 = row
            .get(0)
            .map_err(|_| TxError::Fallback("v2 full rowid missing"))?;
        let timestamp = row
            .get_ref(1)
            .map_err(|_| TxError::Fallback("v2 full timestamp missing"))?;
        let pre_cutoff_anchor: i64 = row
            .get(3)
            .map_err(|_| TxError::Fallback("v2 full flag missing"))?;
        if pre_cutoff_anchor != 0 {
            if let Some(anchor) = parse_anchor_value(timestamp).filter(|v| v.is_finite()) {
                tail_entries.insert(
                    rid,
                    TailEntry {
                        row: None,
                        go_anchor_ms: Some(anchor),
                    },
                );
            }
            continue;
        }
        let data = row
            .get_ref(2)
            .map_err(|_| TxError::Fallback("v2 full data missing"))?;
        let (parsed, go_anchor_ms) =
            decode_raw_row_with_anchor(true, timestamp, data, extra_providers, strings)
                .map_err(TxError::Fallback)?;
        if rid <= frozen_watermark {
            if let Some(anchor) = go_anchor_ms.filter(|v| v.is_finite()) {
                frozen_anchor_ms = Some(frozen_anchor_ms.map_or(anchor, |e| e.min(anchor)));
            }
            if let Some(parsed) = parsed {
                fold_row_into_frozen(
                    &parsed,
                    since,
                    tile_since,
                    &mut frozen_accumulator,
                    &mut frozen_rate_totals,
                    &mut frozen_go_costs,
                    &mut frozen_max_row_ms,
                );
            }
        } else if parsed.is_some() || go_anchor_ms.is_some() {
            tail_entries.insert(
                rid,
                TailEntry {
                    row: parsed.as_ref().map(StoredRow::from_row),
                    go_anchor_ms,
                },
            );
        }
    }

    let tail_row_timestamps = query_tail_timestamps(conn, frozen_watermark, None)?;
    let mut state = IncrementalDbState {
        schema_version: STATE_SCHEMA_VERSION,
        frozen_watermark,
        frozen_count: frozen_agg.frozen_count,
        frozen_rowid_sum: frozen_agg.frozen_rowid_sum,
        frozen_tu_lo_sum: frozen_agg.frozen_tu_lo_sum,
        frozen_tu_hi_sum: frozen_agg.frozen_tu_hi_sum,
        frozen_max_tu: frozen_agg.frozen_max_tu,
        frozen_tc_lo_sum: frozen_agg.frozen_tc_lo_sum,
        frozen_tc_hi_sum: frozen_agg.frozen_tc_hi_sum,
        frozen_max_tc: frozen_agg.frozen_max_tc,
        frozen_accumulator,
        frozen_rate_totals: frozen_rate_totals
            .into_iter()
            .map(|(k, (c, t))| (k, c, t))
            .collect(),
        frozen_go_costs,
        frozen_anchor_ms,
        frozen_max_row_ms,
        tail_watermark: 0,
        tail_count: 0,
        tail_rowid_sum: 0,
        tail_tu_lo_sum: 0,
        tail_tu_hi_sum: 0,
        tail_max_tu: 0,
        tail_tc_lo_sum: 0,
        tail_tc_hi_sum: 0,
        tail_max_tc: 0,
        tail_row_timestamps,
        tail_entries,
    };
    refresh_tail_stats(&mut state);
    Ok(state)
}

fn compact_tail(
    conn: &Connection,
    state: &mut IncrementalDbState,
    since: f64,
    tile_since: f64,
) -> Result<(), TxError> {
    let keep = TAIL_KEEP_ROWS as usize;
    if state.tail_row_timestamps.len() <= keep {
        return Ok(());
    }
    let split = state.tail_row_timestamps.len() - keep;
    let new_frozen_wm = state.tail_row_timestamps[split - 1].0;
    let new_agg = query_table_agg(conn, new_frozen_wm, state.tail_watermark)?;
    let mut rate_totals: HashMap<(String, String), (f64, f64)> = state
        .frozen_rate_totals
        .iter()
        .map(|(k, c, t)| (k.clone(), (*c, *t)))
        .collect();
    let mut strings = RowStrings::default();
    let remaining_entries = state.tail_entries.split_off(&(new_frozen_wm + 1));
    for (_, entry) in std::mem::replace(&mut state.tail_entries, remaining_entries) {
        if let Some(anchor) = entry.go_anchor_ms.filter(|v| v.is_finite()) {
            state.frozen_anchor_ms = Some(state.frozen_anchor_ms.map_or(anchor, |e| e.min(anchor)));
        }
        if let Some(stored) = entry.row {
            let row = stored.to_row(&mut strings);
            fold_row_into_frozen(
                &row,
                since,
                tile_since,
                &mut state.frozen_accumulator,
                &mut rate_totals,
                &mut state.frozen_go_costs,
                &mut state.frozen_max_row_ms,
            );
        }
    }
    state.frozen_rate_totals = rate_totals
        .into_iter()
        .map(|(k, (c, t))| (k, c, t))
        .collect();
    state.frozen_watermark = new_frozen_wm;
    state.frozen_count = new_agg.frozen_count;
    state.frozen_rowid_sum = new_agg.frozen_rowid_sum;
    state.frozen_tu_lo_sum = new_agg.frozen_tu_lo_sum;
    state.frozen_tu_hi_sum = new_agg.frozen_tu_hi_sum;
    state.frozen_max_tu = new_agg.frozen_max_tu;
    state.frozen_tc_lo_sum = new_agg.frozen_tc_lo_sum;
    state.frozen_tc_hi_sum = new_agg.frozen_tc_hi_sum;
    state.frozen_max_tc = new_agg.frozen_max_tc;
    state.tail_row_timestamps = state.tail_row_timestamps.split_off(split);
    refresh_tail_stats(state);
    Ok(())
}

fn fold_row_into_frozen(
    row: &Row,
    since: f64,
    tile_since: f64,
    accumulator: &mut DailyUsageAccumulator,
    rate_totals: &mut HashMap<(String, String), (f64, f64)>,
    go_costs: &mut Vec<(f64, f64)>,
    max_row_ms: &mut Option<f64>,
) {
    *max_row_ms = Some(max_row_ms.map_or(row.ms, |current| current.max(row.ms)));
    accumulate_rate_total(rate_totals, row, tile_since);
    if row.ms / 1000.0 < since {
        return;
    }
    let at = row.ms / 1000.0;
    accumulator.place_in_hour(&row.day, at, DayZone::Local, row.tokens, row.cost, true);
    accumulator.add_with(
        &row.day,
        row.tokens,
        row.cost,
        &row.model,
        RowOptions {
            token_count_saturated: row.saturated,
            ..RowOptions::default()
        },
    );
    if row.provider.as_ref() == GO_PROVIDER_ID {
        if let Some(cost) = row.cost {
            go_costs.push((row.ms, cost));
        }
    }
}

fn query_legacy_mixed(
    conn: &Connection,
    cutoff_ms: i64,
    providers_sql: &str,
    extra_providers: &[String],
    strings: &mut RowStrings,
    cancel: &CancelToken,
) -> Result<(Vec<Row>, Option<f64>), TxError> {
    let sql = format!(
        "SELECT id, time_created, data FROM message \
         WHERE json_extract(data,'$.role') = 'assistant' AND time_created >= ?1 \
         AND COALESCE(json_extract(data,'$.providerID'), json_extract(data,'$.model.providerID')) IN {providers_sql} \
         AND NOT EXISTS (SELECT 1 FROM session_message AS migrated WHERE migrated.id = message.id)"
    );
    let mut stmt = conn
        .prepare(&sql)
        .map_err(|_| TxError::Fallback("legacy prepare failed"))?;
    let mut rows_iter = stmt
        .query(params![cutoff_ms])
        .map_err(|_| TxError::Fallback("legacy query failed"))?;
    let mut rows = Vec::new();
    let mut seen_ids: HashSet<Vec<u8>> = HashSet::new();
    while let Some(row) = rows_iter
        .next()
        .map_err(|_| TxError::Fallback("legacy row failed"))?
    {
        if cancel.is_cancelled() {
            return Err(TxError::Cancelled);
        }
        use rusqlite::types::ValueRef;
        let id_bytes = match row
            .get_ref(0)
            .map_err(|_| TxError::Fallback("legacy id missing"))?
        {
            ValueRef::Text(v) | ValueRef::Blob(v) => v.to_vec(),
            ValueRef::Integer(v) => v.to_le_bytes().to_vec(),
            _ => return Err(TxError::Fallback("legacy id invalid")),
        };
        if !seen_ids.insert(id_bytes) {
            return Err(TxError::Fallback("duplicate legacy id"));
        }
        let timestamp = row
            .get_ref(1)
            .map_err(|_| TxError::Fallback("legacy timestamp missing"))?;
        let data = row
            .get_ref(2)
            .map_err(|_| TxError::Fallback("legacy data missing"))?;
        let (parsed, _) =
            decode_raw_row_with_anchor(false, timestamp, data, extra_providers, strings)
                .map_err(TxError::Fallback)?;
        if let Some(parsed) = parsed {
            rows.push(parsed);
        }
    }
    let anchor: Option<f64> = conn
        .query_row(
            "SELECT MIN(time_created) FROM message \
             WHERE json_extract(data,'$.role') = 'assistant' \
             AND COALESCE(json_extract(data,'$.providerID'), json_extract(data,'$.model.providerID')) = 'opencode-go' \
             AND json_type(data,'$.cost') IN ('integer','real')",
            [],
            |row| Ok(parse_anchor_value(row.get_ref(0)?)),
        )
        .map_err(|_| TxError::Fallback("legacy anchor failed"))?;
    Ok((rows, anchor.filter(|v| v.is_finite())))
}

fn assemble_result(
    state: &IncrementalDbState,
    legacy_rows: &[Row],
    legacy_anchor: Option<f64>,
    since: f64,
    tile_since: f64,
    kind: DbFoldKind,
) -> IncrementalDbResult {
    let mut accumulator = state.frozen_accumulator.clone();
    let mut rate_totals: HashMap<(String, String), (f64, f64)> = state
        .frozen_rate_totals
        .iter()
        .map(|(k, c, t)| (k.clone(), (*c, *t)))
        .collect();
    let mut go_costs = state.frozen_go_costs.clone();
    let mut anchor_ms = state.frozen_anchor_ms;
    let mut max_row_ms = state.frozen_max_row_ms;
    let mut strings = RowStrings::default();

    for entry in state.tail_entries.values() {
        if let Some(anchor) = entry.go_anchor_ms.filter(|v| v.is_finite()) {
            anchor_ms = Some(anchor_ms.map_or(anchor, |e| e.min(anchor)));
        }
        if let Some(stored) = &entry.row {
            let row = stored.to_row(&mut strings);
            fold_row_into_frozen(
                &row,
                since,
                tile_since,
                &mut accumulator,
                &mut rate_totals,
                &mut go_costs,
                &mut max_row_ms,
            );
        }
    }
    if let Some(anchor) = legacy_anchor.filter(|v| v.is_finite()) {
        anchor_ms = Some(anchor_ms.map_or(anchor, |e| e.min(anchor)));
    }
    for row in legacy_rows {
        fold_row_into_frozen(
            row,
            since,
            tile_since,
            &mut accumulator,
            &mut rate_totals,
            &mut go_costs,
            &mut max_row_ms,
        );
    }

    IncrementalDbResult {
        accumulator,
        rate_totals,
        go_costs,
        anchor_ms,
        max_row_ms,
        kind,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::opencode::scanner::{finalize_rates, fold_native_for_test};

    fn create_v2_db(path: &Path) -> Connection {
        let conn = Connection::open(path).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE session_message (
                 id TEXT PRIMARY KEY,
                 session_id TEXT NOT NULL,
                 type TEXT NOT NULL,
                 seq INTEGER NOT NULL,
                 time_created INTEGER NOT NULL,
                 time_updated INTEGER NOT NULL,
                 data TEXT NOT NULL
             );
             CREATE INDEX session_message_time_created_idx ON session_message (time_created);",
        )
        .unwrap();
        conn
    }

    fn insert_msg(
        conn: &Connection,
        id: &str,
        created_ms: i64,
        updated_ms: i64,
        provider: &str,
        model: &str,
        tokens: i64,
        cost: Option<f64>,
    ) {
        let cost_json = match cost {
            Some(c) => format!(r#","cost":{c}"#),
            None => String::new(),
        };
        let data = format!(
            r#"{{"model":{{"id":"{model}","providerID":"{provider}"}},"tokens":{{"total":{tokens}}}{cost_json}}}"#
        );
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data) \
             VALUES (?1, 's1', 'assistant', 1, ?2, ?3, ?4)",
            params![id, created_ms, updated_ms, data],
        )
        .unwrap();
    }

    #[test]
    fn incremental_append_update_delete_and_compaction_match_full_scan() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("opencode.db");
        let store = ScanStore::at(dir.path().join("scan-cache.sqlite"));
        let conn = create_v2_db(&db);
        let now = 1_800_000_000.0;
        let since = now - 30.0 * 86_400.0;
        let tile_since = now - 30.0 * 86_400.0;
        let base_ms = (now as i64 - 3_600) * 1_000;
        let cancel = CancelToken::new();

        // Seed 2,050 rows so frozen_watermark > 0 (frozen prefix + mutable tail).
        conn.execute_batch("BEGIN").unwrap();
        for i in 0..2_050i64 {
            let ts = base_ms + i * 1_000;
            insert_msg(
                &conn,
                &format!("m-{i}"),
                ts,
                ts + 10,
                if i % 10 == 0 {
                    "opencode-go"
                } else {
                    "opencode"
                },
                "gpt-5.5",
                100 + (i % 7),
                Some(0.01),
            );
        }
        conn.execute_batch("COMMIT").unwrap();

        let assert_matches_full = |expected_kind: DbFoldKind| {
            let inc = match fold_database_incremental(
                &db,
                Schema::V2,
                since,
                tile_since,
                now,
                &[],
                Some(&store),
                &cancel,
            ) {
                IncrementalOutcome::Ready(r) => r,
                _ => panic!("expected Ready"),
            };
            assert_eq!(inc.kind, expected_kind);
            let full =
                fold_native_for_test(&[db.clone()], since, tile_since, (now + 300.0) * 1000.0);
            assert_eq!(inc.accumulator.build(), full.accumulator.build());
            assert_eq!(finalize_rates(inc.rate_totals), full.rates);
            assert_eq!(inc.anchor_ms, full.anchor_ms);
            assert_eq!(inc.go_costs.len(), full.go_costs.len());
        };

        // 1. Cold full build populates checkpoint.
        assert_matches_full(DbFoldKind::Full);
        // 2. Second pass with no DB changes hits Verified.
        assert_matches_full(DbFoldKind::Verified);
        // 3. Append new messages -> Incremental.
        insert_msg(
            &conn,
            "m-new-1",
            base_ms + 2_100_000,
            base_ms + 2_100_050,
            "opencode-go",
            "gpt-5.5",
            500,
            Some(0.05),
        );
        insert_msg(
            &conn,
            "m-new-2",
            base_ms + 2_101_000,
            base_ms + 2_101_050,
            "opencode",
            "claude-sonnet",
            900,
            Some(0.09),
        );
        assert_matches_full(DbFoldKind::Incremental);
        // 4. In-place streaming update of an existing tail row -> Incremental.
        conn.execute(
            "UPDATE session_message SET time_updated = ?1, data = ?2 WHERE id = 'm-new-1'",
            params![
                base_ms + 2_102_000,
                r#"{"model":{"id":"gpt-5.5","providerID":"opencode-go"},"tokens":{"total":1234},"cost":0.12}"#
            ],
        )
        .unwrap();
        assert_matches_full(DbFoldKind::Incremental);
        // 5. Delete a row in the mutable tail -> Incremental (tail re-read, not full!).
        conn.execute("DELETE FROM session_message WHERE id = 'm-new-2'", [])
            .unwrap();
        assert_matches_full(DbFoldKind::Incremental);
        // 6. Mutate a row inside the frozen prefix -> falls back to Full and matches!
        conn.execute(
            "UPDATE session_message SET time_updated = time_updated + 50, data = ?1 WHERE id = 'm-0'",
            params![r#"{"model":{"id":"gpt-5.5","providerID":"opencode-go"},"tokens":{"total":9999},"cost":0.99}"#],
        )
        .unwrap();
        assert_matches_full(DbFoldKind::Full);
        // 7. Subsequent append compacts tail once > 4,000 rows are added.
        conn.execute_batch("BEGIN").unwrap();
        for i in 0..2_100i64 {
            let ts = base_ms + 2_200_000 + i * 100;
            insert_msg(
                &conn,
                &format!("m-burst-{i}"),
                ts,
                ts + 5,
                "opencode",
                "gpt-5.5",
                50,
                Some(0.005),
            );
        }
        conn.execute_batch("COMMIT").unwrap();
        assert_matches_full(DbFoldKind::Incremental);
        assert_matches_full(DbFoldKind::Verified);
    }

    #[test]
    fn incremental_handles_mixed_schema_migration_and_future_timestamp() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("opencode.db");
        let store = ScanStore::at(dir.path().join("scan-cache.sqlite"));
        let conn = create_v2_db(&db);
        conn.execute_batch(
            "CREATE TABLE message (id TEXT PRIMARY KEY, time_created INTEGER NOT NULL, data TEXT NOT NULL);",
        )
        .unwrap();
        let now = 1_800_000_000.0;
        let since = now - 10.0 * 86_400.0;
        let base_ms = (now as i64 - 3_600) * 1_000;
        conn.execute(
            "INSERT INTO message (id, time_created, data) VALUES ('leg-1', ?1, ?2), ('leg-2', ?3, ?4)",
            params![
                base_ms,
                r#"{"role":"assistant","providerID":"opencode","modelID":"gpt-5.5","tokens":{"total":200},"cost":0.02}"#,
                base_ms + 1_000,
                r#"{"role":"assistant","providerID":"opencode-go","modelID":"gpt-5.5","tokens":{"total":300},"cost":0.03}"#,
            ],
        )
        .unwrap();
        // Migrate leg-1 into session_message so legacy dedupe drops leg-1.
        insert_msg(
            &conn,
            "leg-1",
            base_ms,
            base_ms + 5,
            "opencode",
            "gpt-5.5",
            200,
            Some(0.02),
        );

        let cancel = CancelToken::new();
        let inc = match fold_database_incremental(
            &db,
            Schema::Mixed,
            since,
            since,
            now,
            &[],
            Some(&store),
            &cancel,
        ) {
            IncrementalOutcome::Ready(r) => r,
            _ => panic!("expected Ready"),
        };
        let full = fold_native_for_test(&[db.clone()], since, since, (now + 300.0) * 1000.0);
        assert_eq!(inc.accumulator.build(), full.accumulator.build());
        assert_eq!(inc.anchor_ms, full.anchor_ms);
    }

    #[test]
    fn pre_cutoff_go_anchor_in_tail_tracks_updates_and_deletes() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("opencode.db");
        let store = ScanStore::at(dir.path().join("scan-cache.sqlite"));
        let conn = create_v2_db(&db);
        let now: f64 = 1_800_000_000.0;
        let since = now - 30.0 * 86_400.0;
        let cutoff_ms = (since * 1000.0).floor() as i64;
        let base_ms = (now as i64 - 3_600) * 1_000;
        let cancel = CancelToken::new();

        conn.execute_batch("BEGIN").unwrap();
        for i in 0..2_045i64 {
            insert_msg(
                &conn,
                &format!("m-{i}"),
                base_ms + i * 1_000,
                base_ms + i * 1_000 + 10,
                "opencode",
                "gpt-5.5",
                100 + (i % 5),
                Some(0.01),
            );
        }
        // Two pre-cutoff GO rows land in the mutable tail (rowid > frozen watermark).
        insert_msg(
            &conn,
            "pre-a",
            cutoff_ms - 100_000,
            cutoff_ms - 100_000 + 10,
            "opencode-go",
            "gpt-5.5",
            300,
            Some(0.03),
        );
        insert_msg(
            &conn,
            "pre-b",
            cutoff_ms - 50_000,
            cutoff_ms - 50_000 + 10,
            "opencode-go",
            "gpt-5.5",
            400,
            Some(0.04),
        );
        conn.execute_batch("COMMIT").unwrap();

        let assert_matches_full = |expected_kind: DbFoldKind| {
            let inc = match fold_database_incremental(
                &db,
                Schema::V2,
                since,
                since,
                now,
                &[],
                Some(&store),
                &cancel,
            ) {
                IncrementalOutcome::Ready(r) => r,
                _ => panic!("expected Ready"),
            };
            assert_eq!(inc.kind, expected_kind);
            let full = fold_native_for_test(&[db.clone()], since, since, (now + 300.0) * 1000.0);
            assert_eq!(inc.accumulator.build(), full.accumulator.build());
            assert_eq!(finalize_rates(inc.rate_totals), full.rates);
            assert_eq!(inc.anchor_ms, full.anchor_ms);
            assert_eq!(inc.go_costs.len(), full.go_costs.len());
            inc.anchor_ms
        };

        assert_matches_full(DbFoldKind::Full);
        assert_eq!(
            assert_matches_full(DbFoldKind::Verified),
            Some((cutoff_ms - 100_000) as f64)
        );

        // Moving the minimum anchor later must refresh the cached pre-cutoff anchor.
        conn.execute(
            "UPDATE session_message SET time_created = ?1, time_updated = ?2 WHERE id = 'pre-a'",
            params![cutoff_ms - 25_000, cutoff_ms - 25_000 + 10],
        )
        .unwrap();
        assert_eq!(
            assert_matches_full(DbFoldKind::Incremental),
            Some((cutoff_ms - 50_000) as f64)
        );

        // Deleting the anchor row must not leave a stale minimum behind.
        conn.execute("DELETE FROM session_message WHERE id = 'pre-b'", [])
            .unwrap();
        assert_eq!(
            assert_matches_full(DbFoldKind::Incremental),
            Some((cutoff_ms - 25_000) as f64)
        );

        // A tail row edited out of the pre-cutoff GO anchor set clears the anchor.
        conn.execute(
            "UPDATE session_message SET time_updated = time_updated + 10, data = ?1 WHERE id = 'pre-a'",
            params![r#"{"model":{"id":"gpt-5.5","providerID":"opencode"},"tokens":{"total":300},"cost":0.03}"#],
        )
        .unwrap();
        assert_eq!(assert_matches_full(DbFoldKind::Incremental), None);
    }

    #[test]
    fn persisted_incremental_state_recovers_from_corrupt_or_old_schema_records() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("opencode.db");
        let store = ScanStore::at(dir.path().join("scan-cache.sqlite"));
        let conn = create_v2_db(&db);
        let now = 1_800_000_000.0;
        let since = now - 30.0 * 86_400.0;
        let tile_since = since;
        let base_ms = (now as i64 - 3_600) * 1_000;
        insert_msg(
            &conn,
            "m-1",
            base_ms,
            base_ms + 10,
            "opencode-go",
            "gpt-5.5",
            500,
            Some(0.05),
        );
        let cancel = CancelToken::new();
        let fold = |expected: DbFoldKind| match fold_database_incremental(
            &db,
            Schema::V2,
            since,
            tile_since,
            now,
            &[],
            Some(&store),
            &cancel,
        ) {
            IncrementalOutcome::Ready(result) => {
                assert_eq!(result.kind, expected);
                result
            }
            _ => panic!("expected Ready"),
        };

        fold(DbFoldKind::Full);
        fold(DbFoldKind::Verified);

        let key = state_store_key(&db);
        let fp =
            state_fingerprint(since, tile_since, now, &[], database_file_identity(&db)).unwrap();
        store.store_result(&key, &fp, b"{ not-json");
        fold(DbFoldKind::Full);
        fold(DbFoldKind::Verified);

        let old_schema = serde_json::to_vec(&serde_json::json!({
            "schema_version": STATE_SCHEMA_VERSION - 1
        }))
        .unwrap();
        store.store_result(&key, &fp, &old_schema);
        fold(DbFoldKind::Full);
    }
}

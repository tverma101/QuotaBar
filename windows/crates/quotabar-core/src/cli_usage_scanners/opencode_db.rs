//! Read the two local OpenCode message layouts in one transaction.
use super::{
    UsageEntry, epoch_number_to_utc, is_opencode_usage, parse_iso_timestamp,
    parse_opencode_message_json, warn_unreadable_usage_file,
};
use chrono::{DateTime, Utc};
use rusqlite::{Connection, types::ValueRef};
use serde_json::Value;
use std::collections::HashSet;
use std::path::Path;

fn sqlite_id_string(value: ValueRef<'_>) -> Option<String> {
    match value {
        ValueRef::Text(bytes) | ValueRef::Blob(bytes) => {
            Some(String::from_utf8_lossy(bytes).into_owned())
        }
        ValueRef::Integer(number) => Some(number.to_string()),
        ValueRef::Real(number) => Some(number.to_string()),
        ValueRef::Null => None,
    }
}

fn sqlite_time_created(value: ValueRef<'_>) -> Option<DateTime<Utc>> {
    match value {
        ValueRef::Integer(number) => epoch_number_to_utc(number as f64),
        ValueRef::Real(number) => epoch_number_to_utc(number),
        ValueRef::Text(bytes) => {
            let text = std::str::from_utf8(bytes).ok()?.trim();
            text.parse::<f64>()
                .ok()
                .and_then(epoch_number_to_utc)
                .or_else(|| parse_iso_timestamp(text))
        }
        _ => None,
    }
}

/// Read assistant rows from one OpenCode message table (`message` v1 or `session_message` v2;
/// both are internal literals). Rows are deduplicated against `seen_ids` as they are read, so
/// reading v2 first makes the newer migrated copy win over its v1 duplicate. Deterministically
/// malformed rows (NULL/non-text `data`, invalid JSON) are skipped like invalid JSON always
/// was; only query-step errors mark the read incomplete.
fn read_opencode_table(
    conn: &Connection,
    table: &str,
    assistant_type_column: bool,
    db_path: &Path,
    since: DateTime<Utc>,
    seen_ids: &mut HashSet<String>,
) -> (Vec<UsageEntry>, bool) {
    // One schema read per table. An absent layout is normal, a failed read is not.
    let columns = conn
        .prepare(&format!("PRAGMA table_info({table})"))
        .and_then(|mut stmt| {
            stmt.query_map([], |row| row.get::<_, String>(1))?
                .collect::<rusqlite::Result<HashSet<_>>>()
        });
    let Ok(columns) = columns else {
        return (Vec::new(), false);
    };
    if columns.is_empty() {
        return (Vec::new(), true);
    }
    let time_column = ["time_created", "created_at"]
        .into_iter()
        .find(|col| columns.contains(*col));
    let mut clauses = Vec::new();
    let mut params = Vec::new();
    if assistant_type_column && columns.contains("type") {
        clauses.push("type = 'assistant'".to_string());
    }
    if let Some(col) = time_column {
        // A single predicate supports mixed seconds/milliseconds without a separate MAX scan.
        // Keep missing or placeholder columns for the JSON timestamp fallback.
        clauses.push(format!(
            "({col} >= ?1 OR ({col} >= ?2 AND {col} < 100000000000) OR {col} IS NULL OR {col} < 1000000000 OR typeof({col}) = 'text')"
        ));
        params.push(since.timestamp_millis().saturating_sub(86_400_000));
        params.push(since.timestamp().saturating_sub(86_400));
    }

    let time_expr = time_column.unwrap_or("NULL");
    let mut sql = format!("SELECT id, data, {time_expr} FROM {table}");
    if !clauses.is_empty() {
        sql.push_str(" WHERE ");
        sql.push_str(&clauses.join(" AND "));
    }

    let Ok(mut stmt) = conn.prepare(&sql) else {
        return (Vec::new(), false);
    };

    let mut entries = Vec::new();
    let mut rows = match stmt.query(rusqlite::params_from_iter(params)) {
        Ok(rows) => rows,
        Err(_) => return (entries, false),
    };
    let source: std::sync::Arc<str> = db_path.to_string_lossy().into();
    loop {
        let row = match rows.next() {
            Ok(Some(row)) => row,
            Ok(None) => return (entries, true),
            Err(_) => return (entries, false),
        };
        // Parse SQLite's borrowed bytes in place. Large messages can include
        // full tool output, which we don't need to copy into an owned string.
        let id = sqlite_id_string(row.get_ref_unwrap(0));
        if id.as_ref().is_some_and(|id| seen_ids.contains(id)) {
            continue;
        }
        let (ValueRef::Text(bytes) | ValueRef::Blob(bytes)) = row.get_ref_unwrap(1) else {
            continue;
        };
        let Ok(val) = serde_json::from_slice::<Value>(bytes) else {
            continue;
        };
        if !is_opencode_usage(&val, assistant_type_column) {
            continue;
        }
        let Some(mut entry) = parse_opencode_message_json(
            &val,
            id.as_deref(),
            sqlite_time_created(row.get_ref_unwrap(2)),
        ) else {
            continue;
        };
        // The column id is the migration identity and the legacy JSON file stem.
        if let Some(key) = id.or_else(|| entry.dedup_id.clone()) {
            if !seen_ids.insert(key) {
                continue;
            }
        }
        entry.source_id = Some(source.clone());
        entries.push(entry);
    }
}

/// Open once, then read both layouts from the same transaction. A failed scan is never cached.
pub(super) fn read_opencode_db(
    db_path: &Path,
    since: DateTime<Utc>,
    seen_ids: &mut HashSet<String>,
) -> (Vec<UsageEntry>, bool) {
    let Ok(Some(conn)) = quotabar_engine::sqlite::open_read_only_for_scan(
        db_path,
        true,
        std::time::Duration::from_secs(30),
    ) else {
        warn_unreadable_usage_file(db_path);
        return (Vec::new(), false);
    };
    let Ok(tx) = conn.unchecked_transaction() else {
        warn_unreadable_usage_file(db_path);
        return (Vec::new(), false);
    };
    // v2 wins over the migrated v1 copy. Share one ID set across every store.
    let (mut entries, v2_ok) =
        read_opencode_table(&tx, "session_message", true, db_path, since, seen_ids);
    let (v1, v1_ok) = read_opencode_table(&tx, "message", false, db_path, since, seen_ids);
    entries.extend(v1);
    if !v2_ok || !v1_ok {
        warn_unreadable_usage_file(db_path);
    }
    (entries, v2_ok && v1_ok)
}

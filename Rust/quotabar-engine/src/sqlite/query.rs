//! Bounded text queries over read-only SQLite connections.

use super::{deadline_in, open_for_query, SqliteError, MAX_QUERY_TIMEOUT, QUERY_TIMEOUT};
use crate::context::CancelToken;
use rusqlite::Connection;
use std::fmt::Write;
use std::path::Path;
use std::time::Duration;

/// The SQLite shell's plain list output. Some legacy scanner queries consume multiple rows
/// separated by newlines, with pipes between columns and empty strings for SQL NULLs.
pub fn query_text(
    path: &Path,
    sql: &str,
    allow_wal_retry: bool,
) -> Result<Option<String>, SqliteError> {
    query_text_within(path, sql, allow_wal_retry, QUERY_TIMEOUT)
}

/// Read text while observing a scan's cancellation and deadline inside SQLite's VM.
/// Callers distinguish cancellation from a database failure using the same token.
pub fn query_text_cancellable(
    path: &Path,
    sql: &str,
    allow_wal_retry: bool,
    cancel: &CancelToken,
) -> Result<Option<String>, SqliteError> {
    query_text_with_options_and_cancel(
        path,
        sql,
        allow_wal_retry,
        QUERY_TIMEOUT,
        None,
        Some(cancel),
    )
}

/// [`query_text`] with a caller-chosen wall-clock budget. The five-second default suits credential
/// probes and small stores; usage scanners over multi-hundred-MB databases (OpenCode, Freebuff)
/// pass a wider budget because their whole-history queries legitimately outrun five seconds on a
/// cold page cache. The budget is clamped to `[0.1s, MAX_QUERY_TIMEOUT]`.
pub fn query_text_within(
    path: &Path,
    sql: &str,
    allow_wal_retry: bool,
    timeout: Duration,
) -> Result<Option<String>, SqliteError> {
    query_text_with_options(path, sql, allow_wal_retry, timeout, None)
}

pub(crate) fn query_text_with_options(
    path: &Path,
    sql: &str,
    allow_wal_retry: bool,
    timeout: Duration,
    memory_map_bytes: Option<u64>,
) -> Result<Option<String>, SqliteError> {
    query_text_with_options_and_cancel(path, sql, allow_wal_retry, timeout, memory_map_bytes, None)
}

fn query_text_with_options_and_cancel(
    path: &Path,
    sql: &str,
    allow_wal_retry: bool,
    timeout: Duration,
    memory_map_bytes: Option<u64>,
    cancel: Option<&CancelToken>,
) -> Result<Option<String>, SqliteError> {
    check_cancelled(cancel)?;
    let timeout = timeout.clamp(Duration::from_millis(100), MAX_QUERY_TIMEOUT);
    let Some(conn) = open_for_query(path, allow_wal_retry, deadline_in(timeout), cancel)? else {
        return Ok(None);
    };
    if let Some(bytes) = memory_map_bytes {
        conn.pragma_update(None, "mmap_size", bytes.min(2 * 1024 * 1024 * 1024) as i64)?;
    }
    query_text_on_connection(&conn, sql, cancel)
}

pub(super) fn query_text_on_connection(
    conn: &Connection,
    sql: &str,
    cancel: Option<&CancelToken>,
) -> Result<Option<String>, SqliteError> {
    check_cancelled(cancel)?;
    let mut statement = conn.prepare(sql)?;
    if !statement.readonly() {
        return Err(SqliteError::Unreadable(
            "Expected a read-only SQLite query.".into(),
        ));
    }
    let columns = statement.column_count();
    let mut rows = statement.query([])?;
    let mut output = String::new();
    while let Some(row) = rows.next()? {
        check_cancelled(cancel)?;
        for index in 0..columns {
            if index > 0 {
                output.push('|');
            }
            use rusqlite::types::ValueRef;
            match row.get_ref(index)? {
                ValueRef::Null => {}
                ValueRef::Text(value) | ValueRef::Blob(value) => {
                    output.push_str(&String::from_utf8_lossy(value))
                }
                ValueRef::Integer(value) => {
                    let _ = write!(output, "{value}");
                }
                ValueRef::Real(value) => {
                    let _ = write!(output, "{value}");
                }
            }
        }
        output.push('\n');
    }
    check_cancelled(cancel)?;
    let start = output.len() - output.trim_start().len();
    let end = output.trim_end().len();
    if start >= end {
        return Ok(None);
    }
    // Drop surrounding whitespace in place: only leading whitespace needs a new buffer.
    if start == 0 {
        output.truncate(end);
        Ok(Some(output))
    } else {
        Ok(Some(output[start..end].to_owned()))
    }
}

pub(super) fn check_cancelled(cancel: Option<&CancelToken>) -> Result<(), SqliteError> {
    if cancel.is_some_and(CancelToken::is_stopped) {
        Err(SqliteError::Unreadable("SQLite query cancelled.".into()))
    } else {
        Ok(())
    }
}

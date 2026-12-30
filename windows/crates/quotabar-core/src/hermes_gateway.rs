use crate::log_usage_types::{TokenBreakdown, expand_tilde};
use crate::model_pricing::default_pricing;
use quotabar_engine::providers::hermes::gateway::{
    GatewayError, GatewayUsage, visit_gateway_usage,
};
use serde_json::{Value, json};
use std::path::Path;
use std::time::Duration;

pub fn scan(
    enabled: bool,
    timeout: Duration,
    mut is_cancelled: impl FnMut() -> bool,
) -> Result<Vec<Value>, GatewayError> {
    if !enabled {
        return Ok(vec![]);
    }
    if is_cancelled() {
        return Err(GatewayError::Cancelled);
    }
    let path = state_db_path();
    scan_path(&path, timeout, is_cancelled)
}

fn state_db_path() -> std::path::PathBuf {
    if let Some(home) = crate::plugin_engine::host_api::resolve_env_value("HERMES_HOME") {
        return expand_tilde(home.trim()).join("state.db");
    }
    #[cfg(windows)]
    {
        let local = crate::plugin_engine::host_api::resolve_env_value("LOCALAPPDATA")
            .unwrap_or_else(|| "~/AppData/Local".to_string());
        let native = expand_tilde(&local).join("hermes").join("state.db");
        if native.exists() {
            return native;
        }
    }
    expand_tilde("~/.hermes").join("state.db")
}

fn scan_path(
    path: &Path,
    timeout: Duration,
    mut is_cancelled: impl FnMut() -> bool,
) -> Result<Vec<Value>, GatewayError> {
    if !path.try_exists().map_err(|_| GatewayError::Unreadable)? {
        return Ok(vec![]);
    }
    let since = crate::log_usage_types::since_local_midnight(3653).timestamp() as f64;
    let stamp = crate::plugin_engine::history_memo::sqlite_stamp(path);
    let key = (
        path.to_path_buf(),
        stamp.clone(),
        since as i64,
        default_pricing().revision(),
    );
    if let Some((saved, rows)) = CACHE.lock().unwrap_or_else(|e| e.into_inner()).as_ref()
        && !stamp.is_empty()
        && *saved == key
    {
        return Ok(rows.clone());
    }
    let latest = (chrono::Utc::now().timestamp_millis() + 300_000) as f64 / 1000.0;
    let mut rows = Vec::new();
    visit_gateway_usage(path, since, latest, timeout, &mut is_cancelled, |row| {
        rows.push(gateway_row(row));
    })?;
    if is_cancelled() {
        return Err(GatewayError::Cancelled);
    }
    if !stamp.is_empty()
        && !has_later_sessions(path, latest)
        && crate::plugin_engine::history_memo::sqlite_stamp(path) == stamp
    {
        *CACHE.lock().unwrap_or_else(|e| e.into_inner()) = Some((key, rows.clone()));
    }
    Ok(rows)
}

/// Sessions ahead of the clock are left out now and counted later, so such reads are not reused.
fn has_later_sessions(path: &Path, latest: f64) -> bool {
    quotabar_engine::sqlite::open_read_only(path)
        .ok()
        .flatten()
        .and_then(|conn| {
            conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM sessions WHERE started_at > ?1)",
                [latest],
                |row| row.get::<_, bool>(0),
            )
            .ok()
        })
        .unwrap_or(true)
}

type CacheKey = (std::path::PathBuf, String, i64, u64);
static CACHE: std::sync::Mutex<Option<(CacheKey, Vec<Value>)>> = std::sync::Mutex::new(None);

fn gateway_row(row: GatewayUsage) -> Value {
    let tokens =
        row.tokens.input + row.tokens.output + row.tokens.cache_read + row.tokens.cache_write_5m;
    let cost = row.recorded_cost.or_else(|| {
        default_pricing().estimated_cost_dollars(
            &row.model,
            &TokenBreakdown {
                input: i32::try_from(row.tokens.input).ok()?,
                output: i32::try_from(row.tokens.output).ok()?,
                cache_read: i32::try_from(row.tokens.cache_read).ok()?,
                cache_write5m: i32::try_from(row.tokens.cache_write_5m).ok()?,
                ..Default::default()
            },
        )
    });
    json!({
        "createdMs": row.timestamp * 1000.0,
        "tokens": tokens,
        "cost": cost,
        "go": row.go,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_hermes_gateway_rows_and_rejects_a_corrupt_scan() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("Hermes gateway.db");
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch("CREATE TABLE sessions (started_at REAL, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, estimated_cost_usd REAL, model TEXT, billing_provider TEXT, billing_base_url TEXT, ended_at REAL)").unwrap();
        let timestamp = chrono::Utc::now().timestamp() - 60;
        conn.execute("INSERT INTO sessions VALUES (?1, 0, 37, 0, 0, 30, 0.25, 'synthetic-model', 'opencode', 'https://opencode.ai/zen/go/v1', NULL)", [timestamp]).unwrap();
        let rows = scan_path(&path, Duration::from_secs(5), || false).unwrap();
        assert_eq!(
            rows,
            vec![
                json!({"createdMs": timestamp as f64 * 1000.0, "tokens": 37, "cost": 0.25, "go": false})
            ]
        );
        assert_eq!(
            scan_path(&path, Duration::from_secs(5), || false).unwrap(),
            rows
        );
        conn.execute("INSERT INTO sessions VALUES (?1, -1, 0, 0, 0, 0, NULL, 'synthetic-model', 'opencode', NULL, NULL)", [timestamp + 1]).unwrap();
        assert_eq!(
            scan_path(&path, Duration::from_secs(5), || false),
            Err(GatewayError::Unreadable)
        );
    }
}

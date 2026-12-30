//! Grok Build usage already saved on this computer, read without a sign-in.
//!
//! T3 Code keeps a copy of the account's usage export in per-account caches, and
//! the Cursor SDK records each run's tokens in `~/.cursor/projects/*/sdk-agent-store/*/index.db`.

use super::csv::{is_opaque_grok_bot_product_label, CursorUsageCSVRow, FUTURE_TOLERANCE_SECONDS};
use crate::context::{CancelToken, Cancelled};
use crate::host::plugin_tag;
use crate::pricing::{ModelPricing, TokenBreakdown};
use crate::time::parse_iso8601;
use crate::{qlog, sqlite};
use serde::Deserialize;
use std::path::{Path, PathBuf};

pub const T3_USAGE_CACHE: &str = ".t3/userdata/usage-cursor-account-cache-v2.json";

mod exports;
mod history;
pub(super) use history::history;

#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SdkUsage {
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub cache_read_tokens: i64,
    pub cache_write_tokens: i64,
}

impl SdkUsage {
    /// The SDK counts cached tokens inside `inputTokens`.
    pub fn tokens(&self) -> Option<TokenBreakdown> {
        let counts = [
            self.input_tokens,
            self.output_tokens,
            self.cache_read_tokens,
            self.cache_write_tokens,
        ];
        if counts.iter().any(|count| *count < 0) {
            return None;
        }
        let cached = self
            .cache_read_tokens
            .checked_add(self.cache_write_tokens)?;
        self.input_tokens.checked_add(self.output_tokens)?;
        Some(TokenBreakdown {
            input: self.input_tokens.checked_sub(cached)?,
            cache_write_5m: self.cache_write_tokens,
            cache_read: self.cache_read_tokens,
            output: self.output_tokens,
            ..TokenBreakdown::default()
        })
    }
}

#[derive(Clone, Debug)]
pub struct SdkRun {
    pub run_id: String,
    pub agent_id: String,
    pub model: String,
    pub usage: SdkUsage,
    pub started: f64,
    pub finished: f64,
}

/// Every SDK store under `~/.cursor/projects`.
pub fn sdk_stores(home: &Path) -> Vec<PathBuf> {
    let children = |dir: &Path| -> Vec<PathBuf> {
        std::fs::read_dir(dir)
            .map(|entries| entries.flatten().map(|entry| entry.path()).collect())
            .unwrap_or_default()
    };
    let mut stores: Vec<PathBuf> = children(&home.join(".cursor/projects"))
        .iter()
        .flat_map(|project| children(&project.join("sdk-agent-store")))
        .map(|store| store.join("index.db"))
        .filter(|db| db.is_file())
        .collect();
    stores.sort();
    stores
}

/// Whether an SDK store changed at or after `since` seconds.
pub fn store_changed_since(db: &Path, since: f64) -> bool {
    let modified = |path: &Path, sidecar: bool| {
        std::fs::metadata(path)
            .ok()
            .filter(|meta| !sidecar || meta.len() > 0)
            .and_then(|meta| meta.modified().ok())
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .is_some_and(|time| time.as_secs_f64() >= since)
    };
    modified(db, false) || modified(&db.with_extension("db-wal"), true)
}

/// Finished runs with recorded tokens in one SDK store.
pub fn sdk_runs(db: &Path) -> Result<Vec<SdkRun>, sqlite::SqliteError> {
    let Some(conn) = sqlite::open_read_only(db)? else {
        return Ok(Vec::new());
    };
    let mut statement = conn.prepare(
        "SELECT run_id, agent_id, COALESCE(model, ''), usage_json, started_at,
                COALESCE(finished_at, cancelled_at, expired_at, updated_at)
         FROM runs WHERE usage_json IS NOT NULL AND started_at IS NOT NULL",
    )?;
    let rows = statement.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?,
            row.get::<_, String>(5)?,
        ))
    })?;
    let mut runs = Vec::new();
    for row in rows {
        let (run_id, agent_id, model, usage, started, finished) = row?;
        let (Ok(usage), Some(started), Some(finished)) = (
            serde_json::from_str::<SdkUsage>(&usage),
            parse_iso8601(&started),
            parse_iso8601(&finished),
        ) else {
            continue;
        };
        runs.push(SdkRun {
            run_id,
            agent_id,
            model,
            usage,
            started,
            finished,
        });
    }
    Ok(runs)
}

fn usage_row(
    date: f64,
    model: &str,
    tokens: TokenBreakdown,
    pricing: &ModelPricing,
) -> Option<CursorUsageCSVRow> {
    let model = model.trim();
    let counts = [
        tokens.input,
        tokens.cache_write_5m,
        tokens.cache_read,
        tokens.output,
    ];
    if model.is_empty() || counts.iter().any(|count| *count < 0) {
        return None;
    }
    let total = counts
        .iter()
        .try_fold(0i64, |sum, count| sum.checked_add(*count))?;
    if total == 0 {
        return None;
    }
    let opaque = is_opaque_grok_bot_product_label(model);
    let imputed = (!opaque)
        .then(|| pricing.estimated_cursor_cost_dollars(model, &tokens, false))
        .flatten();
    Some(CursorUsageCSVRow {
        date,
        model: model.to_owned(),
        tokens,
        imputed_cost_dollars: imputed,
        reported_cost_dollars: None,
        cost_is_opaque_grok_bot: opaque,
    })
}

/// Usage rows saved on this computer from `start` through `now`.
pub fn usage_rows(
    home: &Path,
    start: f64,
    now: f64,
    pricing: &ModelPricing,
    cancel: &CancelToken,
) -> Result<Vec<CursorUsageCSVRow>, Cancelled> {
    let latest = now + FUTURE_TOLERANCE_SECONDS;
    let in_window = |date: f64| (start..=latest).contains(&date);
    let mut rows = Vec::new();
    let covered = exports::append(home, start..=latest, pricing, cancel, &mut rows)?;
    let mut seen_runs = std::collections::HashSet::new();
    for db in sdk_stores(home) {
        cancel.check()?;
        if !store_changed_since(&db, start) {
            continue;
        }
        let runs = match sdk_runs(&db) {
            Ok(runs) => runs,
            Err(error) => {
                qlog!(
                    Warn,
                    plugin_tag("cursor"),
                    "could not read a Grok Build SDK store: {error}"
                );
                continue;
            }
        };
        for run in runs {
            if !in_window(run.finished)
                || covered.contains(&run.agent_id, run.finished)
                || !seen_runs.insert(run.run_id)
            {
                continue;
            }
            if let Some(tokens) = run.usage.tokens() {
                rows.extend(usage_row(run.finished, &run.model, tokens, pricing));
            }
        }
    }
    Ok(rows)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use serde_json::json;

    pub fn write_cache(home: &Path, until_ms: i64, records: serde_json::Value) {
        let path = home.join(T3_USAGE_CACHE);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let cache = json!({
            "version": 2,
            "strings": ["grok-4.7", "agent-covered"],
            "accounts": {"key": {"accountKey": "a", "sinceMs": 0, "untilMs": until_ms,
                                 "fetchedAtMs": until_ms, "records": records}},
        });
        std::fs::write(path, cache.to_string()).unwrap();
    }

    pub fn write_store(home: &Path, runs: &[(&str, &str, &str, f64, f64, i64)]) {
        let dir = home.join(".cursor/projects/project/sdk-agent-store/store");
        std::fs::create_dir_all(&dir).unwrap();
        let conn = rusqlite::Connection::open(dir.join("index.db")).unwrap();
        conn.execute_batch(
            "CREATE TABLE runs (run_id TEXT PRIMARY KEY, agent_id TEXT NOT NULL, status TEXT NOT NULL,
             model TEXT, usage_json TEXT, updated_at TEXT NOT NULL, started_at TEXT, finished_at TEXT,
             cancelled_at TEXT, expired_at TEXT);",
        )
        .unwrap();
        let iso = |at: f64| {
            chrono::DateTime::from_timestamp_millis((at * 1000.0) as i64)
                .unwrap()
                .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
        };
        for (run, agent, model, started, finished, output) in runs {
            let usage = json!({"inputTokens": 100, "outputTokens": output,
                               "cacheReadTokens": 60, "cacheWriteTokens": 10});
            conn.execute(
                "INSERT INTO runs VALUES (?1, ?2, 'FINISHED', ?3, ?4, ?6, ?5, ?6, NULL, NULL)",
                rusqlite::params![
                    run,
                    agent,
                    model,
                    usage.to_string(),
                    iso(*started),
                    iso(*finished)
                ],
            )
            .unwrap();
        }
    }

    #[test]
    fn saved_export_and_uncovered_sdk_runs_are_counted_once() {
        let home = tempfile::tempdir().unwrap();
        let now = chrono::Utc::now().timestamp() as f64;
        let ms = |at: f64| (at * 1000.0) as i64;
        let until = now - 600.0;
        write_cache(
            home.path(),
            ms(until),
            json!([
                [ms(now - 900.0), 0, 1, 10, 20, 5, 7, 0.5, "one"],
                [ms(now - 900.0), 0, 1, 10, 20, 5, 7, 0.5, "one"],
                [ms(now - 100_000.0), 0, 1, 10, 20, 5, 7, null, "old"],
                [ms(now - 900.0), 9, 1, 10, 20, 5, 7, null, "unknown"],
            ]),
        );
        write_store(
            home.path(),
            &[
                (
                    "covered",
                    "agent-covered",
                    "grok-4.7",
                    now - 1_000.0,
                    now - 900.0,
                    50,
                ),
                (
                    "later",
                    "agent-covered",
                    "grok-4.7",
                    now - 300.0,
                    now - 200.0,
                    40,
                ),
                (
                    "other",
                    "agent-other",
                    "grok-4.7",
                    now - 1_000.0,
                    now - 950.0,
                    30,
                ),
            ],
        );
        let mut rows = usage_rows(
            home.path(),
            now - 3_600.0,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        )
        .unwrap();
        rows.sort_by_key(|row| row.tokens.output);
        assert_eq!(
            rows.iter().map(|row| row.tokens.output).collect::<Vec<_>>(),
            [7, 30, 40]
        );
        assert_eq!(rows[0].tokens.cache_read, 20);
        assert_eq!(rows[0].reported_cost_dollars, None);
        assert_eq!(rows[1].tokens.input, 30);
        assert_eq!(rows[1].tokens.total_tokens(), 130);
    }

    #[test]
    fn unreadable_cache_leaves_sdk_runs() {
        let home = tempfile::tempdir().unwrap();
        let now = chrono::Utc::now().timestamp() as f64;
        let path = home.path().join(T3_USAGE_CACHE);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, "{").unwrap();
        write_store(
            home.path(),
            &[("run", "agent", "grok-4.7", now - 20.0, now - 10.0, 5)],
        );
        let rows = usage_rows(
            home.path(),
            now - 3_600.0,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        )
        .unwrap();
        assert_eq!(rows.len(), 1);
    }

    #[test]
    fn copies_across_instances_and_cache_generations_are_reconciled_by_session() {
        let home = tempfile::tempdir().unwrap();
        let ms = 1_800_000_000_000_i64;
        let path = home.path().join(T3_USAGE_CACHE);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        // Two real, otherwise identical receipts in one session. A different provider
        // instance saved the same pair with different receipt IDs and one distinct session.
        let current = json!({
            "version": 2, "strings": ["model", "session", "other"],
            "accounts": {
                "first": {"untilMs": ms, "records": [
                    [ms, 0, 1, 10, 20, 0, 5, null, "a"],
                    [ms, 0, 1, 10, 20, 0, 5, null, "a"],
                    [ms, 0, 1, 10, 20, 0, 5, null, "b"]
                ]},
                "second": {"untilMs": ms, "records": [
                    [ms, 0, 1, 10, 20, 0, 5, null, "alias-a"],
                    [ms, 0, 1, 10, 20, 0, 5, null, "alias-b"],
                    [ms, 0, 2, 10, 20, 0, 5, null, "different-session"]
                ]},
                "empty": {"untilMs": ms, "records": []}
            }
        });
        let legacy = json!({
            "version": 1, "strings": ["session", "model"],
            "accounts": {"old": {"untilMs": ms, "records": [
                [ms, 1, 0, 10, 20, 0, 5, 0.1, "renamed"],
                [ms - 10, 1, 0, 1, 0, 0, 1, null, "legacy-only"],
                [ms, 1, 0, 10, 0, 0, 5, null, "different-counts"]
            ]}}
        });
        std::fs::write(&path, current.to_string()).unwrap();
        std::fs::write(home.path().join(exports::EXPORTS[1].0), legacy.to_string()).unwrap();
        let now = ms as f64 / 1000.0;
        let read = || {
            usage_rows(
                home.path(),
                now - 10.0,
                now,
                &ModelPricing::default(),
                &CancelToken::new(),
            )
            .unwrap()
        };
        let rows = read();
        assert_eq!(rows.len(), 5);
        assert_eq!(
            rows.iter().map(|r| r.tokens.total_tokens()).sum::<i64>(),
            122
        );

        // Partial replacement of one cache must not hide the other account.
        std::fs::write(path, "{").unwrap();
        assert_eq!(read().len(), 3);
    }

    #[test]
    fn an_export_does_not_suppress_earlier_runs_in_the_same_session() {
        let home = tempfile::tempdir().unwrap();
        let now = chrono::Utc::now().timestamp() as f64;
        let ms = (now * 1000.0) as i64;
        write_cache(
            home.path(),
            ms,
            json!([[ms, 0, 1, 1, 0, 0, 2, null, "export"]]),
        );
        let path = home.path().join(T3_USAGE_CACHE);
        let mut cache: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        cache["accounts"]["key"]["sinceMs"] = json!(ms - 20_000);
        std::fs::write(path, cache.to_string()).unwrap();
        write_store(
            home.path(),
            &[
                (
                    "old",
                    "agent-covered",
                    "grok-4.7",
                    now - 60.0,
                    now - 50.0,
                    10,
                ),
                (
                    "included",
                    "agent-covered",
                    "grok-4.7",
                    now - 15.0,
                    now - 10.0,
                    20,
                ),
                (
                    "other",
                    "agent-other",
                    "grok-4.7",
                    now - 15.0,
                    now - 10.0,
                    30,
                ),
            ],
        );
        let rows = usage_rows(
            home.path(),
            now - 90.0,
            now,
            &ModelPricing::default(),
            &CancelToken::new(),
        )
        .unwrap();
        let mut outputs = rows.iter().map(|row| row.tokens.output).collect::<Vec<_>>();
        outputs.sort();
        assert_eq!(outputs, [2, 10, 30]);
    }
}

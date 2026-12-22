//! Freebuff Desktop records start, finish, and output tokens only on its auto-run manager calls.
//! Chat turns keep usage without timing, so they never become speed samples. Only those timing
//! fields are projected; transcripts and the rest of the manager receipt are never read. A receipt
//! is updated when its manager call finishes, so `updated_at` (a plain column) bounds the window
//! before any JSON is parsed.

use super::streaming::{self, Call};
use super::{model_name, ReadIssue, Reading, Sample, ScanWindow};
use crate::context::{CancelToken, Cancelled};
use crate::sqlite;
use rusqlite::params;
use std::path::Path;

const RECEIPTS: &str = "\
    SELECT json_extract(r.manager_json, '$.finishedAt'), json_extract(r.manager_json, '$.durationMs'), \
           json_extract(r.manager_json, '$.usage.outputTokens'), json_extract(r.manager_json, '$.model'), \
           json_extract(r.manager_json, '$.usage.inputTokens'), \
           json_extract(r.manager_json, '$.usage.cachedInputTokens') \
    FROM auto_run_decision_receipts r JOIN threads t ON t.id = r.thread_id \
    WHERE r.updated_at >= ?1 AND t.harness_id = 'codebuff' AND json_valid(r.manager_json) \
      AND json_extract(r.manager_json, '$.harnessId') = 'codebuff' \
      AND COALESCE(json_extract(r.manager_json, '$.usageIncomplete'), 0) = 0 \
      AND typeof(json_extract(r.manager_json, '$.finishedAt')) = 'integer' \
      AND json_extract(r.manager_json, '$.finishedAt') BETWEEN ?1 AND ?2 \
      AND typeof(json_extract(r.manager_json, '$.durationMs')) = 'integer' \
      AND typeof(json_extract(r.manager_json, '$.usage.outputTokens')) = 'integer'";

pub(super) fn scan(
    home: &Path,
    window: ScanWindow,
    cancel: &CancelToken,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let mut calls = Vec::new();
    let root = home.join(".config/freebuff-desktop/projects");
    let projects = match std::fs::read_dir(&root) {
        Ok(projects) => projects,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(reading),
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let mut databases: Vec<_> = projects
        .filter_map(|entry| entry.ok().map(|entry| entry.path().join("desktop-v2.db")))
        // A store untouched since the window opened cannot hold a call that finished inside it.
        .filter(|path| changed_since(path, window.history_start_ms()))
        .collect();
    databases.sort();
    for path in databases {
        cancel.check()?;
        let connection = match sqlite::open_read_only(&path) {
            Ok(Some(connection)) => connection,
            Ok(None) => continue,
            Err(_) => {
                reading.issue = Some(ReadIssue::Unavailable);
                continue;
            }
        };
        let result = (|| -> rusqlite::Result<()> {
            let mut statement = connection.prepare(RECEIPTS)?;
            let mut rows = statement.query(params![window.history_start_ms(), window.now_ms])?;
            while !cancel.is_cancelled() {
                let Some(row) = rows.next()? else { break };
                let sample = Sample {
                    finished_ms: row.get(0)?,
                    duration_ms: row.get(1)?,
                    output_tokens: row.get(2)?,
                    model: row
                        .get::<_, Option<String>>(3)?
                        .as_deref()
                        .and_then(model_name),
                };
                // Calls without an input count can't be split into reading and writing time.
                if let Some(input) = row.get::<_, Option<i64>>(4)? {
                    let cached = row
                        .get::<_, Option<i64>>(5)?
                        .unwrap_or(0)
                        .clamp(0, input.max(0));
                    calls.push(Call {
                        finished_ms: sample.finished_ms,
                        duration_ms: sample.duration_ms,
                        uncached_input: input - cached,
                        cached_input: cached,
                        output: sample.output_tokens,
                    });
                }
                reading.add(&sample, window);
            }
            Ok(())
        })();
        cancel.check()?;
        // Stores created before manager receipts existed simply have none.
        if let Err(error) = result {
            if !error.to_string().contains("no such table") {
                reading.issue = Some(ReadIssue::Unavailable);
            }
        }
    }
    reading.streaming = streaming::estimate_periods(&calls, window);
    Ok(reading)
}

/// Whether the store or its WAL was written since `since_ms`. An empty WAL holds no frames, so its
/// timestamp alone does not mark the store as changed.
fn changed_since(path: &Path, since_ms: i64) -> bool {
    [
        (path.to_path_buf(), false),
        (path.with_extension("db-wal"), true),
    ]
    .iter()
    .any(|(file, is_sidecar)| {
        std::fs::metadata(file)
            .ok()
            .filter(|meta| !is_sidecar || meta.len() > 0)
            .and_then(|meta| meta.modified().ok())
            .and_then(|modified| modified.duration_since(std::time::UNIX_EPOCH).ok())
            .is_some_and(|age| age.as_millis() as i64 >= since_ms)
    })
}

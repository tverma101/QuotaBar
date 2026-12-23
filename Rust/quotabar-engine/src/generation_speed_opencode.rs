//! OpenCode (2.x) keeps one `session_message` row per model call, and current versions record when
//! the call's first token arrived (`time.firstToken`) and when its stream ended (`time.streamed`).
//! That interval is pure writing time: prompt reading before the first token and tool execution
//! after the stream are both outside it. Rows without a first-token time (older OpenCode) are left
//! out rather than mixed in with a different interval. Only timing, token counts and the model id
//! are projected; message content lives in other tables and is never read.
//! Row semantics follow Agent Speed's OpenCode specification, section 4.5.
//! <https://github.com/zoefix/agent-speed/blob/main/spec/METRICS.md>

use super::{model_name, ReadIssue, Reading, Sample, ScanWindow};
use crate::context::{CancelToken, Cancelled};
use crate::sqlite;
use rusqlite::params;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// A call can start before the window opens and still finish inside it.
const MAX_CALL_MS: i64 = 300_000;
/// These databases reach gigabytes, so a month of calls can outlast the default five seconds.
const QUERY_BUDGET: Duration = Duration::from_secs(60);

/// Fork copies keep their original creation time, which is older than the forked session; Agent
/// Speed skips them by that gap so a copied call never counts twice. Errored calls are dropped.
const RESPONSES: &str = "\
    SELECT json_extract(m.data, '$.time.firstToken'), json_extract(m.data, '$.time.streamed'), \
           json_extract(m.data, '$.tokens.output'), json_extract(m.data, '$.tokens.reasoning'), \
           json_extract(m.data, '$.model.id') \
    FROM session_message m JOIN session_v2 s ON s.id = m.session_id \
    WHERE m.type = 'assistant' AND m.time_created BETWEEN ?1 AND ?2 AND json_valid(m.data) \
      AND json_type(m.data, '$.error') IS NULL \
      AND COALESCE(json_extract(m.data, '$.time.created'), m.time_created) >= s.time_created - 2000 \
      AND typeof(json_extract(m.data, '$.time.firstToken')) = 'integer' \
      AND typeof(json_extract(m.data, '$.time.streamed')) = 'integer' \
      AND json_extract(m.data, '$.time.streamed') BETWEEN ?3 AND ?2";

/// Every `opencode*.db` in OpenCode's data folder (one per release channel), like the usage
/// provider: `$OPENCODE_DATA_DIR`, else `$XDG_DATA_HOME/opencode`, else `~/.local/share/opencode`.
pub(super) fn databases(home: &Path, environment: &dyn Fn(&str) -> Option<String>) -> Vec<PathBuf> {
    let configured = |name: &str| environment(name).filter(|value| !value.trim().is_empty());
    let directory = configured("OPENCODE_DATA_DIR")
        .map(|value| crate::paths::expand_home(value.trim()))
        .or_else(|| {
            configured("XDG_DATA_HOME")
                .map(|value| crate::paths::expand_home(value.trim()).join("opencode"))
        })
        .unwrap_or_else(|| home.join(".local/share/opencode"));
    let Ok(entries) = std::fs::read_dir(&directory) else {
        return Vec::new();
    };
    let mut paths: Vec<_> = entries
        .filter_map(|entry| {
            let name = entry.ok()?.file_name().into_string().ok()?;
            (name.starts_with("opencode") && name.ends_with(".db")).then(|| directory.join(name))
        })
        .collect();
    paths.sort();
    paths
}

pub(super) fn scan(
    databases: &[PathBuf],
    window: ScanWindow,
    cancel: &CancelToken,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let mut supported = 0;
    let mut unsupported = 0;
    for path in databases {
        cancel.check()?;
        let connection = match sqlite::open_read_only_within(path, QUERY_BUDGET) {
            Ok(Some(connection)) => connection,
            Ok(None) => continue,
            Err(_) => {
                reading.issue = Some(ReadIssue::Unavailable);
                continue;
            }
        };
        let result = (|| -> rusqlite::Result<()> {
            let mut statement = connection.prepare(RESPONSES)?;
            let mut rows = statement.query(params![
                window.history_start_ms().saturating_sub(MAX_CALL_MS),
                window.now_ms,
                window.history_start_ms()
            ])?;
            while !cancel.is_cancelled() {
                let Some(row) = rows.next()? else { break };
                let first_ms: i64 = row.get(0)?;
                let finished_ms: i64 = row.get(1)?;
                // OpenCode reports reasoning separately from the rest of the output.
                let tokens = [row.get::<_, Option<i64>>(2)?, row.get::<_, Option<i64>>(3)?]
                    .into_iter()
                    .flatten()
                    .map(|value| value.max(0))
                    .fold(0_i64, i64::saturating_add);
                reading.add(
                    &Sample {
                        finished_ms,
                        duration_ms: finished_ms.saturating_sub(first_ms),
                        output_tokens: tokens,
                        model: row
                            .get::<_, Option<String>>(4)?
                            .as_deref()
                            .and_then(model_name),
                        prompt: None,
                    },
                    window,
                );
            }
            Ok(())
        })();
        cancel.check()?;
        match result {
            Ok(()) => supported += 1,
            // Legacy (1.x) stores keep no per-call stream timing.
            Err(error) if error.to_string().contains("no such table") => unsupported += 1,
            Err(_) => reading.issue = Some(ReadIssue::Unavailable),
        }
    }
    if supported == 0 && unsupported > 0 && reading.issue.is_none() {
        reading.issue = Some(ReadIssue::Unsupported);
    }
    Ok(reading)
}

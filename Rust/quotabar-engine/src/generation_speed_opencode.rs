//! OpenCode (2.x) keeps one `session_message` row per model call, and current versions record when
//! the call's first token arrived (`time.firstToken`) and when its stream ended (`time.streamed`).
//! That interval is pure writing time: prompt reading before the first token and tool execution
//! after the stream are both outside it. Rows without a first-token time (older OpenCode) are left
//! out rather than mixed in with a different interval. Only timing, token counts and the model id
//! are projected; message content lives in other tables and is never read.
//! Row semantics follow Agent Speed's OpenCode specification, section 4.5.
//! <https://github.com/zoefix/agent-speed/blob/main/spec/METRICS.md>

use super::store::{self, DatabaseRead, DatabaseStamp};
use super::{model_name, ReadIssue, Reading, Sample, ScanWindow};
use crate::context::{CancelToken, Cancelled};
use crate::providers::opencode::auth;
use crate::sqlite;
use rusqlite::params;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// A call can start before the window opens and still finish inside it.
const MAX_CALL_MS: i64 = 300_000;
/// These databases reach gigabytes, so a month of calls can outlast the default five seconds.
const QUERY_BUDGET: Duration = Duration::from_secs(60);
const SOURCE: &str = "opencode";

/// Fork copies keep their original creation time, which is older than the forked session; Agent
/// Speed skips them by that gap so a copied call never counts twice. Errored calls are dropped.
const RESPONSES: &str = "\
    SELECT json_extract(m.data, '$.time.firstToken'), json_extract(m.data, '$.time.streamed'), \
           json_extract(m.data, '$.tokens.output'), json_extract(m.data, '$.tokens.reasoning'), \
           json_extract(m.data, '$.model.id') \
    FROM session_message m JOIN session_v2 s ON s.id = m.session_id \
    WHERE m.type = 'assistant' AND m.time_created >= ?1 AND json_valid(m.data) \
      AND json_type(m.data, '$.error') IS NULL \
      AND COALESCE(json_extract(m.data, '$.time.created'), m.time_created) >= s.time_created - 2000 \
      AND typeof(json_extract(m.data, '$.time.firstToken')) = 'integer' \
      AND typeof(json_extract(m.data, '$.time.streamed')) = 'integer' \
      AND json_extract(m.data, '$.time.streamed') >= ?2";

/// Use the same primary and additional profile databases as OpenCode usage accounting.
pub(super) fn databases(
    home: &Path,
    environment: &dyn Fn(&str) -> Option<String>,
) -> Result<Vec<PathBuf>, auth::AuthError> {
    databases_for_platform(home, environment, cfg!(windows))
}

fn databases_for_platform(
    home: &Path,
    environment: &dyn Fn(&str) -> Option<String>,
    is_windows: bool,
) -> Result<Vec<PathBuf>, auth::AuthError> {
    let directory = auth::data_directory(home, environment);
    use crate::providers::opencode::locations;
    let configured = environment("QUOTABAR_OPENCODE_HISTORY_DIRS");
    let mut files = if is_windows {
        let roots = locations::windows_history_dirs(
            environment("OPENCODE_DATA_DIR").as_deref(),
            environment("XDG_DATA_HOME")
                .as_deref()
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .map(Path::new),
            Some(home),
            environment("LOCALAPPDATA").as_deref().map(Path::new),
            configured.as_deref(),
        )
        .map_err(|e| auth::AuthError::CredentialsUnreadable(e.into()))?;
        match roots.split_first() {
            Some((first, rest)) => auth::history_databases(first, rest)?,
            None => Vec::new(),
        }
    } else {
        let additional: Vec<_> = configured
            .as_deref()
            .unwrap_or_default()
            .split([',', '\n'])
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(crate::paths::expand_home)
            .collect();
        auth::history_databases(&directory, &additional)?
    };
    if let Some(db) =
        locations::database_override(environment("OPENCODE_DB").as_deref(), &directory)
    {
        let canonical = db
            .canonicalize()
            .map_err(|e| auth::AuthError::CredentialsUnreadable(e.to_string()))?;
        if !files
            .iter()
            .any(|p| p == &db || p.canonicalize().is_ok_and(|v| v == canonical))
        {
            files.push(canonical);
        }
    }
    Ok(files)
}

pub(super) fn scan(
    databases: &[PathBuf],
    window: ScanWindow,
    cancel: &CancelToken,
    saved: store::SavedTiming,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let mut supported = 0;
    let mut unsupported = 0;
    let since_ms = window.history_start_ms();
    for path in databases {
        cancel.check()?;
        let stamp = DatabaseStamp::read(path).ok();
        let reusable = stamp.and_then(|stamp| {
            store::load::<DatabaseRead, Sample>(saved, SOURCE, path)
                .filter(|entry| entry.stamp.covers(stamp, since_ms))
        });
        let samples = match reusable {
            Some(entry) => entry.rows,
            None => match read(path, since_ms, cancel)? {
                Read::Missing => continue,
                Read::Unsupported => {
                    unsupported += 1;
                    continue;
                }
                Read::Failed(samples) => {
                    reading.issue = Some(ReadIssue::Unavailable);
                    samples
                }
                Read::Complete(samples) => {
                    // A write during the read leaves it unclear which revision these rows match.
                    if let Some(stamp) =
                        stamp.filter(|&stamp| DatabaseStamp::read(path).ok() == Some(stamp))
                    {
                        store::save(
                            saved,
                            SOURCE,
                            path,
                            &DatabaseRead { stamp, since_ms },
                            &samples,
                        );
                    }
                    samples
                }
            },
        };
        supported += 1;
        for sample in &samples {
            reading.add(sample, window);
        }
    }
    if supported == 0 && unsupported > 0 && reading.issue.is_none() {
        reading.issue = Some(ReadIssue::Unsupported);
    }
    Ok(reading)
}

enum Read {
    Missing,
    /// Legacy (1.x) stores keep no per-call stream timing.
    Unsupported,
    /// Holds the calls read before the failure. Shown with a notice, never saved.
    Failed(Vec<Sample>),
    Complete(Vec<Sample>),
}

/// Every timed call since `since_ms`. Calls dated in the future are included, because the result can
/// be reused once their time comes; `Reading::add` leaves them out until then.
fn read(path: &Path, since_ms: i64, cancel: &CancelToken) -> Result<Read, Cancelled> {
    let connection = match sqlite::open_read_only_for_scan(path, true, QUERY_BUDGET) {
        Ok(Some(connection)) => connection,
        Ok(None) => return Ok(Read::Missing),
        Err(_) => return Ok(Read::Failed(Vec::new())),
    };
    let mut samples = Vec::new();
    let result = (|| -> rusqlite::Result<()> {
        let mut statement = connection.prepare(RESPONSES)?;
        let mut rows = statement.query(params![since_ms.saturating_sub(MAX_CALL_MS), since_ms])?;
        while !cancel.is_cancelled() {
            let Some(row) = rows.next()? else { break };
            let first_ms: i64 = row.get(0)?;
            let finished_ms: i64 = row.get(1)?;
            // OpenCode reports reasoning separately from the rest of the output.
            let output_tokens = [row.get::<_, Option<i64>>(2)?, row.get::<_, Option<i64>>(3)?]
                .into_iter()
                .flatten()
                .map(|value| value.max(0))
                .fold(0_i64, i64::saturating_add);
            samples.push(Sample {
                finished_ms,
                duration_ms: finished_ms.saturating_sub(first_ms),
                output_tokens,
                model: row
                    .get::<_, Option<String>>(4)?
                    .as_deref()
                    .and_then(model_name),
                prompt: None,
            });
        }
        Ok(())
    })();
    // Checked before the rows are used, so a read cut short is never saved as complete.
    cancel.check()?;
    Ok(match result {
        Ok(()) => Read::Complete(samples),
        Err(error) if error.to_string().contains("no such table") => Read::Unsupported,
        Err(_) => Read::Failed(samples),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_speed_scan_includes_localappdata_and_opencode_db_override() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        let local_app_data = root.path().join("LocalAppData");
        let local_opencode = local_app_data.join("opencode");
        std::fs::create_dir_all(&local_opencode).unwrap();
        let local_db = local_opencode.join("opencode.db");
        std::fs::write(&local_db, b"fixture").unwrap();
        let custom_db = root.path().join("custom.sqlite");
        std::fs::write(&custom_db, b"fixture").unwrap();

        let env = |name: &str| match name {
            "LOCALAPPDATA" => Some(local_app_data.to_string_lossy().into_owned()),
            "OPENCODE_DB" => Some(custom_db.to_string_lossy().into_owned()),
            _ => None,
        };
        let found = databases_for_platform(&home, &env, true).unwrap();
        assert!(found.contains(&local_db), "{found:?}");
        assert!(
            found.contains(&custom_db.canonicalize().unwrap()),
            "{found:?}"
        );

        // Explicit OPENCODE_DATA_DIR must suppress the default LOCALAPPDATA fallback.
        let explicit = root.path().join("explicit");
        std::fs::create_dir_all(&explicit).unwrap();
        let explicit_db = explicit.join("opencode.db");
        std::fs::write(&explicit_db, b"fixture").unwrap();
        let env_explicit = |name: &str| match name {
            "OPENCODE_DATA_DIR" => Some(explicit.to_string_lossy().into_owned()),
            "LOCALAPPDATA" => Some(local_app_data.to_string_lossy().into_owned()),
            _ => None,
        };
        let found_explicit = databases_for_platform(&home, &env_explicit, true).unwrap();
        assert_eq!(found_explicit, vec![explicit_db]);
    }
}

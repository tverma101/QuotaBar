//! Devin CLI records per-response timing in its local session database. Each assistant message
//! carries `metadata.metrics` with the whole response time, output tokens, and prompt tokens, plus
//! the model and finish time. Duplicate copies of one request share a `request_id` and count once.
//! Only those timing and token fields are projected; message content is never read.

use super::store::{self, DatabaseRead, DatabaseStamp};
use super::{model_name, streaming, Prompt, ReadIssue, Reading, Sample, ScanWindow};
use crate::context::{CancelToken, Cancelled};
use crate::sqlite;
use crate::time;
use rusqlite::params;
use std::path::{Path, PathBuf};
use std::time::Duration;

const SOURCE: &str = "devin";
/// The session database can grow to gigabytes, so a month of calls may outlast the default budget.
const QUERY_BUDGET: Duration = Duration::from_secs(30);
/// A row is saved after its response finishes; keep a day of slack for clock skew.
const ROW_TIME_MARGIN_SECS: i64 = 86_400;

/// Every timed assistant response whose row was written since the window opened. `row_id` breaks
/// ties between duplicate copies of the same request, keeping the newest copy.
const RESPONSES: &str = "\
    WITH metered AS (\
        SELECT row_id, \
               json_extract(chat_message, '$.metadata.request_id') AS request_id, \
               json_extract(chat_message, '$.metadata.created_at') AS created_at, \
               json_extract(chat_message, '$.metadata.started_generation_at') AS started_at, \
               json_extract(chat_message, '$.metadata.generation_model') AS model, \
               json_extract(chat_message, '$.metadata.metrics') AS metrics \
        FROM message_nodes \
        WHERE message_nodes.created_at >= ?1 AND json_valid(chat_message) \
          AND json_extract(chat_message, '$.role') = 'assistant' \
          AND json_type(chat_message, '$.metadata.metrics') = 'object' \
          AND json_type(chat_message, '$.metadata.metrics.output_tokens') = 'integer' \
          AND json_type(chat_message, '$.metadata.metrics.total_time_ms') = 'integer'\
    ), unique_calls AS (\
        SELECT *, row_number() OVER (PARTITION BY request_id, \
            CASE WHEN request_id IS NULL OR request_id = '' THEN row_id ELSE 0 END \
            ORDER BY row_id DESC) AS copy_rank \
        FROM metered\
    ) \
    SELECT created_at, started_at, model, \
           json_extract(metrics, '$.total_time_ms'), \
           json_extract(metrics, '$.output_tokens'), \
           json_extract(metrics, '$.input_tokens'), \
           json_extract(metrics, '$.cache_read_tokens') \
    FROM unique_calls WHERE copy_rank = 1";

pub(super) fn scan(
    home: &Path,
    environment: &dyn Fn(&str) -> Option<String>,
    window: ScanWindow,
    cancel: &CancelToken,
    saved: store::SavedTiming,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let env_path = |name| {
        environment(name)
            .filter(|path| !path.is_empty())
            .map(PathBuf::from)
    };
    let roots = crate::providers::devin::history_source::data_roots(
        env_path("XDG_DATA_HOME"),
        cfg!(windows).then(|| env_path("APPDATA").unwrap_or_else(|| home.join("AppData/Roaming"))),
        Some(home.to_path_buf()),
        cfg!(windows)
            .then(|| env_path("LOCALAPPDATA").unwrap_or_else(|| home.join("AppData/Local"))),
    );
    let cli = match crate::providers::devin::history_source::locate_cli(roots) {
        Ok(Some(cli)) => cli,
        Ok(None) => return Ok(reading),
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let database = cli.join("sessions.db");
    let path = database.as_path();
    let since_ms = window.history_start_ms();
    let stamp = match DatabaseStamp::read(path) {
        Ok(stamp) => stamp,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(reading),
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let reusable = store::load::<DatabaseRead, Sample>(saved, SOURCE, path)
        .filter(|entry| entry.stamp.covers(stamp, since_ms));
    let (samples, cached) = match reusable {
        Some(entry) => (entry.rows, true),
        None => match read(path, since_ms, cancel)? {
            Read::Missing => return Ok(reading),
            Read::Unsupported => {
                reading.issue = Some(ReadIssue::Unsupported);
                return Ok(reading);
            }
            Read::Failed(samples) => {
                reading.issue = Some(ReadIssue::Unavailable);
                (samples, false)
            }
            Read::Complete(samples) => {
                // A write during the read leaves it unclear which revision these rows match.
                if DatabaseStamp::read(path).ok() == Some(stamp) {
                    store::save(
                        saved,
                        SOURCE,
                        path,
                        &DatabaseRead { stamp, since_ms },
                        &samples,
                    );
                }
                (samples, false)
            }
        },
    };
    reading.databases = Some(super::DatabaseFiles {
        parsed: usize::from(!cached),
        cache_hits: usize::from(cached),
    });
    for sample in &samples {
        reading.add(sample, window);
    }
    streaming::separate_waiting(&mut reading);
    Ok(reading)
}

enum Read {
    Missing,
    /// A store without the assistant-message timing columns.
    Unsupported,
    /// Holds the calls read before the failure. Shown with a notice, never saved.
    Failed(Vec<Sample>),
    Complete(Vec<Sample>),
}

fn read(path: &Path, since_ms: i64, cancel: &CancelToken) -> Result<Read, Cancelled> {
    let connection = match sqlite::open_read_only_within(path, QUERY_BUDGET) {
        Ok(Some(connection)) => connection,
        Ok(None) => return Ok(Read::Missing),
        Err(_) => return Ok(Read::Failed(Vec::new())),
    };
    let mut samples = Vec::new();
    let result = (|| -> rusqlite::Result<()> {
        let mut statement = connection.prepare(RESPONSES)?;
        let since_secs = since_ms
            .div_euclid(1000)
            .saturating_sub(ROW_TIME_MARGIN_SECS);
        let mut rows = statement.query(params![since_secs])?;
        while !cancel.is_cancelled() {
            let Some(row) = rows.next()? else { break };
            let created: Option<String> = row.get(0)?;
            let started: Option<String> = row.get(1)?;
            let model: Option<String> = row.get(2)?;
            let total_ms: i64 = row.get(3)?;
            let output_tokens: i64 = row.get(4)?;
            if total_ms <= 0 || output_tokens <= 0 {
                continue;
            }
            let input_tokens: Option<i64> = row.get(5)?;
            let cache_read: Option<i64> = row.get(6)?;
            let finished_ms = created
                .as_deref()
                .and_then(time::parse_iso8601)
                .map(|seconds| (seconds * 1000.0).round() as i64)
                .or_else(|| {
                    started
                        .as_deref()
                        .and_then(time::parse_iso8601)
                        .and_then(|seconds| {
                            ((seconds * 1000.0).round() as i64).checked_add(total_ms)
                        })
                });
            let Some(finished_ms) = finished_ms else {
                continue;
            };
            let prompt = input_tokens.map(|input| Prompt {
                uncached: input.max(0),
                cached: cache_read.unwrap_or(0).max(0),
            });
            samples.push(Sample {
                finished_ms,
                duration_ms: total_ms,
                output_tokens,
                model: model.as_deref().and_then(model_name),
                prompt,
            });
        }
        Ok(())
    })();
    // Checked before the rows are used, so a read cut short is never saved as complete.
    cancel.check()?;
    Ok(match result {
        Ok(()) => Read::Complete(samples),
        Err(error)
            if error.to_string().contains("no such table")
                || error.to_string().contains("no such column") =>
        {
            Read::Unsupported
        }
        Err(_) => Read::Failed(samples),
    })
}

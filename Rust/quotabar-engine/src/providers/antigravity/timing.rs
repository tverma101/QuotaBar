//! Planner-response timing rows for the Token Speed dashboard.
//!
//! Ported from Swift `AntigravityConversationReader`, itself derived from the MIT Agent Speed
//! project (<https://github.com/zoefix/agent-speed>). The scan is strictly local: it reads only
//! Antigravity conversation databases already on disk, never credentials or the network.

use super::timing_proto::Message;
use crate::context::{CancelToken, Cancelled};
use rusqlite::types::ValueRef;
use rusqlite::Connection;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

#[path = "timing_cache.rs"]
mod timing_cache;
use crate::generation_speed::store::{DatabaseStamp, SavedTiming};

const STEP_SIZE_GUARD: i64 = 1_048_576;
const MAX_TOKENS: u64 = 10_000_000;
const OPEN_STATUSES: [i64; 5] = [1, 2, 8, 9, 11];
const FAILED_STATUSES: [i64; 3] = [6, 7, 12];

/// The fields the TPS scan needs from one completed planner response.
#[derive(Clone)]
pub struct AntigravityResponse {
    pub key: String,
    pub start_ms: i64,
    pub end_ms: i64,
    pub output_tokens: i64,
    pub model: Option<String>,
}

#[derive(Default)]
pub struct GenerationResponseScan {
    pub responses: Vec<AntigravityResponse>,
    pub has_read_failures: bool,
    pub databases_parsed: usize,
    pub database_cache_hits: usize,
}

/// Fold every planner response in the window, deduplicated by response key. Each store fails open
/// so one unreadable database does not drop the rest; cancellation aborts the whole scan.
pub fn scan_responses(
    home: &Path,
    since_ms: i64,
    now_ms: i64,
    cancel: &CancelToken,
    saved: SavedTiming,
) -> Result<GenerationResponseScan, Cancelled> {
    let paths = conversation_databases(home);
    // Each database is independent, so a cold scan reads them on a few threads. Results keep path
    // order so deduplication below picks the same copy of a response as a sequential read.
    let next = AtomicUsize::new(0);
    let workers = std::thread::available_parallelism()
        .map_or(1, |count| count.get())
        .clamp(1, MAX_READ_THREADS)
        .min(paths.len().max(1));
    let mut outcomes: Vec<Option<Outcome>> = (0..paths.len()).map(|_| None).collect();
    let read = || -> Result<Vec<(usize, Outcome)>, Cancelled> {
        let mut done = Vec::new();
        loop {
            let index = next.fetch_add(1, Ordering::Relaxed);
            let Some(path) = paths.get(index) else {
                return Ok(done);
            };
            cancel.check()?;
            done.push((index, read_one(path, since_ms, cancel, saved)?));
        }
    };
    let batches = std::thread::scope(|scope| {
        let handles: Vec<_> = (1..workers).map(|_| scope.spawn(read)).collect();
        let mut batches = vec![read()];
        batches.extend(handles.into_iter().map(|handle| {
            handle
                .join()
                .unwrap_or_else(|panic| std::panic::resume_unwind(panic))
        }));
        batches
    });
    for batch in batches {
        for (index, outcome) in batch? {
            outcomes[index] = Some(outcome);
        }
    }

    let mut seen = HashSet::new();
    let mut result = GenerationResponseScan::default();
    for outcome in outcomes.into_iter().flatten() {
        let rows = match outcome {
            Outcome::Skipped => continue,
            Outcome::Failed => {
                result.has_read_failures = true;
                continue;
            }
            Outcome::Cached(rows) => {
                result.database_cache_hits += 1;
                rows
            }
            Outcome::Parsed { rows, complete } => {
                result.databases_parsed += 1;
                result.has_read_failures |= !complete;
                rows
            }
        };
        for row in rows.iter() {
            let start = row.start_ms;
            let duration = row.end_ms - start;
            if start <= 0
                || row.end_ms < since_ms
                || row.end_ms > now_ms
                || !(200..=300_000).contains(&duration)
                || row.output_tokens <= 0
                || !seen.insert(row.key.clone())
            {
                continue;
            }
            result.responses.push(row.clone());
        }
    }
    Ok(result)
}

/// Enough threads to overlap SQLite reads and protobuf decoding without crowding the app.
const MAX_READ_THREADS: usize = 6;

enum Outcome {
    Skipped,
    Failed,
    Cached(Arc<[AntigravityResponse]>),
    Parsed {
        rows: Arc<[AntigravityResponse]>,
        complete: bool,
    },
}

fn read_one(
    path: &Path,
    since_ms: i64,
    cancel: &CancelToken,
    saved: SavedTiming,
) -> Result<Outcome, Cancelled> {
    let stamp = match DatabaseStamp::read(path) {
        Ok(stamp) if stamp.updated_since(since_ms) => stamp,
        Ok(_) => return Ok(Outcome::Skipped),
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Outcome::Skipped),
        Err(_) => return Ok(Outcome::Failed),
    };
    if let Some(rows) = timing_cache::read(path, stamp, since_ms, saved) {
        return Ok(Outcome::Cached(rows));
    }
    let Some((rows, models_read)) = read_database(path, since_ms, cancel)? else {
        return Ok(Outcome::Failed);
    };
    let rows: Arc<[AntigravityResponse]> = rows.into();
    if models_read && DatabaseStamp::read(path).ok() == Some(stamp) {
        timing_cache::store(path, stamp, since_ms, Arc::clone(&rows), saved);
    }
    Ok(Outcome::Parsed {
        rows,
        complete: models_read,
    })
}

/// Every conversation database under the local stores, in path order (stable for dedup), skipping
/// any whose content cannot hold an in-window row. Root/listing failures are skipped exactly as the
/// Swift reader did; failures after a database has been selected are reported by the scan.
fn conversation_databases(home: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let discovered = super::scanner::roots::ConversationRoots::discover(home);
    for conversations in discovered.directories {
        let Ok(entries) = fs::read_dir(&conversations) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            if name.starts_with('.') || !name.to_ascii_lowercase().ends_with(".db") {
                continue;
            }
            if entry
                .file_type()
                .map(|kind| kind.is_symlink())
                .unwrap_or(true)
            {
                continue;
            }
            if !is_conversation_database_name(&name) {
                continue;
            }
            found.push(path);
        }
    }
    found.sort();
    found
}

/// UUID-shaped database names only — `conversation_summaries.db` and friends are not conversations.
fn is_conversation_database_name(name: &str) -> bool {
    let Some(stem) = name.strip_suffix(".db") else {
        return false;
    };
    if stem.len() != 36 {
        return false;
    }
    for (index, byte) in stem.bytes().enumerate() {
        let hyphen = matches!(index, 8 | 13 | 18 | 23);
        if hyphen != (byte == b'-') {
            return false;
        }
        if !hyphen && !byte.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

pub(crate) fn clear_cache() {
    timing_cache::clear();
}

fn read_database(
    path: &Path,
    since_ms: i64,
    cancel: &CancelToken,
) -> Result<Option<(Vec<AntigravityResponse>, bool)>, Cancelled> {
    let Ok(Some(connection)) = crate::sqlite::open_read_only(path) else {
        return Ok(None);
    };
    // Match timing and model metadata from the same SQLite snapshot.
    let Ok(snapshot) = connection.unchecked_transaction() else {
        return Ok(None);
    };
    let conversation_id = path
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or_default()
        .to_string();
    let Some(mut rows) = read_steps(&snapshot, since_ms, &conversation_id, cancel)? else {
        return Ok(None);
    };
    let mut models_read = true;
    if !rows.is_empty() {
        let step_ids = rows
            .iter()
            .filter_map(|(index, _)| u64::try_from(*index).ok())
            .collect();
        if let Some(models) = read_step_models(&snapshot, &step_ids, cancel)? {
            for (id, row) in &mut rows {
                row.model = u64::try_from(*id)
                    .ok()
                    .and_then(|id| models.get(&id))
                    .and_then(|model| model.clone());
            }
        } else {
            models_read = false;
        }
    }
    if snapshot.commit().is_err() {
        return Ok(None);
    }
    Ok(Some((
        rows.into_iter().map(|(_, row)| row).collect(),
        models_read,
    )))
}

/// Resolve only an explicit generation-to-step relation with a recorded response model.
/// Conflicting records leave the response unattributed.
fn read_step_models(
    connection: &Connection,
    steps: &HashSet<u64>,
    cancel: &CancelToken,
) -> Result<Option<HashMap<u64, Option<String>>>, Cancelled> {
    let mut models: HashMap<u64, Option<String>> = HashMap::new();
    let sql = format!(
        "SELECT data FROM gen_metadata WHERE typeof(size) = 'integer' AND size <= {STEP_SIZE_GUARD}
         AND length(data) <= {STEP_SIZE_GUARD}"
    );
    let Ok(mut statement) = connection.prepare(&sql) else {
        return Ok(None);
    };
    let Ok(mut rows) = statement.query([]) else {
        return Ok(None);
    };
    loop {
        cancel.check()?;
        let row = match rows.next() {
            Ok(Some(row)) => row,
            Ok(None) => break,
            Err(_) => return Ok(None),
        };
        let Ok(ValueRef::Blob(data)) = row.get_ref(0) else {
            continue;
        };
        let Some(generation) = Message::parse(data) else {
            continue;
        };
        let Some(model) = generation
            .message(1)
            .and_then(|chat| non_empty(chat.string(19)))
        else {
            continue;
        };
        for step in generation.repeated_uint(2).unwrap_or_default() {
            if !steps.contains(&step) {
                continue;
            }
            models
                .entry(step)
                .and_modify(|stored| {
                    if stored.as_ref() != Some(&model) {
                        *stored = None;
                    }
                })
                .or_insert_with(|| Some(model.clone()));
        }
    }
    Ok(Some(models))
}

fn read_steps(
    connection: &Connection,
    since_ms: i64,
    conversation_id: &str,
    cancel: &CancelToken,
) -> Result<Option<Vec<(i64, AntigravityResponse)>>, Cancelled> {
    let sql = format!(
        "SELECT idx, status, CASE WHEN length(metadata) <= {STEP_SIZE_GUARD} THEN metadata END \
         FROM steps WHERE step_type = 15 ORDER BY idx, rowid"
    );
    let Ok(mut statement) = connection.prepare(&sql) else {
        return Ok(None);
    };
    let Ok(mut rows) = statement.query([]) else {
        return Ok(None);
    };
    let mut result = Vec::new();
    loop {
        let row = match rows.next() {
            Ok(Some(row)) => row,
            Ok(None) => break,
            Err(_) => return Ok(None),
        };
        if cancel.is_cancelled() {
            return Err(Cancelled);
        }
        let Ok(idx) = row.get::<_, i64>(0) else {
            continue;
        };
        let Ok(status) = row.get::<_, i64>(1) else {
            continue;
        };
        let blob = match row.get_ref(2) {
            Ok(ValueRef::Blob(blob)) => blob,
            _ => continue,
        };
        let Some(metadata) = StepMetadata::decode(blob) else {
            continue;
        };
        if OPEN_STATUSES.contains(&status) || FAILED_STATUSES.contains(&status) {
            continue;
        }
        let output = if metadata.output_tokens > 0 {
            metadata.output_tokens
        } else {
            metadata.thinking_tokens + metadata.response_output_tokens
        };
        if output <= 0 {
            continue;
        }
        let (Some(start_ms), Some(end_ms)) = (metadata.created_ms, metadata.finished_generating_ms)
        else {
            continue;
        };
        if end_ms < since_ms {
            continue;
        }
        let key = metadata
            .usage_key
            .unwrap_or_else(|| format!("antigravity:{conversation_id}:{idx}"));
        result.push((
            idx,
            AntigravityResponse {
                key,
                start_ms,
                end_ms,
                output_tokens: output,
                model: None,
            },
        ));
    }
    Ok(Some(result))
}

struct StepMetadata {
    created_ms: Option<i64>,
    finished_generating_ms: Option<i64>,
    usage_key: Option<String>,
    output_tokens: i64,
    thinking_tokens: i64,
    response_output_tokens: i64,
}

impl StepMetadata {
    fn decode(bytes: &[u8]) -> Option<Self> {
        let message = Message::parse(bytes)?;
        let mut step = StepMetadata {
            created_ms: message.timestamp_ms(1),
            finished_generating_ms: message.timestamp_ms(7),
            usage_key: None,
            output_tokens: 0,
            thinking_tokens: 0,
            response_output_tokens: 0,
        };
        if let Some(usage) = message.message(9) {
            let input = usage.uint(2);
            let output = usage.uint(3);
            let cache_read = usage.uint(5);
            let thinking = usage.uint(9);
            let response = usage.uint(10);
            if [input, output, cache_read, thinking, response]
                .iter()
                .any(|value| *value > MAX_TOKENS)
            {
                return None;
            }
            step.output_tokens = output as i64;
            step.thinking_tokens = thinking as i64;
            step.response_output_tokens = response as i64;
            step.usage_key = non_empty(usage.string(11)).or_else(|| non_empty(usage.string(7)));
        }
        Some(step)
    }
}

fn non_empty(raw: String) -> Option<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

#[cfg(test)]
#[path = "timing_tests.rs"]
mod tests;

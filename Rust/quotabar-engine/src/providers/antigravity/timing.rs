//! Planner-response timing rows for the Generation Speed dashboard.
//!
//! Ported from Swift `AntigravityConversationReader`, itself derived from the MIT Agent Speed
//! project (<https://github.com/zoefix/agent-speed>). The scan is strictly local: it reads only
//! Antigravity conversation databases already on disk, never credentials or the network.

use super::scanner;
use super::timing_proto::Message;
use crate::context::{CancelToken, Cancelled};
use rusqlite::types::ValueRef;
use rusqlite::Connection;
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

const STEP_SIZE_GUARD: i64 = 1_048_576;
const MAX_TOKENS: u64 = 10_000_000;
const OPEN_STATUSES: [i64; 5] = [1, 2, 8, 9, 11];
const FAILED_STATUSES: [i64; 3] = [6, 7, 12];

/// One completed planner response. The field names are the engine JSON contract consumed by
/// Swift's `GenerationSpeedScanner`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AntigravityResponse {
    pub key: String,
    pub end_ms: i64,
    pub start_ms: Option<i64>,
    pub output_tokens: i64,
    pub reasoning_tokens: i64,
    pub input_tokens: i64,
    pub cache_read_tokens: i64,
    pub model: Option<String>,
    pub failed: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GenerationResponseScan {
    pub responses: Vec<AntigravityResponse>,
    pub has_read_failures: bool,
}

/// Fold every planner response in the window, deduplicated by response key. Each store fails open
/// so one unreadable database does not drop the rest; cancellation aborts the whole scan.
pub fn scan_responses(
    home: &Path,
    since_ms: i64,
    now_ms: i64,
    cancel: &CancelToken,
) -> Result<GenerationResponseScan, Cancelled> {
    let mut seen = HashSet::new();
    let mut result = GenerationResponseScan::default();
    for path in conversation_databases(home, since_ms) {
        cancel.check()?;
        let Some(rows) = read_database(&path, since_ms, cancel)? else {
            result.has_read_failures = true;
            continue;
        };
        for row in rows {
            let Some(start) = row.start_ms else { continue };
            let duration = row.end_ms - start;
            if start <= 0
                || row.end_ms < start
                || row.end_ms > now_ms
                || !(200..=300_000).contains(&duration)
                || row.output_tokens <= 0
                || !seen.insert(row.key.clone())
            {
                continue;
            }
            result.responses.push(row);
        }
    }
    Ok(result)
}

/// Every conversation database under the local stores, in path order (stable for dedup), skipping
/// any whose content cannot hold an in-window row. Root/listing failures are skipped exactly as the
/// Swift reader did; failures after a database has been selected are reported by the scan.
fn conversation_databases(home: &Path, since_ms: i64) -> Vec<PathBuf> {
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
            if !is_conversation_database_name(&name) || skip_stale(&path, since_ms) {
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

/// True when both the database and an active WAL companion cannot have been written inside the
/// window. Missing files are treated as stale (nothing to fold).
fn skip_stale(path: &Path, since_ms: i64) -> bool {
    fn modified_ms(path: &Path) -> Option<i64> {
        let modified = fs::metadata(path).ok()?.modified().ok()?;
        let millis = modified.duration_since(UNIX_EPOCH).ok()?.as_millis();
        i64::try_from(millis).ok()
    }
    let mut wal_path = path.as_os_str().to_owned();
    wal_path.push("-wal");
    let wal_modified = modified_ms(Path::new(&wal_path));
    let main_modified = modified_ms(path);
    if wal_modified.is_some_and(|mtime| mtime >= since_ms) {
        return false;
    }
    main_modified.map(|mtime| mtime < since_ms).unwrap_or(true)
}

fn read_database(
    path: &Path,
    since_ms: i64,
    cancel: &CancelToken,
) -> Result<Option<Vec<AntigravityResponse>>, Cancelled> {
    let Ok((connection, _immutable)) = scanner::open_readonly(path) else {
        return Ok(None);
    };
    let conversation_id = path
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or_default()
        .to_string();
    let Some(steps) = read_steps(&connection, since_ms, &conversation_id, cancel)? else {
        return Ok(None);
    };
    let generations = read_generations(&connection);
    let executors = read_executors(&connection);
    let step_indices: Vec<i64> = steps.iter().map(|step| step.idx).collect();
    let models = resolve_step_models(&step_indices, &generations, &executors);
    Ok(Some(
        steps
            .into_iter()
            .map(|step| AntigravityResponse {
                key: step.key,
                end_ms: step.end_ms,
                start_ms: step.start_ms,
                output_tokens: step.output_tokens,
                reasoning_tokens: step.thinking_tokens,
                input_tokens: step.input_tokens,
                cache_read_tokens: step.cache_read_tokens,
                model: models.get(&step.idx).cloned(),
                failed: step.failed,
            })
            .collect(),
    ))
}

struct StepRow {
    idx: i64,
    key: String,
    start_ms: Option<i64>,
    end_ms: i64,
    input_tokens: i64,
    output_tokens: i64,
    thinking_tokens: i64,
    cache_read_tokens: i64,
    failed: bool,
}

fn read_steps(
    connection: &Connection,
    since_ms: i64,
    conversation_id: &str,
    cancel: &CancelToken,
) -> Result<Option<Vec<StepRow>>, Cancelled> {
    let sql = format!(
        "SELECT idx, step_type, status, CASE WHEN length(metadata) <= {STEP_SIZE_GUARD} THEN metadata END \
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
        let Ok(status) = row.get::<_, i64>(2) else {
            continue;
        };
        let blob = match row.get_ref(3) {
            Ok(ValueRef::Blob(blob)) => blob,
            _ => continue,
        };
        let Some(metadata) = StepMetadata::decode(blob) else {
            continue;
        };
        if OPEN_STATUSES.contains(&status) {
            continue;
        }
        let output = if metadata.output_tokens > 0 {
            metadata.output_tokens
        } else {
            metadata.thinking_tokens + metadata.response_output_tokens
        };
        if output <= 0 && metadata.input_tokens <= 0 && metadata.cache_read_tokens <= 0 {
            continue;
        }
        let (Some(start_ms), Some(end_ms)) = (metadata.created_ms, metadata.finished_generating_ms)
        else {
            continue;
        };
        if FAILED_STATUSES.contains(&status) || end_ms < since_ms {
            continue;
        }
        let key = metadata
            .usage_key
            .unwrap_or_else(|| format!("antigravity:{conversation_id}:{idx}"));
        result.push(StepRow {
            idx,
            key,
            start_ms: Some(start_ms),
            end_ms,
            input_tokens: metadata.input_tokens,
            output_tokens: output,
            thinking_tokens: metadata.thinking_tokens,
            cache_read_tokens: metadata.cache_read_tokens,
            failed: FAILED_STATUSES.contains(&status),
        });
    }
    Ok(Some(result))
}

#[derive(Clone)]
struct Generation {
    idx: i64,
    step_indices: HashSet<u64>,
    model: Option<String>,
}

#[derive(Clone)]
struct Executor {
    idx: i64,
    last_step_idx: i64,
    model: Option<String>,
}

fn read_generations(connection: &Connection) -> Vec<Generation> {
    let sql = format!(
        "SELECT idx, CASE WHEN typeof(size) = 'integer' AND size <= {STEP_SIZE_GUARD} \
         AND length(data) <= {STEP_SIZE_GUARD} THEN data END FROM gen_metadata ORDER BY idx, rowid"
    );
    let mut result = Vec::new();
    let Ok(mut statement) = connection.prepare(&sql) else {
        return result;
    };
    let Ok(mut rows) = statement.query([]) else {
        return result;
    };
    loop {
        let row = match rows.next() {
            Ok(Some(row)) => row,
            Ok(None) | Err(_) => break,
        };
        let Ok(idx) = row.get::<_, i64>(0) else {
            continue;
        };
        let blob = match row.get_ref(1) {
            Ok(ValueRef::Blob(blob)) => blob,
            _ => continue,
        };
        if let Some(generation) = decode_generation(blob) {
            result.push(Generation {
                idx,
                step_indices: generation.step_indices,
                model: generation.response_model.or(generation.label),
            });
        }
    }
    result
}

fn read_executors(connection: &Connection) -> Vec<Executor> {
    let sql = format!(
        "SELECT idx, CASE WHEN length(data) <= {STEP_SIZE_GUARD} THEN data END \
         FROM executor_metadata ORDER BY idx, rowid"
    );
    let mut result = Vec::new();
    let Ok(mut statement) = connection.prepare(&sql) else {
        return result;
    };
    let Ok(mut rows) = statement.query([]) else {
        return result;
    };
    loop {
        let row = match rows.next() {
            Ok(Some(row)) => row,
            Ok(None) | Err(_) => break,
        };
        let Ok(idx) = row.get::<_, i64>(0) else {
            continue;
        };
        let blob = match row.get_ref(1) {
            Ok(ValueRef::Blob(blob)) => blob,
            _ => continue,
        };
        if let Some(executor) = decode_executor(blob) {
            result.push(Executor {
                idx,
                last_step_idx: executor.last_step_idx,
                model: executor.model,
            });
        }
    }
    result
}

/// Step idx → model, from the lowest generation listing the step, else from the executor run with
/// the smallest `last_step_idx >= the step` (ties: lowest executor idx).
fn resolve_step_models(
    step_indices: &[i64],
    generations: &[Generation],
    executors: &[Executor],
) -> HashMap<i64, String> {
    let mut model_of_step = HashMap::new();
    let mut generation_of_step: HashMap<u64, i64> = HashMap::new();
    let mut sorted = generations.to_vec();
    sorted.sort_by_key(|generation| generation.idx);
    for generation in &sorted {
        for step in &generation.step_indices {
            if generation_of_step
                .get(step)
                .is_some_and(|current| *current <= generation.idx)
            {
                continue;
            }
            generation_of_step.insert(*step, generation.idx);
        }
    }
    let mut generation_by_index = HashMap::new();
    for generation in generations {
        generation_by_index
            .entry(generation.idx)
            .or_insert(generation);
    }
    for (step, generation_idx) in generation_of_step {
        let Some(model) = generation_by_index
            .get(&generation_idx)
            .and_then(|generation| generation.model.as_ref())
        else {
            continue;
        };
        model_of_step.insert(step as i64, model.clone());
    }

    let resolvable: Vec<&Executor> = executors
        .iter()
        .filter(|executor| executor.model.is_some())
        .collect();
    for step in step_indices {
        if model_of_step.contains_key(step) {
            continue;
        }
        let best = resolvable
            .iter()
            .filter(|executor| executor.last_step_idx >= *step)
            .min_by_key(|executor| (executor.last_step_idx, executor.idx));
        if let Some(best) = best {
            if let Some(model) = &best.model {
                model_of_step.insert(*step, model.clone());
            }
        }
    }
    model_of_step
}

struct StepMetadata {
    created_ms: Option<i64>,
    finished_generating_ms: Option<i64>,
    usage_key: Option<String>,
    input_tokens: i64,
    output_tokens: i64,
    thinking_tokens: i64,
    response_output_tokens: i64,
    cache_read_tokens: i64,
}

impl StepMetadata {
    fn decode(bytes: &[u8]) -> Option<Self> {
        let message = Message::parse(bytes)?;
        let mut step = StepMetadata {
            created_ms: message.timestamp_ms(1),
            finished_generating_ms: message.timestamp_ms(7),
            usage_key: None,
            input_tokens: 0,
            output_tokens: 0,
            thinking_tokens: 0,
            response_output_tokens: 0,
            cache_read_tokens: 0,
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
            step.input_tokens = input as i64;
            step.output_tokens = output as i64;
            step.cache_read_tokens = cache_read as i64;
            step.thinking_tokens = thinking as i64;
            step.response_output_tokens = response as i64;
            step.usage_key = non_empty(usage.string(11)).or_else(|| non_empty(usage.string(7)));
        }
        Some(step)
    }
}

struct GenerationMetadata {
    response_model: Option<String>,
    label: Option<String>,
    step_indices: HashSet<u64>,
}

fn decode_generation(bytes: &[u8]) -> Option<GenerationMetadata> {
    let message = Message::parse(bytes)?;
    let chat = message.message(1);
    Some(GenerationMetadata {
        response_model: chat.as_ref().and_then(|chat| non_empty(chat.string(19))),
        label: chat.as_ref().and_then(|chat| non_empty(chat.string(21))),
        step_indices: message
            .repeated_uint(2)
            .unwrap_or_default()
            .into_iter()
            .collect(),
    })
}

struct ExecutorMetadata {
    last_step_idx: i64,
    model: Option<String>,
}

fn decode_executor(bytes: &[u8]) -> Option<ExecutorMetadata> {
    let message = Message::parse(bytes)?;
    let planner = message.message(10).and_then(|envelope| envelope.message(1));
    let override_message = planner.as_ref().and_then(|planner| planner.message(56));
    let model_name = non_empty(message.string(28)).or_else(|| {
        planner
            .as_ref()
            .and_then(|planner| non_empty(planner.string(28)))
    });
    Some(ExecutorMetadata {
        last_step_idx: message.int(3),
        model: model_name.or_else(|| {
            override_message
                .as_ref()
                .and_then(|override_message| non_empty(override_message.string(19)))
        }),
    })
}

fn non_empty(raw: String) -> Option<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

#[cfg(test)]
#[path = "timing_tests.rs"]
mod tests;

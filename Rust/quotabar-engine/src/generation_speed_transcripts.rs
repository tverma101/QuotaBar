//! Bounded local transcript reads for sources with recorded timing markers.
//! Field semantics were cross-checked with Agent Speed's public measurement specification.
//! <https://github.com/zoefix/agent-speed/blob/main/spec/METRICS.md>

use super::{
    model_name, store, streaming, Prompt, ReadIssue, Reading, Sample, ScanWindow, TranscriptFiles,
};
use crate::context::{CancelToken, Cancelled};
use crate::scan::{discover, Extensions, Revision};
use crate::time::parse_iso8601;
use serde::Deserialize;
use serde_json::value::RawValue;
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

const MAX_FILES: usize = 1_024;
/// Long sessions reach hundreds of megabytes, mostly tool output, and responses sit throughout. Read
/// each file once in bounded pieces, then only what was appended.
const MAX_READ_BYTES: u64 = 512 * 1024 * 1024;
/// A response's start marker or spans sit shortly before it. Re-read this much of the previous end so
/// a response split by the last scan still pairs.
const RESUME_OVERLAP: u64 = 1024 * 1024;
const READ_BUFFER_BYTES: usize = 256 * 1024;
/// Each source keeps its own budget. One shared 128-file budget was smaller than a normal week of
/// Claude and Codex files together, so each scan evicted the files the next source needed and the
/// warm Codex scan re-read every session.
const MAX_CACHE_FILES_PER_SOURCE: usize = MAX_FILES;
const MAX_CACHE_RESPONSES_PER_FILE: usize = 16_384;
/// Bounds memory across all sources (roughly 30 MB of samples) when files are unusually dense.
const MAX_CACHE_RESPONSES: usize = 262_144;

struct CacheEntry {
    path: PathBuf,
    source: Source,
    revision: Revision,
    samples: Arc<Vec<TimedResponse>>,
}

static CACHE: Mutex<VecDeque<CacheEntry>> = Mutex::new(VecDeque::new());

pub(crate) fn clear_cache() {
    CACHE
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .clear();
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Source {
    Claude,
    Codex,
    Pi,
}

impl Source {
    fn name(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Pi => "pi",
        }
    }
}

pub(super) fn scan(
    roots: &[PathBuf],
    source: Source,
    window: ScanWindow,
    cancel: &CancelToken,
    saved: store::SavedTiming,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let mut files = Vec::new();
    let mut visited = HashSet::new();
    for root in roots {
        cancel.check()?;
        match discover(root, Extensions::Jsonl) {
            Ok(found) => files.extend(found.into_iter().filter(|file| {
                file.revision.mtime_ns / 1_000_000 >= window.history_start_ms()
                    && visited.insert(file.path.clone())
            })),
            Err(_) => reading.issue = Some(ReadIssue::Unavailable),
        }
    }
    files.sort_unstable_by(|a, b| {
        b.revision
            .mtime_ns
            .cmp(&a.revision.mtime_ns)
            .then_with(|| a.path.cmp(&b.path))
    });
    let mut stats = TranscriptFiles {
        eligible: files.len(),
        ..Default::default()
    };
    if files.len() > MAX_FILES {
        reading.issue = Some(ReadIssue::Unavailable);
    }
    let mut seen = HashSet::new();
    for file in files.into_iter().take(MAX_FILES) {
        cancel.check()?;
        if file.revision.size > MAX_READ_BYTES {
            reading.issue = Some(ReadIssue::Unavailable);
        }
        let Some((samples, cache_hit)) = samples_for_file(&file.path, source, cancel, saved)?
        else {
            reading.issue = Some(ReadIssue::Unavailable);
            stats.unreadable += 1;
            continue;
        };
        if cache_hit {
            stats.cache_hits += 1;
        } else {
            stats.parsed += 1;
        }
        for (id, sample) in samples.iter() {
            cancel.check()?;
            if sample.is_valid(window.history_start_ms(), window.now_ms) && seen.insert(id.clone())
            {
                reading.add(sample, window);
            }
        }
    }
    reading.files = Some(stats);
    // Claude times a request from when it was sent; Codex times only the writing. Pi's replies
    // keep their whole time: the estimate has not been checked against its history.
    if source == Source::Claude {
        streaming::separate_waiting(&mut reading);
    }
    Ok(reading)
}

/// Use the full file revision, including ctime and inode, so replacement or a same-size rewrite
/// cannot reuse stale readings. Cache only parsed numeric samples, even for an empty/unknown shape.
fn samples_for_file(
    path: &Path,
    source: Source,
    cancel: &CancelToken,
    saved: store::SavedTiming,
) -> Result<Option<FileSamples>, Cancelled> {
    let Ok(revision) = Revision::read(path) else {
        return Ok(None);
    };
    restore_saved_entry(path, source, saved);
    let mut resume: Option<(u64, Arc<Vec<TimedResponse>>)> = None;
    {
        let mut cache = CACHE.lock().unwrap_or_else(|error| error.into_inner());
        if let Some(index) = cache.iter().position(|entry| {
            entry.path == path && entry.source == source && entry.revision == revision
        }) {
            let entry = cache
                .remove(index)
                .expect("cache index came from this queue");
            let samples = Arc::clone(&entry.samples);
            cache.push_back(entry);
            return Ok(Some((samples, true)));
        }
        // Same session, grown by an append: keep samples from the part we already read.
        if let Some(entry) = cache.iter().find(|entry| {
            entry.path == path
                && entry.source == source
                && entry.revision.same_file(&revision)
                && revision.size > entry.revision.size
        }) {
            resume = Some((entry.revision.size, Arc::clone(&entry.samples)));
        }
    }

    let Ok(mut file) = File::open(path) else {
        return Ok(None);
    };
    let Ok(metadata) = file.metadata() else {
        return Ok(None);
    };
    let before = Revision::of(&metadata);
    let start = match &resume {
        None => before.size.saturating_sub(MAX_READ_BYTES),
        Some((cached_size, _)) => {
            let Ok(start) = line_start(&mut file, cached_size.saturating_sub(RESUME_OVERLAP))
            else {
                return Ok(None);
            };
            start
        }
    };
    let Ok(mut samples) = parse_range(&mut file, start, before.size, source, cancel)? else {
        return Ok(None);
    };
    let Ok(after) = Revision::read(path) else {
        return Ok(None);
    };
    // A concurrent append leaves our bounded prefix readable. A replacement, shrink, or
    // in-place edit leaves it ambiguous and is reported as partial rather than cached.
    if before != after && (!before.same_file(&after) || after.size <= before.size) {
        return Ok(None);
    }

    if let Some((_, previous)) = resume {
        samples = merge_samples(&previous, samples, source);
    }
    let samples = Arc::new(samples);

    // A session that grew while it was read is stored at the size read, so the next scan resumes there.
    if samples.len() <= MAX_CACHE_RESPONSES_PER_FILE {
        store::save(saved, source.name(), path, &before, &samples);
        let entry = CacheEntry {
            path: path.to_path_buf(),
            source,
            revision: before,
            samples: Arc::clone(&samples),
        };
        let mut cache = CACHE.lock().unwrap_or_else(|error| error.into_inner());
        insert_cache_entry(
            &mut cache,
            entry,
            MAX_CACHE_FILES_PER_SOURCE,
            MAX_CACHE_RESPONSES,
        );
    }
    Ok(Some((samples, false)))
}

/// Bring back what an earlier run of the app parsed from this file, as if it had just been read. The
/// caller still compares revisions, so a changed file is read again and a grown one is resumed.
fn restore_saved_entry(path: &Path, source: Source, saved: store::SavedTiming) {
    let is_cached = |cache: &VecDeque<CacheEntry>| {
        cache
            .iter()
            .any(|entry| entry.path == path && entry.source == source)
    };
    if is_cached(&CACHE.lock().unwrap_or_else(|error| error.into_inner())) {
        return;
    }
    let Some(saved) = store::load::<Revision, TimedResponse>(saved, source.name(), path) else {
        return;
    };
    let mut cache = CACHE.lock().unwrap_or_else(|error| error.into_inner());
    if is_cached(&cache) {
        return;
    }
    insert_cache_entry(
        &mut cache,
        CacheEntry {
            path: path.to_path_buf(),
            source,
            revision: saved.stamp,
            samples: Arc::new(saved.rows),
        },
        MAX_CACHE_FILES_PER_SOURCE,
        MAX_CACHE_RESPONSES,
    );
}

/// Least-recently-used insertion. A source only evicts its own oldest file when it reaches its file
/// budget, so scanning one source cannot flush another's warm entries. The response budget evicts
/// the oldest entries of any source.
fn insert_cache_entry(
    cache: &mut VecDeque<CacheEntry>,
    entry: CacheEntry,
    files_per_source: usize,
    max_responses: usize,
) {
    cache.retain(|cached| cached.path != entry.path || cached.source != entry.source);
    while cache
        .iter()
        .filter(|cached| cached.source == entry.source)
        .count()
        >= files_per_source
    {
        let Some(oldest) = cache
            .iter()
            .position(|cached| cached.source == entry.source)
        else {
            break;
        };
        cache.remove(oldest);
    }
    let mut responses: usize = cache
        .iter()
        .map(|cached| cached.samples.len())
        .sum::<usize>()
        + entry.samples.len();
    while responses > max_responses {
        let Some(oldest) = cache.pop_front() else {
            break;
        };
        responses -= oldest.samples.len();
    }
    cache.push_back(entry);
}

/// Combine earlier samples with those from the re-read tail; both can hold the same response.
fn merge_samples(
    previous: &[TimedResponse],
    reread: Vec<TimedResponse>,
    source: Source,
) -> Vec<TimedResponse> {
    let (first, second) = match source {
        // A usage record is final, and its model may be named before the re-read tail.
        Source::Codex => (previous.to_vec(), reread),
        // Claude writes one response as several lines, so a later read can have more of it.
        Source::Claude | Source::Pi => (reread, previous.to_vec()),
    };
    let mut seen = HashSet::with_capacity(first.len() + second.len());
    first
        .into_iter()
        .chain(second)
        .filter(|(id, _)| seen.insert(id.clone()))
        .collect()
}

/// Where the line containing `offset` begins. A tool result can be longer than the overlap and also
/// mark where the next response starts, so a resumed read must not begin partway through one.
fn line_start(file: &mut File, offset: u64) -> io::Result<u64> {
    let mut end = offset;
    let mut buffer = vec![0; READ_BUFFER_BYTES];
    while end > 0 {
        let start = end.saturating_sub(READ_BUFFER_BYTES as u64);
        let block = &mut buffer[..(end - start) as usize];
        file.seek(SeekFrom::Start(start))?;
        file.read_exact(block)?;
        if let Some(newline) = block.iter().rposition(|&byte| byte == b'\n') {
            return Ok(start + newline as u64 + 1);
        }
        end = start;
    }
    Ok(0)
}

/// Parse complete lines from `start` to the metadata snapshot, one line in memory at a time. A line
/// cut in half by `start`, or still being written at `end`, is ignored.
fn parse_range(
    file: &mut File,
    start: u64,
    end: u64,
    source: Source,
    cancel: &CancelToken,
) -> Result<io::Result<Vec<TimedResponse>>, Cancelled> {
    let mut parser = match source {
        Source::Claude => Parser::Claude(Claude::default()),
        Source::Codex => Parser::Codex(Codex::default()),
        Source::Pi => Parser::Pi,
    };
    // Starting one byte early makes the first line empty when `start` is already a line boundary.
    let mut skip_line = start > 0;
    if let Err(error) = file.seek(SeekFrom::Start(start.saturating_sub(1))) {
        return Ok(Err(error));
    }
    let length = end.saturating_sub(start.saturating_sub(1));
    let mut reader = BufReader::with_capacity(READ_BUFFER_BYTES, file.take(length));
    let mut samples = Vec::new();
    let mut line = Vec::new();
    loop {
        cancel.check()?;
        line.clear();
        match reader.read_until(b'\n', &mut line) {
            Ok(0) => break,
            Ok(_) => {}
            Err(error) => return Ok(Err(error)),
        }
        if std::mem::take(&mut skip_line) || !line.ends_with(b"\n") {
            continue;
        }
        match serde_json::from_slice(&line) {
            Ok(event) => samples.extend(parser.consume(&event)),
            Err(_) => parser.invalidate(),
        }
    }
    samples.extend(parser.finish());
    Ok(Ok(samples))
}

type TimedResponse = (String, Sample);
/// A file's timed responses and whether they came from the cache.
type FileSamples = (Arc<Vec<TimedResponse>>, bool);

enum Parser {
    Claude(Claude),
    Codex(Codex),
    Pi,
}

impl Parser {
    fn consume(&mut self, event: &Event<'_>) -> Option<TimedResponse> {
        match self {
            Self::Claude(parser) => parser.consume(event),
            Self::Codex(parser) => parser.consume(event),
            Self::Pi => pi_response(event),
        }
    }

    fn invalidate(&mut self) {
        match self {
            Self::Claude(parser) => {
                parser.active = None;
                parser.pending_start = None;
            }
            Self::Codex(parser) => parser.reset(false),
            Self::Pi => {}
        }
    }

    fn finish(&mut self) -> Option<TimedResponse> {
        match self {
            Self::Claude(parser) => parser.finish(),
            Self::Codex(_) | Self::Pi => None,
        }
    }
}

fn timestamp_ms(event: &Event<'_>) -> Option<i64> {
    event
        .timestamp
        .filter(|timestamp| timestamp.is_ascii())
        .and_then(parse_iso8601)
        .map(|seconds| (seconds * 1_000.0).round() as i64)
}

fn decode<'a, T: Deserialize<'a>>(raw: Option<&'a RawValue>) -> Option<T> {
    serde_json::from_str(raw?.get()).ok()
}

fn identifier(value: Option<&str>) -> Option<&str> {
    value.filter(|value| !value.trim().is_empty() && value.len() <= 256)
}

#[path = "generation_speed_event.rs"]
mod envelope;
use envelope::{ClaudeMessage, CodexPayload, Event, PiMessage};

#[derive(Default)]
struct Claude {
    pending_start: Option<i64>,
    active: Option<ClaudeResponse>,
    seen_requests: HashSet<String>,
}

struct ClaudeResponse {
    id: String,
    start: i64,
    end: i64,
    tokens: i64,
    completed: bool,
    model: Option<String>,
    prompt: Option<Prompt>,
}

impl Claude {
    fn consume(&mut self, event: &Event<'_>) -> Option<TimedResponse> {
        match event.kind? {
            "api-request" => {
                let previous = self.finish();
                self.pending_start = timestamp_ms(event);
                previous
            }
            "user" => {
                // A tool can finish while the reply that called it is still being written, so its
                // result does not end the reply. The next request or the end of the file does.
                self.pending_start = None;
                None
            }
            "system" if event.subtype == Some("api_error") => {
                self.pending_start = None;
                // A failed attempt can emit a partial response before the retry.
                self.active = None;
                None
            }
            "assistant" => self.assistant(event),
            _ => None,
        }
    }

    fn assistant(&mut self, event: &Event<'_>) -> Option<TimedResponse> {
        let message: Option<ClaudeMessage<'_>> = decode(event.message);
        if event.is_api_error == Some(true)
            || message
                .as_ref()
                .and_then(|message| message.model.as_deref())
                == Some("<synthetic>")
        {
            self.pending_start = None;
            self.active = None;
            return None;
        }
        let (Some(id), Some(end)) = (identifier(event.request_id), timestamp_ms(event)) else {
            self.pending_start = None;
            return self.finish();
        };
        let completed = matches!(
            message.as_ref().and_then(|message| message.stop_reason),
            Some(
                "end_turn"
                    | "tool_use"
                    | "max_tokens"
                    | "stop_sequence"
                    | "refusal"
                    | "model_context_window_exceeded"
            )
        );
        let usage = message.as_ref().and_then(|message| message.usage.as_ref());
        let tokens = usage.and_then(|usage| usage.output_tokens).unwrap_or(0);
        // Writing the cache still means reading those tokens for the first time.
        let prompt = usage.and_then(|usage| {
            Some(Prompt {
                uncached: usage
                    .input_tokens?
                    .max(0)
                    .saturating_add(usage.cache_creation_input_tokens.unwrap_or(0).max(0)),
                cached: usage.cache_read_input_tokens.unwrap_or(0).max(0),
            })
        });
        let model = message
            .and_then(|message| message.model)
            .as_deref()
            .and_then(model_name);
        if let Some(active) = self.active.as_mut().filter(|response| response.id == id) {
            if end >= active.end {
                active.end = end;
                if tokens > 0 {
                    active.tokens = tokens;
                }
                active.prompt = prompt.or(active.prompt);
                active.completed |= completed;
                if model.is_some() {
                    active.model = model;
                }
            }
            return None;
        }
        if !self.seen_requests.insert(id.to_owned()) {
            return None;
        }

        let previous = self.finish();
        if let Some(start) = self.pending_start.take().filter(|&start| end >= start) {
            self.active = Some(ClaudeResponse {
                id: id.to_owned(),
                start,
                end,
                tokens,
                completed,
                model,
                prompt,
            });
        }
        previous
    }

    fn finish(&mut self) -> Option<TimedResponse> {
        let response = self.active.take().filter(|response| response.completed)?;
        Some((
            response.id,
            Sample {
                finished_ms: response.end,
                duration_ms: response.end.checked_sub(response.start)?,
                output_tokens: response.tokens,
                model: response.model,
                prompt: response.prompt,
            },
        ))
    }
}

#[derive(Default)]
struct Codex {
    after_boundary: bool,
    has_untimed_output: bool,
    /// A tool call has no span of its own. Its argument time runs from the last span to the usage record.
    saw_tool_call: bool,
    /// A tool call before a later span leaves a hole in the middle of the response.
    tool_before_span: bool,
    output_ids: HashSet<String>,
    spans: HashMap<String, Span>,
    turn_model: Option<(String, String)>,
}

struct Span {
    turn: String,
    thread: String,
    start: i64,
    end: i64,
}

impl Codex {
    fn consume(&mut self, event: &Event<'_>) -> Option<TimedResponse> {
        let kind = event.kind?;
        if !matches!(
            kind,
            "turn_context" | "token_usage_record" | "event_msg" | "response_item"
        ) {
            return None;
        }
        let Some(payload): Option<CodexPayload<'_>> = decode(event.payload) else {
            self.reset(false);
            return None;
        };
        match (kind, payload.kind) {
            ("turn_context", _) => {
                self.turn_model = identifier(payload.turn_id)
                    .zip(payload.model.as_deref().and_then(model_name))
                    .map(|(turn, model)| (turn.to_owned(), model));
                None
            }
            ("token_usage_record", _) => {
                let sample = self.sample(event, &payload);
                self.reset(true);
                sample
            }
            ("event_msg", Some("task_started" | "task_complete" | "turn_aborted")) => {
                self.reset(payload.kind == Some("task_started"));
                None
            }
            ("response_item", Some(kind))
                if kind.ends_with("_output")
                    && (self.saw_tool_call || !self.output_ids.is_empty()) =>
            {
                // The tool finished before the reply's usage record, so the reply is still being
                // written. Timing what follows alone would pair all its tokens with part of its time.
                self.reset(false);
                None
            }
            ("response_item", Some(kind))
                if kind.ends_with("_output")
                    || (kind == "message" && payload.role != Some("assistant")) =>
            {
                // A prompt/tool result is a hard boundary. It cannot supply a denominator.
                self.reset(true);
                None
            }
            ("response_item", Some(kind))
                if kind == "reasoning"
                    || (kind == "message" && payload.role == Some("assistant")) =>
            {
                if let Some(id) = identifier(payload.id) {
                    self.output_ids.insert(id.to_owned());
                } else {
                    self.has_untimed_output = true;
                }
                None
            }
            ("response_item", Some("custom_tool_call" | "function_call")) => {
                // The call's arguments are written after the last spanned item. Command runtime
                // is logged after the usage record and is not part of this interval.
                self.saw_tool_call = true;
                None
            }
            ("response_item", _) => {
                // Hosted searches and unknown output shapes lack a matched span and a closing timestamp.
                self.has_untimed_output = true;
                None
            }
            ("event_msg", Some("item_completed")) => {
                self.record_span(&payload);
                None
            }
            _ => None,
        }
    }

    fn reset(&mut self, after_boundary: bool) {
        self.after_boundary = after_boundary;
        self.has_untimed_output = false;
        self.saw_tool_call = false;
        self.tool_before_span = false;
        self.output_ids.clear();
        self.spans.clear();
    }

    fn record_span(&mut self, payload: &CodexPayload<'_>) {
        let Some(item) = payload.item.as_ref() else {
            return;
        };
        if !matches!(item.kind, Some("Reasoning" | "AgentMessage")) {
            return;
        }
        let (Some(id), Some(turn), Some(thread), Some(start), Some(end)) = (
            identifier(item.id),
            identifier(payload.turn_id),
            identifier(payload.thread_id),
            payload.started_at_ms,
            payload.completed_at_ms,
        ) else {
            self.has_untimed_output = true;
            return;
        };
        if start <= 0 || end <= start || self.spans.contains_key(id) {
            self.has_untimed_output = true;
            return;
        }
        if self.saw_tool_call {
            self.tool_before_span = true;
        }
        self.spans.insert(
            id.to_owned(),
            Span {
                turn: turn.into(),
                thread: thread.into(),
                start,
                end,
            },
        );
    }

    fn sample(&self, event: &Event<'_>, payload: &CodexPayload<'_>) -> Option<TimedResponse> {
        if !self.after_boundary
            || self.has_untimed_output
            || self.tool_before_span
            || self.output_ids.is_empty()
            || self.output_ids.len() != self.spans.len()
        {
            return None;
        }
        let turn = identifier(payload.turn_id)?;
        let thread = identifier(payload.thread_id)?;
        let completed = timestamp_ms(event)?;
        let id = identifier(payload.response_id)?;
        let tokens = payload.usage.as_ref()?.output_tokens?;
        let model = payload.model.as_deref().and_then(model_name).or_else(|| {
            self.turn_model
                .as_ref()
                .filter(|(id, _)| id == turn)
                // The recorded turn request is useful, but it does not establish what the
                // server served. A tab keeps its bucket distinct from every valid model label.
                .map(|(_, model)| format!("\t{model}"))
        });
        let mut spans = Vec::with_capacity(self.output_ids.len());
        for id in &self.output_ids {
            let span = self.spans.get(id)?;
            if span.turn != turn || span.thread != thread || span.end > completed {
                return None;
            }
            spans.push((span.start, span.end));
        }
        spans.sort_unstable();
        // Reasoning and message spans can overlap. Count the recorded time once and omit gaps.
        let mut covered_until = 0;
        let mut duration: i64 = 0;
        for (start, end) in spans {
            duration = duration.checked_add((end - covered_until.max(start)).max(0))?;
            covered_until = covered_until.max(end);
        }
        if self.saw_tool_call {
            // The usage timestamp is when the model finished the tool arguments.
            duration = duration.checked_add(completed.checked_sub(covered_until)?)?;
        }
        Some((
            id.into(),
            Sample {
                finished_ms: completed,
                duration_ms: duration,
                output_tokens: tokens,
                model,
                prompt: None,
            },
        ))
    }
}

/// Pi records each assistant message's request start and total duration, so one line is one
/// complete timed response. Failed and aborted attempts are not generation.
fn pi_response(event: &Event<'_>) -> Option<TimedResponse> {
    if event.kind != Some("message") {
        return None;
    }
    let message: PiMessage<'_> = decode(event.message)?;
    if message.role != Some("assistant") || matches!(message.stop_reason, Some("error" | "aborted"))
    {
        return None;
    }
    let start_ms = message
        .timestamp
        .filter(|value| value.is_finite() && *value > 0.0)?
        .round() as i64;
    let duration_ms = message
        .duration_ms
        .filter(|value| value.is_finite() && *value > 0.0)?
        .round() as i64;
    let tokens = message.usage?.output.filter(|&tokens| tokens > 0)?;
    let id = identifier(message.response_id)
        .map(str::to_owned)
        .unwrap_or_else(|| format!("{start_ms}-{tokens}"));
    Some((
        id,
        Sample {
            finished_ms: start_ms.checked_add(duration_ms)?,
            duration_ms,
            output_tokens: tokens,
            model: message.model.as_deref().and_then(model_name),
            prompt: None,
        },
    ))
}

#[cfg(test)]
mod cache_tests {
    use super::*;

    fn entry(name: &str, source: Source, responses: usize) -> CacheEntry {
        let sample = Sample {
            finished_ms: 0,
            duration_ms: 1,
            output_tokens: 1,
            model: None,
            prompt: None,
        };
        CacheEntry {
            path: PathBuf::from(name),
            source,
            revision: Revision {
                size: 1,
                mtime_ns: 0,
                ctime_ns: 0,
                dev: 0,
                ino: 0,
            },
            samples: Arc::new(vec![(name.to_string(), sample); responses]),
        }
    }

    fn names(cache: &VecDeque<CacheEntry>) -> Vec<String> {
        cache
            .iter()
            .map(|cached| cached.path.to_string_lossy().into_owned())
            .collect()
    }

    #[test]
    fn one_source_filling_its_budget_keeps_another_sources_files() {
        // A week with more Claude and Codex files together than one source's budget used to
        // evict across sources on every scan, so the warm Codex scan never hit the cache.
        let mut cache = VecDeque::new();
        for name in ["claude-1", "claude-2", "claude-3"] {
            insert_cache_entry(&mut cache, entry(name, Source::Claude, 1), 3, usize::MAX);
        }
        for name in ["codex-1", "codex-2"] {
            insert_cache_entry(&mut cache, entry(name, Source::Codex, 1), 3, usize::MAX);
        }
        assert_eq!(
            names(&cache),
            ["claude-1", "claude-2", "claude-3", "codex-1", "codex-2"]
        );

        insert_cache_entry(
            &mut cache,
            entry("claude-4", Source::Claude, 1),
            3,
            usize::MAX,
        );
        assert_eq!(
            names(&cache),
            ["claude-2", "claude-3", "codex-1", "codex-2", "claude-4"]
        );
    }

    #[test]
    fn response_budget_evicts_oldest_entries_and_replaces_same_file() {
        let mut cache = VecDeque::new();
        insert_cache_entry(&mut cache, entry("claude-1", Source::Claude, 4), 8, 10);
        insert_cache_entry(&mut cache, entry("codex-1", Source::Codex, 4), 8, 10);
        insert_cache_entry(&mut cache, entry("codex-1", Source::Codex, 5), 8, 10);
        assert_eq!(names(&cache), ["claude-1", "codex-1"]);

        insert_cache_entry(&mut cache, entry("pi-1", Source::Pi, 3), 8, 10);
        assert_eq!(names(&cache), ["codex-1", "pi-1"]);
        assert!(
            cache
                .iter()
                .map(|cached| cached.samples.len())
                .sum::<usize>()
                <= 10
        );
    }
}

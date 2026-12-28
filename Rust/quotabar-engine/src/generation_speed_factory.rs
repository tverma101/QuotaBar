//! Factory Droid's CLI log records each agent response's output tokens and its request timing.
//! `[Agent] Streaming result` lines carry output tokens; `chat_client_request_duration` and
//! `chat_client_time_to_first_token` metrics carry the whole request time and time to first token.
//! Pairing them by session, model, and log order gives the writing time (duration - ttft). Only
//! those fields are read; message content is never logged here.

use super::store;
use super::{model_name, ReadIssue, Reading, Sample, ScanWindow, TranscriptFiles};
use crate::context::{CancelToken, Cancelled};
use crate::scan::Revision;
use crate::time;
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

const SOURCE: &str = "factory";
const MAX_FILES: usize = 128;
const READ_BUFFER_BYTES: usize = 256 * 1024;
/// The duration metric is logged just before the streaming result; allow for buffered writes.
const STREAM_MATCH_MS: i64 = 2_000;
/// The first-token metric and duration metric should differ by the reported writing time.
const TTFT_MATCH_MS: f64 = 250.0;
/// A request can run for five minutes; keep pending first-token lines a little longer.
const TTFT_KEEP_MS: i64 = 600_000;
const DURATION_KEEP_MS: i64 = 10_000;
/// A log last written before the window opened cannot hold a response inside it.
const FILE_TIME_MARGIN_MS: i64 = 86_400_000;

/// Factory Droid's log directory, matching the provider's `FACTORY_HOME` override.
pub(super) fn logs_directory(home: &Path, environment: &dyn Fn(&str) -> Option<String>) -> PathBuf {
    let root = environment("FACTORY_HOME")
        .filter(|value| !value.trim().is_empty())
        .map(|value| crate::paths::expand_home(&value))
        .unwrap_or_else(|| home.join(".factory"));
    root.join("logs")
}

pub(super) fn scan(
    logs: &Path,
    window: ScanWindow,
    cancel: &CancelToken,
    saved: store::SavedTiming,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let mut files = Vec::new();
    match std::fs::read_dir(logs) {
        Ok(entries) => {
            for entry in entries.flatten() {
                cancel.check()?;
                let path = entry.path();
                let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
                    continue;
                };
                if !name.starts_with("droid-log-single.log") || name.ends_with(".gz") {
                    continue;
                }
                if !path.is_file() {
                    continue;
                }
                let Ok(revision) = Revision::read(&path) else {
                    continue;
                };
                if revision.mtime_ns / 1_000_000 < window.history_start_ms() - FILE_TIME_MARGIN_MS {
                    continue;
                }
                files.push((path, revision));
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(reading),
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    }
    files.sort_by(|a, b| b.1.mtime_ns.cmp(&a.1.mtime_ns).then_with(|| a.0.cmp(&b.0)));
    let eligible = files.len();
    if files.len() > MAX_FILES {
        reading.issue = Some(ReadIssue::Unavailable);
        files.truncate(MAX_FILES);
    }
    files.reverse();
    let mut stats = TranscriptFiles {
        eligible,
        ..Default::default()
    };
    let mut seen = HashSet::new();
    for (path, revision) in files {
        cancel.check()?;
        let cached = store::load::<Revision, (String, Sample)>(saved, SOURCE, &path)
            .filter(|entry| entry.stamp == revision);
        let (samples, cache_hit) = match cached {
            Some(entry) => (entry.rows, true),
            None => match read_log(&path, cancel)? {
                Some(samples) => {
                    // A write during the read leaves it unclear which revision these rows match.
                    if Revision::read(&path).ok() == Some(revision) {
                        store::save(saved, SOURCE, &path, &revision, &samples);
                    }
                    (samples, false)
                }
                None => {
                    reading.issue = Some(ReadIssue::Unavailable);
                    stats.unreadable += 1;
                    continue;
                }
            },
        };
        if cache_hit {
            stats.cache_hits += 1;
        } else {
            stats.parsed += 1;
        }
        for (id, sample) in samples {
            cancel.check()?;
            if sample.is_valid(window.history_start_ms(), window.now_ms) && seen.insert(id) {
                reading.add(&sample, window);
            }
        }
    }
    reading.files = Some(stats);
    Ok(reading)
}

fn read_log(path: &Path, cancel: &CancelToken) -> Result<Option<Vec<(String, Sample)>>, Cancelled> {
    let Ok(file) = File::open(path) else {
        return Ok(None);
    };
    let mut reader = BufReader::with_capacity(READ_BUFFER_BYTES, file);
    let mut parser = Parser::default();
    let mut line = Vec::new();
    loop {
        cancel.check()?;
        line.clear();
        match reader.read_until(b'\n', &mut line) {
            Ok(0) => break,
            Ok(_) => {}
            Err(_) => return Ok(None),
        }
        let Ok(text) = std::str::from_utf8(&line) else {
            continue;
        };
        parser.consume(text);
    }
    Ok(Some(parser.finish()))
}

#[derive(Default)]
struct Parser {
    pending_ttft: HashMap<(String, String), Vec<Ttft>>,
    pending_duration: HashMap<(String, String), Vec<Pending>>,
    seen: HashSet<String>,
    samples: Vec<(String, Sample)>,
}

struct Ttft {
    ts_ms: i64,
    seconds: f64,
}

struct Pending {
    finish_ms: i64,
    duration_ms: i64,
    ttft_ms: i64,
}

enum Kind {
    Stream,
    Duration,
    Ttft,
}

impl Parser {
    fn consume(&mut self, line: &str) {
        let Some((header, json)) = line.split_once(" | Context: ") else {
            return;
        };
        let kind = if header.ends_with("[Agent] Streaming result") {
            Kind::Stream
        } else if header.ends_with("[metrics_log_chat_client_request_duration]") {
            Kind::Duration
        } else if header.ends_with("[metrics_log_chat_client_time_to_first_token]") {
            Kind::Ttft
        } else {
            return;
        };
        let Some(ts_ms) = line_timestamp_ms(line) else {
            return;
        };
        let Ok(context) = serde_json::from_str::<Context>(json.trim()) else {
            return;
        };
        let session = context.tags.session_id.unwrap_or_default();
        let model = context
            .tags
            .model_id
            .or(context.model_id)
            .unwrap_or_default();
        let key = (session, model);
        match kind {
            Kind::Ttft => {
                let Some(seconds) = context.value else {
                    return;
                };
                if !seconds.is_finite() || seconds < 0.0 {
                    return;
                }
                if is_non_response(context.message_call_type.as_deref()) {
                    return;
                }
                let pending = self.pending_ttft.entry(key).or_default();
                pending.retain(|entry| ts_ms - entry.ts_ms <= TTFT_KEEP_MS);
                pending.push(Ttft { ts_ms, seconds });
            }
            Kind::Duration => {
                let Some(seconds) = context.value else {
                    return;
                };
                if !seconds.is_finite() || seconds <= 0.0 {
                    return;
                }
                if is_non_response(context.message_call_type.as_deref()) {
                    return;
                }
                let Some(ttfts) = self.pending_ttft.get_mut(&key) else {
                    return;
                };
                let mut best: Option<(usize, f64)> = None;
                for (index, ttft) in ttfts.iter().enumerate() {
                    if ttft.seconds > seconds {
                        continue;
                    }
                    let observed = (ts_ms - ttft.ts_ms) as f64 / 1000.0;
                    let expected = seconds - ttft.seconds;
                    let error = (observed - expected).abs();
                    if error <= TTFT_MATCH_MS / 1000.0
                        && best.is_none_or(|(_, best_error)| error < best_error)
                    {
                        best = Some((index, error));
                    }
                }
                let Some((index, _)) = best else {
                    return;
                };
                let ttft = ttfts.remove(index);
                if ttfts.is_empty() {
                    self.pending_ttft.remove(&key);
                }
                let pending = self.pending_duration.entry(key).or_default();
                pending.retain(|entry| ts_ms - entry.finish_ms <= DURATION_KEEP_MS);
                pending.push(Pending {
                    finish_ms: ts_ms,
                    duration_ms: (seconds * 1000.0).round() as i64,
                    ttft_ms: (ttft.seconds * 1000.0).round() as i64,
                });
            }
            Kind::Stream => {
                let Some(output_tokens) = context.output_tokens else {
                    return;
                };
                if output_tokens <= 0 {
                    return;
                }
                if matches!(
                    context.reason.as_deref(),
                    Some("error" | "aborted" | "cancelled" | "canceled")
                ) {
                    return;
                }
                let Some(pending) = self.pending_duration.get_mut(&key) else {
                    return;
                };
                let mut best: Option<(usize, i64)> = None;
                for (index, entry) in pending.iter().enumerate() {
                    let distance = (ts_ms - entry.finish_ms).abs();
                    if distance <= STREAM_MATCH_MS
                        && best.is_none_or(|(_, best_distance)| distance < best_distance)
                    {
                        best = Some((index, distance));
                    }
                }
                let Some((index, _)) = best else {
                    return;
                };
                let entry = pending.remove(index);
                if pending.is_empty() {
                    self.pending_duration.remove(&key);
                }
                let writing_ms = entry.duration_ms - entry.ttft_ms;
                if writing_ms <= 0 {
                    return;
                }
                let id = context
                    .upstream_response_id
                    .filter(|id| !id.is_empty())
                    .unwrap_or_else(|| format!("{}:{}:{}", key.0, entry.finish_ms, output_tokens));
                if !self.seen.insert(id.clone()) {
                    return;
                }
                self.samples.push((
                    id,
                    Sample {
                        finished_ms: entry.finish_ms,
                        duration_ms: writing_ms,
                        output_tokens,
                        model: model_name(&key.1),
                        prompt: None,
                    },
                ));
            }
        }
    }

    fn finish(self) -> Vec<(String, Sample)> {
        self.samples
    }
}

fn line_timestamp_ms(line: &str) -> Option<i64> {
    let rest = line.strip_prefix('[')?;
    let end = rest.find(']')?;
    let seconds = time::parse_iso8601(&rest[..end])?;
    Some((seconds * 1000.0).round() as i64)
}

fn is_non_response(call_type: Option<&str>) -> bool {
    matches!(call_type, Some("compaction" | "session-title-generation"))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Context {
    #[serde(default)]
    value: Option<f64>,
    #[serde(default)]
    output_tokens: Option<i64>,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    upstream_response_id: Option<String>,
    #[serde(default)]
    model_id: Option<String>,
    #[serde(default)]
    message_call_type: Option<String>,
    #[serde(default)]
    tags: Tags,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct Tags {
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    model_id: Option<String>,
}

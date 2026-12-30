//! Grok Build timing from local files only.
//!
//! T3 Code's provider logs record each Grok Build model call. Runs without those logs fall back to
//! the whole-run timing the Cursor SDK stores.

use super::{
    model_name, streaming, Prompt, ReadIssue, Reading, Sample, ScanWindow, TranscriptFiles,
};
use crate::context::{CancelToken, Cancelled};
use crate::providers::cursor::local::{self, SdkUsage};
use crate::scan::{
    DiscoveredFile, IncrementalScanner, LineError, LineParser, Reader, Record, Revision, ScanError,
    ScanStore, Writer,
};
use crate::time::parse_iso8601;
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

#[derive(Clone)]
struct Call {
    id: String,
    run_id: String,
    sample: Sample,
}

impl Record for Call {
    fn encode(&self, writer: &mut Writer) {
        let prompt = self.sample.prompt.unwrap_or(Prompt {
            uncached: 0,
            cached: 0,
        });
        writer.str(&self.id);
        writer.str(&self.run_id);
        writer.i64(self.sample.finished_ms);
        writer.i64(self.sample.duration_ms);
        writer.i64(self.sample.output_tokens);
        writer.opt_str(self.sample.model.as_deref());
        writer.i64(prompt.uncached);
        writer.i64(prompt.cached);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            id: reader.str()?.to_string(),
            run_id: reader.str()?.to_string(),
            sample: Sample {
                finished_ms: reader.i64()?,
                duration_ms: reader.i64()?,
                output_tokens: reader.i64()?,
                model: reader.opt_str()?.map(|value| value.to_string()),
                prompt: Some(Prompt {
                    uncached: reader.i64()?,
                    cached: reader.i64()?,
                }),
            },
        })
    }
}

#[derive(Clone, Default)]
struct Step {
    run_id: String,
    started_ms: i64,
    listed_ms: i64,
}

impl Record for Step {
    fn encode(&self, writer: &mut Writer) {
        writer.str(&self.run_id);
        writer.i64(self.started_ms);
        writer.i64(self.listed_ms);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            run_id: reader.str()?.to_string(),
            started_ms: reader.i64()?,
            listed_ms: reader.i64()?,
        })
    }
}

#[derive(Clone, Default)]
struct LogState {
    model: Option<String>,
    steps: Vec<Step>,
}

impl Record for LogState {
    fn encode(&self, writer: &mut Writer) {
        writer.opt_str(self.model.as_deref());
        writer.seq(&self.steps);
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            model: reader.opt_str()?.map(|value| value.to_string()),
            steps: reader.seq()?,
        })
    }
}

#[derive(Deserialize)]
struct Line {
    provider: String,
    event: Event,
}

#[derive(Deserialize)]
struct Event {
    payload: Payload,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Payload {
    #[serde(rename = "type")]
    kind: String,
    run_id: Option<String>,
    options: Option<Options>,
    update: Option<Update>,
}

#[derive(Deserialize)]
struct Options {
    model: Option<Model>,
}

#[derive(Deserialize)]
struct Model {
    id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Update {
    #[serde(rename = "type")]
    kind: String,
    model_call_id: Option<String>,
    usage: Option<SdkUsage>,
}

fn prompt(usage: &SdkUsage) -> Option<Prompt> {
    let tokens = usage.tokens()?;
    Some(Prompt {
        uncached: tokens.input.saturating_add(tokens.cache_write_5m),
        cached: tokens.cache_read,
    })
}

fn millis(seconds: f64) -> i64 {
    (seconds * 1000.0).round() as i64
}

struct TimingParser;

impl LineParser for TimingParser {
    type Item = Call;
    type State = LogState;
    const LAYOUT: u32 = 1;

    fn wants(&self, line: &[u8]) -> bool {
        let has = |word: &[u8]| memchr::memmem::find(line, word).is_some();
        has(br#""provider":"cursor""#)
            && (has(br#""step-started""#)
                || has(br#""tool-requests-listed""#)
                || has(br#""model-call-completed""#)
                || has(br#""run.start""#)
                || has(br#""agent.open""#))
    }

    fn parse(
        &self,
        state: &mut LogState,
        line: &[u8],
        out: &mut Vec<Call>,
    ) -> Result<(), LineError> {
        read_line(state, line, out);
        Ok(())
    }
}

fn read_line(state: &mut LogState, line: &[u8], out: &mut Vec<Call>) -> Option<()> {
    let close = memchr::memchr(b']', line)?;
    let at = millis(parse_iso8601(
        std::str::from_utf8(line.get(1..close)?).ok()?,
    )?);
    let body = &line[memchr::memchr(b'{', line)?..];
    let parsed: Line = serde_json::from_slice(body).ok()?;
    if parsed.provider != "cursor" {
        return None;
    }
    let payload = parsed.event.payload;
    match payload.kind.as_str() {
        "agent.open" | "run.start" => {
            if let Some(model) = payload
                .options
                .and_then(|options| options.model?.id)
                .and_then(|id| model_name(&id))
            {
                state.model = Some(model);
            }
        }
        "interaction.update" => {
            let run_id = payload.run_id.filter(|id| id.len() <= 256)?;
            let update = payload.update?;
            match update.kind.as_str() {
                "step-started" => {
                    state.steps.retain(|step| step.run_id != run_id);
                    if state.steps.len() >= 16 {
                        state.steps.remove(0);
                    }
                    state.steps.push(Step {
                        run_id,
                        started_ms: at,
                        listed_ms: 0,
                    });
                }
                // Tool execution starts here, so the model's own work ends.
                "tool-requests-listed" => {
                    if let Some(step) = state.steps.iter_mut().find(|step| step.run_id == run_id) {
                        step.listed_ms = at;
                    }
                }
                "model-call-completed" => {
                    let index = state.steps.iter().position(|step| step.run_id == run_id)?;
                    let step = state.steps.remove(index);
                    let end = if step.listed_ms > step.started_ms {
                        step.listed_ms
                    } else {
                        at
                    };
                    let usage = update.usage?;
                    let id = update
                        .model_call_id
                        .filter(|id| !id.is_empty() && id.len() <= 256)?;
                    let sample = Sample {
                        finished_ms: end,
                        duration_ms: end - step.started_ms,
                        output_tokens: usage.output_tokens,
                        model: state.model.clone(),
                        prompt: prompt(&usage),
                    };
                    if sample.prompt.is_some()
                        && sample.output_tokens > 0
                        && (200..=300_000).contains(&sample.duration_ms)
                    {
                        out.push(Call { id, run_id, sample });
                    }
                }
                _ => {}
            }
        }
        _ => {}
    }
    Some(())
}

static LOGS: OnceLock<IncrementalScanner<TimingParser>> = OnceLock::new();

pub(super) fn clear_cache() -> bool {
    LOGS.get().is_none_or(IncrementalScanner::release_memory)
}

/// Threads with Grok Build turns, when T3 Code's state database lists them.
fn cursor_threads(userdata: &Path) -> Option<HashSet<String>> {
    let conn = crate::sqlite::open_read_only(&userdata.join("statev2.sqlite")).ok()??;
    let mut statement = conn
        .prepare(
            "SELECT DISTINCT thread_id FROM orchestration_v2_projection_provider_turns
             WHERE provider_turn_id >= 'provider-turn:provider:cursor:'
               AND provider_turn_id < 'provider-turn:provider:cursor;'",
        )
        .ok()?;
    let rows = statement
        .query_map([], |row| row.get::<_, String>(0))
        .ok()?;
    rows.collect::<Result<_, _>>().ok()
}

fn log_files(userdata: &Path, since: f64) -> std::io::Result<Vec<DiscoveredFile>> {
    let entries = match std::fs::read_dir(userdata.join("logs/provider")) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let mut candidates: Vec<(String, PathBuf, Revision)> = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let Some((thread, suffix)) = name
            .strip_prefix("events.")
            .and_then(|rest| rest.rsplit_once(".log"))
        else {
            continue;
        };
        let rotated = suffix
            .strip_prefix('.')
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
        if !(suffix.is_empty() || rotated) || thread == "_global" {
            continue;
        }
        let Ok(meta) = entry.metadata() else { continue };
        let revision = Revision::of(&meta);
        if meta.is_file() && revision.mtime() >= since {
            candidates.push((thread.to_owned(), entry.path(), revision));
        }
    }
    if candidates.is_empty() {
        return Ok(Vec::new());
    }
    let threads = cursor_threads(userdata);
    let mut files: Vec<DiscoveredFile> = candidates
        .into_iter()
        .filter(|(thread, _, _)| {
            threads
                .as_ref()
                .is_none_or(|threads| threads.contains(thread))
        })
        .map(|(_, path, revision)| DiscoveredFile { path, revision })
        .collect();
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(files)
}

pub(super) fn scan(
    home: &Path,
    window: ScanWindow,
    cancel: &CancelToken,
    use_shared_cache: bool,
) -> Result<Reading, Cancelled> {
    let since = window.history_start_ms() as f64 / 1_000.0;
    let mut reading = Reading::default();
    let mut runs = HashMap::new();
    for db in local::sdk_stores(home) {
        cancel.check()?;
        if !local::store_changed_since(&db, since) {
            continue;
        }
        match local::sdk_runs(&db) {
            Ok(found) => runs.extend(found.into_iter().map(|run| (run.run_id.clone(), run))),
            Err(_) => reading.issue = Some(ReadIssue::Unavailable),
        }
    }

    let isolated;
    let scanner = if use_shared_cache {
        LOGS.get_or_init(|| {
            IncrementalScanner::new(TimingParser, "speed-cursor", Some(ScanStore::shared()))
        })
    } else {
        isolated = IncrementalScanner::new(TimingParser, "speed-cursor-isolated", None);
        &isolated
    };
    let mut timed_runs = HashSet::new();
    match log_files(&home.join(".t3/userdata"), since) {
        Ok(files) if files.is_empty() => {}
        Ok(files) => match scanner.scan(&files, Some(since), cancel) {
            Ok(scanned) => {
                let stats = scanner.last_stats();
                reading.files = Some(TranscriptFiles {
                    eligible: files.len(),
                    parsed: stats.full + stats.appended,
                    cache_hits: stats.reused,
                    unreadable: 0,
                });
                let mut seen = HashSet::new();
                for file in &scanned {
                    for call in file.iter() {
                        cancel.check()?;
                        timed_runs.insert(call.run_id.clone());
                        if !seen.insert(call.id.as_str()) {
                            continue;
                        }
                        let mut sample = call.sample.clone();
                        if let Some(model) = runs
                            .get(&call.run_id)
                            .and_then(|run| model_name(&run.model))
                        {
                            sample.model = Some(model);
                        }
                        reading.add(&sample, window);
                    }
                }
            }
            Err(ScanError::Cancelled) => return Err(Cancelled),
            Err(_) => reading.issue = Some(ReadIssue::Unavailable),
        },
        Err(_) => reading.issue = Some(ReadIssue::Unavailable),
    }

    let mut remaining: Vec<_> = runs
        .into_values()
        .filter(|run| !timed_runs.contains(&run.run_id))
        .collect();
    remaining.sort_by(|a, b| {
        a.finished
            .total_cmp(&b.finished)
            .then_with(|| a.run_id.cmp(&b.run_id))
    });
    for run in remaining {
        let Some(prompt) = prompt(&run.usage) else {
            continue;
        };
        reading.add(
            &Sample {
                finished_ms: millis(run.finished),
                duration_ms: millis(run.finished) - millis(run.started),
                output_tokens: run.usage.output_tokens,
                model: model_name(&run.model),
                prompt: Some(prompt),
            },
            window,
        );
    }
    streaming::separate_waiting(&mut reading);
    Ok(reading)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    fn line(at_ms: i64, provider: &str, payload: Value) -> String {
        let at = chrono::DateTime::from_timestamp_millis(at_ms)
            .unwrap()
            .to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
        format!(
            "[{at}] NTIVE: {}\n",
            json!({"provider": provider, "event": {"payload": payload}})
        )
    }

    fn update(run: &str, update: Value) -> Value {
        json!({"type": "interaction.update", "runId": run, "update": update})
    }

    #[test]
    fn times_logged_model_calls_and_falls_back_to_sdk_runs() {
        let home = tempfile::tempdir().unwrap();
        let now_ms = chrono::Utc::now().timestamp_millis();
        let window = ScanWindow {
            now_ms,
            today_ms: now_ms - 60_000,
            yesterday_ms: now_ms - 86_400_000,
            week_ms: now_ms - 604_800_000,
            history_ms: None,
        };
        let t = now_ms - 30_000;
        let usage = json!({"inputTokens": 100, "outputTokens": 80, "cacheReadTokens": 50, "cacheWriteTokens": 0});
        let log = [
            line(t, "cursor", json!({"type": "run.start", "message": "hi", "options": {"model": {"id": "grok-4.7"}}})),
            line(t, "cursor", update("run-a", json!({"type": "step-started", "stepId": 0}))),
            line(t + 2_000, "cursor", update("run-a", json!({"type": "tool-requests-listed", "callCount": 1}))),
            line(t + 9_000, "cursor", update("run-a", json!({"type": "model-call-completed", "modelCallId": "c1", "usage": usage}))),
            line(t + 10_000, "cursor", update("run-a", json!({"type": "step-started", "stepId": 1}))),
            line(t + 11_000, "cursor", update("run-a", json!({"type": "model-call-completed", "modelCallId": "c2", "usage": usage}))),
            line(t, "codex", update("run-x", json!({"type": "step-started"}))),
            line(t + 1_000, "codex", update("run-x", json!({"type": "model-call-completed", "modelCallId": "x", "usage": usage}))),
        ]
        .concat();
        let logs = home.path().join(".t3/userdata/logs/provider");
        std::fs::create_dir_all(&logs).unwrap();
        std::fs::write(logs.join("events.thread.log"), &log).unwrap();
        std::fs::write(logs.join("events.thread.log.1"), &log).unwrap();
        let secs = |ms: i64| ms as f64 / 1000.0;
        local::tests::write_store(
            home.path(),
            &[
                ("run-a", "agent", "grok-4.7", secs(t), secs(t + 12_000), 999),
                ("run-b", "agent", "other", secs(t), secs(t + 4_000), 40),
            ],
        );

        let reading = scan(home.path(), window, &CancelToken::new(), false).unwrap();
        assert_eq!(reading.issue, None);
        assert_eq!(reading.today.samples, 3);
        assert_eq!(reading.today.tokens, 200.0);
        assert_eq!(reading.today.seconds, 7.0);
        assert_eq!(reading.models.today["grok-4.7"].samples, 2);
        assert_eq!(reading.models.today["other"].samples, 1);

        let state =
            rusqlite::Connection::open(home.path().join(".t3/userdata/statev2.sqlite")).unwrap();
        state
            .execute_batch(
                "CREATE TABLE orchestration_v2_projection_provider_turns (provider_turn_id TEXT PRIMARY KEY, thread_id TEXT);
                 INSERT INTO orchestration_v2_projection_provider_turns VALUES ('provider-turn:provider:codex:1', 'thread');",
            )
            .unwrap();
        let reading = scan(home.path(), window, &CancelToken::new(), false).unwrap();
        assert_eq!(
            reading.today.samples, 2,
            "logs of threads without Grok Build turns are skipped"
        );
    }
}

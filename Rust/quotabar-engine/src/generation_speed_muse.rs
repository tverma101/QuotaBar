//! Native Muse timed completions. OpenCode bridge transcripts are not native Muse usage.
use super::{model_name, ReadIssue, Reading, Sample, ScanWindow, TranscriptFiles};
use crate::context::{CancelToken, Cancelled};
use crate::scan::{
    IncrementalScanner, LineError, LineParser, Reader, Record, ScanError, ScanStore, Writer,
};
use serde::Deserialize;
use serde_json::value::RawValue;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

#[derive(Clone)]
struct Completion(String, Sample);

impl Record for Completion {
    fn encode(&self, writer: &mut Writer) {
        writer.str(&self.0);
        writer.i64(self.1.finished_ms);
        writer.i64(self.1.duration_ms);
        writer.i64(self.1.output_tokens);
        writer.opt_str(self.1.model.as_deref());
    }

    fn decode(reader: &mut Reader<'_>) -> Option<Self> {
        Some(Self(
            reader.str()?.to_string(),
            Sample {
                finished_ms: reader.i64()?,
                duration_ms: reader.i64()?,
                output_tokens: reader.i64()?,
                model: reader.opt_str()?.map(|value| value.to_string()),
            },
        ))
    }
}

#[derive(Deserialize)]
struct Envelope<'a> {
    schema_version: u32,
    record_type: &'a str,
    payload_type: &'a str,
    payload_schema_version: u32,
    id: &'a str,
    recorded_at: i64,
    stream: Stream<'a>,
    payload: Payload<'a>,
}

#[derive(Deserialize)]
struct Stream<'a> {
    kind: &'a str,
}

#[derive(Deserialize)]
struct Payload<'a> {
    source_run_record_id: Option<&'a str>,
    event: &'a RawValue,
}

#[derive(Deserialize)]
struct Event<'a> {
    kind: &'a str,
    duration_ms: Option<i64>,
    model: Option<Model<'a>>,
    usage: Option<Usage>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Model<'a> {
    Name(&'a str),
    Object { model_id: &'a str },
}

#[derive(Deserialize)]
struct Usage {
    output_tokens: Option<i64>,
}

struct TimingParser;

impl LineParser for TimingParser {
    type Item = Completion;
    type State = ();
    const LAYOUT: u32 = 1;

    fn wants(&self, line: &[u8]) -> bool {
        memchr::memmem::find(line, br#""model_completed""#).is_some()
            || memchr::memmem::find(line, br#""automated_review_completed""#).is_some()
    }

    fn parse(&self, _: &mut (), line: &[u8], out: &mut Vec<Completion>) -> Result<(), LineError> {
        if let Some(completion) = completion(line) {
            out.push(completion);
        }
        Ok(())
    }
}

fn completion(line: &[u8]) -> Option<Completion> {
    let row: Envelope<'_> = serde_json::from_slice(line).ok()?;
    if row.schema_version != 1
        || row.record_type != "event"
        || row.payload_type != "runtime.session"
        || !matches!(row.payload_schema_version, 1 | 3)
        || row.stream.kind != "session"
    {
        return None;
    }
    let event: Event<'_> = serde_json::from_str(row.payload.event.get()).ok()?;
    if !matches!(event.kind, "model_completed" | "automated_review_completed") {
        return None;
    }
    let id = row.payload.source_run_record_id.unwrap_or(row.id);
    if id.trim().is_empty() || id.len() > 256 || row.recorded_at <= 0 {
        return None;
    }
    let model = event.model.and_then(|model| match model {
        Model::Name(name) | Model::Object { model_id: name } => model_name(name),
    });
    let sample = Sample {
        // The native envelope records microseconds since epoch, not milliseconds.
        finished_ms: row.recorded_at / 1_000,
        duration_ms: event.duration_ms?,
        output_tokens: event.usage?.output_tokens?,
        model,
    };
    (sample.output_tokens > 0 && (200..=300_000).contains(&sample.duration_ms))
        .then(|| Completion(id.to_owned(), sample))
}

pub(super) fn scan(
    home: &Path,
    environment: &dyn Fn(&str) -> Option<String>,
    window: ScanWindow,
    cancel: &CancelToken,
    use_shared_cache: bool,
) -> Result<Reading, Cancelled> {
    static NATIVE: OnceLock<IncrementalScanner<TimingParser>> = OnceLock::new();
    static FALLBACK: OnceLock<IncrementalScanner<TimingParser>> = OnceLock::new();
    let local;
    let (native_cache, fallback_cache) = if use_shared_cache {
        (
            NATIVE.get_or_init(|| {
                IncrementalScanner::new(TimingParser, "speed-muse", Some(ScanStore::shared()))
            }),
            FALLBACK.get_or_init(|| {
                IncrementalScanner::new(TimingParser, "speed-muse-t3", Some(ScanStore::shared()))
            }),
        )
    } else {
        local = IncrementalScanner::new(TimingParser, "speed-muse-isolated", None);
        (&local, &local)
    };
    let native = absolute_path(environment("XDG_DATA_HOME"))
        .map(|path| path.join("muse/sessions"))
        .unwrap_or_else(|| crate::providers::muse::sessions_directory(home));
    let bridge = absolute_path(environment("QUOTABAR_OPENCODE_MUSE_SESSIONS"))
        .and_then(|path| path.canonicalize().ok());
    let mut reading = read(
        std::slice::from_ref(&native),
        bridge.as_deref(),
        window,
        cancel,
        native_cache,
    )?;
    if reading.week.samples == 0 && reading.issue.is_none() {
        let fallback = t3_roots(home, &native);
        if !fallback.is_empty() {
            reading = read(&fallback, bridge.as_deref(), window, cancel, fallback_cache)?;
        }
    }
    Ok(reading)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::fs;

    fn write(path: &Path, rows: &[Value]) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(
            path,
            rows.iter()
                .map(|row| format!("{row}\n"))
                .collect::<String>(),
        )
        .unwrap();
    }

    #[test]
    fn muse_falls_back_to_t3_and_counts_only_owned_reported_output_once() {
        let home = tempfile::tempdir().unwrap();
        let now_ms = chrono::Utc::now().timestamp_millis();
        let window = ScanWindow {
            now_ms,
            today_ms: now_ms - 60_000,
            yesterday_ms: now_ms - 86_400_000,
            week_ms: now_ms - 604_800_000,
        };
        let row = |id: &str, source: Option<&str>, duration: Option<i64>, output: i64| {
            json!({
                "schema_version": 1, "record_type": "event", "payload_type": "runtime.session",
                "payload_schema_version": 3, "id": id, "recorded_at": (now_ms - 1_000) * 1_000,
                "stream": {"kind":"session"}, "payload": {
                    "source_run_record_id": source, "event": {
                        "kind": "model_completed", "model": {"model_id":"example"}, "duration_ms": duration,
                        "usage": {"input_tokens": 10_000, "output_tokens": output, "reasoning_tokens": 5}
                    }
                }
            })
        };
        let alternate = home.path().join("alternate");
        let bridge = alternate.join("sessions/bridge");
        write(
            &home
                .path()
                .join(".t3/userdata/usage-muse-home-cache-v1.json"),
            &[json!({"version": 1, "entries": {"one": alternate, "alias": alternate}})],
        );
        write(
            &alternate.join("sessions/a/session.jsonl"),
            &[
                row("original", Some("response"), Some(2_000), 100),
                row("copy", Some("response"), Some(2_000), 100),
                row("missing-timing", None, None, 90),
                row("zero-output", None, Some(2_000), 0),
            ],
        );
        write(
            &bridge.join("session.jsonl"),
            &[row("bridge", None, Some(2_000), 999)],
        );
        let environment = |name: &str| {
            (name == "QUOTABAR_OPENCODE_MUSE_SESSIONS")
                .then(|| bridge.to_string_lossy().into_owned())
        };
        let cancel = CancelToken::default();
        let reading = scan(home.path(), &environment, window, &cancel, false).unwrap();
        assert_eq!(reading.today.tokens, 100.0);
        assert_eq!(reading.today.seconds, 2.0);
        assert_eq!(reading.today.samples, 1);
        assert_eq!(reading.models.today["example"].samples, 1);

        let native =
            crate::providers::muse::sessions_directory(home.path()).join("b/session.jsonl");
        write(&native, &[row("native", None, Some(1_000), 70)]);
        let reading = scan(home.path(), &environment, window, &cancel, false).unwrap();
        assert_eq!(reading.today.tokens, 70.0);
        assert_eq!(reading.today.seconds, 1.0);
    }
}

fn absolute_path(value: Option<String>) -> Option<PathBuf> {
    let path = PathBuf::from(value?);
    path.is_absolute().then_some(path)
}

fn t3_roots(home: &Path, native: &Path) -> Vec<PathBuf> {
    use std::io::Read;
    #[derive(Deserialize)]
    struct Cache {
        version: u32,
        entries: HashMap<String, String>,
    }
    let Ok(file) = std::fs::File::open(home.join(".t3/userdata/usage-muse-home-cache-v1.json"))
    else {
        return Vec::new();
    };
    let mut bytes = Vec::new();
    if file.take(65_537).read_to_end(&mut bytes).is_err() || bytes.len() > 65_536 {
        return Vec::new();
    }
    let Ok(cache) = serde_json::from_slice::<Cache>(&bytes) else {
        return Vec::new();
    };
    if cache.version != 1 {
        return Vec::new();
    }
    let native = native.canonicalize().ok();
    let mut roots: Vec<_> = cache
        .entries
        .into_values()
        .filter_map(|path| {
            absolute_path(Some(path))?
                .join("sessions")
                .canonicalize()
                .ok()
        })
        .filter(|path| native.as_ref() != Some(path))
        .collect();
    roots.sort();
    roots.dedup();
    roots
}

fn read(
    roots: &[PathBuf],
    bridge: Option<&Path>,
    window: ScanWindow,
    cancel: &CancelToken,
    cache: &IncrementalScanner<TimingParser>,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    cancel.check()?;
    let mut files = match crate::providers::muse::discover_session_files(roots) {
        Ok(files) => files,
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let since = window.week_ms as f64 / 1_000.0;
    files.retain(|file| {
        file.revision.mtime() >= since && !bridge.is_some_and(|root| file.path.starts_with(root))
    });
    if files.is_empty() {
        return Ok(reading);
    }
    let scanned = match cache.scan(&files, Some(since), cancel) {
        Ok(scanned) => scanned,
        Err(ScanError::Cancelled) => return Err(Cancelled),
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let stats = cache.last_stats();
    reading.files = Some(TranscriptFiles {
        eligible: files.len(),
        parsed: stats.full + stats.appended,
        cache_hits: stats.reused,
        unreadable: 0,
    });
    let mut seen = HashSet::new();
    for file in &scanned {
        for Completion(id, sample) in file.iter() {
            cancel.check()?;
            if sample.is_valid(window.week_ms, window.now_ms) && seen.insert(id) {
                reading.add(sample, window);
            }
        }
    }
    Ok(reading)
}

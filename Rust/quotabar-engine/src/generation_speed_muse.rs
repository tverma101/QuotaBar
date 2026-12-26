//! Native Muse timed completions. OpenCode bridge transcripts are not native Muse usage.
use super::{model_name, ReadIssue, Reading, Sample, ScanWindow, TranscriptFiles};
use crate::context::{CancelToken, Cancelled};
use crate::scan::{
    DiscoveredFile, FileItems, IncrementalScanner, LineError, LineParser, Reader, Record,
    ScanError, ScanStore, Writer,
};
use serde::Deserialize;
use serde_json::value::RawValue;
use std::collections::HashSet;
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
                prompt: None,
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
        prompt: None,
    };
    (sample.output_tokens > 0 && (200..=300_000).contains(&sample.duration_ms))
        .then(|| Completion(id.to_owned(), sample))
}

static NATIVE: OnceLock<IncrementalScanner<TimingParser>> = OnceLock::new();
static FALLBACK: OnceLock<IncrementalScanner<TimingParser>> = OnceLock::new();
static CONFIGURED: OnceLock<IncrementalScanner<TimingParser>> = OnceLock::new();

/// Release every shared scanner's rows. The scan store keeps them on disk for the next read.
pub(super) fn clear_cache() -> bool {
    let mut released = true;
    for scanner in [&NATIVE, &FALLBACK, &CONFIGURED] {
        if let Some(scanner) = scanner.get() {
            released &= scanner.release_memory();
        }
    }
    released
}

pub(super) fn scan(
    home: &Path,
    environment: &dyn Fn(&str) -> Option<String>,
    window: ScanWindow,
    cancel: &CancelToken,
    use_shared_cache: bool,
) -> Result<Reading, Cancelled> {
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
    let probe = scan_roots(
        std::slice::from_ref(&native),
        bridge.as_deref(),
        window,
        cancel,
        native_cache,
    )?;
    let mut reading = reading_from(&probe, window, cancel)?;
    let extra = match crate::providers::muse_history::directories(home) {
        Ok(paths) => paths,
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let mut roots = if !reading.has_history_samples() && reading.issue.is_none() {
        crate::providers::muse_history::t3_roots(home, &native)
    } else {
        vec![native.clone()]
    };
    if !extra.is_empty() {
        let configured = configured_scanner(use_shared_cache, native_cache);
        if reading.has_history_samples() && reading.issue.is_none() {
            // Native already yielded valid samples, so it owns the result (no T3 fallback
            // roots) and its tree was just scanned with the bridge excluded. Scan only the
            // extras and merge, instead of re-reading native under the configured partition.
            // Extra files already covered by the native scan are skipped, so an extra root
            // overlapping native cannot be counted or parsed twice.
            let ScanOutcome {
                mut scanned,
                paths: native_files,
                parsed,
                cache_hits,
                issue: _,
            } = probe;
            let mut extra_files = match eligible_files(&extra, bridge.as_deref(), window) {
                Ok(files) => files,
                Err(issue) => {
                    let mut merged = Reading::default();
                    merged.issue = Some(issue);
                    return Ok(merged);
                }
            };
            let native_paths: HashSet<&Path> = native_files.iter().map(PathBuf::as_path).collect();
            extra_files.retain(|file| !native_paths.contains(file.path.as_path()));
            let extra_outcome = if extra_files.is_empty() {
                ScanOutcome::default()
            } else {
                scan_files(extra_files, window, cancel, configured)?
            };
            if let Some(issue) = extra_outcome.issue {
                let mut merged = Reading::default();
                merged.issue = Some(issue);
                return Ok(merged);
            }
            scanned.extend(extra_outcome.scanned);
            // Discovery sorts by path, so merging in path order keeps the combined scan's
            // first-row-wins dedup exactly as it was.
            scanned.sort_by(|a, b| a.path.cmp(&b.path));
            let files = TranscriptFiles {
                eligible: native_files.len() + extra_outcome.paths.len(),
                parsed: parsed + extra_outcome.parsed,
                cache_hits: cache_hits + extra_outcome.cache_hits,
                unreadable: 0,
            };
            return aggregate(&scanned, Some(files), window, cancel);
        }
        roots.extend(extra);
        reading = read(&roots, bridge.as_deref(), window, cancel, configured)?;
    } else if !roots.is_empty() && roots != [native] {
        reading = read(&roots, bridge.as_deref(), window, cancel, fallback_cache)?;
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
            history_ms: None,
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

        // Configured extras join the valid native reading without re-reading its tree: the
        // extra copy sorts before the native file, so dedup keeps that row exactly as the
        // single combined scan did, and the T3 fallback stays out because native has samples.
        let extra = home.path().join(".aaa-extra");
        write(
            &home.path().join(".quotabar/muse-history.json"),
            &[json!({"version": 1, "directories": [extra]})],
        );
        write(
            &extra.join("session.jsonl"),
            &[
                row("extra-copy", Some("native"), Some(3_000), 999),
                row("extra-only", None, Some(1_000), 30),
            ],
        );
        let reading = scan(home.path(), &environment, window, &cancel, false).unwrap();
        assert_eq!(reading.today.tokens, 1029.0);
        assert_eq!(reading.today.seconds, 4.0);
        assert_eq!(reading.today.samples, 2);
        let files = reading.files.as_ref().unwrap();
        assert_eq!(files.eligible, 2);
        assert_eq!(files.parsed, 2);
        assert_eq!(files.cache_hits, 0);

        // With no native samples the real fallback decision still applies even with extras
        // configured: T3 roots plus extras replace native instead of merging with it.
        fs::remove_file(&native).unwrap();
        let reading = scan(home.path(), &environment, window, &cancel, false).unwrap();
        assert_eq!(reading.today.tokens, 1129.0);
        assert_eq!(reading.today.seconds, 6.0);
        assert_eq!(reading.today.samples, 3);
        assert_eq!(reading.models.today["example"].samples, 3);
    }

    #[test]
    fn muse_keeps_native_history_older_than_the_week_bucket() {
        let home = tempfile::tempdir().unwrap();
        let now_ms = chrono::Utc::now().timestamp_millis();
        let day = 86_400_000;
        let window = ScanWindow {
            now_ms,
            today_ms: now_ms - 60_000,
            yesterday_ms: now_ms - day,
            week_ms: now_ms - 7 * day,
            history_ms: Some(now_ms - 29 * day),
        };
        let row = |id: &str, finished_ms: i64, duration: i64, output: i64| {
            json!({
                "schema_version": 1, "record_type": "event", "payload_type": "runtime.session",
                "payload_schema_version": 3, "id": id, "recorded_at": finished_ms * 1_000,
                "stream": {"kind":"session"}, "payload": {
                    "source_run_record_id": null, "event": {
                        "kind": "model_completed", "model": {"model_id":"example"}, "duration_ms": duration,
                        "usage": {"input_tokens": 10_000, "output_tokens": output, "reasoning_tokens": 5}
                    }
                }
            })
        };
        // A T3 fallback root with a response from today: taking it would replace the native
        // reading and lose the older native history.
        let alternate = home.path().join("alternate");
        write(
            &alternate.join("sessions/a/session.jsonl"),
            &[row("t3", now_ms - 1_000, 2_000, 100)],
        );
        write(
            &home
                .path()
                .join(".t3/userdata/usage-muse-home-cache-v1.json"),
            &[json!({"version": 1, "entries": {"one": alternate}})],
        );
        // The native response is eight days old: outside the fixed week bucket, inside history.
        let native_finished = now_ms - 8 * day;
        let native =
            crate::providers::muse::sessions_directory(home.path()).join("b/session.jsonl");
        write(&native, &[row("native", native_finished, 1_000, 70)]);

        let cancel = CancelToken::default();
        let reading = scan(home.path(), &|_: &str| None, window, &cancel, false).unwrap();
        assert_eq!(
            reading.today.samples, 0,
            "the eight-day-old response is not today's"
        );
        assert_eq!(reading.points.len(), 1);
        assert_eq!(
            reading.points[0][0], native_finished,
            "native history outside the week bucket must survive, not be replaced by T3 roots"
        );

        // Configured extras merge into that native history instead of replacing it too.
        let extra = home.path().join(".aaa-extra");
        write(
            &home.path().join(".quotabar/muse-history.json"),
            &[json!({"version": 1, "directories": [extra]})],
        );
        write(
            &extra.join("session.jsonl"),
            &[row("extra", now_ms - 2_000, 1_000, 30)],
        );
        let reading = scan(home.path(), &|_: &str| None, window, &cancel, false).unwrap();
        assert_eq!(
            reading.today.tokens, 30.0,
            "only the extra's today response is counted"
        );
        assert!(reading
            .points
            .iter()
            .any(|point| point[0] == native_finished));
    }
}

fn absolute_path(value: Option<String>) -> Option<PathBuf> {
    let path = PathBuf::from(value?);
    path.is_absolute().then_some(path)
}

fn configured_scanner<'a>(
    use_shared_cache: bool,
    native_cache: &'a IncrementalScanner<TimingParser>,
) -> &'a IncrementalScanner<TimingParser> {
    if use_shared_cache {
        CONFIGURED.get_or_init(|| {
            IncrementalScanner::new(
                TimingParser,
                "speed-muse-configured",
                Some(ScanStore::shared()),
            )
        })
    } else {
        native_cache
    }
}

/// One root set scanned under one cache partition, before aggregation. Discovery or scan
/// failures surface as `issue` with no rows, matching the combined read they replace.
#[derive(Default)]
struct ScanOutcome {
    scanned: Vec<FileItems<Completion>>,
    paths: Vec<PathBuf>,
    parsed: usize,
    cache_hits: usize,
    issue: Option<ReadIssue>,
}

fn eligible_files(
    roots: &[PathBuf],
    bridge: Option<&Path>,
    window: ScanWindow,
) -> Result<Vec<DiscoveredFile>, ReadIssue> {
    let mut files = crate::providers::muse::discover_session_files(roots)
        .map_err(|_| ReadIssue::Unavailable)?;
    let since = window.history_start_ms() as f64 / 1_000.0;
    files.retain(|file| {
        file.revision.mtime() >= since && !bridge.is_some_and(|root| file.path.starts_with(root))
    });
    Ok(files)
}

fn scan_files(
    files: Vec<DiscoveredFile>,
    window: ScanWindow,
    cancel: &CancelToken,
    cache: &IncrementalScanner<TimingParser>,
) -> Result<ScanOutcome, Cancelled> {
    let since = window.history_start_ms() as f64 / 1_000.0;
    let paths = files.iter().map(|file| file.path.clone()).collect();
    let scanned = match cache.scan(&files, Some(since), cancel) {
        Ok(scanned) => scanned,
        Err(ScanError::Cancelled) => return Err(Cancelled),
        Err(_) => {
            return Ok(ScanOutcome {
                issue: Some(ReadIssue::Unavailable),
                ..Default::default()
            });
        }
    };
    let stats = cache.last_stats();
    Ok(ScanOutcome {
        scanned,
        paths,
        parsed: stats.full + stats.appended,
        cache_hits: stats.reused,
        issue: None,
    })
}

fn scan_roots(
    roots: &[PathBuf],
    bridge: Option<&Path>,
    window: ScanWindow,
    cancel: &CancelToken,
    cache: &IncrementalScanner<TimingParser>,
) -> Result<ScanOutcome, Cancelled> {
    cancel.check()?;
    let files = match eligible_files(roots, bridge, window) {
        Ok(files) => files,
        Err(issue) => {
            return Ok(ScanOutcome {
                issue: Some(issue),
                ..Default::default()
            });
        }
    };
    if files.is_empty() {
        return Ok(ScanOutcome::default());
    }
    scan_files(files, window, cancel, cache)
}

fn reading_from(
    outcome: &ScanOutcome,
    window: ScanWindow,
    cancel: &CancelToken,
) -> Result<Reading, Cancelled> {
    if let Some(issue) = outcome.issue {
        let mut reading = Reading::default();
        reading.issue = Some(issue);
        return Ok(reading);
    }
    let files = (!outcome.paths.is_empty()).then_some(TranscriptFiles {
        eligible: outcome.paths.len(),
        parsed: outcome.parsed,
        cache_hits: outcome.cache_hits,
        unreadable: 0,
    });
    aggregate(&outcome.scanned, files, window, cancel)
}

fn aggregate(
    scanned: &[FileItems<Completion>],
    files: Option<TranscriptFiles>,
    window: ScanWindow,
    cancel: &CancelToken,
) -> Result<Reading, Cancelled> {
    let mut reading = Reading {
        files,
        ..Default::default()
    };
    let mut seen = HashSet::new();
    for file in scanned {
        for Completion(id, sample) in file.iter() {
            cancel.check()?;
            if sample.is_valid(window.history_start_ms(), window.now_ms) && seen.insert(id) {
                reading.add(sample, window);
            }
        }
    }
    Ok(reading)
}

fn read(
    roots: &[PathBuf],
    bridge: Option<&Path>,
    window: ScanWindow,
    cancel: &CancelToken,
    cache: &IncrementalScanner<TimingParser>,
) -> Result<Reading, Cancelled> {
    let outcome = scan_roots(roots, bridge, window, cancel, cache)?;
    reading_from(&outcome, window, cancel)
}

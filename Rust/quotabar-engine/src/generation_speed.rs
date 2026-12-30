//! Read-only TPS snapshots. Each provider keeps its own recorded interval and token totals.

#[path = "generation_speed_transcripts.rs"]
mod transcripts;

#[path = "generation_speed_burst.rs"]
mod burst;
#[path = "generation_speed_cursor.rs"]
mod cursor;
#[path = "generation_speed_custom.rs"]
mod custom;

#[path = "generation_speed_freebuff.rs"]
mod freebuff;

#[path = "generation_speed_devin.rs"]
mod devin;

#[path = "generation_speed_factory.rs"]
mod factory;

#[path = "generation_speed_streaming.rs"]
mod streaming;

#[path = "generation_speed_opencode.rs"]
mod opencode;

#[path = "generation_speed_muse.rs"]
mod muse;

#[path = "generation_speed_store.rs"]
pub(crate) mod store;

/// Register subscriptions and ingest completion receipts through the shared local store.
pub fn custom_usage(params: serde_json::Value) -> Result<serde_json::Value, String> {
    let command = serde_json::from_value(params)
        .map_err(|_| "Invalid custom provider command or receipt fields.")?;
    custom::execute(command)
}

use crate::context::{CancelToken, Cancelled};
use crate::{paths, sqlite};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, TryLockError};
use std::time::{Duration, Instant};

const TIMING_IDLE_AGE: Duration = Duration::from_secs(10 * 60);

struct TimingActivity {
    active: usize,
    last_started: Option<Instant>,
}

impl TimingActivity {
    fn is_idle(&self, now: Instant) -> bool {
        self.active == 0
            && self
                .last_started
                .is_none_or(|started| now.saturating_duration_since(started) >= TIMING_IDLE_AGE)
    }
}

static TIMING_ACTIVITY: Mutex<TimingActivity> = Mutex::new(TimingActivity {
    active: 0,
    last_started: None,
});

/// Counts physical scanner lifetimes, not Swift's latest visible loading generation. The same gate
/// also fences a new scan's start against cache eviction, including a scan queued across the ABI.
struct ActiveTimingScan<'a>(&'a Mutex<TimingActivity>);

impl<'a> ActiveTimingScan<'a> {
    fn start(activity: &'a Mutex<TimingActivity>, now: Instant) -> Self {
        let mut state = activity.lock().unwrap_or_else(|error| error.into_inner());
        state.active += 1;
        state.last_started = Some(state.last_started.map_or(now, |previous| previous.max(now)));
        Self(activity)
    }
}

impl Drop for ActiveTimingScan<'_> {
    fn drop(&mut self) {
        let mut state = self.0.lock().unwrap_or_else(|error| error.into_inner());
        state.active -= 1;
    }
}

fn drop_cache_rows() -> bool {
    transcripts::clear_cache();
    let released = muse::clear_cache() & cursor::clear_cache();
    crate::providers::antigravity::timing::clear_cache();
    released
}

/// The existing explicit memory-pressure path can request immediate, best-effort release.
pub(crate) fn clear_cache() {
    drop_cache_rows();
}

/// Returns false if the engine is busy, was used recently, or a scanner could not release its rows.
/// Rechecking age here protects a fresh scan that raced the asynchronously queued Swift request.
pub(crate) fn clear_idle_cache() -> bool {
    let state = match TIMING_ACTIVITY.try_lock() {
        Ok(state) => state,
        Err(TryLockError::Poisoned(error)) => error.into_inner(),
        Err(TryLockError::WouldBlock) => return false,
    };
    state.is_idle(Instant::now()) && drop_cache_rows()
}

#[cfg(test)]
mod idle_activity_tests {
    use super::*;

    #[test]
    fn active_or_recent_scans_prevent_idle_release() {
        let activity = Mutex::new(TimingActivity {
            active: 0,
            last_started: None,
        });
        let now = Instant::now();
        let later = now + TIMING_IDLE_AGE;
        assert!(activity.lock().unwrap().is_idle(now));
        let first = ActiveTimingScan::start(&activity, now);
        let second = ActiveTimingScan::start(&activity, later);
        assert!(!activity.lock().unwrap().is_idle(later + TIMING_IDLE_AGE));
        drop(second);
        // A superseded scan can still be reading after the newer one has finished.
        assert!(!activity.lock().unwrap().is_idle(later + TIMING_IDLE_AGE));
        drop(first);
        // A queued eviction cannot drop rows belonging to a freshly completed scan.
        assert!(!activity.lock().unwrap().is_idle(later));
        assert!(activity.lock().unwrap().is_idle(later + TIMING_IDLE_AGE));
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScanRequest {
    pub zcode_path: String,
    pub home: Option<String>,
    #[serde(default)]
    pub codex_homes: Vec<String>,
    pub window: ScanWindow,
    #[serde(default)]
    pub request_id: Option<u64>,
    /// Per-response points cost most of the reply; only a screen that draws them asks for them.
    /// Without it they serialize as empty arrays, so the reply keeps one shape.
    #[serde(default)]
    pub include_points: bool,
    /// Send points as one packed string per source (see [`Reading::pack_points`]) instead of nested
    /// arrays. Building, sending and decoding a JSON value for every number took hundreds of
    /// megabytes for a month of replies.
    #[serde(default)]
    pub packed_points: bool,
    /// Optional allowlist of standard source keys to scan (e.g. `["claude", "codex"]`).
    /// When omitted (`None`), every source is scanned.
    #[serde(default)]
    pub enabled_sources: Option<Vec<String>>,
    /// Capy replies the macOS app already read; the engine has no reader for Capy's storage.
    #[serde(default)]
    pub capy_calls: Vec<TimedCall>,
    /// Nobody is waiting for this read, so it keeps to the background CPU allowance.
    #[serde(default)]
    pub background: bool,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TimedCall {
    finished_ms: i64,
    duration_ms: i64,
    uncached_input: i64,
    cached_input: i64,
    output: i64,
    model: String,
}

impl ScanRequest {
    fn should_scan(&self, source: &str) -> bool {
        match &self.enabled_sources {
            None => true,
            Some(list) => list.iter().any(|entry| entry == source),
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScanWindow {
    now_ms: i64,
    today_ms: i64,
    yesterday_ms: i64,
    week_ms: i64,
    /// Start of the retained history window when the screen asks for more than a week.
    /// Omitted (or `None`) keeps the original seven-day behavior.
    #[serde(default)]
    history_ms: Option<i64>,
}

impl ScanWindow {
    /// Lower bound for reading and keeping timed responses. The named today/yesterday/week
    /// buckets still use their own boundaries; only the retained history widens.
    fn history_start_ms(&self) -> i64 {
        self.history_ms
            .map_or(self.week_ms, |history| history.min(self.week_ms))
    }
}

#[derive(Clone)]
struct Sample {
    finished_ms: i64,
    duration_ms: i64,
    output_tokens: i64,
    model: Option<String>,
    /// Set by sources whose recorded time includes waiting for the first token.
    prompt: Option<Prompt>,
}

/// What a reply had to read before it could start writing.
#[derive(Clone, Copy, Debug)]
struct Prompt {
    uncached: i64,
    cached: i64,
}

fn model_name(value: &str) -> Option<String> {
    let name = value.trim();
    (!name.is_empty() && name.len() <= 256 && !name.chars().any(char::is_control))
        .then(|| name.to_owned())
}

impl Sample {
    fn is_valid(&self, since_ms: i64, now_ms: i64) -> bool {
        (since_ms..=now_ms).contains(&self.finished_ms)
            && (200..=300_000).contains(&self.duration_ms)
            && self.output_tokens > 0
    }
}

#[derive(Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Totals {
    tokens: f64,
    seconds: f64,
    samples: usize,
}

impl Totals {
    fn add(&mut self, sample: &Sample) {
        self.tokens += sample.output_tokens as f64;
        self.seconds += sample.duration_ms as f64 / 1000.0;
        self.samples += 1;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
enum ReadIssue {
    Unavailable,
    Unsupported,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Reading {
    today: Totals,
    yesterday: Totals,
    week: Totals,
    issue: Option<ReadIssue>,
    files: Option<TranscriptFiles>,
    databases: Option<DatabaseFiles>,
    models: ModelPeriods,
    /// Every timed response in the retained history window as `[finished_ms, duration_ms,
    /// output_tokens, model index, writing_ms]`, so the panel can draw trends and rate spreads
    /// without a second scan. Writing time is the whole duration unless `writing` names the model.
    points: Vec<[i64; 5]>,
    /// `points` as base64, when the caller asked for the packed form. `points` is then empty.
    #[serde(skip_serializing_if = "Option::is_none")]
    packed_points: Option<String>,
    /// The prompt behind each of `points`.
    #[serde(skip)]
    prompts: Vec<Option<Prompt>>,
    /// Model names indexed by `points`; empty is unattributed timing, as in `models`.
    point_models: Vec<String>,
    #[serde(skip)]
    point_model_index: HashMap<String, usize>,
    /// Models whose waiting time was estimated and left out of their points' writing time.
    writing: BTreeMap<String, streaming::Estimate>,
    /// Resolved display names keyed by raw wire model ID, leaving recorded IDs and samples intact.
    #[serde(skip_serializing_if = "Option::is_none")]
    model_display_names: Option<BTreeMap<String, String>>,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct TranscriptFiles {
    eligible: usize,
    parsed: usize,
    cache_hits: usize,
    unreadable: usize,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct DatabaseFiles {
    parsed: usize,
    cache_hits: usize,
}

#[derive(Debug, Default, Serialize)]
struct ModelPeriods {
    today: BTreeMap<String, Totals>,
    yesterday: BTreeMap<String, Totals>,
    week: BTreeMap<String, Totals>,
}

impl Reading {
    fn add(&mut self, sample: &Sample, window: ScanWindow) {
        if !sample.is_valid(window.history_start_ms(), window.now_ms) {
            return;
        }
        // Empty is a wire key for unattributed timing. Validated model names are always non-empty.
        let model = sample.model.as_deref().unwrap_or_default();
        let index = match self.point_model_index.get(model) {
            Some(&index) => index,
            None => {
                self.point_models.push(model.to_owned());
                self.point_model_index
                    .insert(model.to_owned(), self.point_models.len() - 1);
                self.point_models.len() - 1
            }
        };
        self.points.push([
            sample.finished_ms,
            sample.duration_ms,
            sample.output_tokens,
            index as i64,
            sample.duration_ms,
        ]);
        self.prompts.push(sample.prompt);
        // The named week bucket keeps its seven-day meaning even when the screen retains more.
        if sample.finished_ms >= window.week_ms {
            self.week.add(sample);
            self.models
                .week
                .entry(model.to_owned())
                .or_default()
                .add(sample);
        }
        if sample.finished_ms >= window.today_ms {
            self.today.add(sample);
            self.models
                .today
                .entry(model.to_owned())
                .or_default()
                .add(sample);
        } else if sample.finished_ms >= window.yesterday_ms {
            self.yesterday.add(sample);
            self.models
                .yesterday
                .entry(model.to_owned())
                .or_default()
                .add(sample);
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GenerationSpeedReport {
    claude: Reading,
    codex: Reading,
    cursor: Reading,
    antigravity: Reading,
    freebuff: Reading,
    devin: Reading,
    factory: Reading,
    muse: Reading,
    opencode: Reading,
    pi: Reading,
    zcode: Reading,
    capy: Reading,
    custom_providers: Vec<custom::ProviderReading>,
    custom_unavailable: bool,
}

pub fn scan_report(
    request: &ScanRequest,
    cancel: &CancelToken,
) -> Result<GenerationSpeedReport, Cancelled> {
    let _active = ActiveTimingScan::start(&TIMING_ACTIVITY, Instant::now());
    let window = request.window;
    let home = request
        .home
        .as_deref()
        .map(PathBuf::from)
        .unwrap_or_else(paths::home);
    let environment = |name: &str| {
        request
            .home
            .is_none()
            .then(|| {
                let value = crate::host::env_var(name);
                #[cfg(windows)]
                let value = value
                    .filter(|v| !v.trim().is_empty())
                    .or_else(|| crate::windows_environment::persisted_path(name));
                value
            })
            .flatten()
    };

    // Unit tests always use another home, and their shared store is already a temporary one.
    let saved: store::SavedTiming =
        (request.home.is_none() || cfg!(test)).then(crate::scan::ScanStore::shared);

    let claude_roots = configured_roots(environment("CLAUDE_CONFIG_DIR"));
    let claude_roots = if claude_roots.is_empty() {
        vec![
            environment("XDG_CONFIG_HOME")
                .filter(|value| !value.trim().is_empty())
                .map(|value| paths::expand_home(&value))
                .unwrap_or_else(|| home.join(".config"))
                .join("claude/projects"),
            home.join(".claude/projects"),
        ]
    } else {
        claude_roots
            .into_iter()
            .map(|root| {
                if root.ends_with("projects") {
                    root
                } else {
                    root.join("projects")
                }
            })
            .collect()
    };
    let mut codex_homes = configured_roots(environment("CODEX_HOME"));
    codex_homes.push(home.join(".codex"));
    codex_homes.extend(
        request
            .codex_homes
            .iter()
            .map(|path| paths::expand_home(path)),
    );
    let codex_roots = codex_homes
        .iter()
        .flat_map(|root| [root.join("sessions"), root.join("archived_sessions")])
        .collect::<Vec<_>>();
    let pi_root = crate::providers::pi::sessions_directory(&home, &environment);
    let freebuff_roots = freebuff::project_roots(&home, &environment);
    let factory_logs = factory::logs_directory(&home, &environment);

    let want_claude = request.should_scan("claude");
    let want_codex = request.should_scan("codex");
    let want_cursor = request.should_scan("cursor");
    let want_antigravity = request.should_scan("antigravity");
    let want_freebuff = request.should_scan("freebuff");
    let want_devin = request.should_scan("devin");
    let want_factory = request.should_scan("factory");
    let want_muse = request.should_scan("muse");
    let want_opencode = request.should_scan("opencode");
    let want_pi = request.should_scan("pi");
    let want_zcode = request.should_scan("zcode");

    // Sources are independent stores, so enabled ones are read side by side: the screen waits for
    // the slowest active one rather than the sum of all of them, and disabled ones spawn no thread.
    let (
        claude,
        codex,
        cursor,
        antigravity,
        freebuff,
        devin,
        factory,
        muse,
        opencode,
        pi,
        zcode,
        custom,
    ) = std::thread::scope(|scope| {
        let claude = want_claude.then(|| {
            scope.spawn(|| {
                transcripts::scan(
                    &claude_roots,
                    transcripts::Source::Claude,
                    window,
                    cancel,
                    saved,
                )
            })
        });
        let codex = want_codex.then(|| {
            scope.spawn(|| {
                transcripts::scan(
                    &codex_roots,
                    transcripts::Source::Codex,
                    window,
                    cancel,
                    saved,
                )
            })
        });
        let cursor = want_cursor
            .then(|| scope.spawn(|| cursor::scan(&home, window, cancel, request.home.is_none())));
        let antigravity = want_antigravity
            .then(|| scope.spawn(|| scan_antigravity(&home, window, cancel, saved)));
        let freebuff =
            want_freebuff.then(|| scope.spawn(|| freebuff::scan(&freebuff_roots, window, cancel)));
        let devin = want_devin
            .then(|| scope.spawn(|| devin::scan(&home, &environment, window, cancel, saved)));
        let factory = want_factory
            .then(|| scope.spawn(|| factory::scan(&factory_logs, window, cancel, saved)));
        let muse = want_muse.then(|| {
            scope.spawn(|| muse::scan(&home, &environment, window, cancel, request.home.is_none()))
        });
        let opencode = want_opencode.then(|| {
            scope.spawn(|| match opencode::databases(&home, &environment) {
                Ok(databases) => opencode::scan(&databases, window, cancel, saved),
                Err(error) => {
                    crate::qlog!(
                        Warn,
                        "tps",
                        "could not find OpenCode timing databases: {error:?}"
                    );
                    Ok(Reading {
                        issue: Some(ReadIssue::Unavailable),
                        ..Reading::default()
                    })
                }
            })
        });
        let pi = want_pi.then(|| {
            scope.spawn(|| {
                transcripts::scan(&[pi_root], transcripts::Source::Pi, window, cancel, saved)
            })
        });
        let zcode = want_zcode
            .then(|| scope.spawn(|| scan_zcode(Path::new(&request.zcode_path), window, cancel)));
        let custom = custom::scan(&custom::location(&home), window, cancel);
        let join = |handle: Option<std::thread::ScopedJoinHandle<'_, _>>| match handle {
            Some(handle) => handle
                .join()
                .unwrap_or_else(|panic| std::panic::resume_unwind(panic)),
            None => Ok(Reading::default()),
        };
        (
            join(claude),
            join(codex),
            join(cursor),
            join(antigravity),
            join(freebuff),
            join(devin),
            join(factory),
            join(muse),
            join(opencode),
            join(pi),
            join(zcode),
            custom,
        )
    });
    let (claude, codex, cursor, antigravity, freebuff, devin, factory, muse, opencode, pi, zcode) = (
        claude?,
        codex?,
        cursor?,
        antigravity?,
        freebuff?,
        devin?,
        factory?,
        muse?,
        opencode?,
        pi?,
        zcode?,
    );
    let (custom_providers, custom_unavailable) = match custom? {
        Ok(providers) => (providers, false),
        Err(error) => {
            crate::qlog!(Error, "tps", "{error}");
            (Vec::new(), true)
        }
    };

    let (mut codex, mut opencode, mut zcode) = (codex, opencode, zcode);
    for reading in [&mut codex, &mut opencode, &mut zcode] {
        let limits = burst::limits(reading);
        burst::leave_out(reading, &limits, window);
    }

    cancel.check()?;
    let mut report = GenerationSpeedReport {
        claude,
        codex,
        cursor,
        antigravity,
        freebuff,
        devin,
        factory,
        muse,
        opencode,
        pi,
        zcode,
        capy: if request.should_scan("capy") {
            read_calls(&request.capy_calls, window)
        } else {
            Reading::default()
        },
        custom_providers,
        custom_unavailable,
    };
    if !request.include_points {
        report.for_each_reading(Reading::drop_points);
    } else if request.packed_points {
        report.for_each_reading(Reading::pack_points);
    }
    Ok(report)
}

impl Reading {
    /// Whether any timed response landed in the retained history, including responses older
    /// than the fixed week bucket. `add` fills `points` for every retained response before
    /// `drop_points` runs, so this is the history-wide emptiness check.
    fn has_history_samples(&self) -> bool {
        !self.points.is_empty()
    }

    fn drop_points(&mut self) {
        self.points = Vec::new();
        self.prompts = Vec::new();
        self.point_models = Vec::new();
    }

    /// Moves `points` into 28 little-endian bytes each, in array order: finish (i64),
    /// duration (u32), output tokens (i64), model index (u32), writing time (u32).
    /// Durations are at most five minutes. Keep the entire signed token count so the
    /// custom-period point fold agrees with the fixed-period totals.
    fn pack_points(&mut self) {
        use base64::Engine as _;
        let mut bytes = Vec::with_capacity(self.points.len() * 28);
        let narrow = |value: i64| u32::try_from(value.max(0)).unwrap_or(u32::MAX);
        for point in std::mem::take(&mut self.points) {
            bytes.extend_from_slice(&point[0].to_le_bytes());
            bytes.extend_from_slice(&narrow(point[1]).to_le_bytes());
            bytes.extend_from_slice(&point[2].to_le_bytes());
            bytes.extend_from_slice(&narrow(point[3]).to_le_bytes());
            bytes.extend_from_slice(&narrow(point[4]).to_le_bytes());
        }
        self.prompts = Vec::new();
        self.packed_points = Some(base64::engine::general_purpose::STANDARD.encode(bytes));
    }

    fn apply_model_display_names(&mut self, resolve: &mut impl FnMut(&str) -> Option<String>) {
        let mut names = BTreeMap::new();
        let ids = self
            .models
            .today
            .keys()
            .chain(self.models.yesterday.keys())
            .chain(self.models.week.keys())
            .chain(self.point_models.iter());
        for id in ids {
            if id.is_empty() || names.contains_key(id) {
                continue;
            }
            let raw = id.strip_prefix('\t').unwrap_or(id);
            if let Some(display) = resolve(raw).filter(|value| !value.is_empty()) {
                names.insert(id.clone(), display);
            }
        }
        self.model_display_names = (!names.is_empty()).then_some(names);
    }
}

impl GenerationSpeedReport {
    /// Applies display names to native Freebuff and custom `freebuff` / `freebuff-*` / `freebuff_*`
    /// bundles while keeping every recorded model key and timing sample untouched.
    pub fn apply_freebuff_display_names(
        &mut self,
        mut resolve: impl FnMut(&str) -> Option<String>,
    ) {
        self.freebuff.apply_model_display_names(&mut resolve);
        for provider in &mut self.custom_providers {
            let id = provider.provider_id();
            if id == "freebuff" || id.starts_with("freebuff-") || id.starts_with("freebuff_") {
                provider.for_each_reading_mut(|reading| {
                    reading.apply_model_display_names(&mut resolve);
                });
            }
        }
    }

    fn for_each_reading(&mut self, change: fn(&mut Reading)) {
        for reading in [
            &mut self.claude,
            &mut self.codex,
            &mut self.cursor,
            &mut self.antigravity,
            &mut self.freebuff,
            &mut self.devin,
            &mut self.factory,
            &mut self.muse,
            &mut self.opencode,
            &mut self.pi,
            &mut self.zcode,
            &mut self.capy,
        ] {
            change(reading);
        }
        for provider in &mut self.custom_providers {
            provider.for_each_reading(change);
        }
    }
}

/// Whole-call timing, so the wait is estimated as it is for Freebuff and Claude.
fn read_calls(timed: &[TimedCall], window: ScanWindow) -> Reading {
    let mut reading = Reading::default();
    for call in timed {
        reading.add(
            &Sample {
                finished_ms: call.finished_ms,
                duration_ms: call.duration_ms,
                output_tokens: call.output,
                model: model_name(&call.model),
                prompt: Some(Prompt {
                    uncached: call.uncached_input,
                    cached: call.cached_input,
                }),
            },
            window,
        );
    }
    streaming::separate_waiting(&mut reading);
    reading
}

fn scan_antigravity(
    home: &Path,
    window: ScanWindow,
    cancel: &CancelToken,
    saved: store::SavedTiming,
) -> Result<Reading, Cancelled> {
    let responses = crate::providers::antigravity::timing::scan_responses(
        home,
        window.history_start_ms(),
        window.now_ms,
        cancel,
        saved,
    )?;
    let mut antigravity = Reading {
        issue: responses
            .has_read_failures
            .then_some(ReadIssue::Unavailable),
        databases: Some(DatabaseFiles {
            parsed: responses.databases_parsed,
            cache_hits: responses.database_cache_hits,
        }),
        ..Default::default()
    };
    for row in responses.responses {
        antigravity.add(
            &Sample {
                finished_ms: row.end_ms,
                duration_ms: row.end_ms.saturating_sub(row.start_ms),
                output_tokens: row.output_tokens,
                model: row.model.as_deref().and_then(model_name),
                prompt: None,
            },
            window,
        );
    }
    Ok(antigravity)
}

fn configured_roots(raw: Option<String>) -> Vec<PathBuf> {
    raw.iter()
        .flat_map(|value| value.split(','))
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(paths::expand_home)
        .collect()
}

fn scan_zcode(path: &Path, window: ScanWindow, cancel: &CancelToken) -> Result<Reading, Cancelled> {
    let mut reading = Reading::default();
    let connection = match sqlite::open_read_only(path) {
        Ok(Some(connection)) => connection,
        Ok(None) => return Ok(reading),
        Err(_) => {
            reading.issue = Some(ReadIssue::Unavailable);
            return Ok(reading);
        }
    };
    let has_model = connection
        .query_row(
            "SELECT count(*) FROM pragma_table_info('model_usage') WHERE name = 'model_id'",
            [],
            |row| row.get::<_, i64>(0),
        )
        .is_ok_and(|count| count > 0);
    let model_column = if has_model {
        "CASE WHEN typeof(model_id) = 'text' THEN model_id END"
    } else {
        "NULL"
    };
    let sql = format!(
        "SELECT completed_at, first_token_at, output_tokens, {model_column} FROM model_usage \
               WHERE status = 'completed' AND typeof(completed_at) = 'integer' \
                 AND completed_at BETWEEN ?1 AND ?2 \
                 AND typeof(first_token_at) = 'integer' AND first_token_at > 0 \
                 AND completed_at - first_token_at BETWEEN 200 AND 300000 \
                 AND typeof(output_tokens) = 'integer' AND output_tokens > 0"
    );
    let result = (|| -> rusqlite::Result<()> {
        let mut statement = connection.prepare(&sql)?;
        let mut rows = statement.query(params![window.history_start_ms(), window.now_ms])?;
        while !cancel.is_cancelled() {
            let Some(row) = rows.next()? else { break };
            let finished_ms: i64 = row.get(0)?;
            let first_ms: i64 = row.get(1)?;
            reading.add(
                &Sample {
                    finished_ms,
                    duration_ms: finished_ms - first_ms,
                    output_tokens: row.get(2)?,
                    model: row
                        .get::<_, Option<String>>(3)?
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
    if let Err(error) = result {
        reading.issue = Some(if error.to_string().contains("no such column") {
            ReadIssue::Unsupported
        } else {
            ReadIssue::Unavailable
        });
    }
    Ok(reading)
}

#[cfg(test)]
#[path = "generation_speed_tests.rs"]
mod tests;

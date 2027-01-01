//! Antigravity limits through Google's official, read-only `agy usage --json` (Antigravity CLI
//! 1.5.22+), the same source T3 Code adopted after it stopped calling Google's internal quota APIs.
//!
//! QuotaBar runs the user's own installed `agy` with the user's normal environment. It never reads,
//! copies, or refreshes the CLI's sign-in: `agy` reads its own login and prints the quota buckets.
//! For an extra account the user registered (`super::accounts`), the only difference is `HOME`, which
//! points `agy` at the folder the user signed in with.
//!
//! Each launch is heavy, so reads are event-driven instead of timed: limits only move when the user
//! works in Antigravity, when a window resets, or when another machine uses the same account. A
//! cached reading is therefore reused until local conversation history changes, a reported reset
//! time passes, or [`MAX_IDLE_SECONDS`] elapses — never more often than [`MIN_ACTIVE_SECONDS`]
//! for background passes, or [`MIN_MANUAL_SECONDS`] for a manual refresh.

use super::mapper::{
    line, CLAUDE_LABEL, CLAUDE_WEEKLY_LABEL, SESSION_LABEL, SESSION_MS, WEEKLY_LABEL, WEEK_MS,
};
use crate::context::RefreshContext;
use crate::host;
use crate::model::MetricLine;
use crate::qlog;
use crate::time::parse_iso8601;
use serde_json::Value;
use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

/// Floor between background launches while the user is actively working in Antigravity.
pub const MIN_ACTIVE_SECONDS: f64 = 300.0;
/// Floor between launches for a manual refresh.
pub const MIN_MANUAL_SECONDS: f64 = 60.0;
/// Ceiling for an idle Mac, so usage on another machine still shows up.
pub const MAX_IDLE_SECONDS: f64 = 1_800.0;
/// Ceiling for an extra account while nothing on this Mac used Antigravity since its reading.
pub const MAX_QUIET_SECONDS: f64 = 14_400.0;
/// Retry delay after a transient failure (timeout, crash, unreadable output).
pub const FAILURE_RETRY_SECONDS: f64 = 300.0;
const TIMEOUT: Duration = Duration::from_secs(30);
const MAX_STDOUT_BYTES: usize = 256 * 1024;
const MAX_STDERR_BYTES: usize = 16 * 1024;

pub const SIGN_IN_WARNING: &str = "Sign in to the Antigravity CLI (agy) to see limits.";
pub const UPDATE_WARNING: &str =
    "Update the Antigravity CLI (agy) to 1.5.22 or newer to see limits.";
pub const FAILED_WARNING: &str =
    "Antigravity limits could not be read. Last known values are shown.";
pub const ACCOUNT_SIGN_IN_WARNING: &str =
    "Sign in to agy in this account's folder, then refresh to see limits.";
pub const ACCOUNT_FOLDER_WARNING: &str =
    "This account's folder is missing. Restore it, or remove the account.";

const BUCKETS: [(&str, &str, i64); 4] = [
    ("gemini-5h", SESSION_LABEL, SESSION_MS),
    ("gemini-weekly", WEEKLY_LABEL, WEEK_MS),
    ("3p-5h", CLAUDE_LABEL, SESSION_MS),
    ("3p-weekly", CLAUDE_WEEKLY_LABEL, WEEK_MS),
];

#[derive(Clone, Debug, PartialEq)]
pub enum CliUsage {
    Limits(Vec<MetricLine>),
    /// A read that produced no meters. `keeps_prior` is true for transient failures so the store
    /// keeps the last good meters beside the warning.
    Unavailable {
        warning: &'static str,
        keeps_prior: bool,
    },
}

/// One account's latest reading.
#[derive(Clone, Debug, PartialEq)]
pub struct AccountReading {
    pub usage: CliUsage,
    /// The last meters this account reported, kept through transient failures only.
    pub last_meters: Option<Vec<MetricLine>>,
}

/// Cheap fingerprints of local history (`AntigravityScanner::activity_fingerprint`).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Activity {
    /// This account's own folder. `None` disables that trigger.
    pub own: Option<u64>,
    /// For an extra account, the user's normal home. Other clients there, such as T3 Code, may be
    /// signed in to any account, so their work keeps the shorter idle ceiling.
    pub elsewhere: Option<u64>,
}

struct CachedRead {
    read_at: f64,
    /// Local activity when the read ran.
    activity: Activity,
    usage: CliUsage,
    last_meters: Option<Vec<MetricLine>>,
}

impl CachedRead {
    /// The earliest future reset among the reading's windows, as of the read.
    fn next_reset(&self) -> Option<f64> {
        let CliUsage::Limits(lines) = &self.usage else {
            return None;
        };
        lines
            .iter()
            .filter_map(|line| match line {
                MetricLine::Progress { resets_at, .. } => *resets_at,
                _ => None,
            })
            .filter(|reset| *reset > self.read_at)
            .min_by(f64::total_cmp)
    }
}

/// Whether a cached reading still describes the account. Pure so the policy is testable.
fn is_current(cached: &CachedRead, now: f64, manual: bool, activity: Activity) -> bool {
    let age = now - cached.read_at;
    if !(0.0..).contains(&age) {
        return false;
    }
    if manual {
        return age < MIN_MANUAL_SECONDS;
    }
    if age < MIN_ACTIVE_SECONDS {
        return true;
    }
    let ceiling = match cached.usage {
        CliUsage::Unavailable {
            keeps_prior: true, ..
        } => FAILURE_RETRY_SECONDS,
        _ if activity.elsewhere.is_some() && activity.elsewhere == cached.activity.elsewhere => {
            MAX_QUIET_SECONDS
        }
        _ => MAX_IDLE_SECONDS,
    };
    if age >= ceiling {
        return false;
    }
    let used_antigravity = activity.own.is_some() && activity.own != cached.activity.own;
    let window_reset = cached.next_reset().is_some_and(|reset| now >= reset);
    !used_antigravity && !window_reset
}

/// The executable and, for an extra account, the folder it runs in.
type CacheKey = (PathBuf, Option<PathBuf>);

fn cache() -> &'static Mutex<HashMap<CacheKey, CachedRead>> {
    static CACHE: LazyLock<Mutex<HashMap<CacheKey, CachedRead>>> = LazyLock::new(Mutex::default);
    &CACHE
}

/// The `agy` executable on `PATH` or in a standard install location, if any. Metadata only.
pub fn locate() -> Option<PathBuf> {
    let home = host::env_var("HOME").map(PathBuf::from);
    let mut candidates: Vec<PathBuf> = host::env_var("PATH")
        .map(|path| {
            std::env::split_paths(&path)
                .map(|dir| dir.join("agy"))
                .collect()
        })
        .unwrap_or_default();
    if let Some(home) = &home {
        candidates.push(home.join(".local/bin/agy"));
        candidates.push(home.join(".antigravity/bin/agy"));
    }
    candidates.push(PathBuf::from("/opt/homebrew/bin/agy"));
    candidates.push(PathBuf::from("/usr/local/bin/agy"));
    candidates.into_iter().find(|path| is_executable(path))
}

fn is_executable(path: &Path) -> bool {
    let Ok(metadata) = std::fs::metadata(path) else {
        return false;
    };
    if !metadata.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// Reads one account's limits through `agy`, reusing the last reading while nothing could have moved
/// them. `home` is an extra account's folder; `None` is the user's normal sign-in. After
/// `launch_until` nothing new starts: the account keeps its last meters and the next pass reads it.
pub fn read(
    executable: &Path,
    home: Option<&Path>,
    ctx: &RefreshContext,
    activity: Activity,
    launch_until: Instant,
) -> AccountReading {
    let key = (executable.to_path_buf(), home.map(Path::to_path_buf));
    let mut previous_meters = None;
    if let Some(cached) = cache()
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .get(&key)
    {
        if is_current(cached, ctx.now, ctx.is_manual, activity) {
            return AccountReading {
                usage: cached.usage.clone(),
                last_meters: cached.last_meters.clone(),
            };
        }
        previous_meters = cached.last_meters.clone();
    }
    if ctx.is_cancelled() || Instant::now() >= launch_until {
        return AccountReading {
            usage: CliUsage::Unavailable {
                warning: FAILED_WARNING,
                keeps_prior: true,
            },
            last_meters: previous_meters,
        };
    }
    // `agy` creates its folders on launch, so a deleted account folder must not be launched into.
    let usage = if home.is_some_and(|home| !home.is_dir()) {
        CliUsage::Unavailable {
            warning: ACCOUNT_FOLDER_WARNING,
            keeps_prior: false,
        }
    } else {
        run(executable, home, ctx)
    };
    let last_meters = match &usage {
        CliUsage::Limits(lines) => Some(lines.clone()),
        CliUsage::Unavailable {
            keeps_prior: true, ..
        } => previous_meters,
        CliUsage::Unavailable { .. } => None,
    };
    if !ctx.is_cancelled() {
        cache()
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .insert(
                key,
                CachedRead {
                    read_at: ctx.now,
                    activity,
                    usage: usage.clone(),
                    last_meters: last_meters.clone(),
                },
            );
    }
    AccountReading { usage, last_meters }
}

fn run(executable: &Path, home: Option<&Path>, ctx: &RefreshContext) -> CliUsage {
    let mut command = Command::new(executable);
    if let Some(home) = home {
        command.env("HOME", home);
    }
    let spawned = command
        .args(["usage", "--json"])
        // A limits read must never self-update the user's CLI.
        .env("AGY_CLI_DISABLE_AUTO_UPDATE", "true")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(error) => {
            qlog!(
                Warn,
                host::plugin_tag(super::ID),
                "agy usage could not start: {error}"
            );
            return CliUsage::Unavailable {
                warning: FAILED_WARNING,
                keeps_prior: true,
            };
        }
    };
    let stdout = child
        .stdout
        .take()
        .map(|pipe| drain(pipe, MAX_STDOUT_BYTES));
    let stderr = child
        .stderr
        .take()
        .map(|pipe| drain(pipe, MAX_STDERR_BYTES));
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if ctx.is_cancelled() || started.elapsed() >= TIMEOUT => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(100)),
            Err(_) => break None,
        }
    };
    let stdout = stdout
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    let stderr = stderr
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    match status {
        Some(status) if status.success() => parse(&stdout),
        Some(status) => classify_failure(status.code(), &String::from_utf8_lossy(&stderr)),
        None => {
            if !ctx.is_cancelled() {
                qlog!(Warn, host::plugin_tag(super::ID), "agy usage timed out");
            }
            CliUsage::Unavailable {
                warning: FAILED_WARNING,
                keeps_prior: true,
            }
        }
    }
}

fn drain(mut pipe: impl Read + Send + 'static, cap: usize) -> std::thread::JoinHandle<Vec<u8>> {
    std::thread::spawn(move || {
        let mut kept = Vec::new();
        let mut buffer = [0u8; 8192];
        loop {
            match pipe.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(read) => {
                    let room = cap.saturating_sub(kept.len());
                    kept.extend_from_slice(&buffer[..read.min(room)]);
                }
            }
        }
        kept
    })
}

/// Maps a non-zero exit. Output is never logged: it can name the signed-in account.
pub fn classify_failure(code: Option<i32>, stderr: &str) -> CliUsage {
    let lowered = stderr.to_ascii_lowercase();
    if lowered.contains("please sign in") {
        return CliUsage::Unavailable {
            warning: SIGN_IN_WARNING,
            keeps_prior: false,
        };
    }
    if lowered.contains("unexpected argument \"usage\"") {
        return CliUsage::Unavailable {
            warning: UPDATE_WARNING,
            keeps_prior: false,
        };
    }
    qlog!(
        Warn,
        host::plugin_tag(super::ID),
        "agy usage failed with exit code {}",
        code.map_or_else(|| "none".to_string(), |code| code.to_string())
    );
    CliUsage::Unavailable {
        warning: FAILED_WARNING,
        keeps_prior: true,
    }
}

/// `agy usage --json` → the same Session / Weekly / Claude / Claude Weekly meters as the summary RPC.
pub fn parse(stdout: &[u8]) -> CliUsage {
    let failed = CliUsage::Unavailable {
        warning: FAILED_WARNING,
        keeps_prior: true,
    };
    let Ok(root) = serde_json::from_slice::<Value>(trim(stdout)) else {
        return failed;
    };
    if root.get("status").and_then(Value::as_str) != Some("SUCCESS") {
        return failed;
    }
    let Some(groups) = root
        .pointer("/command/data/groups")
        .and_then(Value::as_array)
    else {
        return failed;
    };
    let mut found: Vec<(&str, f64, Option<f64>)> = Vec::new();
    for bucket in groups
        .iter()
        .filter_map(|group| group.get("buckets").and_then(Value::as_array))
        .flatten()
    {
        let Some(id) = bucket.get("id").and_then(Value::as_str) else {
            continue;
        };
        let Some(fraction) = bucket
            .get("remaining_fraction")
            .and_then(Value::as_f64)
            .filter(|value| value.is_finite())
        else {
            continue;
        };
        // An untouched bucket reports the Unix epoch: its window has not started.
        let reset = bucket
            .get("reset_time")
            .and_then(Value::as_str)
            .and_then(parse_iso8601)
            .filter(|timestamp| *timestamp > 0.0);
        match found.iter_mut().find(|(known, _, _)| *known == id) {
            // Several groups can report one bucket; the most constrained reading is the truthful one.
            Some(existing) if fraction < existing.1 => *existing = (existing.0, fraction, reset),
            Some(_) => {}
            None => {
                if let Some((known, _, _)) = BUCKETS.iter().find(|(known, _, _)| *known == id) {
                    found.push((known, fraction, reset));
                }
            }
        }
    }
    let lines: Vec<MetricLine> = BUCKETS
        .iter()
        .filter_map(|(id, label, period)| {
            found
                .iter()
                .find(|(known, _, _)| known == id)
                .map(|(_, fraction, reset)| line(label, *fraction, *reset, *period))
        })
        .collect();
    if lines.is_empty() {
        failed
    } else {
        CliUsage::Limits(lines)
    }
}

fn trim(bytes: &[u8]) -> &[u8] {
    let start = bytes
        .iter()
        .position(|byte| !byte.is_ascii_whitespace())
        .unwrap_or(bytes.len());
    let end = bytes
        .iter()
        .rposition(|byte| !byte.is_ascii_whitespace())
        .map_or(start, |index| index + 1);
    &bytes[start..end]
}

#[cfg(test)]
#[path = "cli_usage_tests.rs"]
mod tests;

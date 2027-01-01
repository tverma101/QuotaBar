//! Antigravity limits through Google's official, read-only `agy usage --json` (Antigravity CLI
//! 1.5.22+), the same source T3 Code adopted after it stopped calling Google's internal quota APIs.
//!
//! QuotaBar runs the user's own installed `agy` with the user's normal environment. It never reads,
//! copies, or refreshes the CLI's sign-in: `agy` reads its own login and prints the quota buckets.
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
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Floor between background launches while the user is actively working in Antigravity.
pub const MIN_ACTIVE_SECONDS: f64 = 120.0;
/// Floor between launches for a manual refresh.
pub const MIN_MANUAL_SECONDS: f64 = 60.0;
/// Ceiling for an idle Mac, so usage on another machine still shows up.
pub const MAX_IDLE_SECONDS: f64 = 1_800.0;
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

const BUCKETS: [(&str, &str, i64); 4] = [
    ("gemini-5h", SESSION_LABEL, SESSION_MS),
    ("gemini-weekly", WEEKLY_LABEL, WEEK_MS),
    ("3p-5h", CLAUDE_LABEL, SESSION_MS),
    ("3p-weekly", CLAUDE_WEEKLY_LABEL, WEEK_MS),
];

#[derive(Clone, Debug, PartialEq)]
pub enum CliUsage {
    /// No `agy` executable was found; the card shows local history only.
    NotInstalled,
    Limits(Vec<MetricLine>),
    /// A read that produced no meters. `keeps_prior` is true for transient failures so the store
    /// keeps the last good meters beside the warning.
    Unavailable {
        warning: &'static str,
        keeps_prior: bool,
    },
}

struct CachedRead {
    executable: PathBuf,
    read_at: f64,
    /// Local conversation activity when the read ran (`AntigravityScanner::activity_fingerprint`).
    activity: Option<u64>,
    usage: CliUsage,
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
fn is_current(cached: &CachedRead, now: f64, manual: bool, activity: Option<u64>) -> bool {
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
        _ => MAX_IDLE_SECONDS,
    };
    if age >= ceiling {
        return false;
    }
    let used_antigravity = activity.is_some() && activity != cached.activity;
    let window_reset = cached.next_reset().is_some_and(|reset| now >= reset);
    !used_antigravity && !window_reset
}

fn cache() -> &'static Mutex<Option<CachedRead>> {
    static CACHE: Mutex<Option<CachedRead>> = Mutex::new(None);
    &CACHE
}

/// The `agy` executable on `PATH` or in a standard install location, if any. Metadata only.
/// Windows uses `%USERPROFILE%` and `%LOCALAPPDATA%` instead of the Unix `HOME` layout.
pub fn locate_for(
    platform: crate::paths::Platform,
    home: &Path,
    env: &dyn Fn(&str) -> Option<String>,
    known_local: Option<&Path>,
) -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = env("PATH")
        .map(|path| {
            std::env::split_paths(&path)
                .flat_map(|dir| {
                    if platform == crate::paths::Platform::Windows {
                        vec![dir.join("agy.exe"), dir.join("agy")]
                    } else {
                        vec![dir.join("agy")]
                    }
                })
                .collect()
        })
        .unwrap_or_default();
    if platform == crate::paths::Platform::Windows {
        candidates.push(home.join(".local/bin/agy.exe"));
        candidates.push(home.join(".antigravity/bin/agy.exe"));
        let local = crate::paths::local_app_data_for(platform, home, env, known_local);
        candidates.push(local.join("Programs/Antigravity/agy.exe"));
        candidates.push(local.join("Programs/antigravity/agy.exe"));
        candidates.push(local.join("Programs/Antigravity CLI/agy.exe"));
    } else {
        candidates.push(home.join(".local/bin/agy"));
        candidates.push(home.join(".antigravity/bin/agy"));
        candidates.push(PathBuf::from("/opt/homebrew/bin/agy"));
        candidates.push(PathBuf::from("/usr/local/bin/agy"));
    }
    candidates.into_iter().find(|path| is_executable(path))
}

pub fn locate() -> Option<PathBuf> {
    if !host::allow_external_commands() {
        return None;
    }
    locate_for(
        crate::paths::Platform::current(),
        &crate::paths::home(),
        &host::env_var,
        crate::paths::known_local_app_data().as_deref(),
    )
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

/// Reads limits through `agy`, reusing the last reading while nothing could have moved them.
/// `activity` is a cheap fingerprint of local Antigravity history; `None` disables that trigger.
pub fn read(ctx: &RefreshContext, activity: impl FnOnce() -> Option<u64>) -> CliUsage {
    let Some(executable) = locate() else {
        return CliUsage::NotInstalled;
    };
    let activity = activity();
    if let Ok(guard) = cache().lock() {
        if let Some(cached) = guard.as_ref() {
            if cached.executable == executable
                && is_current(cached, ctx.now, ctx.is_manual, activity)
            {
                return cached.usage.clone();
            }
        }
    }
    let usage = run(&executable, ctx);
    if ctx.is_cancelled() {
        return usage;
    }
    if let Ok(mut guard) = cache().lock() {
        *guard = Some(CachedRead {
            executable,
            read_at: ctx.now,
            activity,
            usage: usage.clone(),
        });
    }
    usage
}

#[cfg(test)]
pub fn clear_cache() {
    if let Ok(mut guard) = cache().lock() {
        *guard = None;
    }
}

fn run(executable: &Path, ctx: &RefreshContext) -> CliUsage {
    let spawned = Command::new(executable)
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
mod tests {
    use super::*;

    #[cfg(unix)]
    fn make_executable(path: &Path) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, b"#!/bin/sh\n").unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn windows_cli_lookup_uses_path_then_home_and_local_app_data() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("Users/dana");
        let local = temp.path().join("Local");
        let env = |name: &str| (name == "PATH").then(|| "/missing".to_string());
        let home_exe = home.join(".local/bin/agy.exe");
        make_executable(&home_exe);
        assert_eq!(
            locate_for(crate::paths::Platform::Windows, &home, &env, Some(&local)),
            Some(home_exe)
        );
        let local_exe = local.join("Programs/Antigravity/agy.exe");
        make_executable(&local_exe);
        let empty_home = temp.path().join("no-home");
        assert_eq!(
            locate_for(
                crate::paths::Platform::Windows,
                &empty_home,
                &env,
                Some(&local)
            ),
            Some(local_exe)
        );
    }

    #[cfg(unix)]
    #[test]
    fn windows_path_lookup_prefers_a_path_entry_before_home_and_local_app_data() {
        let temp = tempfile::tempdir().unwrap();
        let bin = temp.path().join("bin");
        let home = temp.path().join("Users/dana");
        let local = temp.path().join("Local");
        let path_exe = bin.join("agy.exe");
        let home_exe = home.join(".local/bin/agy.exe");
        let local_exe = local.join("Programs/Antigravity/agy.exe");
        make_executable(&path_exe);
        make_executable(&home_exe);
        make_executable(&local_exe);
        let path_value = bin.to_string_lossy().into_owned();
        let env = move |name: &str| (name == "PATH").then(|| path_value.clone());
        assert_eq!(
            locate_for(crate::paths::Platform::Windows, &home, &env, Some(&local)),
            Some(path_exe)
        );
    }

    const SAMPLE: &str = r#"{
      "status": "SUCCESS",
      "command": { "name": "usage", "data": { "groups": [
        { "name": "Gemini", "buckets": [
          { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "2026-12-05T20:00:00Z" },
          { "id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.4, "reset_time": "2026-12-09T00:00:00Z" }
        ]},
        { "name": "Claude & GPT", "buckets": [
          { "id": "3p-5h", "window": "5h", "remaining_fraction": 1.0, "reset_time": "1970-01-01T00:00:00Z" },
          { "id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.9 }
        ]}
      ]}}
    }"#;

    fn progress(line: &MetricLine) -> (String, f64, Option<f64>) {
        match line {
            MetricLine::Progress {
                label,
                used,
                resets_at,
                ..
            } => (label.clone(), *used, *resets_at),
            other => panic!("unexpected line {other:?}"),
        }
    }

    #[test]
    fn maps_every_bucket_to_the_existing_meters() {
        let CliUsage::Limits(lines) = parse(SAMPLE.as_bytes()) else {
            panic!("expected limits");
        };
        let mapped: Vec<_> = lines.iter().map(progress).collect();
        assert_eq!(mapped.len(), 4);
        assert_eq!(mapped[0].0, SESSION_LABEL);
        assert!((mapped[0].1 - 25.0).abs() < 1e-9);
        assert!(mapped[0].2.is_some());
        assert_eq!(mapped[1].0, WEEKLY_LABEL);
        assert!((mapped[1].1 - 60.0).abs() < 1e-9);
        assert_eq!(mapped[2].0, CLAUDE_LABEL);
        assert_eq!(
            mapped[2].2, None,
            "an epoch reset means the window has not started"
        );
        assert_eq!(mapped[3].0, CLAUDE_WEEKLY_LABEL);
    }

    #[test]
    fn rejects_unsuccessful_or_empty_output() {
        assert!(matches!(
            parse(br#"{"status":"ERROR"}"#),
            CliUsage::Unavailable {
                keeps_prior: true,
                ..
            }
        ));
        assert!(matches!(
            parse(br#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#),
            CliUsage::Unavailable {
                keeps_prior: true,
                ..
            }
        ));
        assert!(matches!(parse(b"not json"), CliUsage::Unavailable { .. }));
    }

    #[test]
    fn classifies_sign_in_and_old_cli_failures() {
        assert_eq!(
            classify_failure(Some(1), "Error: Please sign in to view account usage."),
            CliUsage::Unavailable {
                warning: SIGN_IN_WARNING,
                keeps_prior: false
            }
        );
        assert_eq!(
            classify_failure(Some(2), "Error: unexpected argument \"usage\"."),
            CliUsage::Unavailable {
                warning: UPDATE_WARNING,
                keeps_prior: false
            }
        );
        assert!(matches!(
            classify_failure(Some(3), "boom"),
            CliUsage::Unavailable {
                keeps_prior: true,
                ..
            }
        ));
    }

    #[cfg(unix)]
    fn cached(usage: CliUsage, activity: Option<u64>) -> CachedRead {
        CachedRead {
            executable: PathBuf::from("/usr/local/bin/agy"),
            read_at: 1_000.0,
            activity,
            usage,
        }
    }

    fn limits(reset: Option<f64>) -> CliUsage {
        CliUsage::Limits(vec![line(SESSION_LABEL, 0.5, reset, SESSION_MS)])
    }

    #[test]
    fn idle_reading_is_reused_until_the_ceiling() {
        let read = cached(limits(None), Some(7));
        assert!(is_current(&read, 1_000.0 + 600.0, false, Some(7)));
        assert!(is_current(
            &read,
            1_000.0 + MAX_IDLE_SECONDS - 1.0,
            false,
            Some(7)
        ));
        assert!(!is_current(
            &read,
            1_000.0 + MAX_IDLE_SECONDS,
            false,
            Some(7)
        ));
    }

    #[test]
    fn local_activity_rereads_after_the_active_floor() {
        let read = cached(limits(None), Some(7));
        assert!(is_current(
            &read,
            1_000.0 + MIN_ACTIVE_SECONDS - 1.0,
            false,
            Some(8)
        ));
        assert!(!is_current(
            &read,
            1_000.0 + MIN_ACTIVE_SECONDS,
            false,
            Some(8)
        ));
    }

    #[test]
    fn a_passed_reset_rereads() {
        let read = cached(limits(Some(1_500.0)), Some(7));
        assert!(is_current(&read, 1_400.0, false, Some(7)));
        assert!(!is_current(&read, 1_500.0, false, Some(7)));
    }

    #[test]
    fn manual_refresh_and_transient_failures_use_their_own_windows() {
        let read = cached(limits(None), Some(7));
        assert!(is_current(
            &read,
            1_000.0 + MIN_MANUAL_SECONDS - 1.0,
            true,
            Some(7)
        ));
        assert!(!is_current(
            &read,
            1_000.0 + MIN_MANUAL_SECONDS,
            true,
            Some(7)
        ));
        let failed = cached(
            CliUsage::Unavailable {
                warning: FAILED_WARNING,
                keeps_prior: true,
            },
            Some(7),
        );
        assert!(is_current(
            &failed,
            1_000.0 + FAILURE_RETRY_SECONDS - 1.0,
            false,
            Some(7)
        ));
        assert!(!is_current(
            &failed,
            1_000.0 + FAILURE_RETRY_SECONDS,
            false,
            Some(7)
        ));
        assert!(
            !is_current(&read, 900.0, false, Some(7)),
            "a clock step back rereads"
        );
    }

    #[test]
    fn runs_the_cli_once_per_interval() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::TempDir::new().unwrap();
        let counter = dir.path().join("count");
        let script = dir.path().join("agy");
        std::fs::write(
            &script,
            format!(
                "#!/bin/sh\n[ \"$1 $2\" = \"usage --json\" ] || exit 9\n[ \"$AGY_CLI_DISABLE_AUTO_UPDATE\" = true ] || exit 8\necho x >> '{}'\ncat <<'EOF'\n{}\nEOF\n",
                counter.display(),
                SAMPLE
            ),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
        clear_cache();
        let first = RefreshContext::new(crate::context::Scope::MenuBar);
        assert!(matches!(run(&script, &first), CliUsage::Limits(_)));
        let reads = std::fs::read_to_string(&counter).unwrap();
        assert_eq!(reads.lines().count(), 1);
    }
}

//! Background polling + desktop notifications when usage crosses a threshold.
//! No tray icon — terminal-focused binary only.

use anyhow::{Context, Result};
use quotabar_core::limits_export::probe_error_message;
use quotabar_core::plugin_engine::manifest::LoadedPlugin;
use quotabar_core::usage_snapshot::PluginSelection;
use notify_rust::Notification;
use std::collections::HashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::tui::view_model::NormalizedMetricsMapper;

fn daemon_lock_path(app_data: &Path) -> PathBuf {
    app_data.join("quotabar-cli-daemon.lock")
}

/// Take the daemon's single-instance lock. The returned `File` must be
/// held for the daemon's lifetime; the OS releases it when the handle
/// closes (process exit included), so no stale pidfile can wedge it.
fn acquire_daemon_lock(path: &Path) -> Result<std::fs::File> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("create_dir_all {:?}", parent))?;
    }
    let file = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .open(path)
        .with_context(|| format!("open daemon lock {:?}", path))?;
    match file.try_lock() {
        Ok(()) => Ok(file),
        Err(std::fs::TryLockError::WouldBlock) => {
            anyhow::bail!(
                "quotabar-cli daemon is already running (lock: {}). Stop the existing daemon first.",
                path.display()
            )
        }
        Err(std::fs::TryLockError::Error(e)) => {
            Err(e).with_context(|| format!("lock daemon lock {:?}", path))
        }
    }
}

/// Forwarded to the detached child process.
pub struct SpawnArgs {
    pub app_data: PathBuf,
    pub interval_sec: u64,
    pub threshold_percent: f64,
    pub cooldown_sec: u64,
    pub log_file: Option<PathBuf>,
    pub plugin_ids: Vec<String>,
}

pub struct RunArgs {
    pub app_data: PathBuf,
    pub version: String,
    pub plugins: Arc<Vec<LoadedPlugin>>,
    pub interval_sec: u64,
    pub threshold_percent: f64,
    pub cooldown_sec: u64,
    pub log_file: Option<PathBuf>,
    pub plugin_ids: Vec<String>,
    /// If true, stdout is the terminal (user ran `daemon` without `--detach`).
    pub foreground: bool,
}

pub fn spawn_detached(args: SpawnArgs) -> Result<()> {
    // Refuse up front when a daemon already holds the lock, instead of
    // spawning a second child that exits silently with output discarded.
    // The child re-acquires the lock in `run` for its actual lifetime;
    // this probe only closes the common double-invocation case.
    drop(acquire_daemon_lock(&daemon_lock_path(&args.app_data))?);
    // Fail before spawning if the log cannot be opened; the detached child
    // discards stderr, so an error there would be invisible to the user.
    append_log(args.log_file.as_deref(), "")?;
    let exe = std::env::current_exe().context("resolve current executable")?;
    let mut cmd = Command::new(exe);
    cmd.arg("daemon").arg("--child");
    cmd.arg("--interval-sec").arg(args.interval_sec.to_string());
    cmd.arg("--threshold-percent")
        .arg(format!("{}", args.threshold_percent));
    cmd.arg("--cooldown-sec").arg(args.cooldown_sec.to_string());
    if let Some(ref p) = args.log_file {
        cmd.arg("--log-file").arg(p);
    }
    for id in &args.plugin_ids {
        cmd.arg(id);
    }

    cmd.stdin(Stdio::null());
    #[cfg(unix)]
    {
        cmd.stdout(Stdio::null());
        cmd.stderr(Stdio::null());
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x08000000;
        cmd.creation_flags(CREATE_NO_WINDOW);
        cmd.stdout(Stdio::null());
        cmd.stderr(Stdio::null());
    }

    let child = cmd.spawn().context("spawn daemon child")?;
    eprintln!(
        "quotabar-cli: background daemon started (pid {}). Log: {}",
        child.id(),
        args.log_file
            .as_ref()
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| "(none; use --log-file with --detach)".into())
    );
    Ok(())
}

pub fn run(args: RunArgs) -> Result<()> {
    let selected: Vec<&LoadedPlugin> = if args.plugin_ids.is_empty() {
        // Watch what the app shows. A provider turned off there must not alert here.
        let selection = PluginSelection::read(&args.app_data).context("Could not read app settings")?;
        let known: Vec<String> = args.plugins.iter().map(|p| p.manifest.id.clone()).collect();
        let enabled = selection.matching_ids(&known, None);
        args.plugins.iter().filter(|p| enabled.contains(&p.manifest.id)).collect()
    } else {
        match crate::select_plugins(args.plugins.as_slice(), &args.plugin_ids) {
            Ok(selected) => selected,
            Err(id) => crate::exit_unknown_plugin(&id),
        }
    };

    if selected.is_empty() {
        anyhow::bail!("No enabled providers to watch. Turn one on in the app or name it on the command line.");
    }

    let _daemon_lock = acquire_daemon_lock(&daemon_lock_path(&args.app_data))?;

    if args.foreground {
        eprintln!(
            "quotabar-cli daemon: watching {} provider(s), every {}s (threshold {:.0}%, cooldown {}s). Ctrl+C to stop.",
            selected.len(),
            args.interval_sec,
            args.threshold_percent,
            args.cooldown_sec
        );
    }

    let mut last_notify: HashMap<String, Instant> = HashMap::new();
    let sleep = Duration::from_secs(args.interval_sec.max(5));

    loop {
        // Settings can turn combined Antigravity history off while the daemon runs.
        let watched: Vec<&LoadedPlugin> = selected
            .iter()
            .copied()
            .filter(|plugin| {
                quotabar_core::usage_snapshot::combined_antigravity_scan_allowed(
                    &args.app_data,
                    &plugin.manifest.id,
                    !args.plugin_ids.is_empty(),
                )
            })
            .collect();
        let outputs = crate::batch_probe::run_probes_parallel(
            &watched,
            &args.app_data,
            &args.version,
            None,
            |_, _, _, _| {},
        );
        let mut failed = 0usize;
        for out in &outputs {
            if let Some(message) = probe_error_message(out) {
                failed += 1;
                log::warn!("probe failed for {}: {message}", out.provider_id);
                append_log(
                    args.log_file.as_deref(),
                    &format!("[WARN] probe failed for {}: {message}\n", out.provider_id),
                )?;
                continue;
            }
            let m = NormalizedMetricsMapper::from_output(out);

            if m.primary_percent + f64::EPSILON < args.threshold_percent {
                continue;
            }

            let cooldown = Duration::from_secs(args.cooldown_sec.max(60));
            let now = Instant::now();
            let allow = last_notify
                .get(&out.provider_id)
                .map(|t| now.duration_since(*t) >= cooldown)
                .unwrap_or(true);

            if !allow {
                continue;
            }

            let title = format!("{} — high usage", out.display_name);
            let body = format!(
                "Primary usage ~ {:.0}% (threshold {:.0}%).",
                m.primary_percent, args.threshold_percent
            );

            match Notification::new()
                .summary(&title)
                .body(&body)
                .appname("quotabar-cli")
                .show()
            {
                Ok(handle) => {
                    log::info!("notification id {:?}", handle);
                    last_notify.insert(out.provider_id.clone(), now);
                }
                Err(e) => {
                    log::warn!("desktop notification failed (headless session?): {e}");
                    append_log(
                        args.log_file.as_deref(),
                        &format!("[WARN] notify failed for {}: {e}\n", out.provider_id),
                    )?;
                }
            }

            if args.foreground {
                eprintln!(
                    "[daemon] alert: {} ~ {:.0}%",
                    out.display_name, m.primary_percent
                );
            }
        }

        let summary = if failed == 0 {
            "OK".to_string()
        } else {
            format!("with {failed} error(s)")
        };
        append_log(
            args.log_file.as_deref(),
            &format!(
                "[{}] polled {} plugins {}\n",
                chrono::Utc::now().format("%Y-%m-%d %H:%M:%S UTC"),
                watched.len(),
                summary
            ),
        )?;

        std::thread::sleep(sleep);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn append_log_creates_parent_dirs_and_rejects_directory_paths() {
        let dir = std::env::temp_dir().join(format!(
            "quotabar-daemon-log-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::SystemTime::UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        let log = dir.join("nested").join("daemon.log");
        append_log(Some(&log), "line\n").expect("write log");
        assert_eq!(std::fs::read_to_string(&log).expect("read log"), "line\n");
        assert!(append_log(Some(&dir), "").is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn daemon_lock_excludes_second_holder_and_releases_on_drop() {
        let dir = std::env::temp_dir().join(format!(
            "quotabar-daemon-lock-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let path = dir.join("daemon.lock");
        let first = acquire_daemon_lock(&path).expect("first holder acquires");
        let second = acquire_daemon_lock(&path);
        assert!(second.is_err(), "second holder must be refused while the lock is held");
        drop(first);
        let third = acquire_daemon_lock(&path).expect("lock releases on drop");
        drop(third);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

fn append_log(path: Option<&Path>, line: &str) -> Result<()> {
    let Some(path) = path else {
        return Ok(());
    };
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).with_context(|| format!("create_dir_all {:?}", parent))?;
    }
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .with_context(|| format!("open log {:?}", path))?;
    f.write_all(line.as_bytes())
        .with_context(|| format!("write log {:?}", path))?;
    Ok(())
}

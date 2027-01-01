//! `agy usage --json` parsing, reuse policy, and per-account launches against a stand-in `agy`.

use super::*;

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

fn own(activity: u64) -> Activity {
    Activity {
        own: Some(activity),
        elsewhere: None,
    }
}

fn soon() -> Instant {
    Instant::now() + TIMEOUT
}

fn cached(usage: CliUsage, activity: Activity) -> CachedRead {
    CachedRead {
        read_at: 1_000.0,
        activity,
        usage,
        last_meters: None,
    }
}

fn limits(reset: Option<f64>) -> CliUsage {
    CliUsage::Limits(vec![line(SESSION_LABEL, 0.5, reset, SESSION_MS)])
}

#[test]
fn idle_reading_is_reused_until_the_ceiling() {
    let read = cached(limits(None), own(7));
    assert!(is_current(&read, 1_000.0 + 600.0, false, own(7)));
    assert!(is_current(
        &read,
        1_000.0 + MAX_IDLE_SECONDS - 1.0,
        false,
        own(7)
    ));
    assert!(!is_current(
        &read,
        1_000.0 + MAX_IDLE_SECONDS,
        false,
        own(7)
    ));
}

#[test]
fn a_quiet_mac_rereads_extra_accounts_rarely() {
    let seen = |elsewhere| Activity {
        own: Some(7),
        elsewhere: Some(elsewhere),
    };
    let read = cached(limits(None), seen(1));
    let after = |seconds: f64| 1_000.0 + seconds;
    assert!(is_current(
        &read,
        after(MAX_QUIET_SECONDS - 1.0),
        false,
        seen(1)
    ));
    assert!(!is_current(&read, after(MAX_QUIET_SECONDS), false, seen(1)));
    // Antigravity was used somewhere else on this Mac, perhaps with this account.
    assert!(!is_current(&read, after(MAX_IDLE_SECONDS), false, seen(2)));
}

#[test]
fn local_activity_rereads_after_the_active_floor() {
    let read = cached(limits(None), own(7));
    assert!(is_current(
        &read,
        1_000.0 + MIN_ACTIVE_SECONDS - 1.0,
        false,
        own(8)
    ));
    assert!(!is_current(
        &read,
        1_000.0 + MIN_ACTIVE_SECONDS,
        false,
        own(8)
    ));
}

#[test]
fn a_passed_reset_rereads() {
    let read = cached(limits(Some(1_500.0)), own(7));
    assert!(is_current(&read, 1_400.0, false, own(7)));
    assert!(!is_current(&read, 1_500.0, false, own(7)));
}

#[test]
fn manual_refresh_and_transient_failures_use_their_own_windows() {
    let read = cached(limits(None), own(7));
    assert!(is_current(
        &read,
        1_000.0 + MIN_MANUAL_SECONDS - 1.0,
        true,
        own(7)
    ));
    assert!(!is_current(
        &read,
        1_000.0 + MIN_MANUAL_SECONDS,
        true,
        own(7)
    ));
    let failed = cached(
        CliUsage::Unavailable {
            warning: FAILED_WARNING,
            keeps_prior: true,
        },
        own(7),
    );
    assert!(is_current(
        &failed,
        1_000.0 + FAILURE_RETRY_SECONDS - 1.0,
        false,
        own(7)
    ));
    assert!(!is_current(
        &failed,
        1_000.0 + FAILURE_RETRY_SECONDS,
        false,
        own(7)
    ));
    assert!(
        !is_current(&read, 900.0, false, own(7)),
        "a clock step back rereads"
    );
}

/// A stand-in `agy` that reports limits only in a home holding a `signed-in` marker, fails while
/// `broken` exists, and counts its launches per home.
#[cfg(unix)]
fn stub_agy(dir: &Path) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let script = dir.join("agy");
    std::fs::write(
        &script,
        format!(
            r#"#!/bin/sh
[ "$*" = "usage --json" ] || exit 9
[ "$AGY_CLI_DISABLE_AUTO_UPDATE" = true ] || exit 8
echo x >> "$HOME/launches"
[ -e "$HOME/broken" ] && exit 3
[ -e "$HOME/signed-in" ] || {{ echo "Error: Please sign in to view account usage." >&2; exit 1; }}
cat <<'EOF'
{SAMPLE}
EOF
"#
        ),
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    script
}

#[cfg(unix)]
#[test]
fn each_account_runs_in_its_own_home_and_keeps_its_own_reading() {
    let dir = tempfile::TempDir::new().unwrap();
    let script = stub_agy(dir.path());
    let (work, lab) = (dir.path().join("work"), dir.path().join("lab"));
    std::fs::create_dir(&work).unwrap();
    std::fs::create_dir(&lab).unwrap();
    std::fs::write(work.join("signed-in"), "").unwrap();
    let launches = |home: &Path| {
        std::fs::read_to_string(home.join("launches"))
            .map_or(0, |launches| launches.lines().count())
    };

    let mut ctx = RefreshContext::new(crate::context::Scope::MenuBar);
    let first = read(&script, Some(&work), &ctx, Activity::default(), soon());
    assert!(matches!(first.usage, CliUsage::Limits(_)));
    assert_eq!(
        read(&script, Some(&lab), &ctx, Activity::default(), soon()).usage,
        CliUsage::Unavailable {
            warning: SIGN_IN_WARNING,
            keeps_prior: false
        },
        "one account's sign-in must not answer for another"
    );
    read(&script, Some(&work), &ctx, Activity::default(), soon());
    assert_eq!((launches(&work), launches(&lab)), (1, 1));

    // A transient failure keeps the meters; signing out drops them.
    std::fs::write(work.join("broken"), "").unwrap();
    ctx.now += MAX_IDLE_SECONDS;
    let failed = read(&script, Some(&work), &ctx, Activity::default(), soon());
    assert!(matches!(
        failed.usage,
        CliUsage::Unavailable {
            keeps_prior: true,
            ..
        }
    ));
    assert_eq!(failed.last_meters, first.last_meters);
    std::fs::remove_file(work.join("broken")).unwrap();
    std::fs::remove_file(work.join("signed-in")).unwrap();
    ctx.now += MAX_IDLE_SECONDS;
    assert_eq!(
        read(&script, Some(&work), &ctx, Activity::default(), soon()).last_meters,
        None
    );
}

#[cfg(unix)]
#[test]
fn nothing_launches_after_the_pass_runs_out_of_time() {
    let dir = tempfile::TempDir::new().unwrap();
    let script = stub_agy(dir.path());
    let home = dir.path().join("home");
    std::fs::create_dir(&home).unwrap();
    std::fs::write(home.join("signed-in"), "").unwrap();
    let ctx = RefreshContext::new(crate::context::Scope::MenuBar);
    let skipped = read(
        &script,
        Some(&home),
        &ctx,
        Activity::default(),
        Instant::now(),
    );
    assert!(matches!(
        skipped.usage,
        CliUsage::Unavailable {
            keeps_prior: true,
            ..
        }
    ));
    assert!(!home.join("launches").exists());
    // The skip is not remembered, so the next pass reads the account right away.
    let next = read(&script, Some(&home), &ctx, Activity::default(), soon());
    assert!(matches!(next.usage, CliUsage::Limits(_)));
}

#[cfg(unix)]
#[test]
fn a_missing_account_folder_is_reported_without_launching() {
    let dir = tempfile::TempDir::new().unwrap();
    let script = stub_agy(dir.path());
    let gone = dir.path().join("gone");
    let ctx = RefreshContext::new(crate::context::Scope::MenuBar);
    assert_eq!(
        read(&script, Some(&gone), &ctx, Activity::default(), soon()).usage,
        CliUsage::Unavailable {
            warning: ACCOUNT_FOLDER_WARNING,
            keeps_prior: false
        }
    );
    assert!(!gone.exists());
}

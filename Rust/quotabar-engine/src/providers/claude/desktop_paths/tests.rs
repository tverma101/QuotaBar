use super::*;
use crate::context::CancelToken;
use crate::pricing::ModelPricing;
use crate::providers::claude::{
    ClaudeIncrementalScanner, ClaudeLineParser, ClaudeLogConfig, ClaudeLogScanner, ClaudeScanResult,
};
use std::sync::Arc;

const NOW: f64 = 1_796_854_800.0;
const ACCOUNT: &str = "11111111-1111-4111-8111-111111111111";
const ORG: &str = "22222222-2222-4222-8222-222222222222";

struct DesktopHost {
    roaming: PathBuf,
    local: Option<PathBuf>,
    environment_local: PathBuf,
}

impl crate::host::Host for DesktopHost {
    fn log(&self, _: crate::host::LogLevel, _: &str, _: &str) {}
    fn log_level(&self) -> crate::host::LogLevel {
        crate::host::LogLevel::Error
    }
    fn secure_read(&self, _: &crate::host::SecureReadRequest) -> crate::host::SecureReadOutcome {
        crate::host::SecureReadOutcome::NotFound
    }
    fn env_var(&self, name: &str) -> Option<String> {
        (name == "LOCALAPPDATA").then(|| self.environment_local.to_string_lossy().into_owned())
    }
    fn roaming_app_data(&self) -> Option<PathBuf> {
        Some(self.roaming.clone())
    }
    fn local_app_data(&self) -> Option<PathBuf> {
        self.local.clone()
    }
}

#[test]
fn live_windows_roots_prefer_known_local_folder_with_environment_fallback() {
    let temp = tempfile::tempdir().unwrap();
    let roaming = temp.path().join("known roaming");
    let local = temp.path().join("known local");
    let environment_local = temp.path().join("environment local");
    for known in [Some(local.clone()), None] {
        let expected_local = known.as_ref().unwrap_or(&environment_local);
        let expected = windows_desktop_roots(Some(&roaming), Some(expected_local));
        let host = DesktopHost {
            roaming: roaming.clone(),
            local: known,
            environment_local: environment_local.clone(),
        };
        crate::host::with_test_host(Arc::new(host), || {
            assert_eq!(windows_live_roots(), expected);
        });
    }
}

fn log(root: &Path, filename: &str, message: &str, input: i64) {
    let projects = root.join("projects/test");
    std::fs::create_dir_all(&projects).unwrap();
    let row = serde_json::json!({
        "type": "assistant", "timestamp": "2026-12-09T21:00:00Z",
        "requestId": message, "costUSD": 0.0,
        "message": { "id": message, "model": "claude-sonnet-4",
            "usage": { "input_tokens": input, "output_tokens": 1 } }
    });
    std::fs::write(
        projects.join(format!("{filename}.jsonl")),
        format!("{row}\n"),
    )
    .unwrap();
}

fn scanner(mut config: ClaudeLogConfig) -> ClaudeLogScanner {
    config.incremental = Some(Arc::new(ClaudeIncrementalScanner::new(
        ClaudeLineParser::default(),
        "desktop-paths",
        None,
    )));
    ClaudeLogScanner::new(config)
}

fn total(scanner: &ClaudeLogScanner) -> i64 {
    match scanner.scan_result(2, NOW, &ModelPricing::default(), &CancelToken::new()) {
        ClaudeScanResult::Complete(Some(scan)) => {
            scan.series.daily.iter().map(|day| day.total_tokens).sum()
        }
        value => panic!("expected complete history: {value:?}"),
    }
}

#[test]
fn windows_roots_include_both_packaged_layouts_and_roaming_in_native_order() {
    let temp = tempfile::tempdir().unwrap();
    let roaming = temp.path().join("Redirected Roaming");
    let local = temp.path().join("Redirected Local");
    assert_eq!(
        windows_desktop_roots(Some(&roaming), Some(&local)),
        vec![
            local.join("Claude-Data/claude_pzs8sxrjxfjjc"),
            local.join("Packages/Claude_pzs8sxrjxfjjc/LocalCache/Roaming/Claude"),
            roaming.join("Claude"),
        ]
    );
    assert!(windows_desktop_roots(None, None).is_empty());
    let home = temp.path().join("home");
    let config = ClaudeLogConfig::new(home.clone());
    let expected = if cfg!(windows) {
        windows_desktop_roots(
            Some(&home.join("AppData/Roaming")),
            Some(&home.join("AppData/Local")),
        )
    } else {
        vec![home.join("Library/Application Support/Claude")]
    };
    assert_eq!(config.desktop_data_directories, expected);
}

#[test]
fn packaged_cowork_and_explicit_cli_roots_match_the_native_deduplicated_totals() {
    let temp = tempfile::tempdir().unwrap();
    let desktop = windows_desktop_roots(
        Some(&temp.path().join("roaming")),
        Some(&temp.path().join("local")),
    );
    let cli = [temp.path().join("cli-one"), temp.path().join("cli-two")];
    log(&cli[0], "first", "first", 10);
    log(&cli[1], "shared", "shared", 20);
    log(&temp.path().join(".claude"), "default", "default", 1000);
    for (index, root) in desktop.iter().enumerate() {
        let group = root.join("local-agent-mode-sessions/account/org");
        log(&group.join("local_session/.claude"), "shared", "shared", 20);
        log(
            &group.join("agent/local_session/.claude"),
            "unique",
            &format!("desktop-{index}"),
            5,
        );
    }
    let mut config = ClaudeLogConfig::new(temp.path().into());
    config.desktop_data_directories = desktop;
    let configured = format!("{},{}", cli[0].display(), cli[1].join("projects").display());
    config.env = Arc::new(move |key| (key == "CLAUDE_CONFIG_DIR").then(|| configured.clone()));
    assert_eq!(total(&scanner(config)), 50);
}

#[test]
fn cowork_scoping_excludes_other_accounts_and_organizations_in_every_layout() {
    let temp = tempfile::tempdir().unwrap();
    let desktop = windows_desktop_roots(
        Some(&temp.path().join("roaming")),
        Some(&temp.path().join("local")),
    );
    for (index, root) in desktop.iter().enumerate() {
        for (account, org, input) in [
            (ACCOUNT, ORG, 10),
            ("other-account", ORG, 1000),
            (ACCOUNT, "other-org", 1000),
        ] {
            let sandbox = root
                .join("local-agent-mode-sessions")
                .join(account)
                .join(org)
                .join("agent/local_session/.claude");
            log(
                &sandbox,
                "session",
                &format!("{index}-{account}-{org}"),
                input,
            );
        }
    }
    let mut config = ClaudeLogConfig::new(temp.path().into());
    config.desktop_data_directories = desktop;
    config.account_uuid = Some(ACCOUNT.into());
    config.organization_uuid = Some(ORG.into());
    // A CLI override never suppresses the desktop app's independent sandboxes.
    let missing = temp
        .path()
        .join("missing-cli")
        .to_string_lossy()
        .into_owned();
    config.env = Arc::new(move |key| (key == "CLAUDE_CONFIG_DIR").then(|| missing.clone()));
    assert_eq!(total(&scanner(config)), 33);
}

#[test]
fn scoped_session_indexes_union_layouts_and_an_unreadable_index_preserves_history() {
    let temp = tempfile::tempdir().unwrap();
    let desktop = windows_desktop_roots(
        Some(&temp.path().join("roaming")),
        Some(&temp.path().join("local")),
    );
    let sessions = [
        "33333333-3333-4333-8333-333333333333",
        "44444444-4444-4444-8444-444444444444",
    ];
    for (index, session) in sessions.iter().enumerate() {
        log(&temp.path().join(".claude"), session, session, 10);
        let dir = desktop[index]
            .join("claude-code-sessions")
            .join(ACCOUNT)
            .join(ORG);
        std::fs::create_dir_all(&dir).unwrap();
        let entry = serde_json::json!({"cliSessionId": session});
        std::fs::write(dir.join("local_session.json"), entry.to_string()).unwrap();
    }
    // Well-formed logs absent from these account's indexes must stay excluded.
    log(
        &temp.path().join(".claude"),
        "55555555-5555-4555-8555-555555555555",
        "other",
        1000,
    );
    let mut config = ClaudeLogConfig::new(temp.path().into());
    config.desktop_data_directories = desktop.clone();
    config.account_uuid = Some(ACCOUNT.into());
    config.organization_uuid = Some(ORG.into());
    config.env = Arc::new(|_| None);
    let scanner = scanner(config);
    assert_eq!(total(&scanner), 22);
    let bad = desktop[2]
        .join("claude-code-sessions")
        .join(ACCOUNT)
        .join(ORG);
    std::fs::create_dir_all(&bad).unwrap();
    std::fs::write(bad.join("local_broken.json"), "{").unwrap();
    assert_eq!(
        scanner.scan_result(2, NOW, &ModelPricing::default(), &CancelToken::new()),
        ClaudeScanResult::Incomplete
    );
}

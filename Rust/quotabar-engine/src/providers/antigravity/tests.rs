//! Public provider regressions: local accounting and silent setup, without any live CLI execution.

use super::*;
use crate::host::{Host, LogLevel, SecureReadOutcome, SecureReadRequest};
use crate::pricing::{ModelPricing, ModelRates, PricingCatalog, PricingSupplement};
use rusqlite::{params, Connection};
use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::Mutex;

/// A host that records every log line and Keychain read so the public build's local-only path can
/// be proven: no credential access and exactly one policy line no matter how many refreshes run.
struct PolicyHost {
    logs: Arc<Mutex<Vec<String>>>,
    secure_reads: Arc<Mutex<usize>>,
}

impl Host for PolicyHost {
    fn log(&self, level: LogLevel, tag: &str, message: &str) {
        let _ = level;
        self.logs.lock().unwrap().push(format!("[{tag}] {message}"));
    }
    fn log_level(&self) -> LogLevel {
        LogLevel::Info
    }
    fn secure_read(&self, _request: &SecureReadRequest) -> SecureReadOutcome {
        *self.secure_reads.lock().unwrap() += 1;
        SecureReadOutcome::Found {
            value: "synthetic-unused-login".into(),
        }
    }
}

fn test_pricing() -> Arc<ModelPricing> {
    let mut entries = HashMap::new();
    entries.insert(
        "gemini-2.5-flash".to_string(),
        ModelRates::new(1.0, 2.0, 1.0, 0.1),
    );
    Arc::new(ModelPricing::new(
        PricingSupplement::default(),
        PricingCatalog::from_entries(entries),
        PricingCatalog::default(),
        PricingCatalog::default(),
        None,
    ))
}

/// Seed one local conversation database. No credentials or network are involved.
fn seed_local_history(home: &Path) -> f64 {
    let conversations = home.join(".gemini/antigravity/conversations");
    fs::create_dir_all(&conversations).unwrap();
    let timestamp = 1_800_000_000u64;
    let connection = Connection::open(conversations.join("session.db")).unwrap();
    connection
        .execute(
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)",
            [],
        )
        .unwrap();
    connection
        .execute(
            "INSERT INTO gen_metadata (idx, data) VALUES (1, ?1)",
            params![proto::encode_generation_blob(
                "gemini-2.5-flash",
                12,
                3,
                4,
                0,
                timestamp,
            )],
        )
        .unwrap();
    drop(connection);
    timestamp as f64 + 60.0
}

#[test]
fn fold_only_scope_skips_network_and_keeps_history() {
    let dir = tempfile::tempdir().unwrap();

    let now = seed_local_history(dir.path());
    let provider =
        AntigravityProvider::with_scanner(AntigravityScanner::with_home(dir.path().to_path_buf()))
            .with_pricing_override(test_pricing());
    let mut ctx = RefreshContext::new(crate::context::Scope::PanelAccounting);
    ctx.now = now;
    let snapshot = provider.refresh(&ctx);
    assert!(snapshot.usage_history.is_some());
    assert!(snapshot.lines.iter().any(|line| line.label() == "Today"));
    assert!(snapshot
        .lines
        .iter()
        .all(|line| !matches!(line, MetricLine::Progress { .. })));
}

// Public Antigravity accounting must not consult the Keychain.

#[test]
fn public_build_reads_only_local_history_and_logs_policy_once() {
    host::diagnostic_gate::clear(POLICY_DISABLED_LOG_GATE);
    AntigravityScanner::unload_caches();
    let dir = tempfile::tempdir().unwrap();
    let now = seed_local_history(dir.path());
    let logs = Arc::new(Mutex::new(Vec::new()));
    let secure_reads = Arc::new(Mutex::new(0));

    let host = Arc::new(PolicyHost {
        logs: Arc::clone(&logs),
        secure_reads: Arc::clone(&secure_reads),
    });
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_scanner(AntigravityScanner::with_home(
            dir.path().to_path_buf(),
        ))
        .with_pricing_override(test_pricing());
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = now;
        let first = provider.refresh(&ctx);
        let second = provider.refresh(&ctx);

        // Local history still folds: Today is derived from the seeded conversation database.
        assert!(!first.is_error());
        assert!(!second.is_error());
        assert!(first.lines.iter().any(|line| line.label() == "Today"));
        // No live quota meters and no failed-refresh error, even with a Keychain token available.
        assert!(first
            .lines
            .iter()
            .all(|line| !matches!(line, MetricLine::Progress { .. })));
        assert!(!first
            .lines
            .iter()
            .any(|line| line.label() == mapper::SESSION_LABEL));
        assert_eq!(first.replaces_prior_quota_progress, Some(true));

        // No Keychain read. The provider has no direct HTTP client or credential transport.

        assert_eq!(*secure_reads.lock().unwrap(), 0);
    });
    let policy_lines = logs
        .lock()
        .unwrap()
        .iter()
        .filter(|line| line.contains(POLICY_DISABLED_LOG))
        .count();
    assert_eq!(
        policy_lines, 1,
        "the policy line must be logged once across refreshes: {logs:?}"
    );
    AntigravityScanner::unload_caches();
}

#[test]
fn public_build_setup_probe_checks_only_local_history() {
    let dir = tempfile::tempdir().unwrap();
    let secure_reads = Arc::new(Mutex::new(0));
    let host = Arc::new(PolicyHost {
        logs: Arc::new(Mutex::new(Vec::new())),
        secure_reads: Arc::clone(&secure_reads),
    });
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_scanner(AntigravityScanner::with_home(
            dir.path().to_path_buf(),
        ));
        assert!(!provider.has_local_credentials());
        seed_local_history(dir.path());
        assert!(provider.has_local_credentials());
        assert_eq!(
            *secure_reads.lock().unwrap(),
            0,
            "public setup detection must never consult the Keychain"
        );
    });
}

/// A stand-in `agy`: it answers only in a home whose sign-in marker exists, with that home's numbers.
#[cfg(unix)]
fn stub_agy(dir: &Path) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let script = dir.join("agy");
    fs::write(
        &script,
        r#"#!/bin/sh
[ -e "$HOME/remaining" ] || { echo "Error: Please sign in to view account usage." >&2; exit 1; }
printf '{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"gemini-5h","remaining_fraction":%s}]}]}}}' "$(cat "$HOME/remaining")"
"#,
    )
    .unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
    script
}

#[cfg(unix)]
#[test]
fn registered_accounts_appear_beside_the_main_one_and_leave_with_it() {
    let user_home = tempfile::tempdir().unwrap();
    let work = tempfile::tempdir().unwrap();
    let registry = user_home.path().join(accounts::REGISTRY_SUBPATH);
    fs::create_dir_all(registry.parent().unwrap()).unwrap();
    fs::write(
        &registry,
        serde_json::json!({"version": 1, "accounts": [{"name": "Work", "home": work.path()}]})
            .to_string(),
    )
    .unwrap();
    fs::write(work.path().join("remaining"), "0.25").unwrap();
    // The stub reads HOME, and the test must not touch the developer's own home.
    let bin = tempfile::tempdir().unwrap();
    let stub = stub_agy(bin.path());

    let mut provider = AntigravityProvider::with_scanner(AntigravityScanner::with_home(
        user_home.path().to_path_buf(),
    ));
    let ctx = RefreshContext::new(crate::context::Scope::MenuBar);
    let missing = provider.refresh(&ctx).warning;
    assert!(missing.unwrap().contains("Install the Antigravity CLI"));
    provider.agy = AgyCli::At(stub);
    let snapshot = provider.refresh(&ctx);
    let quotas = snapshot.account_quotas.unwrap();
    let names: Vec<_> = quotas
        .iter()
        .map(|quota| (quota.id, quota.name.as_str()))
        .collect();
    assert_eq!(names, [(1, "Main"), (2, "Work")]);
    assert!(quotas[0].notice.is_some() && quotas[0].meters.is_empty());
    assert!(matches!(&quotas[1].meters[..],
        [MetricLine::Progress { used, .. }] if (used - 75.0).abs() < 1e-9));
    assert!(
        snapshot.lines.is_empty(),
        "an extra account must not answer for the main one"
    );

    // Fold-only passes leave saved account rows alone; removing the account clears them.
    let fold = provider.refresh(&RefreshContext::new(crate::context::Scope::PanelAccounting));
    assert_eq!(fold.account_quotas, None);
    fs::remove_file(&registry).unwrap();
    assert_eq!(provider.refresh(&ctx).account_quotas, Some(Vec::new()));

    fs::write(&registry, "damaged").unwrap();
    let damaged = provider.refresh(&ctx);
    assert!(damaged.warning.unwrap().contains("account list"));
}

#[test]
fn usage_from_a_registered_account_folder_is_counted() {
    AntigravityScanner::unload_caches();
    let user_home = tempfile::tempdir().unwrap();
    let work = tempfile::tempdir().unwrap();
    let now = seed_local_history(work.path());
    let registry = user_home.path().join(accounts::REGISTRY_SUBPATH);
    fs::create_dir_all(registry.parent().unwrap()).unwrap();
    fs::write(
        &registry,
        serde_json::json!({"version": 1, "accounts": [{"name": "Work", "home": work.path()}]})
            .to_string(),
    )
    .unwrap();
    let provider = AntigravityProvider::with_scanner(AntigravityScanner::with_home(
        user_home.path().to_path_buf(),
    ))
    .with_pricing_override(test_pricing());
    assert!(provider.has_local_credentials());
    let mut ctx = RefreshContext::new(crate::context::Scope::PanelAccounting);
    ctx.now = now;
    let snapshot = provider.refresh(&ctx);
    assert!(snapshot.lines.iter().any(|line| line.label() == "Today"));
}

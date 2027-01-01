//! Public provider regressions: local accounting and silent setup, without any live CLI execution.

use super::*;
use crate::host::{Host, LogLevel, SecureReadOutcome, SecureReadRequest};
use crate::pricing::{ModelPricing, ModelRates, PricingCatalog, PricingSupplement};
use rusqlite::{params, Connection};
use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::Mutex;

/// Tests that run a full refresh while swapping the test host share the process-wide once-only
/// policy log gate, so they must not overlap.
static FULL_REFRESH_LOCK: Mutex<()> = Mutex::new(());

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
    let _guard = FULL_REFRESH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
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

#[test]
fn extra_antigravity_account_is_refused_without_credentials_or_local_history() {
    let dir = tempfile::tempdir().unwrap();
    let now = seed_local_history(dir.path());
    let logs = Arc::new(Mutex::new(Vec::new()));
    let secure_reads = Arc::new(Mutex::new(0));
    let host = Arc::new(PolicyHost {
        logs,
        secure_reads: Arc::clone(&secure_reads),
    });
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_scanner(AntigravityScanner::with_home(
            dir.path().to_path_buf(),
        ))
        .with_pricing_override(test_pricing());
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = now;
        ctx.config = Some(serde_json::json!({
            "providerID": "antigravity:work",
            "baseProviderID": "antigravity",
            "cardID": "antigravity:work",
            "displayName": "Antigravity (Work)",
            "credentialSource": "saved",
            "apiKey": "synthetic-unused-key",
            "accessToken": "synthetic-unused-token"
        }));

        assert!(!provider.has_local_credentials_with_config(ctx.config.as_ref()));
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, Some(ErrorCategory::NotAvailable));
        assert!(snapshot.usage_history.is_none());
        assert!(snapshot
            .lines
            .iter()
            .all(|line| !matches!(line, MetricLine::Progress { .. })));
        assert!(snapshot.lines.iter().all(|line| line.label() != "Today"));
        assert!(snapshot.lines.iter().any(|line| matches!(
            line,
            MetricLine::Badge { label, text, .. }
                if label == "Error" && text == EXTRA_ACCOUNT_MSG
        )));
        assert_eq!(
            *secure_reads.lock().unwrap(),
            0,
            "refusing an extra account must not read any credential store"
        );
    });
}

#[test]
fn base_account_ignores_saved_credential_fields_and_reads_only_local_history() {
    let _guard = FULL_REFRESH_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let dir = tempfile::tempdir().unwrap();
    let now = seed_local_history(dir.path());
    let secure_reads = Arc::new(Mutex::new(0));
    let host = Arc::new(PolicyHost {
        logs: Arc::new(Mutex::new(Vec::new())),
        secure_reads: Arc::clone(&secure_reads),
    });
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_scanner(AntigravityScanner::with_home(
            dir.path().to_path_buf(),
        ))
        .with_pricing_override(test_pricing());
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = now;
        ctx.config = Some(serde_json::json!({
            "providerID": "antigravity",
            "baseProviderID": "antigravity",
            "cardID": "antigravity",
            "credentialSource": "saved",
            "apiKey": "synthetic-unused-key"
        }));

        assert!(provider.has_local_credentials_with_config(ctx.config.as_ref()));
        let snapshot = provider.refresh(&ctx);
        assert!(!snapshot.is_error());
        assert!(snapshot.lines.iter().any(|line| line.label() == "Today"));
        assert!(snapshot
            .lines
            .iter()
            .all(|line| !matches!(line, MetricLine::Progress { .. })));
        assert_eq!(*secure_reads.lock().unwrap(), 0);
    });
}

#[test]
fn only_real_extra_antigravity_rows_request_extra_account_handling() {
    for (config, expected) in [
        (
            serde_json::json!({ "providerID": "antigravity", "cardID": "antigravity" }),
            false,
        ),
        (
            serde_json::json!({ "providerID": "antigravity-cli" }),
            false,
        ),
        (
            serde_json::json!({ "baseProviderID": "antigravity" }),
            false,
        ),
        (
            serde_json::json!({"providerID": "antigravity:work", "baseProviderID": "antigravity"}),
            true,
        ),
        (serde_json::json!({ "cardID": "antigravity:work" }), true),
        (
            serde_json::json!({ "providerID": "antigravity-cli:work" }),
            true,
        ),
    ] {
        assert_eq!(extra_account_requested(Some(&config)), expected, "{config}");
    }
    assert!(!extra_account_requested(None));
}

#[test]
fn a_windows_profile_shaped_home_uses_the_same_local_history_roots() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("Users/dana");
    let now = seed_local_history(&home);
    let provider = AntigravityProvider::with_scanner(AntigravityScanner::with_home(home))
        .with_pricing_override(test_pricing());
    let mut ctx = RefreshContext::new(crate::context::Scope::PanelAccounting);
    ctx.now = now;
    let snapshot = provider.refresh(&ctx);
    assert!(!snapshot.is_error());
    assert!(snapshot.usage_history.is_some());
    assert!(snapshot.lines.iter().any(|line| line.label() == "Today"));
}

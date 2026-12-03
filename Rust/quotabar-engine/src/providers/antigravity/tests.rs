//! Provider-level tests: auth extraction, mapping, the Cloud Code fallback path, and the
//! compile-time Google-terms gate. Live-source tests only compile with `google-private-access`.

use super::*;
use crate::host::{Host, LogLevel};
#[cfg(not(feature = "google-private-access"))]
use crate::host::{SecureReadOutcome, SecureReadRequest};
#[cfg(feature = "google-private-access")]
use crate::http::mock::FnClient;
use crate::http::mock::MockClient;
#[cfg(feature = "google-private-access")]
use crate::http::{HttpError, Response};
use crate::pricing::{ModelPricing, ModelRates, PricingCatalog, PricingSupplement};
#[cfg(feature = "google-private-access")]
use base64::Engine as _;
use rusqlite::{params, Connection};
use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::Mutex;

#[cfg(feature = "google-private-access")]
struct EnvHost {
    secrets: Mutex<HashMap<String, String>>,
}

#[cfg(feature = "google-private-access")]
impl Host for EnvHost {
    fn log(&self, _: LogLevel, _: &str, _: &str) {}
    fn log_level(&self) -> LogLevel {
        LogLevel::Error
    }
    fn secure_read(&self, request: &SecureReadRequest) -> SecureReadOutcome {
        self.secrets
            .lock()
            .unwrap()
            .get(&request.service)
            .cloned()
            .map(|value| SecureReadOutcome::Found { value })
            .unwrap_or(SecureReadOutcome::NotFound)
    }
}

#[cfg(feature = "google-private-access")]
fn ok(body: &str) -> Response {
    Response {
        status: 200,
        headers: Vec::new(),
        body: body.as_bytes().to_vec(),
    }
}

/// A host that records every log line and Keychain read so the public build's local-only path can
/// be proven: no credential access and exactly one policy line no matter how many refreshes run.
#[cfg(not(feature = "google-private-access"))]
struct PolicyHost {
    logs: Arc<Mutex<Vec<String>>>,
    secure_reads: Arc<Mutex<usize>>,
}

#[cfg(not(feature = "google-private-access"))]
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
        SecureReadOutcome::NotFound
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
fn derived_token_cache_uses_the_native_cache_file_name() {
    assert_eq!(auth::DERIVED_TOKEN_CACHE_FILE, "native-auth.json");
}

#[cfg(feature = "google-private-access")]
#[test]
fn cloud_code_summary_maps_meters_and_plan() {
    let dir = tempfile::tempdir().unwrap();
    let token = base64::engine::general_purpose::STANDARD
        .encode(br#"{"token":{"access_token":"access","refresh_token":"refresh"}}"#);
    let mut secrets = HashMap::new();
    secrets.insert(
        auth::KEYCHAIN_SERVICE.to_string(),
        format!("go-keyring-base64:{token}"),
    );
    let host = Arc::new(EnvHost {
        secrets: Mutex::new(secrets),
    });
    let summary = r#"{"groups":[
        {"displayName":"Gemini","buckets":[
            {"bucketId":"gemini-5h","remainingFraction":0.9},
            {"bucketId":"gemini-weekly","remainingFraction":0.8}]},
        {"displayName":"Claude","buckets":[
            {"bucketId":"3p-5h","remainingFraction":0.7},
            {"bucketId":"3p-weekly","remainingFraction":0.6}]}
    ]}"#;
    let http = Arc::new(FnClient::new(move |request| {
        if request.url.contains("retrieveUserQuotaSummary") {
            return Ok(ok(summary));
        }
        if request.url.contains("loadCodeAssist") {
            return Ok(ok(r#"{"paidTier":{"id":"g1-pro-tier"}}"#));
        }
        Err(HttpError::Transport("unexpected".into()))
    }));
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_parts(
            AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
            AntigravityClient::new(http),
            AntigravityScanner::with_home(dir.path().to_path_buf()),
        );
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = 1_800_000_000.0;
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.plan.as_deref(), Some("Pro"));
        assert_eq!(snapshot.lines.len(), 4);
        assert_eq!(snapshot.lines[0].label(), mapper::SESSION_LABEL);
        assert_eq!(snapshot.replaces_prior_quota_progress, Some(true));
    });
}

#[cfg(feature = "google-private-access")]
#[test]
fn cloud_code_auth_failure_and_refresh_are_typed() {
    let dir = tempfile::tempdir().unwrap();
    let token = base64::engine::general_purpose::STANDARD
        .encode(br#"{"token":{"access_token":"expired","refresh_token":"refresh"}}"#);
    let mut secrets = HashMap::new();
    secrets.insert(
        auth::KEYCHAIN_SERVICE.to_string(),
        format!("go-keyring-base64:{token}"),
    );
    let host = Arc::new(EnvHost {
        secrets: Mutex::new(secrets),
    });
    let http = Arc::new(FnClient::new(|request| {
        if request.url == client::GOOGLE_OAUTH_URL {
            return Ok(Response {
                status: 400,
                headers: Vec::new(),
                body: br#"{"error":"invalid_grant"}"#.to_vec(),
            });
        }
        Ok(Response {
            status: 401,
            headers: Vec::new(),
            body: Vec::new(),
        })
    }));
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_parts(
            AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
            AntigravityClient::new(http),
            AntigravityScanner::with_home(dir.path().to_path_buf()),
        );
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = 1_800_000_000.0;
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, Some(ErrorCategory::AuthExpired));
        assert!(snapshot
            .lines
            .iter()
            .any(|line| line.label() == MetricLine::ERROR_BADGE_LABEL));
    });
}

#[cfg(feature = "google-private-access")]
#[test]
fn cloud_code_transport_failure_is_network() {
    let dir = tempfile::tempdir().unwrap();
    let token = base64::engine::general_purpose::STANDARD
        .encode(br#"{"token":{"access_token":"access","refresh_token":"refresh"}}"#);
    let mut secrets = HashMap::new();
    secrets.insert(
        auth::KEYCHAIN_SERVICE.to_string(),
        format!("go-keyring-base64:{token}"),
    );
    let host = Arc::new(EnvHost {
        secrets: Mutex::new(secrets),
    });
    let http = MockClient::new(vec![
        Err(HttpError::Transport("down".into())),
        Err(HttpError::Transport("down".into())),
        Err(HttpError::Transport("down".into())),
        Err(HttpError::Transport("down".into())),
        Err(HttpError::Transport("down".into())),
        Err(HttpError::Transport("down".into())),
    ]);
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_parts(
            AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
            AntigravityClient::new(http),
            AntigravityScanner::with_home(dir.path().to_path_buf()),
        );
        let mut ctx = RefreshContext::new(crate::context::Scope::Full);
        ctx.now = 1_800_000_000.0;
        let snapshot = provider.refresh(&ctx);
        assert_eq!(snapshot.error_category, Some(ErrorCategory::Network));
    });
}

#[test]
fn fold_only_scope_skips_network_and_keeps_history() {
    let dir = tempfile::tempdir().unwrap();
    let http = MockClient::new(vec![]);
    let provider = AntigravityProvider::with_parts(
        AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
        AntigravityClient::new(http.clone()),
        AntigravityScanner::with_home(dir.path().to_path_buf()),
    );
    let mut ctx = RefreshContext::new(crate::context::Scope::PanelAccounting);
    ctx.now = 1_800_000_000.0;
    let snapshot = provider.refresh(&ctx);
    assert!(http.requests.lock().unwrap().is_empty());
    assert!(snapshot
        .lines
        .iter()
        .all(|line| !matches!(line, MetricLine::Progress { .. })));
}

// --- The Google-terms gate -------------------------------------------------------------------
// Public builds (feature OFF) must be unable to reach a Google-backed live source. The gated
// methods in mod.rs/client.rs/auth.rs do not compile in that configuration; these tests pin the
// observable behaviour: local history still folds, no Keychain or HTTP access, one policy line.

#[cfg(not(feature = "google-private-access"))]
#[test]
fn public_build_reads_only_local_history_and_logs_policy_once() {
    host::diagnostic_gate::clear(POLICY_DISABLED_LOG_GATE);
    AntigravityScanner::unload_caches();
    let dir = tempfile::tempdir().unwrap();
    let now = seed_local_history(dir.path());
    let logs = Arc::new(Mutex::new(Vec::new()));
    let secure_reads = Arc::new(Mutex::new(0));
    let http = MockClient::new(vec![]);
    let host = Arc::new(PolicyHost {
        logs: Arc::clone(&logs),
        secure_reads: Arc::clone(&secure_reads),
    });
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_parts(
            AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
            AntigravityClient::new(http.clone()),
            AntigravityScanner::with_home(dir.path().to_path_buf()),
        )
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
        assert_eq!(first.replaces_prior_quota_progress, Some(false));

        // No Cloud Code / OAuth / language-server HTTP, and no Keychain read.
        assert!(http.requests.lock().unwrap().is_empty());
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

#[cfg(not(feature = "google-private-access"))]
#[test]
fn public_build_setup_probe_checks_only_local_history() {
    let dir = tempfile::tempdir().unwrap();
    let secure_reads = Arc::new(Mutex::new(0));
    let host = Arc::new(PolicyHost {
        logs: Arc::new(Mutex::new(Vec::new())),
        secure_reads: Arc::clone(&secure_reads),
    });
    host::with_test_host(host, || {
        let provider = AntigravityProvider::with_parts(
            AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
            AntigravityClient::new(MockClient::new(vec![])),
            AntigravityScanner::with_home(dir.path().to_path_buf()),
        );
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

#[cfg(feature = "google-private-access")]
#[test]
fn private_build_setup_probe_reads_keychain() {
    let dir = tempfile::tempdir().unwrap();
    let reads = Arc::new(Mutex::new(0));
    struct KeychainProbeHost {
        reads: Arc<Mutex<usize>>,
    }
    impl Host for KeychainProbeHost {
        fn log(&self, _: LogLevel, _: &str, _: &str) {}
        fn log_level(&self) -> LogLevel {
            LogLevel::Error
        }
        fn secure_read(&self, _request: &SecureReadRequest) -> SecureReadOutcome {
            *self.reads.lock().unwrap() += 1;
            SecureReadOutcome::InteractionRequired
        }
    }
    host::with_test_host(
        Arc::new(KeychainProbeHost {
            reads: reads.clone(),
        }),
        || {
            let provider = AntigravityProvider::with_parts(
                AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
                AntigravityClient::new(MockClient::new(vec![])),
                AntigravityScanner::with_home(dir.path().to_path_buf()),
            );
            assert!(provider.has_local_credentials());
            assert!(*reads.lock().unwrap() > 0);
        },
    );
}

#[cfg(feature = "google-private-access")]
#[test]
fn private_build_keeps_live_quota_alongside_local_history() {
    let dir = tempfile::tempdir().unwrap();
    let now = seed_local_history(dir.path());
    let token = base64::engine::general_purpose::STANDARD
        .encode(br#"{"token":{"access_token":"access","refresh_token":"refresh"}}"#);
    let mut secrets = HashMap::new();
    secrets.insert(
        auth::KEYCHAIN_SERVICE.to_string(),
        format!("go-keyring-base64:{token}"),
    );
    let summary = r#"{"groups":[{"displayName":"Gemini","buckets":[
        {"bucketId":"gemini-5h","remainingFraction":0.9},
        {"bucketId":"gemini-weekly","remainingFraction":0.8}]}]}"#;
    let http = Arc::new(FnClient::new(move |request| {
        if request.url.contains("retrieveUserQuotaSummary") {
            return Ok(ok(summary));
        }
        Err(HttpError::Transport("unexpected".into()))
    }));
    host::with_test_host(
        Arc::new(EnvHost {
            secrets: Mutex::new(secrets),
        }),
        || {
            let provider = AntigravityProvider::with_parts(
                AntigravityAuth::with_cache_path(dir.path().join("auth.json")),
                AntigravityClient::new(http.clone()),
                AntigravityScanner::with_home(dir.path().to_path_buf()),
            )
            .with_pricing_override(test_pricing());
            let mut ctx = RefreshContext::new(crate::context::Scope::Full);
            ctx.now = now;
            let snapshot = provider.refresh(&ctx);
            assert!(!snapshot.is_error());
            assert!(snapshot
                .lines
                .iter()
                .any(|line| matches!(line, MetricLine::Progress { .. })));
            assert!(snapshot.lines.iter().any(|line| line.label() == "Today"));
            assert!(!http.requests.lock().unwrap().is_empty());
        },
    );
    AntigravityScanner::unload_caches();
}

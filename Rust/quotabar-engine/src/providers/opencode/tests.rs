use super::*;
use crate::context::{CancelToken, RefreshContext, Scope};
use crate::http::{HttpClient, HttpError, Request, Response};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

struct FakeHttp {
    status: u16,
    body: &'static str,
}

struct RecordingHttp {
    authorizations: Mutex<Vec<String>>,
    body: &'static str,
}

impl RecordingHttp {
    fn new(body: &'static str) -> Self {
        RecordingHttp {
            authorizations: Mutex::new(Vec::new()),
            body,
        }
    }

    fn authorizations(&self) -> Vec<String> {
        self.authorizations.lock().unwrap().clone()
    }
}

impl HttpClient for RecordingHttp {
    fn send(&self, request: &Request, _: &CancelToken) -> Result<Response, HttpError> {
        let authorization = request
            .headers
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case("Authorization"))
            .map(|(_, value)| value.clone())
            .unwrap_or_default();
        self.authorizations.lock().unwrap().push(authorization);
        Ok(Response {
            status: 200,
            headers: Vec::new(),
            body: self.body.as_bytes().to_vec(),
        })
    }
}

impl HttpClient for FakeHttp {
    fn send(&self, _: &Request, _: &CancelToken) -> Result<Response, HttpError> {
        Ok(Response {
            status: self.status,
            headers: Vec::new(),
            body: self.body.as_bytes().to_vec(),
        })
    }
}

fn create_v2_database(path: &Path) {
    let conn = rusqlite::Connection::open(path).unwrap();
    conn.execute_batch(
        "CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
    )
    .unwrap();
    let now_ms = 1_780_000_000_000i64;
    for (id, cost, tokens, model) in [("m1", 2.0, 1_000, "glm-5.2"), ("m2", 1.0, 500, "gpt-5.5")] {
        let data = format!(
            r#"{{"role":"assistant","cost":{cost},"tokens":{{"total":{tokens}}},"model":{{"id":"{model}","providerID":"opencode-go"}}}}"#
        );
        conn.execute(
            "INSERT INTO session_message (id, type, time_created, data) VALUES (?1, 'assistant', ?2, ?3)",
            rusqlite::params![id, now_ms, data],
        )
        .unwrap();
    }
}

fn context(data_directory: &Path) -> RefreshContext {
    let mut ctx = RefreshContext::new(Scope::Full);
    ctx.now = 1_780_000_100.0;
    ctx.config = Some(serde_json::json!({
        "dataDirectory": data_directory,
        "gatewayClaude": false,
        "gatewayCodex": false,
        "gatewayHermes": false,
        "gatewayMuse": false
    }));
    ctx
}

#[test]
fn additional_profile_databases_contribute_usage_without_reading_their_keys() {
    let dir = tempfile::tempdir().unwrap();
    let primary = dir.path().join("primary");
    let profile = dir.path().join("profile");
    std::fs::create_dir(&primary).unwrap();
    std::fs::create_dir(&profile).unwrap();
    std::fs::write(profile.join(auth::AUTH_FILE), "invalid JSON").unwrap();
    let profile_db = profile.join("opencode.db");
    create_v2_database(&profile_db);
    rusqlite::Connection::open(&profile_db)
        .unwrap()
        .execute("UPDATE session_message SET id = 'profile-' || id", [])
        .unwrap();
    #[cfg(unix)]
    std::fs::hard_link(&profile_db, profile.join("opencode-alias.db")).unwrap();

    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        Arc::new(FakeHttp {
            status: 500,
            body: "",
        }),
    );
    let mut config = context(&primary);
    config.config.as_mut().unwrap()["additionalHistoryDirectories"] = serde_json::json!([profile]);
    assert!(provider.has_local_credentials_with_config(config.config.as_ref()));

    create_v2_database(&primary.join("opencode.db"));
    let snapshot = provider.refresh(&config);
    assert_eq!(snapshot.error_category, None);
    assert!(
        snapshot.plan.is_none(),
        "extra history does not activate a Go plan"
    );
    let history = snapshot.usage_history.unwrap();
    assert_eq!(history.series.daily[0].total_tokens, 3_000);
}

#[test]
fn provider_uses_local_database_and_go_account_api() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("opencode");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-go"}}"#,
    )
    .unwrap();
    create_v2_database(&data.join("opencode.db"));
    let http = Arc::new(FakeHttp {
        status: 200,
        body: r#"{"usage":{"rolling":{"status":"ok","percent":20},"weekly":{"status":"ok","percent":30},"monthly":{"status":"ok","percent":40}}}"#,
    });
    let provider =
        OpenCodeProvider::with_parts(dir.path().to_path_buf(), dir.path().to_path_buf(), http);
    assert!(
        provider.has_local_credentials_with_config(Some(&serde_json::json!({
            "dataDirectory": data
        })))
    );

    let snapshot = provider.refresh(&context(&data));
    assert_eq!(snapshot.error_category, None);
    assert_eq!(snapshot.plan.as_deref(), Some("Go"));
    assert!(snapshot.lines.iter().any(|line| line.label() == "Session"));
    assert!(snapshot.lines.iter().any(|line| line.label() == "Today"));
    let history = snapshot.usage_history.expect("local history");
    assert!(!history.series.daily.is_empty());
}

#[test]
fn parsed_rows_are_reused_until_the_database_changes() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("opencode");
    std::fs::create_dir_all(&data).unwrap();
    let database = data.join("opencode.db");
    create_v2_database(&database);
    let scan = || {
        scanner::scan(
            &[database.clone()],
            30,
            1_780_000_100.0,
            Arc::new(ModelPricing::default()),
            &FoldSources::default(),
            &CancelToken::new(),
        )
        .unwrap()
        .unwrap()
        .log_scan
        .series
        .daily
        .iter()
        .map(|day| day.total_tokens)
        .sum::<i64>()
    };

    assert_eq!(scan(), 1_500);
    assert_eq!(
        scan(),
        1_500,
        "an unchanged database must reuse the parsed rows"
    );

    let connection = rusqlite::Connection::open(&database).unwrap();
    connection
        .execute(
            "INSERT INTO session_message VALUES ('m3', 'assistant', 1780000000000, ?1)",
            [r#"{"role":"assistant","cost":1.0,"tokens":{"total":250},"model":{"id":"glm-5.2","providerID":"opencode-go"}}"#],
        )
        .unwrap();
    drop(connection);

    assert_eq!(
        scan(),
        1_750,
        "a database write must invalidate the row cache"
    );
}

#[test]
fn unreadable_database_fails_loudly_instead_of_rendering_zero() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("opencode");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-go"}}"#,
    )
    .unwrap();
    std::fs::write(data.join("opencode.db"), "not a sqlite database").unwrap();
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        Arc::new(FakeHttp {
            status: 200,
            body: "{}",
        }),
    );
    let snapshot = provider.refresh(&context(&data));
    assert_eq!(
        snapshot.error_category,
        Some(ErrorCategory::CredentialAccess)
    );
}

#[test]
fn account_errors_surface_as_a_warning_while_history_still_publishes() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("opencode");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-go"}}"#,
    )
    .unwrap();
    create_v2_database(&data.join("opencode.db"));
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        Arc::new(FakeHttp {
            status: 401,
            body: "{}",
        }),
    );
    let snapshot = provider.refresh(&context(&data));
    assert_eq!(snapshot.error_category, None);
    assert!(snapshot.warning.is_some());
    assert!(snapshot.usage_history.is_some());
    assert_eq!(snapshot.clears_prior_menu_bar_quota_state, Some(true));
}

#[test]
fn scans_v1_and_v2_rows_once_during_migration() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("opencode.db");
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch(
        "CREATE TABLE message (id TEXT PRIMARY KEY, time_created INTEGER, data TEXT);
         CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_created INTEGER, data TEXT);",
    )
    .unwrap();
    for table in ["message", "session_message"] {
        let data = r#"{"role":"assistant","cost":1.0,"tokens":{"total":100},"modelID":"m","providerID":"opencode-go"}"#;
        if table == "message" {
            conn.execute(
                "INSERT INTO message VALUES ('same', 1780000000000, ?1)",
                [data],
            )
            .unwrap();
        } else {
            conn.execute(
                "INSERT INTO session_message VALUES ('same', 'assistant', 1780000000000, ?1)",
                [data],
            )
            .unwrap();
        }
    }
    let scan = scanner::scan(
        &[path],
        30,
        1_780_000_100.0,
        Arc::new(ModelPricing::default()),
        &FoldSources::default(),
        &CancelToken::new(),
    )
    .unwrap()
    .unwrap();
    assert_eq!(scan.log_scan.series.daily.len(), 1);
    assert_eq!(scan.log_scan.series.daily[0].total_tokens, 100);
}

#[test]
fn panel_meters_succeeds_for_local_only_database_and_fetches_go_when_logged_in() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("opencode");
    std::fs::create_dir_all(&data).unwrap();
    create_v2_database(&data.join("opencode.db"));

    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        Arc::new(FakeHttp {
            status: 200,
            body: r#"{"usage":{"rolling":{"status":"ok","percent":25},"weekly":{"status":"ok","percent":35},"monthly":{"status":"ok","percent":45}}}"#,
        }),
    );

    // Local-only OpenCode (no Go keys): panelMeters succeeds without NotLoggedIn backoff,
    // and full scan publishes history with no false "OpenCode not detected" warning.
    let mut meters_ctx = context(&data);
    meters_ctx.scope = Scope::PanelMeters;
    let local_meters = provider.refresh(&meters_ctx);
    assert_eq!(local_meters.error_category, None);
    assert_eq!(local_meters.warning, None);

    let local_full = provider.refresh(&context(&data));
    assert_eq!(local_full.error_category, None);
    assert_eq!(local_full.warning, None);
    assert!(local_full.usage_history.is_some());

    // With a Go key: panelMeters fetches live Go quota meters without scanning local history.
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-go"}}"#,
    )
    .unwrap();
    let go_meters = provider.refresh(&meters_ctx);
    assert_eq!(go_meters.error_category, None);
    assert_eq!(go_meters.plan.as_deref(), Some("Go"));
    assert!(go_meters.lines.iter().any(|line| line.label() == "Session"));
    assert!(go_meters.usage_history.is_none());
}

struct ConcurrencyHTTP {
    state: Mutex<ConcurrencyState>,
    changed: Condvar,
    target: usize,
}

struct ConcurrencyState {
    active: usize,
    max_active: usize,
    released: bool,
    authorizations: Vec<String>,
}

impl HttpClient for ConcurrencyHTTP {
    fn send(&self, request: &Request, _: &CancelToken) -> Result<Response, HttpError> {
        let authorization = request
            .headers
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case("Authorization"))
            .map(|(_, value)| value.clone());
        let Some(authorization) = authorization else {
            return Ok(Response {
                status: 200,
                headers: vec![],
                body: b"{}".to_vec(),
            });
        };
        let mut state = self.state.lock().unwrap();
        let index = authorization
            .rsplit('-')
            .next()
            .and_then(|value| value.parse::<i64>().ok())
            .unwrap_or(0);
        state.active += 1;
        state.max_active = state.max_active.max(state.active);
        state.authorizations.push(authorization);
        let deadline = Instant::now() + Duration::from_millis(1000);
        while !state.released && state.active < self.target && Instant::now() < deadline {
            let remaining = deadline.saturating_duration_since(Instant::now());
            let (next, timeout) = self.changed.wait_timeout(state, remaining).unwrap();
            state = next;
            if timeout.timed_out() {
                break;
            }
        }
        if state.active >= self.target {
            state.released = true;
        }
        state.active -= 1;
        self.changed.notify_all();
        drop(state);
        let rolling = 10 + index * 10;
        let weekly = 20 + index * 10;
        let monthly = 30 + index * 10;
        let body = format!(
            r#"{{"usage":{{"rolling":{{"status":"ok","percent":{rolling}}},"weekly":{{"status":"ok","percent":{weekly}}},"monthly":{{"status":"ok","percent":{monthly}}}}}}}"#
        );
        Ok(Response {
            status: 200,
            headers: vec![],
            body: body.into_bytes(),
        })
    }
}

#[test]
fn go_account_fetches_are_parallel_and_bounded() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data).unwrap();
    let saved: Vec<String> = (0..5)
        .map(|index| {
            format!(r#"{{"id":"key-{index}","label":"Account {index}","key":"sk-go-{index}"}}"#)
        })
        .collect();
    std::fs::write(
        auth::saved_keys_path(dir.path()),
        format!("[{}]", saved.join(",")),
    )
    .unwrap();
    let http = Arc::new(ConcurrencyHTTP {
        state: Mutex::new(ConcurrencyState {
            active: 0,
            max_active: 0,
            released: false,
            authorizations: Vec::new(),
        }),
        changed: Condvar::new(),
        target: super::GO_FETCH_CONCURRENCY,
    });
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        http.clone(),
    );
    let mut ctx = context(&data);
    ctx.scope = Scope::PanelMeters;
    let snapshot = provider.refresh(&ctx);
    assert_eq!(snapshot.error_category, None);
    let state = http.state.lock().unwrap();
    assert_eq!(state.authorizations.len(), 5, "one request per saved key");
    assert_eq!(
        state.max_active,
        super::GO_FETCH_CONCURRENCY,
        "keys must overlap up to the concurrency limit, never above it"
    );
    drop(state);
    let session_rows: Vec<(String, String)> = snapshot
        .lines
        .iter()
        .filter_map(|line| match line {
            crate::model::MetricLine::Progress { label, detail, .. }
                if label.starts_with("Session (") =>
            {
                Some((label.clone(), detail.clone().unwrap_or_default()))
            }
            _ => None,
        })
        .collect();
    let expected_labels: Vec<String> = (0..5).map(|i| format!("Session (Account {i})")).collect();
    let labels: Vec<String> = session_rows
        .iter()
        .map(|(label, _)| label.clone())
        .collect();
    assert_eq!(
        labels, expected_labels,
        "results must be rendered in saved-key order regardless of completion order"
    );
    let expected_details = [
        "$10.80 of $12.00",
        "$9.60 of $12.00",
        "$8.40 of $12.00",
        "$7.20 of $12.00",
        "$6.00 of $12.00",
    ];
    let details: Vec<String> = session_rows.into_iter().map(|(_, detail)| detail).collect();
    assert_eq!(
        details, expected_details,
        "each key's response must stay mapped to that key's account label"
    );
}

struct PanickingGoHttp {
    attempts: AtomicUsize,
}

impl HttpClient for PanickingGoHttp {
    fn send(&self, request: &Request, _: &CancelToken) -> Result<Response, HttpError> {
        self.attempts.fetch_add(1, Ordering::SeqCst);
        if request.headers.iter().any(|(name, value)| {
            name.eq_ignore_ascii_case("Authorization") && value == "Bearer sk-go-1"
        }) {
            panic!("synthetic Go transport panic");
        }
        Ok(Response {
            status: 200,
            headers: vec![],
            body: br#"{"usage":{"rolling":{"status":"ok","percent":20},"weekly":{"status":"ok","percent":30},"monthly":{"status":"ok","percent":40}}}"#.to_vec(),
        })
    }
}

#[test]
fn panicking_go_account_reports_failure_without_losing_other_keys() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data).unwrap();
    let saved: Vec<String> = (0..5)
        .map(|index| {
            format!(r#"{{"id":"key-{index}","label":"Account {index}","key":"sk-go-{index}"}}"#)
        })
        .collect();
    std::fs::write(
        auth::saved_keys_path(dir.path()),
        format!("[{}]", saved.join(",")),
    )
    .unwrap();
    let http = Arc::new(PanickingGoHttp {
        attempts: AtomicUsize::new(0),
    });
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        http.clone(),
    );
    let mut ctx = context(&data);
    ctx.scope = Scope::PanelMeters;
    let all = provider.refresh(&ctx);
    let labels: Vec<_> = all
        .lines
        .iter()
        .map(|line| line.label())
        .filter(|label| label.starts_with("Session ("))
        .collect();
    assert_eq!(
        labels,
        [
            "Session (Account 0)",
            "Session (Account 2)",
            "Session (Account 3)",
            "Session (Account 4)"
        ]
    );
    assert_eq!(
        all.warning.as_deref(),
        Some(ClientError::Unavailable(String::new()).message())
    );
    assert_eq!(all.clears_prior_menu_bar_quota_state, Some(true));
    assert_eq!(http.attempts.load(Ordering::SeqCst), 5);

    ctx.config.as_mut().unwrap()["activeKeyID"] = serde_json::json!("key-1");
    let selected = provider.refresh(&ctx);
    assert!(!selected
        .lines
        .iter()
        .any(|line| line.label().starts_with("Session")));
    assert_eq!(
        selected.warning.as_deref(),
        Some(ClientError::Unavailable(String::new()).message())
    );
    assert_eq!(selected.clears_prior_menu_bar_quota_state, Some(true));
}

const GO_OK: &str = r#"{"usage":{"rolling":{"status":"ok","percent":20},"weekly":{"status":"ok","percent":30},"monthly":{"status":"ok","percent":40}}}"#;

fn saved_account_config(
    base: &str,
    instance: &str,
    display_name: &str,
    key: Option<&str>,
) -> serde_json::Value {
    let mut config = serde_json::json!({
        "providerID": instance,
        "baseProviderID": base,
        "cardID": instance,
        "displayName": display_name,
        "accountLabel": if instance == base { "" } else { "Work" },
        "credentialSource": if key.is_some() { "saved" } else { "local" },
        "activeKeyID": if instance == base { base } else { instance },
        "gatewayClaude": false,
        "gatewayCodex": false,
        "gatewayHermes": false,
        "gatewayMuse": false
    });
    if let Some(key) = key {
        config["apiKey"] = serde_json::json!(key);
    }
    config
}

#[test]
fn saved_account_key_overrides_local_login_and_selects_only_that_key() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-local"}}"#,
    )
    .unwrap();
    let http = Arc::new(RecordingHttp::new(GO_OK));
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        http.clone(),
    );
    let mut ctx = context(&data);
    ctx.scope = Scope::PanelMeters;
    let mut config = saved_account_config("opencode", "opencode", "OpenCode", Some("sk-account"));
    config["dataDirectory"] = serde_json::json!(data);
    ctx.config = Some(config);
    let saved = provider.refresh(&ctx);
    assert_eq!(saved.error_category, None);
    assert_eq!(saved.plan.as_deref(), Some("Go"));
    assert_eq!(saved.provider_id, "opencode");
    assert_eq!(saved.display_name, "OpenCode");
    assert_eq!(http.authorizations(), vec!["Bearer sk-account"]);

    // Clearing the saved key returns the base card to its normal local login.
    let mut local_config = saved_account_config("opencode", "opencode", "OpenCode", None);
    local_config["dataDirectory"] = serde_json::json!(data);
    ctx.config = Some(local_config);
    let local = provider.refresh(&ctx);
    assert_eq!(local.error_category, None);
    assert_eq!(local.plan.as_deref(), Some("Go"));
    assert_eq!(
        http.authorizations(),
        vec!["Bearer sk-account", "Bearer sk-local"]
    );
}

#[test]
fn extra_account_uses_only_its_saved_key_and_never_machine_history() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-local"}}"#,
    )
    .unwrap();
    create_v2_database(&data.join("opencode.db"));
    let http = Arc::new(RecordingHttp::new(GO_OK));
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        http.clone(),
    );
    let mut ctx = context(&data);
    // A saved key may arrive only inside the credential object.
    ctx.config = Some(serde_json::json!({
        "providerID": "opencode:work",
        "baseProviderID": "opencode",
        "cardID": "opencode:work",
        "displayName": "OpenCode (Work)",
        "accountLabel": "Work",
        "credentialSource": "saved",
        "activeKeyID": "opencode:work",
        "credential": { "accessToken": "sk-work" },
        "gatewayClaude": false,
        "gatewayCodex": false,
        "gatewayHermes": false,
        "gatewayMuse": false
    }));
    let snapshot = provider.refresh(&ctx);
    assert_eq!(snapshot.error_category, None);
    assert_eq!(snapshot.provider_id, "opencode:work");
    assert_eq!(snapshot.display_name, "OpenCode (Work)");
    assert_eq!(snapshot.plan.as_deref(), Some("Go"));
    assert_eq!(http.authorizations(), vec!["Bearer sk-work"]);
    assert!(
        snapshot.lines.iter().any(|line| line.label() == "Session"),
        "the saved key's Go meters are shown"
    );
    assert!(
        !snapshot.lines.iter().any(|line| line.label() == "Today"),
        "extra accounts must not inherit the base card's local history"
    );
    assert!(snapshot.usage_history.is_none());

    assert!(provider.has_local_credentials_with_config(ctx.config.as_ref()));
}

#[test]
fn extra_account_without_saved_key_fails_closed_and_ignores_local_login_and_history() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-local"}}"#,
    )
    .unwrap();
    create_v2_database(&data.join("opencode.db"));
    let http = Arc::new(RecordingHttp::new(GO_OK));
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        http.clone(),
    );
    let mut ctx = context(&data);
    let config = saved_account_config("opencode", "opencode:work", "OpenCode (Work)", None);
    assert!(
        !provider.has_local_credentials_with_config(Some(&config)),
        "an extra row without its saved key is not a local-login footprint"
    );
    ctx.config = Some(config);
    let snapshot = provider.refresh(&ctx);
    assert_eq!(snapshot.error_category, Some(ErrorCategory::NotLoggedIn));
    assert_eq!(snapshot.provider_id, "opencode:work");
    assert_eq!(snapshot.display_name, "OpenCode (Work)");
    assert!(http.authorizations().is_empty());
    assert!(snapshot.usage_history.is_none());
    assert!(snapshot
        .lines
        .iter()
        .all(|line| !matches!(line, MetricLine::Progress { .. })));
    assert!(snapshot.lines.iter().all(|line| line.label() != "Today"));
}

#[test]
fn opencode_go_base_id_is_accepted_and_reports_its_plugin_name() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data).unwrap();
    let http = Arc::new(RecordingHttp::new(GO_OK));
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        http.clone(),
    );
    let mut ctx = context(&data);
    ctx.scope = Scope::PanelMeters;
    let mut config = saved_account_config(
        "opencode-go",
        "opencode-go",
        "OpenCode Go",
        Some("sk-go-base"),
    );
    config.as_object_mut().unwrap().remove("displayName");
    ctx.config = Some(config);
    let snapshot = provider.refresh(&ctx);
    assert_eq!(snapshot.error_category, None);
    assert_eq!(snapshot.provider_id, "opencode-go");
    assert_eq!(snapshot.display_name, "OpenCode Go");
    assert_eq!(snapshot.plan.as_deref(), Some("Go"));
    assert_eq!(http.authorizations(), vec!["Bearer sk-go-base"]);
}

#[test]
fn an_extra_opencode_go_row_without_a_saved_key_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(
        data.join(auth::AUTH_FILE),
        r#"{"opencode-go":{"type":"api","key":"sk-local"}}"#,
    )
    .unwrap();
    let http = Arc::new(RecordingHttp::new(GO_OK));
    let provider = OpenCodeProvider::with_parts(
        dir.path().to_path_buf(),
        dir.path().to_path_buf(),
        http.clone(),
    );
    let mut ctx = context(&data);
    ctx.config = Some(saved_account_config(
        "opencode-go",
        "opencode-go:work",
        "OpenCode Go (Work)",
        None,
    ));
    let snapshot = provider.refresh(&ctx);
    assert_eq!(snapshot.error_category, Some(ErrorCategory::NotLoggedIn));
    assert_eq!(snapshot.provider_id, "opencode-go:work");
    assert!(http.authorizations().is_empty());
}

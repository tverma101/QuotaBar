use super::cache::{cache_state, read_plugin_selection};
use quotabar_core::limits_export::{LimitsError, limits_from_snapshots};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const BIND_ADDR: &str = "127.0.0.1:6736";
const MAX_CONCURRENT_CONNECTIONS: usize = 16;
const HEAD_LIMIT: usize = 8192;
const PORT: u16 = 6736;
const CONNECTION_TIMEOUT: Duration = Duration::from_secs(5);
/// A busy rejection is a tiny loopback write; never let a stalled client hold
/// the accept loop for the full connection timeout.
const REJECT_WRITE_TIMEOUT: Duration = Duration::from_millis(250);

struct ConnectionLimiter {
    active: Arc<AtomicUsize>,
    max: usize,
}

struct ConnectionPermit {
    active: Arc<AtomicUsize>,
}

impl ConnectionLimiter {
    fn new(max: usize) -> Self {
        Self {
            active: Arc::new(AtomicUsize::new(0)),
            max,
        }
    }

    fn acquire(&self) -> Option<ConnectionPermit> {
        loop {
            let active = self.active.load(Ordering::Acquire);
            if active >= self.max {
                return None;
            }
            if self
                .active
                .compare_exchange(active, active + 1, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
            {
                return Some(ConnectionPermit {
                    active: Arc::clone(&self.active),
                });
            }
        }
    }

    #[cfg(test)]
    fn active_count(&self) -> usize {
        self.active.load(Ordering::Acquire)
    }
}

impl Drop for ConnectionPermit {
    fn drop(&mut self) {
        self.active.fetch_sub(1, Ordering::AcqRel);
    }
}

// ---------------------------------------------------------------------------
// HTTP server
// ---------------------------------------------------------------------------

pub fn start_server() {
    std::thread::spawn(|| {
        let listener = match TcpListener::bind(BIND_ADDR) {
            Ok(l) => {
                log::info!("local HTTP API listening on {}", BIND_ADDR);
                l
            }
            Err(e) => {
                log::warn!(
                    "failed to bind local HTTP API on {}: {} — feature disabled for this session",
                    BIND_ADDR,
                    e
                );
                return;
            }
        };

        let limiter = ConnectionLimiter::new(MAX_CONCURRENT_CONNECTIONS);
        for stream in listener.incoming() {
            match stream {
                Ok(mut stream) => {
                    let Some(permit) = limiter.acquire() else {
                        log::warn!(
                            "local HTTP API connection limit reached (max={})",
                            MAX_CONCURRENT_CONNECTIONS
                        );
                        let _ = stream.set_write_timeout(Some(REJECT_WRITE_TIMEOUT));
                        let _ = stream.write_all(response_service_unavailable().as_bytes());
                        let _ = stream.flush();
                        continue;
                    };
                    std::thread::spawn(move || handle_connection(stream, permit));
                }
                Err(e) => {
                    log::debug!("local HTTP API accept error: {}", e);
                    // Back off so a persistent accept failure cannot spin the CPU.
                    std::thread::sleep(Duration::from_millis(50));
                }
            }
        }
    });
}

fn handle_connection(mut stream: TcpStream, _permit: ConnectionPermit) {
    let _ = stream.set_write_timeout(Some(CONNECTION_TIMEOUT));

    // Authorization depends on the complete request head, not the first TCP
    // read (headers may be split across packets). Bound size and total time.
    let deadline = Instant::now() + CONNECTION_TIMEOUT;
    let Some(request) = read_request_head(|buf| {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(std::io::ErrorKind::TimedOut.into());
        }
        stream.set_read_timeout(Some(remaining))?;
        stream.read(buf)
    }) else {
        return;
    };

    if !request_is_allowed(&request, PORT) {
        let _ = stream.write_all(response_forbidden("browser_request_not_allowed").as_bytes());
        let _ = stream.flush();
        return;
    }

    // Parse request line: "METHOD /path HTTP/1.x\r\n..."
    let first_line = request.lines().next().unwrap_or("");
    let mut parts = first_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let raw_path = parts.next().unwrap_or("");

    // Strip query string and trailing slash (but keep root "/v1/usage" intact)
    let path = raw_path.split('?').next().unwrap_or(raw_path);
    let path = if path.len() > 1 {
        path.trim_end_matches('/')
    } else {
        path
    };

    let response = route(method, path, raw_path);
    let _ = stream.write_all(response.as_bytes());
    let _ = stream.flush();
}

/// Read only a bounded complete header. A split, oversized, non-UTF8 or
/// incomplete request must never be routed before its security headers arrive.
fn read_request_head(mut read: impl FnMut(&mut [u8]) -> std::io::Result<usize>) -> Option<String> {
    let mut head = Vec::with_capacity(HEAD_LIMIT);
    let mut buf = [0u8; 1024];
    while head.len() < HEAD_LIMIT {
        let limit = buf.len().min(HEAD_LIMIT - head.len());
        let n = read(&mut buf[..limit]).ok()?;
        if n == 0 {
            return None;
        }
        head.extend_from_slice(&buf[..n]);
        if let Some(end) = head.windows(4).position(|part| part == b"\r\n\r\n") {
            return String::from_utf8(head[..end].to_vec()).ok();
        }
    }
    None
}

/// Match the native macOS loopback server: no CORS, no browser cross-site
/// access and no non-local Host (even when Origin is absent, as in DNS
/// rebinding). Reject malformed or duplicate security headers.
fn request_is_allowed(request: &str, port: u16) -> bool {
    let mut lines = request.split("\r\n");
    let Some(request_line) = lines.next() else {
        return false;
    };
    if request_line.is_empty() || request_line.bytes().any(|b| b < 32 || b == 127) {
        return false;
    }
    let (mut host, mut origin, mut site) = (None, None, None);
    for line in lines {
        if line.is_empty() {
            break;
        }
        let Some((name, raw_value)) = line.split_once(':') else {
            return false;
        };
        if name.is_empty()
            || !name.bytes().all(|b| (33..=126).contains(&b))
            || raw_value.bytes().any(|b| (b < 32 && b != 9) || b == 127)
        {
            return false;
        }
        let value = raw_value.trim_matches([' ', '\t']);
        let slot = if name.eq_ignore_ascii_case("host") {
            &mut host
        } else if name.eq_ignore_ascii_case("origin") {
            &mut origin
        } else if name.eq_ignore_ascii_case("sec-fetch-site") {
            &mut site
        } else {
            continue;
        };
        if slot.replace(value).is_some() {
            return false;
        }
    }
    if !host.is_some_and(|value| is_loopback_authority(value, Some(port))) {
        return false;
    }
    if site.is_some_and(|value| value.eq_ignore_ascii_case("cross-site")) {
        return false;
    }
    if let Some(origin) = origin {
        let Some((scheme, authority)) = origin.split_once("://") else {
            return false;
        };
        if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
            return false;
        }
        if !is_loopback_authority(authority, None) {
            return false;
        }
    }
    true
}

fn is_loopback_authority(value: &str, expected_port: Option<u16>) -> bool {
    let lower = value.to_ascii_lowercase();
    for host in ["127.0.0.1", "localhost", "[::1]"] {
        if lower == host {
            return true;
        }
        let Some(raw_port) = lower
            .strip_prefix(host)
            .and_then(|suffix| suffix.strip_prefix(':'))
        else {
            continue;
        };
        if raw_port.is_empty() || !raw_port.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        let Ok(port) = raw_port.parse::<u16>() else {
            return false;
        };
        return port > 0 && expected_port.is_none_or(|expected| port == expected);
    }
    false
}

fn route(method: &str, path: &str, raw_path: &str) -> String {
    if path == "/v1/usage" {
        return match method {
            "GET" => handle_get_usage_collection(),
            "OPTIONS" => response_no_content(),
            _ => response_method_not_allowed(),
        };
    }

    if let Some(provider_id) = path.strip_prefix("/v1/usage/") {
        if !provider_id.is_empty() && !provider_id.contains('/') {
            return match method {
                "GET" => handle_get_usage_single(provider_id, family_requested(raw_path)),
                "OPTIONS" => response_no_content(),
                _ => response_method_not_allowed(),
            };
        }
    }

    if path == "/v1/limits" {
        return match method {
            "GET" => handle_get_limits(None),
            "OPTIONS" => response_no_content(),
            _ => response_method_not_allowed(),
        };
    }

    if let Some(provider_id) = path.strip_prefix("/v1/limits/") {
        if !provider_id.is_empty() && !provider_id.contains('/') {
            return match method {
                "GET" => handle_get_limits(Some(provider_id)),
                "OPTIONS" => response_no_content(),
                _ => response_method_not_allowed(),
            };
        }
    }

    if path == "/v1/history/quota" {
        return match method {
            "GET" => handle_get_history_quota(raw_path),
            "OPTIONS" => response_no_content(),
            _ => response_method_not_allowed(),
        };
    }

    if path == "/v1/history/daily" {
        return match method {
            "GET" => handle_get_history_daily(raw_path),
            "OPTIONS" => response_no_content(),
            _ => response_method_not_allowed(),
        };
    }

    if path == "/v1/insights" {
        return match method {
            "GET" => handle_get_insights(raw_path),
            "OPTIONS" => response_no_content(),
            _ => response_method_not_allowed(),
        };
    }

    response_not_found("not_found")
}

fn parse_limit_query(raw_path: &str, default: u32) -> u32 {
    let query = raw_path.split('?').nth(1).unwrap_or("");
    for part in query.split('&') {
        let mut kv = part.splitn(2, '=');
        if kv.next() == Some("limit") {
            if let Some(v) = kv.next() {
                if let Ok(n) = v.parse::<u32>() {
                    return n.clamp(1, 2000);
                }
            }
        }
    }
    default
}

fn cached_app_data_dir() -> std::path::PathBuf {
    cache_state()
        .lock()
        .expect("cache state poisoned")
        .app_data_dir
        .clone()
}

fn cache_location() -> (std::path::PathBuf, Vec<String>) {
    let state = cache_state().lock().expect("cache state poisoned");
    (state.app_data_dir.clone(), state.known_plugin_ids.clone())
}

fn handle_get_history_quota(raw_path: &str) -> String {
    let limit = parse_limit_query(raw_path, 80);
    let dir = cached_app_data_dir();
    if !quotabar_core::usage_history::persist_usage_history_enabled(&dir) {
        return response_json(200, "OK", "[]");
    }
    match quotabar_core::usage_history::list_recent(&dir, limit) {
        Ok(rows) => {
            let body = serde_json::to_string_pretty(&rows).unwrap_or_else(|_| "[]".to_string());
            response_json(200, "OK", &body)
        }
        Err(e) => {
            let body = json_error_body(&e.to_string());
            response_json(500, "Internal Server Error", &body)
        }
    }
}

fn handle_get_history_daily(raw_path: &str) -> String {
    let limit = parse_limit_query(raw_path, 120);
    let dir = cached_app_data_dir();
    if !quotabar_core::usage_history::persist_usage_history_enabled(&dir) {
        return response_json(200, "OK", "[]");
    }
    match quotabar_core::usage_daily::list_recent(&dir, limit, None) {
        Ok(rows) => {
            let body = serde_json::to_string_pretty(&rows).unwrap_or_else(|_| "[]".to_string());
            response_json(200, "OK", &body)
        }
        Err(e) => {
            let body = json_error_body(&e.to_string());
            response_json(500, "Internal Server Error", &body)
        }
    }
}

fn handle_get_insights(raw_path: &str) -> String {
    let limit = parse_limit_query(raw_path, 5);
    let dir = cached_app_data_dir();
    match quotabar_core::usage_history::insights_summary(&dir, limit) {
        Ok(summary) => {
            let body = serde_json::to_string_pretty(&summary).unwrap_or_else(|_| "{}".to_string());
            response_json(200, "OK", &body)
        }
        Err(e) => {
            let body = json_error_body(&e.to_string());
            response_json(500, "Internal Server Error", &body)
        }
    }
}

fn handle_get_usage_collection() -> String {
    // Read settings.json and serialize outside the cache lock so a local API
    // request cannot stall probe result caching.
    let (dir, known) = cache_location();
    let ids = read_plugin_selection(&dir).matching_ids(&known, None);
    let snapshots: Vec<_> = {
        let state = cache_state().lock().expect("cache state poisoned");
        ids.iter()
            .filter_map(|id| state.snapshots.get(id).cloned())
            .collect()
    };
    let body = serde_json::to_string_pretty(&snapshots).unwrap_or_else(|_| "[]".to_string());
    response_json(200, "OK", &body)
}

fn family_requested(raw_path: &str) -> bool {
    raw_path.split_once('?').is_some_and(|(_, query)| query.split('&').any(|item| item == "scope=family"))
}

fn handle_get_usage_single(provider_id: &str, family: bool) -> String {
    let provider_id = if provider_id == "antigravity-cli" { "antigravity" } else { provider_id };
    let (dir, known) = cache_location();
    let ids = read_plugin_selection(&dir).matching_ids(&known, Some(provider_id));
    if ids.is_empty() || (!family && !ids.iter().any(|id| id == provider_id)) {
        return response_not_found("provider_not_found");
    }
    if family {
        let snapshots: Vec<_> = {
            let state = cache_state().lock().expect("cache state poisoned");
            ids.iter()
                .filter_map(|id| state.snapshots.get(id).cloned())
                .collect()
        };
        let body = serde_json::to_string_pretty(&snapshots).unwrap_or_else(|_| "[]".to_string());
        return response_json(200, "OK", &body);
    }

    let snapshot = {
        let state = cache_state().lock().expect("cache state poisoned");
        state.snapshots.get(provider_id).cloned()
    };
    match snapshot {
        Some(snapshot) => {
            let body = serde_json::to_string_pretty(&snapshot).unwrap_or_else(|_| "{}".to_string());
            response_json(200, "OK", &body)
        }
        None => response_no_content(),
    }
}

fn handle_get_limits(provider_id: Option<&str>) -> String {
    let (dir, known) = cache_location();
    let ids = read_plugin_selection(&dir).matching_ids(&known, provider_id);
    if provider_id.is_some() && ids.is_empty() {
        return response_not_found("provider_not_found");
    }
    let (snapshots, errors) = {
        let state = cache_state().lock().expect("cache state poisoned");
        let snapshots: Vec<_> = ids
            .iter()
            .filter_map(|id| state.snapshots.get(id).cloned())
            .collect();
        let errors: Vec<LimitsError> = ids
            .iter()
            .filter(|id| state.failed_providers.contains(*id))
            .map(|id| LimitsError {
                provider_id: id.clone(),
                message: "Last refresh failed.".into(),
            })
            .collect();
        (snapshots, errors)
    };
    let doc = limits_from_snapshots(snapshots.iter(), errors, chrono::Utc::now());
    let body = serde_json::to_string_pretty(&doc).unwrap_or_else(|_| "{}".to_string());
    response_json(200, "OK", &body)
}

// ---------------------------------------------------------------------------
// HTTP response builders
// ---------------------------------------------------------------------------

fn json_error_body(message: &str) -> String {
    serde_json::json!({ "error": message }).to_string()
}

fn response_json(status: u16, reason: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {} {}\r\nConnection: close\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\n\r\n{}",
        status,
        reason,
        body.len(),
        body,
    )
}

fn response_no_content() -> String {
    "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n".to_string()
}

fn response_forbidden(error_code: &str) -> String {
    let body = json_error_body(error_code);
    response_json(403, "Forbidden", &body)
}

fn response_not_found(error_code: &str) -> String {
    let body = json_error_body(error_code);
    response_json(404, "Not Found", &body)
}

fn response_method_not_allowed() -> String {
    let body = r#"{"error":"method_not_allowed"}"#;
    response_json(405, "Method Not Allowed", body)
}

fn response_service_unavailable() -> String {
    let body = r#"{"error":"server_busy"}"#;
    response_json(503, "Service Unavailable", body)
}

#[cfg(test)]
mod tests {
    use super::super::cache::{CachedPluginSnapshot, cache_state};
    use super::*;
    use serial_test::serial;

    fn make_snapshot(id: &str, name: &str) -> CachedPluginSnapshot {
        CachedPluginSnapshot {
            provider_id: id.to_string(),
            display_name: name.to_string(),
            plan: Some("Pro".to_string()),
            warning: None,
            lines: vec![],
            fetched_at: "2026-03-26T08:15:30Z".to_string(),
        }
    }

    #[test]
    fn route_get_history_quota_returns_200() {
        let resp = route("GET", "/v1/history/quota", "/v1/history/quota");
        assert!(resp.starts_with("HTTP/1.1 200"));
    }

    #[test]
    fn route_get_history_daily_returns_200() {
        let resp = route("GET", "/v1/history/daily", "/v1/history/daily?limit=50");
        assert!(resp.starts_with("HTTP/1.1 200"));
    }

    #[test]
    fn route_get_insights_returns_200() {
        let resp = route("GET", "/v1/insights", "/v1/insights?limit=5");
        assert!(resp.starts_with("HTTP/1.1 200"));
    }

    #[test]
    fn route_get_usage_returns_200() {
        let resp = route("GET", "/v1/usage", "/v1/usage");
        assert!(resp.starts_with("HTTP/1.1 200"));
    }

    #[test]
    fn route_get_limits_returns_200() {
        let resp = route("GET", "/v1/limits", "/v1/limits");
        assert!(resp.starts_with("HTTP/1.1 200"));
        assert!(resp.contains("quotabar.limits.v1"));
    }

    #[test]
    fn route_unknown_path_returns_404() {
        let resp = route("GET", "/v2/something", "/v2/something");
        assert!(resp.starts_with("HTTP/1.1 404"));
    }

    #[test]
    fn route_post_returns_405() {
        let resp = route("POST", "/v1/usage", "/v1/usage");
        assert!(resp.starts_with("HTTP/1.1 405"));
    }

    #[test]
    fn route_options_returns_204() {
        let resp = route("OPTIONS", "/v1/usage", "/v1/usage");
        assert!(resp.starts_with("HTTP/1.1 204"));
        assert!(!resp.contains("Access-Control-Allow-Origin"));
    }

    #[test]
    #[serial]
    fn route_unknown_provider_returns_404() {
        {
            let mut state = cache_state().lock().unwrap();
            state.known_plugin_ids = vec!["claude".to_string()];
            state.snapshots.clear();
        }

        let resp = route("GET", "/v1/usage/nonexistent", "/v1/usage/nonexistent");
        assert!(resp.starts_with("HTTP/1.1 404"));
        assert!(resp.contains("provider_not_found"));
    }

    #[test]
    #[serial]
    fn route_known_uncached_provider_returns_204() {
        {
            let mut state = cache_state().lock().unwrap();
            state.known_plugin_ids = vec!["claude".to_string()];
            state.snapshots.clear();
        }

        let resp = route("GET", "/v1/usage/claude", "/v1/usage/claude");
        assert!(resp.starts_with("HTTP/1.1 204"));
    }

    #[test]
    #[serial]
    fn route_known_cached_provider_returns_200() {
        {
            let mut state = cache_state().lock().unwrap();
            state.known_plugin_ids = vec!["claude".to_string()];
            state
                .snapshots
                .insert("claude".to_string(), make_snapshot("claude", "Claude"));
        }

        let resp = route("GET", "/v1/usage/claude", "/v1/usage/claude");
        assert!(resp.starts_with("HTTP/1.1 200"));
        assert!(resp.contains("fetchedAt"));
    }

    #[test]
    #[serial]
    fn family_limits_preserve_last_good_data_and_report_refresh_failures() {
        let dir = std::env::temp_dir().join(format!("quotabar-api-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("settings.json"), r#"{
            "plugins": {
                "providerInstances": {
                    "codex:work": { "baseProviderId": "codex", "label": "Work" },
                    "codex:personal": { "baseProviderId": "codex", "label": "Personal" }
                },
                "disabled": ["codex:work"]
            }
        }"#).unwrap();
        super::super::cache::init(&dir, vec!["codex".into()]);
        cache_state().lock().unwrap().snapshots.insert(
            "codex:work".to_string(), make_snapshot("codex:work", "Codex (Work)"),
        );
        super::super::cache::record_probe_failure("codex:work");
        super::super::cache::record_probe_failure("codex:personal");

        let legacy = route("GET", "/v1/usage/codex", "/v1/usage/codex");
        assert!(legacy.starts_with("HTTP/1.1 204"));
        let scoped = route("GET", "/v1/usage/codex", "/v1/usage/codex?scope=family");
        assert_eq!(parse_body(&scoped)[0]["providerId"], "codex:work");
        let family = route("GET", "/v1/limits/codex", "/v1/limits/codex");
        let limits = parse_body(&family);
        assert_eq!(limits["providers"]["codex:work"]["displayName"], "Codex (Work)");
        assert_eq!(limits["errors"].as_array().unwrap().len(), 2);
        let exact = route("GET", "/v1/limits/codex:personal", "/v1/limits/codex:personal");
        let limits = parse_body(&exact);
        assert!(limits["providers"].as_object().unwrap().is_empty());
        assert_eq!(limits["errors"][0]["providerId"], "codex:personal");

        super::super::cache::init(std::path::Path::new(""), vec![]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    fn parse_body(response: &str) -> serde_json::Value {
        serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap()
    }

    #[test]
    fn route_options_on_provider_returns_204() {
        let resp = route("OPTIONS", "/v1/usage/claude", "/v1/usage/claude");
        assert!(resp.starts_with("HTTP/1.1 204"));
    }

    #[test]
    fn response_json_omits_cors_headers() {
        let resp = response_json(200, "OK", "[]");
        assert!(!resp.contains("Access-Control-Allow-Origin"));
        assert!(resp.contains("Content-Type: application/json; charset=utf-8"));
    }

    #[test]
    fn request_policy_blocks_sec_fetch_site() {
        let req =
            "GET /v1/usage HTTP/1.1\r\nHost: 127.0.0.1:6736\r\nSec-Fetch-Site: cross-site\r\n\r\n";
        assert!(!request_is_allowed(req, PORT));
    }

    #[test]
    fn request_policy_blocks_foreign_origin() {
        let req =
            "GET /v1/usage HTTP/1.1\r\nHost: 127.0.0.1:6736\r\nOrigin: https://evil.example\r\n\r\n";
        assert!(!request_is_allowed(req, PORT));
    }

    #[test]
    fn request_policy_allows_curl_like_request() {
        let req = "GET /v1/usage HTTP/1.1\r\nHost: 127.0.0.1:6736\r\nUser-Agent: curl/8.5.0\r\n\r\n";
        assert!(request_is_allowed(req, PORT));
    }

    #[test]
    fn request_policy_allows_loopback_origin() {
        let req =
            "GET /v1/usage HTTP/1.1\r\nHost: 127.0.0.1:6736\r\nOrigin: http://127.0.0.1:3000\r\n\r\n";
        assert!(request_is_allowed(req, PORT));
    }

    #[test]
    fn request_policy_blocks_loopback_prefixed_foreign_origin() {
        for origin in [
            "http://localhost.evil.example",
            "http://127.0.0.1.evil.example",
            "http://127.0.0.1@evil.example",
        ] {
            let req =
                format!("GET /v1/usage HTTP/1.1\r\nHost: 127.0.0.1:6736\r\nOrigin: {origin}\r\n\r\n");
            assert!(
                !request_is_allowed(&req, PORT),
                "foreign origin with loopback prefix should be blocked: {origin}"
            );
        }
    }

    #[test]
    fn request_policy_allows_ipv6_loopback_origin() {
        let req = "GET /v1/usage HTTP/1.1\r\nHost: 127.0.0.1:6736\r\nOrigin: http://[::1]:3000\r\n\r\n";
        assert!(request_is_allowed(req, PORT));
    }

    #[test]
    fn request_policy_rejects_nonlocal_missing_duplicate_or_malformed_host() {
        for headers in [
            "User-Agent: curl",
            "Host: example.invalid:6736",
            "Host: localhost.example.invalid",
            "Host: localhost@evil.invalid",
            "Host: 127.0.0.1:9999",
            "Host: localhost:0",
            "Host: localhost:99999",
            "Host: localhost:6736/path",
            "Host : localhost:6736",
            "Host: localhost:6736\r\nhost: example.invalid",
        ] {
            let req = format!("GET /v1/usage HTTP/1.1\r\n{headers}");
            assert!(!request_is_allowed(&req, PORT), "{headers}");
        }
        for host in [
            "127.0.0.1:6736",
            "localhost",
            "LOCALHOST:6736",
            "[::1]:6736",
        ] {
            let req = format!("GET /v1/usage HTTP/1.1\r\nHost: {host}");
            assert!(request_is_allowed(&req, PORT), "{host}");
        }
    }

    #[test]
    fn request_policy_rejects_ambiguous_or_invalid_browser_headers() {
        for header in [
            "Origin: null",
            "Origin:",
            "Origin: http://[::1]:3000/path",
            "Origin: http://localhost:3000\r\nOrigin: https://example.invalid",
            "Sec-Fetch-Site: same-origin\r\nsec-fetch-site: cross-site",
            "Origin: http://localhost\nHost: localhost",
        ] {
            let req = format!("GET /v1/usage HTTP/1.1\r\nHost: localhost:6736\r\n{header}");
            assert!(!request_is_allowed(&req, PORT), "{header}");
        }
    }

    #[test]
    fn reads_complete_split_head_before_policy_and_rejects_truncated_or_oversized() {
        let mut chunks = [
            &b"GET /v1/usage HTTP/1.1\r\nHost: localhost:6736\r\n"[..],
            &b"Origin: https://example.invalid\r\n\r"[..],
            &b"\n"[..],
        ]
        .into_iter();
        let head = read_request_head(|buf| {
            let chunk = chunks.next().unwrap_or_default();
            buf[..chunk.len()].copy_from_slice(chunk);
            Ok(chunk.len())
        })
        .expect("complete split head");
        assert!(!request_is_allowed(&head, PORT));
        let mut incomplete = std::io::Cursor::new(b"GET /v1/usage HTTP/1.1\r\nHost: localhost:6736");
        assert!(read_request_head(|buf| incomplete.read(buf)).is_none());
        let oversized = vec![b'x'; HEAD_LIMIT + 1];
        let mut oversized = std::io::Cursor::new(oversized);
        assert!(read_request_head(|buf| oversized.read(buf)).is_none());
    }

    #[test]
    fn connection_checks_complete_head_before_routing() {
        fn request(chunks: &[&[u8]]) -> String {
            let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
            let address = listener.local_addr().unwrap();
            let server = std::thread::spawn(move || {
                let (stream, _) = listener.accept().unwrap();
                handle_connection(stream, ConnectionLimiter::new(1).acquire().unwrap());
            });
            let mut client = TcpStream::connect(address).unwrap();
            client.set_read_timeout(Some(CONNECTION_TIMEOUT)).unwrap();
            for (index, part) in chunks.iter().enumerate() {
                client.write_all(part).unwrap();
                // Encourage separate reads; the deterministic fragmented-read test
                // above also covers split boundaries regardless of TCP coalescing.
                if index + 1 < chunks.len() {
                    std::thread::sleep(Duration::from_millis(30));
                }
            }
            let mut response = String::new();
            client.read_to_string(&mut response).unwrap();
            server.join().unwrap();
            response
        }

        // The known-invalid route requires no cached user state, and returns 404
        // only if the native HTTP request reached the router.
        let native = request(&[b"GET /v2/nonexistent HTTP/1.1\r\nHost: localhost:6736\r\n\r\n"]);
        assert!(native.starts_with("HTTP/1.1 404"));
        assert!(!native.contains("Access-Control-Allow-Origin"));
        let foreign_host =
            request(&[b"GET /v2/nonexistent HTTP/1.1\r\nHost: example.invalid:6736\r\n\r\n"]);
        assert!(foreign_host.starts_with("HTTP/1.1 403"));
        let split_origin = request(&[
            b"GET /v2/nonexistent HTTP/1.1\r\nHost: localhost:6736\r\n",
            b"Origin: https://example.invalid\r\n\r\n",
        ]);
        assert!(split_origin.starts_with("HTTP/1.1 403"));
        assert!(!split_origin.contains("Access-Control-Allow-Origin"));
    }

    #[test]
    fn connection_limiter_rejects_above_capacity_and_releases_on_drop() {
        let limiter = ConnectionLimiter::new(2);
        let first = limiter.acquire().expect("first permit");
        let second = limiter.acquire().expect("second permit");

        assert!(limiter.acquire().is_none());
        assert_eq!(limiter.active_count(), 2);

        drop(first);

        let third = limiter.acquire().expect("permit after release");
        assert_eq!(limiter.active_count(), 2);

        drop(second);
        drop(third);
        assert_eq!(limiter.active_count(), 0);
    }

    #[test]
    fn response_service_unavailable_returns_503_json() {
        let resp = response_service_unavailable();

        assert!(resp.starts_with("HTTP/1.1 503"));
        assert!(resp.contains(r#""error":"server_busy""#));
        assert!(!resp.contains("Access-Control-Allow-Origin"));
    }

    #[test]
    fn json_error_body_escapes_quotes_and_newlines() {
        let body = json_error_body("bad\"quote\nline");
        let parsed: serde_json::Value = serde_json::from_str(&body).expect("valid json");
        assert_eq!(parsed["error"], "bad\"quote\nline");
    }

}

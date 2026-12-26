//! Real two-process proof for the shared pricing cache: two OS processes start a pricing refresh
//! over one cache directory while a local HTTP server holds each response long enough for an
//! unlocked race to overlap. The server counts the requests that actually cross the wire.

use quotabar_engine::http;
use quotabar_engine::pricing::{PricingStore, SourceId, StoreConfig};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const SOURCES: [&str; 4] = ["openrouter", "litellm", "models_dev", "supplement"];

fn feed_for(path: &str) -> &'static str {
    if path.starts_with("litellm") {
        r#"{"fetched-model": {"input_cost_per_token": 5e-06, "output_cost_per_token": 1e-05, "cache_read_input_token_cost": 5e-07}}"#
    } else if path.starts_with("models_dev") {
        r#"{"xai": {"models": {"fetched-dev-model": {"cost": {"input": 1, "output": 2, "cache_read": 0.2}}}}}"#
    } else if path.starts_with("openrouter") {
        r#"{"data": [{"id": "example/fetched-openrouter-model", "pricing": {"prompt": "0.000007", "completion": "0.00002"}}], "total_count": 1, "links": {"next": null}}"#
    } else {
        r#"{"pricing": {"auto": {"input_per_million": 9.0, "output_per_million": 9.0}}, "fast_multipliers": {}, "alias_rules": []}"#
    }
}

fn request_path(line: &str) -> String {
    line.split_whitespace()
        .nth(1)
        .and_then(|target| target.split('?').next())
        .map(|path| path.trim_start_matches('/').to_string())
        .unwrap_or_default()
}

fn serve(listener: TcpListener, stop: Arc<AtomicBool>, requests: Arc<Mutex<Vec<String>>>) {
    listener.set_nonblocking(true).unwrap();
    while !stop.load(Ordering::SeqCst) {
        let mut stream = match listener.accept() {
            Ok((stream, _)) => stream,
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(5));
                continue;
            }
            Err(_) => break,
        };
        let _ = stream.set_nonblocking(false);
        let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
        let mut bytes = Vec::new();
        let mut chunk = [0u8; 1024];
        loop {
            match stream.read(&mut chunk) {
                Ok(0) => break,
                Ok(count) => {
                    bytes.extend_from_slice(&chunk[..count]);
                    if bytes.windows(4).any(|window| window == b"\r\n\r\n") {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
        let first_line = String::from_utf8_lossy(&bytes)
            .lines()
            .next()
            .unwrap_or_default()
            .to_string();
        if first_line.is_empty() {
            continue;
        }
        let path = request_path(&first_line);
        requests.lock().unwrap().push(first_line);
        let body = feed_for(&path);
        // Hold each response so a second process racing without the lock overlaps this fetch.
        thread::sleep(Duration::from_millis(180));
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        );
        let _ = stream.write_all(response.as_bytes());
        let _ = stream.flush();
    }
}

fn wait_for_child(child: &mut Child, timeout: Duration, role: &str) {
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            assert!(status.success(), "child {role} failed with {status}");
            return;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            panic!("child {role} timed out");
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// Child entry point: when `QB_PRICING_CHILD` is absent this returns immediately during the
/// normal test run. The parent re-executes this test binary with the variable set.
#[test]
fn pricing_lock_child() {
    let Ok(role) = std::env::var("QB_PRICING_CHILD") else {
        return;
    };
    let cache_dir = PathBuf::from(std::env::var("QB_CACHE_DIR").unwrap());
    let port: u16 = std::env::var("QB_PORT").unwrap().parse().unwrap();
    let ready = PathBuf::from(std::env::var("QB_READY").unwrap());
    let start = PathBuf::from(std::env::var("QB_START").unwrap());
    let output = PathBuf::from(std::env::var("QB_OUTPUT").unwrap());

    std::fs::write(&ready, b"ready").unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !start.exists() {
        assert!(Instant::now() < deadline, "start gate did not open");
        thread::sleep(Duration::from_millis(5));
    }

    // Isolate the test process from any real app proxy configuration.
    quotabar_engine::paths::configure(quotabar_engine::paths::Paths {
        home: cache_dir.join("fixture-home"),
        app_data: cache_dir.join("fixture-app-data"),
    });
    let base = format!("http://127.0.0.1:{port}");
    let store = PricingStore::new(StoreConfig {
        http: http::shared(),
        cache_dir: Some(cache_dir),
        now: Arc::new(quotabar_engine::context::now_timestamp),
        source_urls: HashMap::from([
            (SourceId::OpenRouter, format!("{base}/openrouter")),
            (SourceId::Litellm, format!("{base}/litellm")),
            (SourceId::ModelsDev, format!("{base}/models_dev")),
            (SourceId::Supplement, format!("{base}/supplement")),
        ]),
        bundled: Arc::new(|_| None),
    });
    store.refresh_now();
    let pricing = store.current(true);
    let result = json!({
        "role": role,
        "input": pricing.resolve("fetched-model").map(|rates| rates.input_per_million),
        "devInput": pricing.resolve("fetched-dev-model").map(|rates| rates.input_per_million),
        "openRouterInput": pricing.resolve("example/fetched-openrouter-model").map(|rates| rates.input_per_million),
        "status": store.status(),
    });
    std::fs::write(output, serde_json::to_vec(&result).unwrap()).unwrap();
}

#[test]
fn pricing_lock_serializes_two_os_processes_and_writes_shared_state() {
    let cache = tempfile::tempdir().unwrap();
    let gate = tempfile::tempdir().unwrap();
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let port = listener.local_addr().unwrap().port();
    let stop = Arc::new(AtomicBool::new(false));
    let requests = Arc::new(Mutex::new(Vec::new()));
    let server = {
        let stop = Arc::clone(&stop);
        let requests = Arc::clone(&requests);
        thread::spawn(move || serve(listener, stop, requests))
    };
    let exe = std::env::current_exe().unwrap();
    let mut children = Vec::new();
    for role in ["a", "b"] {
        let ready = gate.path().join(format!("{role}.ready"));
        let output = gate.path().join(format!("{role}.out"));
        let child = Command::new(&exe)
            .arg("pricing_lock_child")
            .arg("--exact")
            .arg("--nocapture")
            // No ambient HTTP or system proxy may redirect the loopback fixture.
            .env("NO_PROXY", "*")
            .env("no_proxy", "*")
            .env_remove("HTTP_PROXY")
            .env_remove("http_proxy")
            .env_remove("HTTPS_PROXY")
            .env_remove("https_proxy")
            .env_remove("ALL_PROXY")
            .env_remove("all_proxy")
            .env("QB_PRICING_CHILD", role)
            .env("QB_CACHE_DIR", cache.path())
            .env("QB_PORT", port.to_string())
            .env("QB_READY", &ready)
            .env("QB_START", gate.path().join("start"))
            .env("QB_OUTPUT", &output)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        children.push((role, child, ready, output));
    }

    let deadline = Instant::now() + Duration::from_secs(10);
    for (_, _, ready, _) in &children {
        while !ready.exists() {
            assert!(Instant::now() < deadline, "child did not become ready");
            thread::sleep(Duration::from_millis(5));
        }
    }
    std::fs::write(gate.path().join("start"), b"go").unwrap();

    for (role, child, _, output) in &mut children {
        wait_for_child(child, Duration::from_secs(15), role);
        assert!(output.exists(), "child {role} did not write its result");
    }
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();

    let requests = requests.lock().unwrap();
    assert_eq!(
        requests.len(),
        4,
        "two OS processes must produce one wire request per feed; got {requests:?}"
    );
    for source in SOURCES {
        assert_eq!(
            requests
                .iter()
                .filter(|line| request_path(line) == source)
                .count(),
            1,
            "expected exactly one {source} request; got {requests:?}"
        );
    }
    drop(requests);

    for file in [
        "openrouter.json",
        "litellm.json",
        "models_dev.json",
        "supplement.json",
    ] {
        assert!(
            cache.path().join(file).exists(),
            "missing shared cache file {file}"
        );
    }
    let state: Value =
        serde_json::from_slice(&std::fs::read(cache.path().join("state.json")).unwrap()).unwrap();
    let entries = state.as_array().unwrap();
    assert_eq!(
        entries.len(),
        8,
        "state.json must keep all four source states"
    );
    for source in SOURCES {
        assert!(
            entries
                .iter()
                .step_by(2)
                .any(|entry| entry.as_str() == Some(source)),
            "state.json is missing {source}: {state}"
        );
    }

    for (role, _, _, output) in &children {
        let result: Value = serde_json::from_slice(&std::fs::read(output).unwrap()).unwrap();
        assert_eq!(result["role"], *role);
        assert_eq!(result["input"].as_f64(), Some(5.0));
        assert_eq!(result["devInput"].as_f64(), Some(1.0));
        assert_eq!(result["openRouterInput"].as_f64(), Some(7.0));
        assert_eq!(result["status"]["loaded"].as_bool(), Some(true));
    }
}

//! Shared process isolation, local-proxy and fixture helpers for provider tests.

use super::*;
use crate::provider_accounts;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::Path;
use std::process::{Command, Output};
use std::thread;

/// Build a child command that runs one process-isolated rollout case.
pub(super) fn isolated_command(
    module: &str,
    test: &str,
    root_env: &str,
    root: &Path,
    selection: Option<&str>,
) -> Command {
    let mut command = Command::new(std::env::current_exe().unwrap());
    command.args([
        "--exact",
        &format!("engine_bridge::{module}::{test}"),
        "--nocapture",
        "--test-threads=1",
    ]);
    command.env(root_env, root);
    if let Some(selection) = selection {
        command.env(PROVIDERS_ENV, selection);
    } else {
        command.env_remove(PROVIDERS_ENV);
    }
    command
}

/// Assert that a child case succeeded and reached its completion marker.
pub(super) fn assert_case_output(output: &Output, selection: Option<&str>, completion: &str) {
    assert!(
        output.status.success(),
        "selection {selection:?}\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).contains(completion),
        "selection {selection:?}"
    );
}

/// Run a child case and assert that it reached its completion marker.
pub(super) fn run_isolated_case(
    module: &str,
    test: &str,
    root_env: &str,
    root: &Path,
    selection: Option<&str>,
    completion: &str,
) {
    let output = isolated_command(module, test, root_env, root, selection)
        .output()
        .unwrap();
    assert_case_output(&output, selection, completion);
}

pub(super) fn account(data: &Path, instance: &str) -> ProviderAccountContext {
    let saved = provider_accounts::get_account(data, instance)
        .unwrap()
        .unwrap();
    ProviderAccountContext {
        instance_id: saved.instance_id,
        base_provider_id: saved.base_provider_id,
        label: saved.label,
        credential: (!saved.credential.is_empty()).then_some(saved.credential),
        codex_home: saved.codex_home,
        store_path: Some(provider_accounts::store_path(data)),
    }
}

fn read_headers(stream: &mut TcpStream) -> String {
    stream
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let mut bytes = Vec::new();
    let mut buffer = [0; 1024];
    while !bytes.ends_with(b"\r\n\r\n") {
        let count = stream.read(&mut buffer).unwrap();
        assert!(count > 0, "proxy request ended before its headers");
        bytes.extend_from_slice(&buffer[..count]);
        assert!(bytes.len() < 8192);
    }
    String::from_utf8(bytes).unwrap()
}

/// Bind a local proxy on loopback and point the engine HTTP client at it.
pub(super) fn local_proxy() -> TcpListener {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = listener.local_addr().unwrap();
    // Use the same production HTTP policy as configure_once, without reading real proxy config.
    assert!(quotabar_engine::http::configure_plugin_host(Some(
        reqwest::Proxy::all(format!("http://{address}")).unwrap()
    )));
    listener
}

/// Reject the expected CONNECT tunnels so no TLS or provider request opens.
pub(super) fn reject_tunnels(
    listener: TcpListener,
    host: &'static str,
    expected_requests: usize,
    forbidden_secret: &'static str,
) -> thread::JoinHandle<()> {
    let expected = format!("CONNECT {host}:443 HTTP/1.1\r\n");
    thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        for _ in 0..expected_requests {
            let mut stream = loop {
                match listener.accept() {
                    Ok((stream, _)) => break stream,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        assert!(
                            Instant::now() < deadline,
                            "missing production proxy request"
                        );
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(error) => panic!("proxy accept failed: {error}"),
                }
            };
            // Windows accepted sockets inherit the non-blocking mode of the listener.
            stream.set_nonblocking(false).unwrap();
            let headers = read_headers(&mut stream);
            assert!(headers.starts_with(&expected));
            assert!(!headers.contains(forbidden_secret));
            stream
                .write_all(
                    b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                )
                .unwrap();
        }
    })
}

pub(super) fn assert_no_extra_connection(listener: &TcpListener) {
    listener.set_nonblocking(true).unwrap();
    assert!(
        matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
    );
}

pub(super) fn json_contains(value: &serde_json::Value, text: &str) -> bool {
    match value {
        serde_json::Value::String(value) => value.contains(text),
        serde_json::Value::Array(values) => values.iter().any(|value| json_contains(value, text)),
        serde_json::Value::Object(values) => {
            values.values().any(|value| json_contains(value, text))
        }
        _ => false,
    }
}

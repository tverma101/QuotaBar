//! Test one-time process configuration without changing the parent test runner's state.

use quotabar_engine::context::CancelToken;
use quotabar_engine::{http, paths};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::process::Command;
use std::thread;
use std::time::{Duration, Instant};

#[test]
fn first_configuration_or_client_use_freezes_transport() {
    for case in ["host-first", "native-first"] {
        let output = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "configuration_child", "--nocapture"])
            .env("QUOTABAR_HTTP_TEST_CASE", case)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{case}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

#[test]
fn configuration_child() {
    let Ok(case) = std::env::var("QUOTABAR_HTTP_TEST_CASE") else {
        return;
    };
    let directory = tempfile::tempdir().unwrap();
    paths::configure(paths::Paths {
        home: directory.path().to_path_buf(),
        app_data: directory.path().join("data"),
    });
    match case.as_str() {
        "host-first" => assert_public_host_client(),
        "native-first" => {
            let _ = http::shared();
        }
        _ => panic!("unexpected fixture case"),
    }
    let _ = http::shared();
    assert!(
        !http::configure_plugin_host(None),
        "late host configuration must be rejected"
    );
}

fn assert_public_host_client() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let proxy = reqwest::Proxy::all(format!("http://{}", listener.local_addr().unwrap())).unwrap();
    assert!(http::configure_plugin_host(Some(proxy)));
    let server_listener = listener.try_clone().unwrap();
    let server = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut stream = loop {
            match server_listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(
                        Instant::now() < deadline,
                        "configured proxy was not contacted"
                    );
                    thread::sleep(Duration::from_millis(5));
                }
                Err(error) => panic!("proxy accept failed: {error}"),
            }
        };
        stream
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let mut headers = Vec::new();
        let mut buffer = [0; 1024];
        while !headers.windows(4).any(|part| part == b"\r\n\r\n") {
            let count = stream.read(&mut buffer).unwrap();
            assert!(count > 0 && headers.len() < 8192);
            headers.extend_from_slice(&buffer[..count]);
        }
        stream.write_all(b"HTTP/1.1 302 Found\r\nLocation: http://quotabar-fixture.invalid/redirect\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
        String::from_utf8(headers).unwrap()
    });
    let response = http::shared()
        .send(
            &http::Request::get("http://quotabar-fixture.invalid/start")
                .timeout(Duration::from_secs(2)),
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(response.status, 302);
    assert!(server
        .join()
        .unwrap()
        .starts_with("GET http://quotabar-fixture.invalid/start HTTP/1.1"));
    assert!(matches!(listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock));
}

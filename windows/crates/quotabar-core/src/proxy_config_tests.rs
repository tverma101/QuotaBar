use super::*;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::thread;
use std::time::{Duration, Instant};

fn write(path: &Path, contents: &str) {
    std::fs::write(path, contents).unwrap();
}

#[test]
fn legacy_proxy_survives_missing_disabled_invalid_and_unreadable_primary() {
    let directory = tempfile::tempdir().unwrap();
    let primary = directory.path().join("primary.json");
    let legacy = directory.path().join("legacy.json");
    let paths = [primary.clone(), legacy.clone()];
    write(
        &legacy,
        r#"{"proxy":{"enabled":true,"url":"http://127.0.0.1:12345"}}"#,
    );
    assert!(resolve_proxy_paths(&paths).is_some());
    for contents in [
        "{}",
        "not JSON",
        r#"{"proxy":{"enabled":false,"url":"http://disabled.invalid"}}"#,
        r#"{"proxy":{"enabled":true,"url":"http://[invalid"}}"#,
        r#"{"proxy":{"enabled":true}}"#,
    ] {
        write(&primary, contents);
        assert!(
            resolve_proxy_paths(&paths).is_some(),
            "legacy fallback failed for {contents}"
        );
    }
    std::fs::remove_file(&primary).unwrap();
    std::fs::create_dir(&primary).unwrap();
    assert!(
        resolve_proxy_paths(&paths).is_some(),
        "an unreadable primary must allow legacy fallback"
    );
    std::fs::remove_file(&legacy).unwrap();
    assert!(resolve_proxy_paths(&paths).is_none());
}

#[test]
fn primary_proxy_wins_on_the_wire_and_loopback_bypasses_it() {
    let directory = tempfile::tempdir().unwrap();
    let primary = directory.path().join("primary.json");
    let legacy = directory.path().join("legacy.json");
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let legacy_listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    legacy_listener.set_nonblocking(true).unwrap();
    for (path, address) in [
        (&primary, listener.local_addr().unwrap()),
        (&legacy, legacy_listener.local_addr().unwrap()),
    ] {
        write(
            path,
            &format!(r#"{{"proxy":{{"enabled":true,"url":"http://{address}"}}}}"#),
        );
    }
    let proxy = resolve_proxy_paths(&[primary, legacy]).unwrap();
    let server_listener = listener.try_clone().unwrap();
    let server = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut stream = loop {
            match server_listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(Instant::now() < deadline, "primary proxy was not contacted");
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
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            .unwrap();
        String::from_utf8(headers).unwrap()
    });
    let client = reqwest::blocking::Client::builder()
        .no_proxy()
        .proxy(proxy.proxy)
        .timeout(Duration::from_secs(3))
        .build()
        .unwrap();
    assert_eq!(
        client
            .get("http://quotabar-fixture.invalid/legacy-control")
            .send()
            .unwrap()
            .text()
            .unwrap(),
        "ok"
    );
    assert!(server
        .join()
        .unwrap()
        .starts_with("GET http://quotabar-fixture.invalid/legacy-control HTTP/1.1"));
    assert!(
        matches!(legacy_listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock)
    );

    // A refused loopback origin must not turn into a successful response from either proxy.
    let origin = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = origin.local_addr().unwrap();
    drop(origin);
    assert!(client
        .get(format!("http://{address}/direct"))
        .send()
        .is_err());
    assert!(matches!(listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock));
}

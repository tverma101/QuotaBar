use super::*;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc;
use std::thread;
use std::time::Instant;

// Exercise ReqwestClient::send on an isolated local server. Do not read the
// user's proxy config or allow system proxy settings to redirect test traffic.
fn fixture_client() -> ReqwestClient {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();
    let client = {
        let _guard = runtime.enter();
        super::transport::Config::PluginHost { proxy: None }
            .builder(reqwest::Client::builder().no_proxy(), false)
            .build()
            .unwrap()
    };
    ReqwestClient {
        runtime,
        client: Ok(client),
        insecure_loopback: Err(HttpError::Transport(
            "Fixture TLS client is disabled.".into(),
        )),
    }
}

pub(super) fn accept_fixture(listener: &TcpListener) -> TcpStream {
    listener.set_nonblocking(true).unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match listener.accept() {
            Ok((stream, _)) => {
                stream.set_nonblocking(false).unwrap();
                return stream;
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                assert!(Instant::now() < deadline, "client never connected");
                thread::sleep(Duration::from_millis(5));
            }
            Err(error) => panic!("accept failed: {error}"),
        }
    }
}

pub(super) fn read_fixture_headers(stream: &mut TcpStream) -> String {
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut request = Vec::new();
    let mut buffer = [0u8; 1024];
    while !request.windows(4).any(|window| window == b"\r\n\r\n") {
        let count = stream.read(&mut buffer).unwrap();
        assert!(count > 0, "connection closed before request headers");
        request.extend_from_slice(&buffer[..count]);
        assert!(request.len() < 8192, "unexpected fixture request");
    }
    String::from_utf8(request).unwrap()
}

#[test]
fn ordinary_request_returns_status_headers_and_body() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let mut stream = accept_fixture(&listener);
        let request = read_fixture_headers(&mut stream);
        assert!(request.starts_with("GET /success HTTP/1.1"));
        assert!(request.to_ascii_lowercase().contains("x-fixture: local"));
        stream.write_all(b"HTTP/1.1 201 Created\r\nContent-Length: 5\r\nX-Fixture: response\r\nConnection: close\r\n\r\nhello").unwrap();
    });
    let response = fixture_client()
        .send(
            &Request::get(format!("http://{address}/success")).header("x-fixture", "local"),
            &CancelToken::new(),
        )
        .unwrap();
    server.join().unwrap();
    assert_eq!(response.status, 201);
    assert_eq!(response.body, b"hello");
    assert!(response
        .headers
        .iter()
        .any(|(name, value)| { name.eq_ignore_ascii_case("x-fixture") && value == "response" }));
}

fn assert_stalled_body_cancelled(by_deadline: bool) {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = listener.local_addr().unwrap();
    let (body_tx, body_rx) = mpsc::channel();
    let server = thread::spawn(move || {
        let mut stream = accept_fixture(&listener);
        assert!(read_fixture_headers(&mut stream).starts_with("GET /body HTTP/1.1"));
        // Headers and a partial body are delivered, then the remaining bytes
        // never arrive. Cancel must drop the response-body future too.
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\nx")
            .unwrap();
        body_tx.send(()).unwrap();
        let mut byte = [0u8; 1];
        match stream.read(&mut byte) {
            Ok(0) => true,
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionAborted
                ) =>
            {
                true
            }
            _ => false,
        }
    });
    let client = fixture_client();
    let cancel = if by_deadline {
        CancelToken::with_deadline(Instant::now() + Duration::from_secs(2))
    } else {
        CancelToken::new()
    };
    let sender = {
        let cancel = cancel.clone();
        thread::spawn(move || {
            let request =
                Request::get(format!("http://{address}/body")).timeout(Duration::from_secs(8));
            let start = Instant::now();
            let result = client.send(&request, &cancel);
            (result, start.elapsed())
        })
    };
    body_rx
        .recv_timeout(Duration::from_secs(5))
        .expect("fixture sent partial body");
    if !by_deadline {
        thread::sleep(Duration::from_millis(100));
        cancel.cancel();
    }
    let (result, elapsed) = sender.join().unwrap();
    let closed = server.join().unwrap();
    assert_eq!(result.err(), Some(HttpError::Cancelled));
    assert!(
        elapsed < Duration::from_secs(5),
        "must not wait for request timeout: {elapsed:?}"
    );
    assert!(
        closed,
        "cancelling a stalled body must close the connection"
    );
}

#[test]
fn explicit_cancel_aborts_stalled_response_body() {
    assert_stalled_body_cancelled(false);
}

#[test]
fn deadline_aborts_stalled_response_body() {
    assert_stalled_body_cancelled(true);
}

#[test]
fn cancel_aborts_inflight_request_before_timeout_without_retry() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let (ready_tx, ready_rx) = mpsc::channel();
    let server = thread::spawn(move || {
        let connect_deadline = Instant::now() + Duration::from_secs(5);
        let mut stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(Instant::now() < connect_deadline, "client never connected");
                    thread::sleep(Duration::from_millis(5));
                }
                Err(error) => panic!("accept failed: {error}"),
            }
        };
        stream.set_nonblocking(true).unwrap();
        let mut received = Vec::new();
        let mut buffer = [0u8; 1024];
        let mut retries = 0usize;
        let mut complete = false;
        let header_deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < header_deadline && !complete {
            match stream.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => {
                    received.extend_from_slice(&buffer[..count]);
                    complete = received.windows(4).any(|window| window == b"\r\n\r\n");
                }
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(error) => panic!("read request failed: {error}"),
            }
            while listener.accept().is_ok() {
                retries += 1;
            }
            if !complete {
                thread::sleep(Duration::from_millis(5));
            }
        }
        assert!(complete, "request headers were not received");
        let _ = ready_tx.send(());
        let mut closed = false;
        let close_deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < close_deadline && !closed {
            match stream.read(&mut buffer) {
                Ok(0) => closed = true,
                Ok(count) => received.extend_from_slice(&buffer[..count]),
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(_) => closed = true,
            }
            while listener.accept().is_ok() {
                retries += 1;
            }
            if !closed {
                thread::sleep(Duration::from_millis(5));
            }
        }
        let retry_deadline = Instant::now() + Duration::from_millis(250);
        while Instant::now() < retry_deadline {
            while listener.accept().is_ok() {
                retries += 1;
            }
            thread::sleep(Duration::from_millis(5));
        }
        (
            String::from_utf8_lossy(&received).into_owned(),
            closed,
            retries,
        )
    });

    let client = Arc::new(fixture_client());
    let cancel = CancelToken::new();
    let request =
        Request::get(format!("http://{address}/slow")).timeout(Duration::from_millis(1200));
    let sender = {
        let client = Arc::clone(&client);
        let cancel = cancel.clone();
        let request = request.clone();
        thread::spawn(move || {
            let started = Instant::now();
            let result = client.send(&request, &cancel);
            (result, started.elapsed())
        })
    };
    ready_rx
        .recv_timeout(Duration::from_secs(5))
        .expect("server must receive the request headers before cancellation starts");
    let cancel_for_trigger = cancel.clone();
    thread::sleep(Duration::from_millis(100));
    cancel_for_trigger.cancel();
    let (result, elapsed) = sender.join().unwrap();
    let (request_text, closed, retries) = server.join().unwrap();

    assert_eq!(
        result.err(),
        Some(HttpError::Cancelled),
        "cancel must return Cancelled, not a timeout"
    );
    assert!(
        elapsed < Duration::from_millis(700),
        "cancel must not wait for the 1.2 s timeout (took {elapsed:?})"
    );
    assert!(
        request_text.starts_with("GET /slow HTTP/1.1"),
        "request must reach the local server: {request_text:?}"
    );
    assert_eq!(
        request_text.matches("GET /slow HTTP/1.1").count(),
        1,
        "a cancelled request must not be sent again on the same connection: {request_text:?}"
    );
    assert!(closed, "cancelling must close the held connection");
    assert_eq!(
        retries, 0,
        "a cancelled request must not retry on a new connection"
    );
}

#[test]
fn reqwest_client_round_trips_over_a_real_loopback_socket() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let mut stream = accept_fixture(&listener);
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut received = Vec::new();
        let mut chunk = [0u8; 1024];
        while !received.windows(4).any(|window| window == b"\r\n\r\n") {
            match stream.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(count) => received.extend_from_slice(&chunk[..count]),
            }
        }
        let body = br#"{"ok":true}"#;
        let headers = format!(
            "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nX-Reply: yes\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        stream.write_all(headers.as_bytes()).unwrap();
        stream.write_all(body).unwrap();
        stream.flush().unwrap();
        String::from_utf8_lossy(&received).into_owned()
    });
    let client = fixture_client();
    let request = Request::get(format!("http://{address}/ok")).header("X-Test", "value");
    let response = client.send(&request, &CancelToken::new()).unwrap();
    let request_text = server.join().unwrap();

    assert_eq!(response.status, 201);
    assert_eq!(response.header("x-reply"), Some("yes"));
    assert_eq!(response.json(), Some(serde_json::json!({"ok": true})));
    assert!(
        request_text.starts_with("GET /ok HTTP/1.1"),
        "request must cross the loopback socket: {request_text:?}"
    );
    assert!(
        request_text.to_ascii_lowercase().contains("x-test: value"),
        "request header must cross the loopback socket: {request_text:?}"
    );
}

#[test]
fn reqwest_client_timeout_stays_a_transport_timeout_on_the_wire() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let mut stream = accept_fixture(&listener);
        stream.set_nonblocking(true).unwrap();
        let mut buffer = [0u8; 1024];
        let mut received = Vec::new();
        let read_deadline = Instant::now() + Duration::from_secs(3);
        while !received.windows(4).any(|window| window == b"\r\n\r\n") {
            match stream.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => received.extend_from_slice(&buffer[..count]),
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    if Instant::now() >= read_deadline {
                        break;
                    }
                    thread::sleep(Duration::from_millis(5));
                }
                Err(_) => break,
            }
        }
        let close_deadline = Instant::now() + Duration::from_secs(3);
        let mut closed = false;
        while Instant::now() < close_deadline && !closed {
            match stream.read(&mut buffer) {
                Ok(0) => closed = true,
                Ok(_) => {}
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(5));
                }
                Err(_) => closed = true,
            }
        }
        closed
    });
    let client = fixture_client();
    let request =
        Request::get(format!("http://{address}/timeout")).timeout(Duration::from_millis(250));
    let started = Instant::now();
    let result = client.send(&request, &CancelToken::new());
    let elapsed = started.elapsed();
    let closed = server.join().unwrap();

    match result {
        Err(HttpError::Transport(message)) => {
            assert_eq!(message, "The request timed out.");
        }
        other => panic!("timeout must stay a transport timeout, got {other:?}"),
    }
    assert!(elapsed >= Duration::from_millis(180));
    assert!(elapsed < Duration::from_millis(1200));
    assert!(closed, "a timed-out request must close its connection");
}

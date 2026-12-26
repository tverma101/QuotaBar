//! HTTP for provider API calls (Swift `URLSessionHTTPClient`).
//!
//! One shared blocking client (connection pool + TLS sessions reused across refreshes), the system
//! proxy honored, plus the optional app proxy from `~/.quotabar/config.json`. Logging matches the
//! macOS app: one Debug line per request with the method, redacted URL and status; on HTTP >= 400 a
//! redacted, truncated (<= 500 byte) body preview. Headers and successful bodies are never logged.
//!
//! The public client is synchronous and blocking. Call it from a plain thread (the macOS C ABI runs
//! every call on its own thread; the Windows app must use `spawn_blocking`), never from inside an
//! async runtime. Inside, each request runs as an async reqwest future on the client's Tokio
//! runtime; cancelling the token drops that future, which aborts the in-flight connection before
//! the request timeout and starts no retry.

use crate::context::CancelToken;
use crate::qlog;
use crate::redact;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Clone, Debug)]
pub struct Request {
    pub method: &'static str,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Option<Vec<u8>>,
    pub timeout: Duration,
    /// Trust a self-signed loopback certificate. Only ever set for `https://127.0.0.1` requests;
    /// `send` rejects the flag for any other host so a provider cannot accidentally weaken TLS.
    pub allow_insecure_loopback: bool,
}

impl Request {
    pub fn get(url: impl Into<String>) -> Self {
        Request {
            method: "GET",
            url: url.into(),
            headers: Vec::new(),
            body: None,
            timeout: DEFAULT_TIMEOUT,
            allow_insecure_loopback: false,
        }
    }

    pub fn post_json(url: impl Into<String>, body: &serde_json::Value) -> Self {
        Request {
            method: "POST",
            url: url.into(),
            headers: vec![("Content-Type".into(), "application/json".into())],
            body: Some(serde_json::to_vec(body).unwrap_or_default()),
            timeout: DEFAULT_TIMEOUT,
            allow_insecure_loopback: false,
        }
    }

    pub fn post_form(url: impl Into<String>, body: impl Into<String>) -> Self {
        Request {
            method: "POST",
            url: url.into(),
            headers: vec![(
                "Content-Type".into(),
                "application/x-www-form-urlencoded".into(),
            )],
            body: Some(body.into().into_bytes()),
            timeout: DEFAULT_TIMEOUT,
            allow_insecure_loopback: false,
        }
    }

    pub fn header(mut self, name: &str, value: impl Into<String>) -> Self {
        self.headers.push((name.to_string(), value.into()));
        self
    }

    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// Trust the local language server's self-signed certificate. Valid only for loopback HTTPS.
    pub fn insecure_loopback_tls(mut self) -> Self {
        self.allow_insecure_loopback = true;
        self
    }
}

/// Percent-encode unreserved bytes according to RFC 3986 (matches Swift `urlFormEncoded`).
pub fn url_form_encode(input: &str) -> String {
    let mut encoded = String::with_capacity(input.len());
    for byte in input.as_bytes() {
        if matches!(byte, b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~') {
            encoded.push(*byte as char);
        } else {
            use std::fmt::Write;
            let _ = write!(encoded, "%{byte:02X}");
        }
    }
    encoded
}

#[derive(Clone, Debug, Default)]
pub struct Response {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Response {
    pub fn is_success(&self) -> bool {
        (200..300).contains(&self.status)
    }

    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }

    pub fn json(&self) -> Option<serde_json::Value> {
        serde_json::from_slice(&self.body).ok()
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum HttpError {
    Cancelled,
    InvalidUrl,
    /// DNS, TLS, connect, timeout: the request never produced an HTTP status.
    Transport(String),
}

impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            HttpError::Cancelled => f.write_str("cancelled"),
            HttpError::InvalidUrl => f.write_str("invalid URL"),
            HttpError::Transport(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for HttpError {}

/// Seam for tests: providers take an `Arc<dyn HttpClient>`.
pub trait HttpClient: Send + Sync {
    fn send(&self, request: &Request, cancel: &CancelToken) -> Result<Response, HttpError>;
}

pub struct ReqwestClient {
    runtime: tokio::runtime::Runtime,
    client: reqwest::Client,
    insecure_loopback: Option<reqwest::Client>,
}

impl ReqwestClient {
    fn build() -> Self {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("quotabar-http")
            .enable_all()
            .build()
            .unwrap_or_else(|error| {
                qlog!(Error, "http", "HTTP runtime setup failed: {error}");
                panic!("could not start HTTP runtime: {error}")
            });
        let (client, insecure_loopback) = {
            let _guard = runtime.enter();
            let mut builder = reqwest::Client::builder()
                .user_agent(concat!("QuotaBar/", env!("CARGO_PKG_VERSION")))
                .connect_timeout(Duration::from_secs(10))
                .pool_idle_timeout(Duration::from_secs(90));
            if let Some(proxy) = app_proxy() {
                builder = builder.proxy(proxy);
            }
            // `danger_accept_invalid_certs` applies to the local language server only; every
            // non-loopback request still goes through the validating client above.
            let mut insecure = reqwest::Client::builder()
                .user_agent(concat!("QuotaBar/", env!("CARGO_PKG_VERSION")))
                .connect_timeout(Duration::from_secs(10))
                .pool_idle_timeout(Duration::from_secs(90))
                .danger_accept_invalid_certs(true)
                .no_proxy();
            if let Some(proxy) = app_proxy() {
                insecure = insecure.proxy(proxy);
            }
            let insecure_loopback = insecure.build().ok();
            let client = builder.build().unwrap_or_else(|error| {
                qlog!(
                    Error,
                    "http",
                    "HTTP client setup failed, using defaults: {error}"
                );
                reqwest::Client::new()
            });
            (client, insecure_loopback)
        };
        ReqwestClient {
            runtime,
            client,
            insecure_loopback,
        }
    }
}

async fn send_request(
    client: reqwest::Client,
    request: Request,
    method: reqwest::Method,
    url: reqwest::Url,
) -> Result<Response, HttpError> {
    let mut builder = client.request(method, url).timeout(request.timeout);
    for (name, value) in &request.headers {
        builder = builder.header(name.as_str(), value.as_str());
    }
    if let Some(body) = &request.body {
        builder = builder.body(body.clone());
    }
    let redacted_url = redact::redact_url(&request.url);
    let response = builder.send().await.map_err(|error| {
        qlog!(
            Debug,
            "http",
            "{} {} -> transport error: {}",
            request.method,
            redacted_url,
            transport_reason(&error)
        );
        HttpError::Transport(transport_reason(&error))
    })?;
    let status = response.status().as_u16();
    let headers = response
        .headers()
        .iter()
        .filter_map(|(k, v)| {
            v.to_str()
                .ok()
                .map(|v| (k.as_str().to_string(), v.to_string()))
        })
        .collect();
    let body = response
        .bytes()
        .await
        .map_err(|error| HttpError::Transport(transport_reason(&error)))?
        .to_vec();
    if status >= 400 {
        qlog!(
            Debug,
            "http",
            "{} {} -> {} body: {}",
            request.method,
            redacted_url,
            status,
            redact::body_preview(&String::from_utf8_lossy(&body), 500)
        );
    } else {
        qlog!(
            Debug,
            "http",
            "{} {} -> {}",
            request.method,
            redacted_url,
            status
        );
    }
    Ok(Response {
        status,
        headers,
        body,
    })
}

impl HttpClient for ReqwestClient {
    fn send(&self, request: &Request, cancel: &CancelToken) -> Result<Response, HttpError> {
        if cancel.is_stopped() {
            return Err(HttpError::Cancelled);
        }
        let method = reqwest::Method::from_bytes(request.method.as_bytes())
            .map_err(|_| HttpError::InvalidUrl)?;
        let url = reqwest::Url::parse(&request.url).map_err(|_| HttpError::InvalidUrl)?;
        let loopback = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "::1"));
        if request.allow_insecure_loopback && !loopback {
            return Err(HttpError::InvalidUrl);
        }
        let client = if request.allow_insecure_loopback {
            self.insecure_loopback.as_ref().unwrap_or(&self.client)
        } else {
            &self.client
        }
        .clone();
        let owned_request = request.clone();
        let (sender, receiver) = mpsc::sync_channel(1);
        let handle = self.runtime.spawn(async move {
            let result = send_request(client, owned_request, method, url).await;
            let _ = sender.send(result);
        });
        loop {
            if cancel.is_stopped() {
                handle.abort();
                let _ = self.runtime.block_on(handle);
                return Err(HttpError::Cancelled);
            }
            match receiver.recv_timeout(Duration::from_millis(10)) {
                Ok(result) => {
                    let _ = self.runtime.block_on(handle);
                    if cancel.is_stopped() {
                        return Err(HttpError::Cancelled);
                    }
                    return result;
                }
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => {
                    let _ = self.runtime.block_on(handle);
                    return Err(HttpError::Transport(
                        "The network request failed.".to_string(),
                    ));
                }
            }
        }
    }
}

/// A short, secret-free description of a transport failure.
fn transport_reason(error: &reqwest::Error) -> String {
    if error.is_timeout() {
        "The request timed out.".to_string()
    } else if error.is_connect() {
        "Could not connect to the server.".to_string()
    } else if error.is_body() || error.is_decode() {
        "The connection was interrupted.".to_string()
    } else {
        "The network request failed.".to_string()
    }
}

/// The shared production client.
pub fn shared() -> Arc<dyn HttpClient> {
    static CLIENT: OnceLock<Arc<ReqwestClient>> = OnceLock::new();
    CLIENT
        .get_or_init(|| Arc::new(ReqwestClient::build()))
        .clone()
}

/// `~/.quotabar/config.json` → `{"proxy": {"enabled": true, "url": "socks5://host:port"}}`.
/// Absent or disabled means no app proxy (the system proxy still applies). Loopback never proxies.
fn app_proxy() -> Option<reqwest::Proxy> {
    let path = crate::paths::home().join(".quotabar").join("config.json");
    let text = std::fs::read_to_string(&path).ok()?;
    let root: serde_json::Value = match serde_json::from_str(&text) {
        Ok(root) => root,
        Err(_) => {
            qlog!(
                Warn,
                "config",
                "proxy config could not be parsed; ignoring it"
            );
            return None;
        }
    };
    let proxy = root.get("proxy")?;
    if proxy.get("enabled").and_then(|v| v.as_bool()) != Some(true) {
        return None;
    }
    let url = proxy.get("url").and_then(|v| v.as_str())?;
    let lower = url.to_ascii_lowercase();
    if !(lower.starts_with("socks5://")
        || lower.starts_with("http://")
        || lower.starts_with("https://"))
    {
        qlog!(Warn, "config", "proxy url scheme unsupported; ignoring it");
        return None;
    }
    match reqwest::Proxy::all(url) {
        Ok(proxy) => {
            let shown = reqwest::Url::parse(url)
                .map(|u| {
                    format!(
                        "{}://{}:{}",
                        u.scheme(),
                        u.host_str().unwrap_or(""),
                        u.port_or_known_default().unwrap_or(0)
                    )
                })
                .unwrap_or_default();
            qlog!(Info, "config", "proxy enabled {shown}");
            Some(proxy.no_proxy(reqwest::NoProxy::from_string("localhost,127.0.0.1,::1")))
        }
        Err(_) => {
            qlog!(Warn, "config", "proxy url invalid; ignoring it");
            None
        }
    }
}

/// Scripted responses for unit tests.
#[cfg(any(test, feature = "test-support"))]
pub mod mock {
    use super::*;
    use std::sync::Mutex;

    pub struct MockClient {
        pub responses: Mutex<Vec<Result<Response, HttpError>>>,
        pub requests: Mutex<Vec<Request>>,
    }

    impl MockClient {
        pub fn new(responses: Vec<Result<Response, HttpError>>) -> Arc<Self> {
            Arc::new(MockClient {
                responses: Mutex::new(responses),
                requests: Mutex::new(Vec::new()),
            })
        }

        pub fn json(status: u16, body: &str) -> Result<Response, HttpError> {
            Ok(Response {
                status,
                headers: Vec::new(),
                body: body.as_bytes().to_vec(),
            })
        }
    }

    impl HttpClient for MockClient {
        fn send(&self, request: &Request, cancel: &CancelToken) -> Result<Response, HttpError> {
            if cancel.is_cancelled() {
                return Err(HttpError::Cancelled);
            }
            self.requests.lock().unwrap().push(request.clone());
            let mut responses = self.responses.lock().unwrap();
            if responses.is_empty() {
                return Err(HttpError::Transport("no scripted response".into()));
            }
            responses.remove(0)
        }
    }

    pub struct FnClient {
        handler: Box<dyn Fn(&Request) -> Result<Response, HttpError> + Send + Sync>,
        pub requests: Mutex<Vec<Request>>,
    }

    impl FnClient {
        pub fn new(
            handler: impl Fn(&Request) -> Result<Response, HttpError> + Send + Sync + 'static,
        ) -> Self {
            FnClient {
                handler: Box::new(handler),
                requests: Mutex::new(Vec::new()),
            }
        }
    }

    impl HttpClient for FnClient {
        fn send(&self, request: &Request, cancel: &CancelToken) -> Result<Response, HttpError> {
            if cancel.is_cancelled() {
                return Err(HttpError::Cancelled);
            }
            self.requests.lock().unwrap().push(request.clone());
            (self.handler)(request)
        }
    }
}

#[cfg(test)]
mod tests {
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
            reqwest::Client::builder().no_proxy().build().unwrap()
        };
        ReqwestClient {
            runtime,
            client,
            insecure_loopback: None,
        }
    }

    fn accept_fixture(listener: &TcpListener) -> TcpStream {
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

    fn read_fixture_headers(stream: &mut TcpStream) -> String {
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
        assert!(response.headers.iter().any(|(name, value)| {
            name.eq_ignore_ascii_case("x-fixture") && value == "response"
        }));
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
}

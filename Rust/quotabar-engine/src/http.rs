//! HTTP for provider API calls (Swift `URLSessionHTTPClient`).
//!
//! One shared blocking client reuses connections and TLS sessions. The native macOS app reads
//! its app proxy configuration; the desktop/CLI host supplies its resolved proxy and routing
//! policy at startup. System proxies remain available. Each request logs its method, redacted URL
//! and status; HTTP errors include a redacted, truncated (<= 500 byte) body preview. Headers and
//! successful bodies are never logged.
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
use std::sync::Arc;
use std::time::Duration;

mod native_proxy;
mod transport;
pub use transport::{configure_plugin_host, shared};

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
    client: Result<reqwest::Client, HttpError>,
    insecure_loopback: Result<reqwest::Client, HttpError>,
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
            &self.insecure_loopback
        } else {
            &self.client
        }
        .as_ref()
        .map_err(Clone::clone)?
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
mod tests;

use super::*;
use crate::context::CancelToken;
use crate::http::tests::{accept_fixture, read_fixture_headers};
use crate::http::Request;
use std::io::Write;
use std::net::TcpListener;
use std::thread;

fn client(config: Config, insecure: bool) -> ReqwestClient {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();
    let client = {
        let _guard = runtime.enter();
        finish_client(config.builder(Client::builder().no_proxy(), insecure))
    };
    // Exercise either production builder over a plain loopback socket. No self-signed TLS
    // certificate or certificate-verification changes are needed to observe routing policy.
    ReqwestClient {
        runtime,
        client,
        insecure_loopback: Err(HttpError::Transport("Unused fixture client.".into())),
    }
}

fn reply(listener: TcpListener, response: Vec<u8>) -> thread::JoinHandle<String> {
    thread::spawn(move || {
        let mut stream = accept_fixture(&listener);
        let request = read_fixture_headers(&mut stream);
        stream.write_all(&response).unwrap();
        request
    })
}

fn ok() -> Vec<u8> {
    b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".to_vec()
}

#[test]
fn plugin_host_does_not_follow_redirects_but_native_client_does() {
    for insecure in [false, true] {
        for native in [false, true] {
            let origin = TcpListener::bind(("127.0.0.1", 0)).unwrap();
            let target = TcpListener::bind(("127.0.0.1", 0)).unwrap();
            let target_address = target.local_addr().unwrap();
            let request = Request::get(format!("http://{}/start", origin.local_addr().unwrap()))
                .timeout(Duration::from_secs(2));
            let source = reply(origin, format!(
                "HTTP/1.1 302 Found\r\nLocation: http://{target_address}/target\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            ).into_bytes());
            let destination = native.then(|| reply(target.try_clone().unwrap(), ok()));
            let config = if native {
                Config::Native { proxy: None }
            } else {
                Config::PluginHost { proxy: None }
            };
            let response = client(config, insecure)
                .send(&request, &CancelToken::new())
                .unwrap();
            assert!(source.join().unwrap().starts_with("GET /start HTTP/1.1"));
            if let Some(destination) = destination {
                assert_eq!(response.status, 200);
                assert_eq!(response.body, b"ok");
                assert!(destination
                    .join()
                    .unwrap()
                    .starts_with("GET /target HTTP/1.1"));
            } else {
                assert_eq!(response.status, 302);
                assert_eq!(
                    response.header("location"),
                    Some(format!("http://{target_address}/target").as_str())
                );
                target.set_nonblocking(true).unwrap();
                assert!(
                    matches!(target.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock)
                );
            }
        }
    }
}

#[test]
fn plugin_host_is_ipv4_only_with_an_ipv6_native_control() {
    for insecure in [false, true] {
        let listener = match TcpListener::bind(("::1", 0)) {
            Ok(listener) => listener,
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::AddrNotAvailable | std::io::ErrorKind::Unsupported
                ) =>
            {
                eprintln!("IPv6 loopback unavailable: {error}");
                return;
            }
            Err(error) => panic!("could not bind IPv6 control: {error}"),
        };
        let request = Request::get(format!("http://{}/ipv6", listener.local_addr().unwrap()))
            .timeout(Duration::from_millis(500));
        let server = reply(listener.try_clone().unwrap(), ok());
        let response = client(Config::Native { proxy: None }, insecure)
            .send(&request, &CancelToken::new())
            .unwrap();
        assert_eq!(response.status, 200);
        assert!(server.join().unwrap().starts_with("GET /ipv6 HTTP/1.1"));
        assert!(matches!(
            client(Config::PluginHost { proxy: None }, insecure)
                .send(&request, &CancelToken::new()),
            Err(HttpError::Transport(_))
        ));
        listener.set_nonblocking(true).unwrap();
        // A timeout alone could hide an accidental IPv6 connection awaiting a response.
        assert!(matches!(listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock));
    }
}

#[test]
fn host_proxy_routes_authenticated_requests_and_bypasses_loopback() {
    let proxy_listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let proxy = Proxy::all(format!(
        "http://fixture-user:fixture-pass@{}",
        proxy_listener.local_addr().unwrap()
    ))
    .unwrap()
    .no_proxy(reqwest::NoProxy::from_string("localhost,127.0.0.1,::1"));
    let client = client(Config::PluginHost { proxy: Some(proxy) }, false);
    let server = reply(proxy_listener.try_clone().unwrap(), ok());
    let response = client
        .send(
            &Request::get("http://quotabar-fixture.invalid/usage"),
            &CancelToken::new(),
        )
        .unwrap();
    assert_eq!(response.body, b"ok");
    let headers = server.join().unwrap();
    assert!(headers.starts_with("GET http://quotabar-fixture.invalid/usage HTTP/1.1"));
    let auth = headers
        .lines()
        .filter_map(|line| line.split_once(':'))
        .find(|(name, _)| name.eq_ignore_ascii_case("proxy-authorization"))
        .map(|(_, value)| value.trim());
    assert_eq!(auth, Some("Basic Zml4dHVyZS11c2VyOmZpeHR1cmUtcGFzcw=="));
    for host in ["127.0.0.1", "localhost"] {
        let origin = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = origin.local_addr().unwrap().port();
        let server = reply(origin, ok());
        let response = client
            .send(
                &Request::get(format!("http://{host}:{port}/direct")),
                &CancelToken::new(),
            )
            .unwrap();
        assert_eq!(response.body, b"ok");
        let headers = server.join().unwrap().to_ascii_lowercase();
        assert!(headers.starts_with("get /direct http/1.1"));
        assert!(!headers.contains("proxy-authorization"));
    }
    proxy_listener.set_nonblocking(true).unwrap();
    assert!(
        matches!(proxy_listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock)
    );
}

#[test]
fn client_setup_errors_never_fall_back_to_an_unconfigured_client() {
    crate::test_support::install_capture_host();
    let mut client = client(Config::PluginHost { proxy: None }, false);
    let error = {
        let _guard = client.runtime.enter();
        finish_client(Client::builder().user_agent("fixture-secret\ninvalid"))
    };
    assert!(error.is_err());
    client.client = error;
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let request = Request::get(format!("http://{}/unused", listener.local_addr().unwrap()));
    assert_eq!(
        client.send(&request, &CancelToken::new()).unwrap_err(),
        HttpError::Transport("The network client could not be initialized.".into())
    );
    listener.set_nonblocking(true).unwrap();
    assert!(matches!(listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock));
    let logs = crate::test_support::captured_logs().join("\n");
    assert!(logs.contains("HTTP client setup failed; requests are disabled"));
    assert!(!logs.contains("fixture-secret"));
}

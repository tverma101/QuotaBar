//! Production global engine and real HTTP failure routing, isolated from the runner and network.

use super::*;
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{
    engine_metadata, manifest::load_single_plugin, runtime::CollectedProbe,
};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::Command;
use std::thread;

const TEST_ROOT: &str = "QUOTABAR_OPENROUTER_ROLLOUT_TEST_ROOT";
const TRAP: &str = "OpenRouter rollback JavaScript control";

#[test]
fn production_opt_in_and_restart_rollback_keep_the_saved_accounts() {
    let root = tempfile::tempdir().unwrap();
    for selection in [Some("openrouter"), None, Some("hermes")] {
        let mut command = Command::new(std::env::current_exe().unwrap());
        command.args([
            "--exact",
            "engine_bridge::openrouter_rollout_tests::isolated_production_dispatch",
            "--nocapture",
            "--test-threads=1",
        ]);
        command.env(TEST_ROOT, root.path());
        if let Some(selection) = selection {
            command.env(PROVIDERS_ENV, selection);
        } else {
            command.env_remove(PROVIDERS_ENV);
        }
        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains("rollout cases completed"));
    }
}

fn account(data: &Path, instance: &str) -> ProviderAccountContext {
    let saved = provider_accounts::get_account(data, instance)
        .unwrap()
        .unwrap();
    ProviderAccountContext {
        instance_id: saved.instance_id,
        base_provider_id: saved.base_provider_id,
        label: saved.label,
        credential: (!saved.credential.is_empty()).then_some(saved.credential),
        codex_home: None,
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

fn reject_tunnels(listener: TcpListener) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        // Two endpoints for each of the two saved keys. The missing-key account makes no request.
        for _ in 0..4 {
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
            // Windows accepted sockets inherit the listener's non-blocking mode.
            stream.set_nonblocking(false).unwrap();
            let headers = read_headers(&mut stream);
            assert!(headers.starts_with("CONNECT openrouter.ai:443 HTTP/1.1\r\n"));
            assert!(!headers.contains("fixture-key"));
            stream
                .write_all(
                    b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                )
                .unwrap();
        }
        assert!(
            matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
        );
    })
}

// Only the parent test launches this case. No environment changes or test engine injection occur
// after startup. The proxy rejects CONNECT, so TLS and all remote provider requests stay unopened.
#[test]
fn isolated_production_dispatch() {
    let Some(root) = std::env::var_os(TEST_ROOT) else {
        return;
    };
    let data = Path::new(&root);
    crate::provider_accounts_crypto::set_test_master_key(Some([43; 32]));
    let store = provider_accounts::store_path(data);
    if !store.exists() {
        for (instance, key) in [
            ("openrouter", Some("base-fixture-key")),
            ("openrouter:work", Some("extra-fixture-key")),
            ("openrouter:missing", None),
        ] {
            provider_accounts::upsert_account(
                data,
                ProviderAccount {
                    instance_id: instance.into(),
                    base_provider_id: "openrouter".into(),
                    label: if instance == "openrouter" { "" } else { "Work" }.into(),
                    credential: ProviderCredential {
                        access_token: key.map(str::to_owned),
                        ..Default::default()
                    },
                    codex_home: None,
                },
            )
            .unwrap();
        }
    }
    let original = std::fs::read(&store).unwrap();
    assert!(!String::from_utf8_lossy(&original).contains("fixture-key"));
    paths::configure(Paths {
        home: data.join("home"),
        app_data: data.to_path_buf(),
    });
    quotabar_engine::host::set_host(Arc::new(EngineHost));
    let selected = std::env::var(PROVIDERS_ENV).is_ok_and(|value| value == "openrouter");
    assert_eq!(serves("openrouter"), selected);
    assert!(!serves("zai"));

    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = listener.local_addr().unwrap();
    // Use the same production HTTP policy as configure_once, without reading real proxy config.
    assert!(quotabar_engine::http::configure_plugin_host(Some(
        reqwest::Proxy::all(format!("http://{address}")).unwrap()
    )));
    let server = selected.then(|| reject_tunnels(listener.try_clone().unwrap()));
    let mut plugin = if selected {
        let plugin = engine_metadata::load(data, "openrouter").unwrap();
        assert!(plugin.entry_script.is_empty());
        assert!(plugin.icon_file_path.is_file());
        plugin
    } else {
        assert!(engine_metadata::load(data, "openrouter").is_err());
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/openrouter");
        load_single_plugin(&path).unwrap()
    };
    // A positive control on both rollback launches proves the detector actually executes in JS.
    plugin.entry_script =
        format!(r#"globalThis.__openusage_plugin={{probe(){{throw "{TRAP}";}}}};"#);
    for instance in ["openrouter", "openrouter:work", "openrouter:missing"] {
        CollectedProbe::collect(
            &plugin,
            &data.to_path_buf(),
            "test",
            Some(account(data, instance)),
            false,
            None,
        )
        .accept(|output, payloads| {
            assert_eq!(output.provider_id, instance);
            assert_eq!(
                output.display_name,
                if instance == "openrouter" {
                    "OpenRouter"
                } else {
                    "OpenRouter (Work)"
                }
            );
            assert_eq!(output.icon_url, plugin.icon_data_url);
            assert!(payloads.is_empty());
            let error = probe_error_message(&output).unwrap();
            if selected {
                assert_eq!(
                    error,
                    if instance == "openrouter:missing" {
                        quotabar_engine::providers::openrouter::auth::MISSING_ACCOUNT_KEY_ERROR
                    } else {
                        "Couldn't reach OpenRouter. Check your connection."
                    }
                );
            } else {
                assert!(error.contains(TRAP), "{error}");
            }
            let serialized = serde_json::to_string(&output).unwrap();
            assert!(!serialized.contains("fixture-key"));
        })
        .unwrap();
    }
    if let Some(server) = server {
        server.join().unwrap();
    }
    listener.set_nonblocking(true).unwrap();
    assert!(
        matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
    );
    assert_eq!(std::fs::read(store).unwrap(), original);
    assert!(!crate::usage_history::usage_history_db_path(data).exists());
    crate::provider_accounts_crypto::set_test_master_key(None);
    println!("rollout cases completed");
}

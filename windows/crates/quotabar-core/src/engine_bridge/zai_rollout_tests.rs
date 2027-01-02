//! Production Z.ai opt-in and rollback routing, isolated from the runner and network.

use super::*;
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{
    engine_metadata, manifest::load_single_plugin, runtime::CollectedProbe,
};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};
use quotabar_engine::host::{
    Host, LogLevel, SecureDeleteOutcome, SecureDeleteRequest, SecureReadOutcome, SecureReadRequest,
    SecureWriteOutcome, SecureWriteRequest,
};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::Command;
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

const TEST_ROOT: &str = "QUOTABAR_ZAI_ROLLOUT_TEST_ROOT";
const TRAP: &str = "Z.ai rollback JavaScript control";

#[test]
fn production_opt_in_and_restart_rollback_keep_the_saved_accounts() {
    let root = tempfile::tempdir().unwrap();
    for selection in [Some("zai"), None, Some("hermes")] {
        let mut command = Command::new(std::env::current_exe().unwrap());
        command.args([
            "--exact",
            "engine_bridge::zai_rollout_tests::isolated_production_dispatch",
            "--nocapture",
            "--test-threads=1",
        ]);
        command.env(TEST_ROOT, root.path());
        match selection {
            Some(selection) => command.env(PROVIDERS_ENV, selection),
            None => command.env_remove(PROVIDERS_ENV),
        };
        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "{} \n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains("zai rollout cases completed"));
    }
}

// Keep production logging while redirecting known folders and denying host credential and
// environment reads, so Windows never reads a real ZCode store or saved login during the test.
struct IsolatedHost {
    inner: EngineHost,
    roaming: PathBuf,
    local: PathBuf,
}

impl Host for IsolatedHost {
    fn log(&self, level: LogLevel, tag: &str, message: &str) {
        self.inner.log(level, tag, message);
    }

    fn log_level(&self) -> LogLevel {
        self.inner.log_level()
    }

    fn secure_read(&self, _request: &SecureReadRequest) -> SecureReadOutcome {
        SecureReadOutcome::NotFound
    }

    fn secure_write(&self, _request: &SecureWriteRequest) -> SecureWriteOutcome {
        SecureWriteOutcome::Failed {
            message: "isolated test host has no credential store".into(),
        }
    }

    fn secure_delete(&self, _request: &SecureDeleteRequest) -> SecureDeleteOutcome {
        SecureDeleteOutcome::Failed {
            message: "isolated test host has no credential store".into(),
        }
    }

    fn secure_exists(&self, _service: &str) -> Option<bool> {
        Some(false)
    }

    fn env_var(&self, _name: &str) -> Option<String> {
        None
    }

    fn roaming_app_data(&self) -> Option<PathBuf> {
        Some(self.roaming.clone())
    }

    fn local_app_data(&self) -> Option<PathBuf> {
        Some(self.local.clone())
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
        // One quota endpoint for each of the two saved keys.
        for _ in 0..2 {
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
            assert!(headers.starts_with("CONNECT api.z.ai:443 HTTP/1.1\r\n"));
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

// The base account still runs its local ZCode history pass after a failed quota request. Mark the
// pricing sources fresh so that pass uses the bundled snapshot instead of fetching catalogues.
fn seed_fresh_pricing_state(data: &Path) {
    let dir = data.join("pricing");
    std::fs::create_dir_all(&dir).unwrap();
    let unix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs_f64();
    let fetched = unix - 5.0 - quotabar_engine::time::REFERENCE_DATE_UNIX;
    let state = serde_json::json!([
        "openrouter",
        {"fetchedAt": fetched},
        "litellm",
        {"fetchedAt": fetched},
        "models_dev",
        {"fetchedAt": fetched},
        "supplement",
        {"fetchedAt": fetched}
    ]);
    std::fs::write(dir.join("state.json"), serde_json::to_vec(&state).unwrap()).unwrap();
}

fn contains(value: &serde_json::Value, text: &str) -> bool {
    match value {
        serde_json::Value::String(value) => value.contains(text),
        serde_json::Value::Array(values) => values.iter().any(|value| contains(value, text)),
        serde_json::Value::Object(values) => values.values().any(|value| contains(value, text)),
        _ => false,
    }
}

// Only the parent test launches this case. No environment changes or test engine injection occur
// after startup. The proxy rejects CONNECT, so TLS and all remote provider requests stay unopened.
#[test]
fn isolated_production_dispatch() {
    let Some(root) = std::env::var_os(TEST_ROOT) else {
        return;
    };
    let data = Path::new(&root);
    crate::provider_accounts_crypto::set_test_master_key(Some([45; 32]));
    let store = provider_accounts::store_path(data);
    if !store.exists() {
        for (instance, key) in [
            ("zai", "base-fixture-key"),
            ("zai:work", "extra-fixture-key"),
        ] {
            provider_accounts::upsert_account(
                data,
                ProviderAccount {
                    instance_id: instance.into(),
                    base_provider_id: "zai".into(),
                    label: if instance == "zai" { "" } else { "Work" }.into(),
                    credential: ProviderCredential {
                        access_token: Some(key.into()),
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
    seed_fresh_pricing_state(data);
    quotabar_engine::host::set_host(Arc::new(IsolatedHost {
        inner: EngineHost,
        roaming: data.join("roaming"),
        local: data.join("local"),
    }));
    let selected = std::env::var(PROVIDERS_ENV).is_ok_and(|value| value == "zai");
    assert_eq!(serves("zai"), selected);
    assert_eq!(serves("hermes"), !selected);
    assert!(!serves("openrouter"));
    assert!(!serves("copilot"));

    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let address = listener.local_addr().unwrap();
    // Use the same production HTTP policy as configure_once, without reading real proxy config.
    assert!(quotabar_engine::http::configure_plugin_host(Some(
        reqwest::Proxy::all(format!("http://{address}")).unwrap()
    )));
    let server = selected.then(|| reject_tunnels(listener.try_clone().unwrap()));
    let mut plugin = if selected {
        let plugin = engine_metadata::load(data, "zai").unwrap();
        assert!(plugin.entry_script.is_empty());
        assert!(plugin.icon_file_path.is_file());
        plugin
    } else {
        assert!(engine_metadata::load(data, "zai").is_err());
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/zai");
        load_single_plugin(&path).unwrap()
    };
    // A positive control on both rollback launches proves the detector actually executes in JS.
    plugin.entry_script =
        format!(r#"globalThis.__openusage_plugin={{probe(){{throw "{TRAP}";}}}};"#);
    for instance in ["zai", "zai:work"] {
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
                if instance == "zai" {
                    "Z.ai"
                } else {
                    "Z.ai (Work)"
                }
            );
            assert_eq!(output.icon_url, plugin.icon_data_url);
            assert!(payloads.is_empty());
            let error = probe_error_message(&output).unwrap();
            if selected {
                assert_eq!(
                    error,
                    quotabar_engine::providers::error_text::CONNECTION_FAILED
                );
            } else {
                assert!(error.contains(TRAP), "{error}");
            }
            let serialized = serde_json::to_value(&output).unwrap();
            let mut forbidden = vec![
                "base-fixture-key",
                "extra-fixture-key",
                data.to_str().unwrap(),
            ];
            if selected {
                forbidden.push(TRAP);
            }
            for forbidden in forbidden {
                assert!(
                    !contains(&serialized, forbidden),
                    "dispatch output contains a forbidden fixture value: {forbidden}"
                );
            }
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
    println!("zai rollout cases completed");
}

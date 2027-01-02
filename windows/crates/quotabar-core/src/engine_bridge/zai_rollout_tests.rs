//! Production Z.ai opt-in and rollback routing, isolated from the runner and network.

use super::rollout_support;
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
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

const TEST_ROOT: &str = "QUOTABAR_ZAI_ROLLOUT_TEST_ROOT";
const TRAP: &str = "Z.ai rollback JavaScript control";

#[test]
fn production_opt_in_and_restart_rollback_keep_the_saved_accounts() {
    let root = tempfile::tempdir().unwrap();
    for selection in [Some("zai"), None, Some("hermes")] {
        let output = rollout_support::isolated_command(
            "zai_rollout_tests",
            "isolated_production_dispatch",
            TEST_ROOT,
            root.path(),
            selection,
        )
        .output()
        .unwrap();
        rollout_support::assert_case_output(&output, selection, "zai rollout cases completed");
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

    let listener = rollout_support::local_proxy();
    // One quota endpoint for each of the two saved keys.
    let server = selected.then(|| {
        rollout_support::reject_tunnels(listener.try_clone().unwrap(), "api.z.ai", 2, "fixture-key")
    });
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
            Some(rollout_support::account(data, instance)),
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
                    !rollout_support::json_contains(&serialized, forbidden),
                    "dispatch output contains a forbidden fixture value: {forbidden}"
                );
            }
        })
        .unwrap();
    }
    if let Some(server) = server {
        server.join().unwrap();
    }
    rollout_support::assert_no_extra_connection(&listener);
    assert_eq!(std::fs::read(store).unwrap(), original);
    assert!(!crate::usage_history::usage_history_db_path(data).exists());
    crate::provider_accounts_crypto::set_test_master_key(None);
    println!("zai rollout cases completed");
}

//! Production Copilot opt-in and rollback routing, isolated from the runner and network.

use super::rollout_support;
use super::*;
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{
    engine_metadata, manifest::load_single_plugin, runtime::CollectedProbe,
};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};

const TEST_ROOT: &str = "QUOTABAR_COPILOT_ROLLOUT_TEST_ROOT";
const TRAP: &str = "Copilot rollback JavaScript control";

#[test]
fn production_opt_in_and_restart_rollback_keep_the_saved_accounts() {
    let root = tempfile::tempdir().unwrap();
    for selection in [Some("copilot"), None, Some("hermes")] {
        let output = rollout_support::isolated_command(
            "copilot_rollout_tests",
            "isolated_production_dispatch",
            TEST_ROOT,
            root.path(),
            selection,
        )
        .output()
        .unwrap();
        rollout_support::assert_case_output(&output, selection, "copilot rollout cases completed");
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
    crate::provider_accounts_crypto::set_test_master_key(Some([44; 32]));
    let store = provider_accounts::store_path(data);
    if !store.exists() {
        for (instance, token) in [
            ("copilot", "base-fixture-token"),
            ("copilot:work", "extra-fixture-token"),
        ] {
            provider_accounts::upsert_account(
                data,
                ProviderAccount {
                    instance_id: instance.into(),
                    base_provider_id: "copilot".into(),
                    label: if instance == "copilot" { "" } else { "Work" }.into(),
                    credential: ProviderCredential {
                        access_token: Some(token.into()),
                        ..Default::default()
                    },
                    codex_home: None,
                },
            )
            .unwrap();
        }
    }
    let original = std::fs::read(&store).unwrap();
    assert!(!String::from_utf8_lossy(&original).contains("fixture-token"));
    paths::configure(Paths {
        home: data.join("home"),
        app_data: data.to_path_buf(),
    });
    quotabar_engine::host::set_host(Arc::new(EngineHost));
    let selected = std::env::var(PROVIDERS_ENV).is_ok_and(|value| value == "copilot");
    assert_eq!(serves("copilot"), selected);
    assert_eq!(serves("hermes"), !selected);
    assert!(!serves("zai"));

    let listener = rollout_support::local_proxy();
    // One usage endpoint for each of the two saved tokens.
    let server = selected.then(|| {
        rollout_support::reject_tunnels(
            listener.try_clone().unwrap(),
            "api.github.com",
            2,
            "fixture-token",
        )
    });
    let mut plugin = if selected {
        let plugin = engine_metadata::load(data, "copilot").unwrap();
        assert!(plugin.entry_script.is_empty());
        assert!(plugin.icon_file_path.is_file());
        plugin
    } else {
        assert!(engine_metadata::load(data, "copilot").is_err());
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/copilot");
        load_single_plugin(&path).unwrap()
    };
    // A positive control on rollback launches proves the detector actually executes in JS.
    plugin.entry_script =
        format!(r#"globalThis.__openusage_plugin={{probe(){{throw "{TRAP}";}}}};"#);
    for instance in ["copilot", "copilot:work"] {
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
                if instance == "copilot" {
                    "Copilot"
                } else {
                    "Copilot (Work)"
                }
            );
            assert_eq!(output.icon_url, plugin.icon_data_url);
            assert!(payloads.is_empty());
            let error = probe_error_message(&output).unwrap();
            if selected {
                assert_eq!(error, "Couldn't reach GitHub. Check your connection.");
            } else {
                assert!(error.contains(TRAP), "{error}");
            }
            let serialized = serde_json::to_string(&output).unwrap();
            assert!(!serialized.contains("fixture-token"));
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
    println!("copilot rollout cases completed");
}

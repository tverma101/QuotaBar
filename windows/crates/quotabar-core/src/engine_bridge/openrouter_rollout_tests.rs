//! Production global engine and real HTTP failure routing, isolated from the runner and network.

use super::rollout_support;
use super::*;
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{
    engine_metadata, manifest::load_single_plugin, runtime::CollectedProbe,
};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};

const TEST_ROOT: &str = "QUOTABAR_OPENROUTER_ROLLOUT_TEST_ROOT";
const TRAP: &str = "OpenRouter rollback JavaScript control";

#[test]
fn production_opt_in_and_restart_rollback_keep_the_saved_accounts() {
    let root = tempfile::tempdir().unwrap();
    for selection in [Some("openrouter"), None, Some("hermes")] {
        let output = rollout_support::isolated_command(
            "openrouter_rollout_tests",
            "isolated_production_dispatch",
            TEST_ROOT,
            root.path(),
            selection,
        )
        .output()
        .unwrap();
        rollout_support::assert_case_output(&output, selection, "rollout cases completed");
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

    let listener = rollout_support::local_proxy();
    // Two endpoints for each of the two saved keys. The missing-key account makes no request.
    let server = selected.then(|| {
        rollout_support::reject_tunnels(
            listener.try_clone().unwrap(),
            "openrouter.ai",
            4,
            "fixture-key",
        )
    });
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
            Some(rollout_support::account(data, instance)),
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
    rollout_support::assert_no_extra_connection(&listener);
    assert_eq!(std::fs::read(store).unwrap(), original);
    assert!(!crate::usage_history::usage_history_db_path(data).exists());
    crate::provider_accounts_crypto::set_test_master_key(None);
    println!("rollout cases completed");
}

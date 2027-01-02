//! Opt-in live transport qualification for the Copilot engine preview.
//!
//! Run one isolated scenario per process so the production HTTP policy and selection are fixed at
//! startup. The ordinary suites skip this test. It never prints the supplied token and only stores
//! it in the temporary encrypted saved-account file.
//!
//! ```text
//! QUOTABAR_ENGINE_PROVIDERS=copilot QUOTABAR_LIVE_COPILOT_TOKEN=<token> \
//!   cargo test --locked --manifest-path windows/Cargo.toml -p quotabar-core --lib \
//!   engine_bridge::copilot_live_tests::live_copilot_transport -- --ignored --exact --nocapture
//! ```
//!
//! Set `QUOTABAR_LIVE_PROXY_URL` to exercise the host's proxy policy, and
//! `QUOTABAR_LIVE_EXPECT=transport` or `success` when the request should not end in GitHub's 401
//! saved-token error. A synthetic token qualifies TLS and proxy transport; a licensed token
//! qualifies a live usage response. This test asserts result classification, not that the request
//! used the proxy; check proxy logs or use an unreachable proxy when routing must be verified.
//! `success` only checks for no probe error and non-empty lines; inspect the output for plan and org
//! rows.

use super::*;
use crate::limits_export::probe_error_message;
use crate::plugin_engine::{engine_metadata, runtime::CollectedProbe};
use crate::provider_accounts::{self, ProviderAccount, ProviderCredential};
use quotabar_engine::providers::copilot::auth::SAVED_TOKEN_INVALID_MSG;

const TOKEN_ENV: &str = "QUOTABAR_LIVE_COPILOT_TOKEN";
const PROXY_ENV: &str = "QUOTABAR_LIVE_PROXY_URL";
const EXPECT_ENV: &str = "QUOTABAR_LIVE_EXPECT";
const TRANSPORT_ERROR: &str = "Couldn't reach GitHub. Check your connection.";

struct TestKey;

impl Drop for TestKey {
    fn drop(&mut self) {
        crate::provider_accounts_crypto::set_test_master_key(None);
    }
}

fn value_contains(value: &serde_json::Value, needle: &str) -> bool {
    match value {
        serde_json::Value::String(text) => text.contains(needle),
        serde_json::Value::Array(items) => items.iter().any(|item| value_contains(item, needle)),
        serde_json::Value::Object(fields) => fields
            .iter()
            .any(|(key, item)| key.contains(needle) || value_contains(item, needle)),
        _ => false,
    }
}

#[test]
#[ignore = "live network qualification; see the module documentation"]
fn live_copilot_transport() {
    assert!(
        serves("copilot"),
        "set QUOTABAR_ENGINE_PROVIDERS=copilot for the live qualification process"
    );
    let token = std::env::var(TOKEN_ENV)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .expect("set QUOTABAR_LIVE_COPILOT_TOKEN");
    let expected = std::env::var(EXPECT_ENV).unwrap_or_else(|_| "invalid-token".to_string());
    assert!(
        matches!(expected.as_str(), "invalid-token" | "transport" | "success"),
        "unknown {EXPECT_ENV} value {expected:?}"
    );
    let proxy = std::env::var(PROXY_ENV)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .map(|url| {
            reqwest::Proxy::all(url)
                .expect("QUOTABAR_LIVE_PROXY_URL must be a valid proxy URL")
                .no_proxy(reqwest::NoProxy::from_string("localhost,127.0.0.1,::1"))
        });
    assert!(
        quotabar_engine::http::configure_plugin_host(proxy),
        "configure the live HTTP policy before any engine use"
    );

    let data = tempfile::tempdir().unwrap();
    crate::provider_accounts_crypto::set_test_master_key(Some([45; 32]));
    let _key = TestKey;
    paths::configure(Paths {
        home: data.path().join("home"),
        app_data: data.path().to_path_buf(),
    });
    quotabar_engine::host::set_host(Arc::new(EngineHost));
    provider_accounts::upsert_account(
        data.path(),
        ProviderAccount {
            instance_id: "copilot".into(),
            base_provider_id: "copilot".into(),
            label: String::new(),
            credential: ProviderCredential {
                access_token: Some(token.clone()),
                ..Default::default()
            },
            codex_home: None,
        },
    )
    .unwrap();
    let saved = provider_accounts::get_account(data.path(), "copilot")
        .unwrap()
        .unwrap();
    let account = ProviderAccountContext {
        instance_id: saved.instance_id,
        base_provider_id: saved.base_provider_id,
        label: saved.label,
        credential: (!saved.credential.is_empty()).then_some(saved.credential),
        codex_home: None,
        store_path: Some(provider_accounts::store_path(data.path())),
    };
    let plugin = engine_metadata::load(data.path(), "copilot").unwrap();
    assert!(plugin.entry_script.is_empty());
    let (output, payloads) = CollectedProbe::collect(
        &plugin,
        &data.path().to_path_buf(),
        "live-qualification",
        Some(account),
        false,
        None,
    )
    .accept(|output, payloads| (output, payloads))
    .expect("the live result must pass account acceptance");
    assert!(payloads.is_empty(), "Copilot emits no local history");
    let serialized = serde_json::to_string(&output).unwrap();
    let parsed = serde_json::to_value(&output).unwrap();
    assert!(
        !serialized.contains(&token)
            && !value_contains(&parsed, &token)
            && !format!("{output:?}").contains(&token),
        "the token leaked into output"
    );

    let error = probe_error_message(&output);
    match expected.as_str() {
        "invalid-token" => assert_eq!(
            error,
            Some(SAVED_TOKEN_INVALID_MSG),
            "live 401 classification failed"
        ),
        "transport" => assert_eq!(
            error,
            Some(TRANSPORT_ERROR),
            "live transport failure failed"
        ),
        "success" => {
            assert!(error.is_none(), "live usage refresh failed: {error:?}");
            assert!(
                !output.lines.is_empty(),
                "a live usage refresh returned no lines"
            );
        }
        _ => unreachable!("the expected value was validated above"),
    }
    println!(
        "copilot live transport: {expected} -> {:?} ({} lines, plan {:?})",
        error,
        output.lines.len(),
        output.plan
    );
}

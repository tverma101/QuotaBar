//! Saved quota responses through the shared provider and the retained QuickJS plugin.

use super::{fixture_support::presentation, *};
use crate::plugin_engine::host_api::{install_http_mock, take_http_mock_requests};
use crate::plugin_engine::{manifest::load_single_plugin, runtime::CollectedProbe};
use crate::provider_accounts::ProviderCredential;
use quotabar_engine::providers::zai::{QUOTA_URL, SUBSCRIPTION_URL, fixture_support as fixtures};

fn isolated_plugin() -> LoadedPlugin {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/zai");
    let mut plugin = load_single_plugin(&path).unwrap();
    plugin.entry_script.push_str(
        r#"
        ;const fixtureProbe = globalThis.__openusage_plugin.probe;
        globalThis.__openusage_plugin.probe = function(ctx) {
            ctx.nowIso = "2026-07-15T11:30:00.000Z";
            const forbid = () => { throw new Error("fixture forbids local credential discovery"); };
            ctx.host.env.get = forbid;
            for (const operation of Object.keys(ctx.host.fs)) {
                if (typeof ctx.host.fs[operation] === "function") ctx.host.fs[operation] = forbid;
            }
            // This corpus isolates live quota normalization; dispatch tests cover real ZCode data.
            ctx.host.zcode.scan = () => "{}";
            return fixtureProbe(ctx);
        };
    "#,
    );
    plugin
}

#[test]
fn shared_zai_quota_fixtures_match_bridge_and_retained_plugin_twice_per_account() {
    let plugin = isolated_plugin();
    assert_eq!(
        PROVIDERS,
        ["hermes", "openrouter", "copilot", "zai"],
        "fixtures must preserve the explicit opt-in allowlist"
    );
    for case in fixtures::cases() {
        let dir = tempfile::tempdir().unwrap();
        install_http_mock(
            (0..4)
                .flat_map(|_| case.endpoints(true))
                .map(|endpoint| (endpoint.status, endpoint.body_text.as_str()))
                .collect(),
        );
        for (index, snapshot) in fixtures::replay(&case).into_iter().enumerate() {
            fixtures::assert_matches(
                &case.name,
                "engine facts",
                &fixtures::facts(&snapshot),
                &case.expected,
            );
            let base = index < 2;
            let instance = if base { "zai" } else { "zai:work" };
            let name = if base { "Z.ai" } else { "Z.ai (Work)" };
            let shared = plugin_output(snapshot, instance, name, &plugin.icon_data_url);
            let account = ProviderAccountContext {
                instance_id: instance.into(),
                base_provider_id: "zai".into(),
                label: if base { String::new() } else { "Work".into() },
                credential: Some(ProviderCredential {
                    access_token: Some(fixtures::KEYS[usize::from(!base)].into()),
                    ..Default::default()
                }),
                codex_home: None,
                store_path: None,
            };
            let (legacy, daily) = CollectedProbe::collect(
                &plugin,
                &dir.path().to_path_buf(),
                "test",
                Some(account),
                false,
                None,
            )
            .accept(|output, payloads| (output, payloads))
            .unwrap();
            assert!(
                daily.is_empty(),
                "quota-only fixtures must not emit machine history"
            );
            for output in [&shared, &legacy] {
                assert_eq!(output.provider_id, instance);
                assert_eq!(output.display_name, name);
                assert_eq!(output.icon_url, plugin.icon_data_url);
                let encoded = serde_json::to_string(output).unwrap();
                for secret in fixtures::KEYS
                    .into_iter()
                    .chain(["fixture-response-secret"])
                {
                    assert!(!encoded.contains(secret));
                }
            }
            fixtures::assert_matches(
                &case.name,
                "bridge presentation",
                &presentation(&shared),
                &case.presentation,
            );
            fixtures::assert_matches(
                &case.name,
                "retained plugin presentation",
                &presentation(&legacy),
                case.legacy_presentation
                    .as_ref()
                    .unwrap_or(&case.presentation),
            );
        }
        let requests = take_http_mock_requests();
        let count = case.endpoints(true).len();
        assert_eq!(requests.len(), 4 * count, "{} request count", case.name);
        for (index, request) in requests.iter().enumerate() {
            assert_eq!(
                request.url,
                if index % count == 0 {
                    QUOTA_URL
                } else {
                    SUBSCRIPTION_URL
                }
            );
            assert_eq!(request.method, "GET");
            assert!(request.body_text.is_none());
            assert_eq!(
                request.headers.get("Accept").map(String::as_str),
                Some("application/json")
            );
            assert_eq!(
                request.headers.get("Authorization"),
                Some(&format!("Bearer {}", fixtures::KEYS[index / (2 * count)]))
            );
        }
        assert!(!crate::usage_history::usage_history_db_path(dir.path()).exists());
    }
}

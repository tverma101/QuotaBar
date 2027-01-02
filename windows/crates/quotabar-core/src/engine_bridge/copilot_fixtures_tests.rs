//! Compare the engine and retained QuickJS plugin using the same saved HTTP fixtures.

use super::{fixture_support::presentation, *};
use crate::plugin_engine::host_api::{install_http_mock, take_http_mock_requests};
use crate::plugin_engine::manifest::load_single_plugin;
use crate::plugin_engine::runtime::CollectedProbe;
use crate::provider_accounts::ProviderCredential;
use quotabar_engine::providers::copilot::client::USAGE_URL;
use quotabar_engine::providers::copilot::fixture_support as fixtures;

fn isolated_plugin() -> LoadedPlugin {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/copilot");
    let mut plugin = load_single_plugin(&path).unwrap();
    plugin.entry_script.push_str(
        r#"
        ;const fixtureProbe = globalThis.__openusage_plugin.probe;
        globalThis.__openusage_plugin.probe = function(ctx) {
            const forbid = () => { throw new Error("fixture forbids local credential discovery"); };
            ctx.host.env.get = forbid;
            for (const operation of Object.keys(ctx.host.fs)) {
                if (typeof ctx.host.fs[operation] === "function") ctx.host.fs[operation] = forbid;
            }
            if (ctx.host.keychain) {
                for (const operation of Object.keys(ctx.host.keychain)) {
                    if (typeof ctx.host.keychain[operation] === "function") ctx.host.keychain[operation] = forbid;
                }
            }
            return fixtureProbe(ctx);
        };
    "#,
    );
    plugin
}

#[test]
fn shared_copilot_fixtures_match_bridge_and_retained_plugin_twice_per_account() {
    let plugin = isolated_plugin();
    assert_eq!(
        PROVIDERS,
        ["hermes", "openrouter", "copilot", "zai"],
        "fixtures must preserve the explicit opt-in allowlist"
    );
    for case in fixtures::cases() {
        let dir = tempfile::tempdir().unwrap();
        let legacy = case.legacy_responses();
        let installed: Vec<(u16, &str)> = (0..4)
            .flat_map(|_| {
                legacy
                    .iter()
                    .map(|response| (response.status, response.body_text.as_str()))
            })
            .collect();
        install_http_mock(installed);
        for (index, snapshot) in fixtures::replay(&case).into_iter().enumerate() {
            fixtures::assert_matches(
                &case.name,
                "engine facts",
                &fixtures::facts(&snapshot),
                &case.expected,
            );
            let base = index < 2;
            let instance = if base { "copilot" } else { "copilot:work" };
            let name = if base { "Copilot" } else { "Copilot (Work)" };
            let key = fixtures::KEYS[usize::from(!base)];
            let shared = plugin_output(snapshot, instance, name, &plugin.icon_data_url);
            let account = ProviderAccountContext {
                instance_id: instance.into(),
                base_provider_id: "copilot".into(),
                label: if base { String::new() } else { "Work".into() },
                credential: Some(ProviderCredential {
                    access_token: Some(key.into()),
                    ..Default::default()
                }),
                codex_home: None,
                store_path: None,
            };
            let (legacy_output, payloads) = CollectedProbe::collect(
                &plugin,
                &dir.path().to_path_buf(),
                "test",
                Some(account),
                false,
                None,
            )
            .accept(|output, payloads| (output, payloads))
            .unwrap();
            assert!(payloads.is_empty(), "Copilot must not emit machine history");
            for output in [&shared, &legacy_output] {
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
                &presentation(&legacy_output),
                case.legacy_presentation
                    .as_ref()
                    .unwrap_or(&case.presentation),
            );
        }
        let requests = take_http_mock_requests();
        assert_eq!(
            requests.len(),
            4 * legacy.len(),
            "{} request count",
            case.name
        );
        for (index, request) in requests.iter().enumerate() {
            let run = index / legacy.len();
            let expected = &legacy[index % legacy.len()];
            let key = fixtures::KEYS[run / 2];
            assert_eq!(request.url, expected.url);
            assert_eq!(request.method, "GET");
            assert!(request.body_text.is_none());
            assert_eq!(
                request.headers.get("Authorization"),
                Some(&format!("token {key}"))
            );
            assert_eq!(
                request.headers.get("Accept").map(String::as_str),
                Some(if expected.url == USAGE_URL {
                    "application/json"
                } else {
                    "application/vnd.github+json"
                })
            );
        }
        assert!(!crate::usage_history::usage_history_db_path(dir.path()).exists());
    }
}

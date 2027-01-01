//! Compare the engine and retained QuickJS plugin using the same saved HTTP fixtures.

use super::*;
use crate::plugin_engine::host_api::{install_http_mock, take_http_mock_requests};
use crate::plugin_engine::manifest::load_single_plugin;
use crate::plugin_engine::runtime::CollectedProbe;
use crate::provider_accounts::ProviderCredential;
use quotabar_engine::providers::openrouter::{CREDITS_URL, KEY_URL, fixture_support as fixtures};
use serde_json::Value;

/// Keep output fields, order and measurements. Normalize absent optional values, color case and
/// insignificant decimal zeroes in dollar text only. Never round or normalize measured numbers.
pub(super) fn presentation(output: &PluginOutput) -> Value {
    fn normalize(value: &mut Value) {
        match value {
            Value::Object(fields) => {
                fields.retain(|_, value| !value.is_null());
                if let Some(Value::String(color)) = fields.get_mut("color") {
                    color.make_ascii_lowercase();
                }
                if let Some(Value::String(text)) = fields.get_mut("value")
                    && text.starts_with('$')
                    && let Some((_, fraction)) = text.split_once('.')
                    && !fraction.is_empty()
                    && fraction.bytes().all(|byte| byte.is_ascii_digit())
                {
                    *text = text.trim_end_matches('0').trim_end_matches('.').to_string();
                }
                for value in fields.values_mut() {
                    normalize(value);
                }
            }
            Value::Array(values) => values.iter_mut().for_each(normalize),
            _ => {}
        }
    }
    let mut value = serde_json::to_value(output).unwrap();
    let fields = value.as_object_mut().unwrap();
    // Identity and icon are checked separately, not part of the provider's measured response.
    for key in ["providerId", "displayName", "iconUrl"] {
        fields.remove(key);
    }
    normalize(&mut value);
    value
}

fn isolated_plugin() -> LoadedPlugin {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../plugins/openrouter");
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
            return fixtureProbe(ctx);
        };
    "#,
    );
    plugin
}

#[test]
fn shared_openrouter_fixtures_match_bridge_and_retained_plugin_twice() {
    let plugin = isolated_plugin();
    assert_eq!(
        PROVIDERS,
        ["hermes", "openrouter"],
        "fixtures must preserve the explicit opt-in allowlist"
    );
    for case in fixtures::cases() {
        let dir = tempfile::tempdir().unwrap();
        install_http_mock(
            (0..2)
                .flat_map(|_| [&case.credits, &case.key])
                .map(|endpoint| (endpoint.status, endpoint.body_text.as_str()))
                .collect(),
        );
        let snapshots = fixtures::replay(&case);
        for (index, snapshot) in snapshots.into_iter().enumerate() {
            fixtures::assert_matches(
                &case.name,
                "engine facts",
                &fixtures::facts(&snapshot),
                &case.expected,
            );
            let instance = if index == 0 {
                "openrouter"
            } else {
                "openrouter:work"
            };
            let name = if index == 0 {
                "OpenRouter"
            } else {
                "OpenRouter (Work)"
            };
            let shared = plugin_output(snapshot, instance, name, &plugin.icon_data_url);
            let account = ProviderAccountContext {
                instance_id: instance.into(),
                base_provider_id: "openrouter".into(),
                label: if index == 0 {
                    String::new()
                } else {
                    "Work".into()
                },
                credential: Some(ProviderCredential {
                    access_token: Some(fixtures::FIXTURE_KEY.into()),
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
            assert!(daily.is_empty(), "OpenRouter must not emit machine history");
            for output in [&shared, &legacy] {
                assert_eq!(output.provider_id, instance);
                assert_eq!(output.display_name, name);
                assert_eq!(output.icon_url, plugin.icon_data_url);
                let encoded = serde_json::to_string(output).unwrap();
                assert!(!encoded.contains(fixtures::FIXTURE_KEY));
                assert!(!encoded.contains("fixture-response-secret"));
            }
            fixtures::assert_matches(
                &case.name,
                "bridge presentation",
                &presentation(&shared),
                &case.presentation,
            );
            let expected_legacy = case
                .legacy_presentation
                .as_ref()
                .unwrap_or(&case.presentation);
            fixtures::assert_matches(
                &case.name,
                "retained plugin presentation",
                &presentation(&legacy),
                expected_legacy,
            );
        }
        let requests = take_http_mock_requests();
        assert_eq!(requests.len(), 4, "{} request count", case.name);
        for (index, request) in requests.iter().enumerate() {
            assert_eq!(
                request.url,
                if index % 2 == 0 { CREDITS_URL } else { KEY_URL }
            );
            assert_eq!(request.method, "GET");
            assert!(request.body_text.is_none());
            assert!(
                request
                    .headers
                    .get("Authorization")
                    .is_some_and(|value| value == &format!("Bearer {}", fixtures::FIXTURE_KEY))
            );
        }
    }
}

#[test]
fn presentation_keeps_meaningful_amount_changes_and_row_order() {
    let make = |value: &str| {
        serde_json::from_value::<PluginOutput>(serde_json::json!({
        "providerId":"openrouter", "displayName":"OpenRouter", "iconUrl":"icon", "plan":null,
        "lines":[{"type":"text","label":"Today","value":value,"color":null,"subtitle":null,"modelBreakdown":null,"statusDot":null,"expiryTooltip":null}]
    })).unwrap()
    };
    assert_eq!(presentation(&make("$1.00")), presentation(&make("$1")));
    assert_ne!(presentation(&make("$1.01")), presentation(&make("$1")));
    assert_ne!(presentation(&make("$1.001")), presentation(&make("$1")));
    let mut ordered = make("$1");
    let mut second = ordered.lines[0].clone();
    if let MetricLine::Text { label, .. } = &mut second {
        *label = "This Week".into();
    }
    ordered.lines.push(second);
    let mut reversed = ordered.clone();
    reversed.lines.reverse();
    assert_ne!(presentation(&ordered), presentation(&reversed));
}

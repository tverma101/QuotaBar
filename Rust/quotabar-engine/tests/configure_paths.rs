#![cfg(not(feature = "google-private-access"))]

use quotabar_engine::engine::Engine;
use serde_json::{json, Value};

#[test]
fn first_rpc_configures_home_before_built_in_providers_are_created() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let app_data = root.path().join("app-data");
    let conversations = home.join(".gemini/antigravity/conversations");
    std::fs::create_dir_all(&conversations).unwrap();
    std::fs::write(conversations.join("fixture.db"), b"").unwrap();

    let engine = Engine::global();
    let configured: Value = serde_json::from_str(
        &engine.call(
            &json!({
                "method": "configure", "params": {"home": home, "appData": app_data}
            })
            .to_string(),
        ),
    )
    .unwrap();
    assert_eq!(configured, json!({"ok": null}));
    let result: Value = serde_json::from_str(
        &engine.call(r#"{"method":"hasLocalCredentials","params":{"providerId":"antigravity"}}"#),
    )
    .unwrap();
    assert_eq!(result, json!({"ok": true}));
}

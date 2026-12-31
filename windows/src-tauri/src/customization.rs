//! Thin Tauri commands bridging the desktop frontend to the shared `quotabar_core::customization`
//! engine (`Rust/quotabar-engine/src/customization/`).

use quotabar_core::customization;
use serde_json::{json, Value};

fn dispatch_or_err(method: &str, params: Value) -> Result<Value, String> {
    match customization::dispatch(method, params) {
        Some(result) => result,
        None => Err(format!("unknown customization method: {method}")),
    }
}

#[tauri::command]
pub(crate) fn customization_catalog() -> Result<Value, String> {
    dispatch_or_err("customizationCatalog", json!({}))
}

#[tauri::command]
pub(crate) fn customization_reconcile(request: Value) -> Result<Value, String> {
    dispatch_or_err("customizationReconcile", request)
}

#[tauri::command]
pub(crate) fn customization_merge_preserved_ids(
    ordered: Vec<String>,
    previous: Vec<String>,
) -> Vec<String> {
    customization::merge_preserved_ids(&ordered, &previous)
}

#[tauri::command]
pub(crate) fn customization_reorder_subset(
    full_order: Vec<String>,
    reordered_subset: Vec<String>,
) -> Vec<String> {
    customization::reorder_subset_preserving_rest(&full_order, &reordered_subset)
}

#[tauri::command]
pub(crate) fn customization_migrate_identities(request: Value) -> Result<Value, String> {
    dispatch_or_err("customizationMigrateIdentities", request)
}

#[tauri::command]
pub(crate) fn customization_envelope_encode(request: Value) -> Result<Value, String> {
    dispatch_or_err("customizationEnvelopeEncode", request)
}

#[tauri::command]
pub(crate) fn customization_envelope_decode(raw: String) -> Result<Value, String> {
    dispatch_or_err("customizationEnvelopeDecode", json!({ "raw": raw }))
}

#[tauri::command]
pub(crate) fn customization_portable_parse(raw: String) -> Result<Value, String> {
    dispatch_or_err("customizationPortableParse", json!({ "text": raw }))
}

#[tauri::command]
pub(crate) fn customization_portable_preview(request: Value) -> Result<Value, String> {
    dispatch_or_err("customizationPortablePreview", request)
}

#[tauri::command]
pub(crate) fn customization_portable_export(request: Value) -> Result<Value, String> {
    dispatch_or_err("customizationPortableExport", request)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_ten_tauri_customization_commands_dispatch_and_round_trip() {
        // 1. customization_catalog
        let catalog_reply = customization_catalog().expect("catalog command must succeed");
        assert!(catalog_reply.get("catalog").is_some());
        assert!(catalog_reply
            .get("catalogChecksum")
            .and_then(Value::as_str)
            .is_some_and(|s| !s.is_empty()));

        // 2. customization_merge_preserved_ids
        assert_eq!(
            customization_merge_preserved_ids(
                vec!["a".into(), "c".into(), "b".into()],
                vec!["a".into(), "dormant".into(), "b".into(), "c".into()]
            ),
            vec![
                "a".to_string(),
                "dormant".to_string(),
                "c".to_string(),
                "b".to_string()
            ]
        );

        // 3. customization_reorder_subset
        assert_eq!(
            customization_reorder_subset(
                vec!["a".into(), "off".into(), "b".into()],
                vec!["b".into(), "a".into()]
            ),
            vec!["b".to_string(), "off".to_string(), "a".to_string()]
        );

        // 4. customization_reconcile
        let reconciled = customization_reconcile(json!({
            "state": {
                "providerOrder": ["claude", "dormant"],
                "visibleMetricIds": ["claude.session", "dormant.m"]
            },
            "activeCatalog": {
                "providers": [{
                    "id": "claude",
                    "family": "claude",
                    "metrics": [{ "id": "claude.session", "pinnable": true }]
                }]
            },
            "policy": { "seedNewDefaults": false }
        }))
        .expect("reconcile command must succeed");
        assert_eq!(
            reconciled["preserved"]["visibleMetricIds"],
            json!(["dormant.m"])
        );

        // 5. customization_migrate_identities
        let migrated = customization_migrate_identities(json!({
            "state": { "providerOrder": ["claude"] },
            "transitions": [{ "from": "claude", "to": "claude@acct1", "kind": "move" }]
        }))
        .expect("migrate command must succeed");
        assert_eq!(migrated["changed"], json!(true));
        assert_eq!(migrated["state"]["providerOrder"], json!(["claude@acct1"]));

        // 6 & 7. customization_envelope_encode / customization_envelope_decode
        let encoded = customization_envelope_encode(json!({
            "payload": { "order": ["claude"] },
            "appVersion": "0.7.0",
            "updatedAt": "2026-01-01T00:00:00Z"
        }))
        .expect("envelope encode must succeed");
        let raw_envelope = serde_json::to_string(&encoded).unwrap();
        let decoded = customization_envelope_decode(raw_envelope)
            .expect("envelope decode must succeed");
        assert_eq!(decoded["valid"], json!(true));
        assert_eq!(decoded["envelope"]["payload"]["order"], json!(["claude"]));

        // 8. customization_portable_parse (regression test for `text` param key)
        let profile_text = json!({
            "schema": "quotabar.layout.v1",
            "settings": { "density": "compact" },
            "providers": [{
                "id": "claude",
                "enabled": true,
                "menuBarVisible": true,
                "metrics": [{ "id": "claude.session", "visible": true, "onDemand": false, "pinned": true }]
            }]
        })
        .to_string();
        let parsed = customization_portable_parse(profile_text)
            .expect("portable parse must accept `raw` string and forward as `text`");
        assert_eq!(parsed["schema"], json!("quotabar.layout.v1"));

        // 9. customization_portable_preview
        let preview = customization_portable_preview(json!({
            "document": parsed,
            "currentState": {},
            "activeCatalog": {
                "providers": [{
                    "id": "claude",
                    "family": "claude",
                    "metrics": [{ "id": "claude::Session", "pinnable": true }]
                }]
            },
            "platform": "windows",
            "metricSeparator": "doubleColon"
        }))
        .expect("portable preview must succeed");
        assert_eq!(preview["supported"]["providers"], json!(1));
        assert_eq!(preview["supported"]["metrics"], json!(1));

        // 10. customization_portable_export
        let exported = customization_portable_export(json!({
            "state": {
                "providerOrder": ["claude"],
                "visibleMetricIds": ["claude::Session"],
                "pinnedMetricIds": ["claude::Session"]
            },
            "activeCatalog": {
                "providers": [{
                    "id": "claude",
                    "family": "claude",
                    "metrics": [{ "id": "claude::Session", "pinnable": true }]
                }]
            },
            "settings": { "density": "compact" },
            "metricSeparator": "doubleColon"
        }))
        .expect("portable export must succeed");
        assert_eq!(exported["schema"], json!("quotabar.layout.v1"));
        assert_eq!(exported["providers"][0]["id"], json!("claude"));
    }
}

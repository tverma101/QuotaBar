use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

const CATALOG_JSON: &str = include_str!("customization_catalog.json");

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CustomizationCatalog {
    pub schema_version: u32,
    pub max_pins_per_provider: usize,
    pub defaults: DefaultLayoutCatalog,
    pub retired: RetiredRegistry,
    pub settings: Vec<SettingSpec>,
    pub providers: Vec<ProviderSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DefaultLayoutCatalog {
    #[serde(rename = "enabledProviderIDs")]
    pub enabled_provider_ids: Vec<String>,
    pub provider_order_head: Vec<String>,
    #[serde(rename = "metricIDs")]
    pub metric_ids: Vec<String>,
    #[serde(rename = "migrationBaselineMetricIDs")]
    pub migration_baseline_metric_ids: Vec<String>,
    #[serde(rename = "pinnedMetricIDs")]
    pub pinned_metric_ids: Vec<String>,
    #[serde(rename = "migrationBaselinePinnedMetricIDs")]
    pub migration_baseline_pinned_metric_ids: Vec<String>,
    #[serde(rename = "expandedMetricIDs")]
    pub expanded_metric_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RetiredRegistry {
    #[serde(rename = "metricIDs")]
    pub metric_ids: Vec<String>,
    #[serde(default)]
    pub metric_labels: BTreeMap<String, Vec<String>>,
    #[serde(rename = "providerIDs")]
    pub provider_ids: Vec<String>,
    #[serde(default)]
    pub provider_aliases: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SettingSpec {
    pub key: String,
    pub kind: SettingKind,
    #[serde(default)]
    pub options: Vec<String>,
    pub default_value: String,
    pub portability: SettingPortability,
    #[serde(default)]
    pub platforms: Vec<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum SettingKind {
    Enum,
    Bool,
    Period,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum SettingPortability {
    Portable,
    LocalOnly,
    PreviouslyPortable,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProviderSpec {
    pub id: String,
    pub family: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub windows_id: Option<String>,
    pub display_name: String,
    #[serde(default)]
    pub platforms: Vec<String>,
    #[serde(default)]
    pub metrics: Vec<MetricSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MetricSpec {
    pub key: String,
    pub label: String,
    #[serde(default)]
    pub pinnable: bool,
    #[serde(default)]
    pub default_on_demand: bool,
    #[serde(default)]
    pub hides_when_empty: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CatalogReply {
    pub catalog: CustomizationCatalog,
    pub catalog_checksum: String,
}

pub fn catalog() -> &'static CustomizationCatalog {
    static INSTANCE: OnceLock<CustomizationCatalog> = OnceLock::new();
    INSTANCE.get_or_init(|| {
        serde_json::from_str(CATALOG_JSON)
            .expect("embedded customization_catalog.json must be valid JSON")
    })
}

pub fn catalog_reply() -> CatalogReply {
    let cat = catalog().clone();
    let raw_value: Value = serde_json::from_str(CATALOG_JSON)
        .expect("embedded customization_catalog.json must be valid JSON");
    let checksum = sha256_hex(&canonical_json_bytes(&raw_value));
    CatalogReply {
        catalog: cat,
        catalog_checksum: checksum,
    }
}

impl CustomizationCatalog {
    pub fn retired_metric_set(&self) -> BTreeSet<&str> {
        self.retired.metric_ids.iter().map(String::as_str).collect()
    }

    pub fn retired_provider_set(&self) -> BTreeSet<&str> {
        self.retired
            .provider_ids
            .iter()
            .map(String::as_str)
            .collect()
    }

    pub fn is_retired_metric(&self, id: &str) -> bool {
        self.retired.metric_ids.iter().any(|entry| entry == id)
    }

    pub fn is_retired_provider(&self, id: &str) -> bool {
        self.retired.provider_ids.iter().any(|entry| entry == id)
    }

    pub fn setting(&self, key: &str) -> Option<&SettingSpec> {
        self.settings.iter().find(|spec| spec.key == key)
    }

    pub fn portable_setting_keys(&self) -> BTreeSet<&str> {
        self.settings
            .iter()
            .filter(|spec| spec.portability == SettingPortability::Portable)
            .map(|spec| spec.key.as_str())
            .collect()
    }

    pub fn canonical_provider_id<'a>(&'a self, id: &'a str) -> &'a str {
        if let Some(aliased) = self.retired.provider_aliases.get(id) {
            return aliased.as_str();
        }
        for provider in &self.providers {
            if provider.windows_id.as_deref() == Some(id) {
                return provider.id.as_str();
            }
        }
        id
    }

    pub fn provider(&self, id: &str) -> Option<&ProviderSpec> {
        let canonical = self.canonical_provider_id(id);
        self.providers
            .iter()
            .find(|provider| provider.id == canonical)
    }

    pub fn metric_spec(&self, provider_id: &str, metric_key: &str) -> Option<&MetricSpec> {
        self.provider(provider_id)?
            .metrics
            .iter()
            .find(|metric| metric.key == metric_key)
    }

    pub fn metric_key_for_label(&self, provider_id: &str, label: &str) -> Option<&str> {
        self.provider(provider_id)?
            .metrics
            .iter()
            .find(|metric| metric.label == label)
            .map(|metric| metric.key.as_str())
    }
}

/// Produce deterministic compact JSON with recursively sorted object keys and preserved array order.
pub fn canonical_json_bytes(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    write_canonical_json(value, &mut out);
    out
}

fn write_canonical_json(value: &Value, out: &mut Vec<u8>) {
    match value {
        Value::Object(map) => {
            out.push(b'{');
            let sorted: BTreeMap<&str, &Value> = map.iter().map(|(k, v)| (k.as_str(), v)).collect();
            for (index, (key, val)) in sorted.into_iter().enumerate() {
                if index > 0 {
                    out.push(b',');
                }
                let encoded_key = serde_json::to_string(key).expect("string serialization");
                out.extend_from_slice(encoded_key.as_bytes());
                out.push(b':');
                write_canonical_json(val, out);
            }
            out.push(b'}');
        }
        Value::Array(items) => {
            out.push(b'[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push(b',');
                }
                write_canonical_json(item, out);
            }
            out.push(b']');
        }
        _ => {
            let encoded = serde_json::to_string(value).expect("primitive JSON serialization");
            out.extend_from_slice(encoded.as_bytes());
        }
    }
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut hex = String::with_capacity(digest.len() * 2);
    for byte in digest {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    hex
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_catalog_is_valid_and_has_unique_keys() {
        let cat = catalog();
        assert_eq!(cat.schema_version, 1);
        assert_eq!(cat.max_pins_per_provider, 2);

        let mut setting_keys = BTreeSet::new();
        for setting in &cat.settings {
            assert!(
                setting_keys.insert(setting.key.as_str()),
                "duplicate setting key: {}",
                setting.key
            );
        }
        assert!(setting_keys.contains("show-provider-breakdown"));

        let mut provider_ids = BTreeSet::new();
        for provider in &cat.providers {
            assert!(
                provider_ids.insert(provider.id.as_str()),
                "duplicate provider id: {}",
                provider.id
            );
            let mut metric_keys = BTreeSet::new();
            for metric in &provider.metrics {
                assert!(
                    metric_keys.insert(metric.key.as_str()),
                    "duplicate metric key: {}.{}",
                    provider.id,
                    metric.key
                );
            }
        }
        assert!(provider_ids.contains("claude"));
        assert!(provider_ids.contains("codex"));
        assert!(provider_ids.contains("cursor"));
        assert!(provider_ids.contains("devin"));
        assert!(provider_ids.contains("zai"));
        assert!(provider_ids.contains("antigravity"));
    }

    #[test]
    fn portable_layout_resource_matches_embedded_catalog() {
        let resource_path = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("..")
            .join("Sources")
            .join("QuotaBar")
            .join("Resources")
            .join("portable_layout.json");
        let raw = std::fs::read_to_string(&resource_path)
            .expect("Sources/QuotaBar/Resources/portable_layout.json must exist");
        let json: serde_json::Value =
            serde_json::from_str(&raw).expect("portable_layout.json must be valid JSON");
        let cat = catalog();

        let file_settings: BTreeSet<&str> = json["settings"]
            .as_array()
            .expect("settings array")
            .iter()
            .map(|v| v.as_str().expect("string setting key"))
            .collect();
        assert_eq!(
            file_settings,
            cat.portable_setting_keys(),
            "portable_layout.json settings drifted from customization_catalog.json"
        );

        let file_providers = json["providers"].as_object().expect("providers object");
        let cross_platform_providers: Vec<&ProviderSpec> = cat
            .providers
            .iter()
            .filter(|p| {
                p.platforms.iter().any(|pl| pl == "macos")
                    && p.platforms.iter().any(|pl| pl == "windows")
            })
            .collect();
        assert_eq!(
            file_providers.len(),
            cross_platform_providers.len(),
            "portable_layout.json provider count drifted from cross-platform catalog providers"
        );
        for provider in cross_platform_providers {
            let entry = file_providers
                .get(&provider.id)
                .and_then(|v| v.as_object())
                .unwrap_or_else(|| {
                    panic!(
                        "provider '{}' missing from Sources/QuotaBar/Resources/portable_layout.json",
                        provider.id
                    )
                });
            assert_eq!(
                entry.len(),
                provider.metrics.len(),
                "metric count mismatch for provider '{}'",
                provider.id
            );
            for metric in &provider.metrics {
                assert_eq!(
                    entry.get(&metric.key).and_then(|v| v.as_str()),
                    Some(metric.label.as_str()),
                    "metric label mismatch for '{}.{}'",
                    provider.id,
                    metric.key
                );
            }
        }
    }

    #[test]
    fn canonical_json_sorts_nested_keys_deterministically() {
        let a = serde_json::json!({"b": 1, "a": {"z": true, "m": [2, 1]}});
        let b = serde_json::json!({"a": {"m": [2, 1], "z": true}, "b": 1});
        assert_eq!(canonical_json_bytes(&a), canonical_json_bytes(&b));
        assert_eq!(
            String::from_utf8(canonical_json_bytes(&a)).unwrap(),
            r#"{"a":{"m":[2,1],"z":true},"b":1}"#
        );
    }
}

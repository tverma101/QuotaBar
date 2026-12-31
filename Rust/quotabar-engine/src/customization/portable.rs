use super::catalog::{
    canonical_json_bytes, catalog, sha256_hex, CustomizationCatalog, SettingKind,
};
use super::model::{ActiveCatalog, CustomizationState, MetricSeparator, Platform};
use super::reconcile::provider_family_prefix;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

pub const PORTABLE_SCHEMA_V1: &str = "quotabar.layout.v1";
pub const MAX_PORTABLE_PROFILE_BYTES: usize = 256 * 1024;
const MAX_ARGUMENT_BYTES: usize = 512;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PortableDocument {
    pub schema: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub settings: Option<BTreeMap<String, String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub menu_bar_usage_shown: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub all_codex_accounts_hidden: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub windows_default_spend_periods: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub providers: Option<Vec<PortableProvider>>,
    #[serde(flatten)]
    pub unknown_fields: Map<String, Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PortableProvider {
    pub id: String,
    pub enabled: bool,
    pub menu_bar_visible: bool,
    pub metrics: Vec<PortableMetric>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PortableMetric {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub visible: bool,
    pub on_demand: bool,
    pub pinned: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub on_demand_on_enable: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub explicitly_enabled: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PortableExportRequest {
    pub state: CustomizationState,
    pub active_catalog: ActiveCatalog,
    #[serde(default)]
    pub settings: BTreeMap<String, String>,
    #[serde(default)]
    pub windows_default_spend_periods: Option<bool>,
    #[serde(default)]
    pub metric_separator: MetricSeparator,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PortablePreviewRequest {
    pub document: PortableDocument,
    pub current_state: CustomizationState,
    pub active_catalog: ActiveCatalog,
    #[serde(default)]
    pub platform: Platform,
    #[serde(default)]
    pub metric_separator: MetricSeparator,
    #[serde(default)]
    pub max_spend_period_days: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DormantEntry {
    pub kind: String,
    pub id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SupportedCounts {
    pub settings: usize,
    pub providers: usize,
    pub metrics: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PortablePreview {
    pub document: PortableDocument,
    pub supported: SupportedCounts,
    pub skipped: usize,
    pub dormant: Vec<DormantEntry>,
    pub notes: Vec<String>,
    pub apply_fingerprint: String,
}

pub fn parse_portable(text: &str) -> Result<PortableDocument, String> {
    if text.len() > MAX_PORTABLE_PROFILE_BYTES {
        return Err("Choose a profile under 256 KB.".to_string());
    }
    let raw: Value = serde_json::from_str(text)
        .map_err(|_| "Choose a valid QuotaBar JSON profile.".to_string())?;
    if !raw.is_object() {
        return Err("The profile has an invalid entry.".to_string());
    }
    let doc: PortableDocument = serde_json::from_value(raw)
        .map_err(|e| format!("The profile has a missing or invalid entry: {e}"))?;
    validate_document_syntax(&doc)?;
    Ok(doc)
}

pub fn validate_document_syntax(doc: &PortableDocument) -> Result<(), String> {
    if doc.schema != PORTABLE_SCHEMA_V1 {
        return Err("Choose a QuotaBar layout profile.".to_string());
    }
    if let Some(settings) = &doc.settings {
        for (key, value) in settings {
            if !is_short_single_line(key) || !is_short_single_line(value) {
                return Err(
                    "Setting names and values must be single lines of 1 to 512 bytes.".to_string(),
                );
            }
        }
    }
    if let Some(providers) = &doc.providers {
        let mut seen_providers: HashSet<&str> = HashSet::new();
        for provider in providers {
            if !is_short_single_line(&provider.id) {
                return Err("Provider IDs must be single lines of 1 to 512 bytes.".to_string());
            }
            if !seen_providers.insert(provider.id.as_str()) {
                return Err("The profile lists a provider or metric twice.".to_string());
            }
            let mut seen_metrics: HashSet<&str> = HashSet::new();
            for metric in &provider.metrics {
                if !is_short_single_line(&metric.id) {
                    return Err("Metric IDs must be single lines of 1 to 512 bytes.".to_string());
                }
                if !seen_metrics.insert(metric.id.as_str()) {
                    return Err("The profile lists a provider or metric twice.".to_string());
                }
                if metric.explicitly_enabled == Some(true) && !metric.visible {
                    return Err(format!(
                        "{} cannot be explicitly enabled while hidden.",
                        metric.id
                    ));
                }
                if metric.on_demand_on_enable == Some(true) && (metric.visible || metric.on_demand)
                {
                    return Err(format!(
                        "{} cannot wait to move On Demand when it is already visible or On Demand.",
                        metric.id
                    ));
                }
            }
        }
    }
    Ok(())
}

pub fn export_portable(req: &PortableExportRequest) -> PortableDocument {
    let cat = catalog();
    let portable_settings = cat.portable_setting_keys();
    let settings: BTreeMap<String, String> = req
        .settings
        .iter()
        .filter(|(k, _)| portable_settings.contains(k.as_str()))
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();

    let local_by_base = map_portable_providers(cat, &req.active_catalog);
    let base_by_local: HashMap<&str, &str> = local_by_base
        .iter()
        .map(|(base, local)| (local.as_str(), base.as_str()))
        .collect();
    let active_by_id: HashMap<&str, &super::model::ActiveProvider> = req
        .active_catalog
        .providers
        .iter()
        .map(|p| (p.id.as_str(), p))
        .collect();
    let visible_set: HashSet<&str> = req
        .state
        .visible_metric_ids
        .iter()
        .map(String::as_str)
        .collect();

    let ordered_locals = if req.state.provider_order.is_empty() {
        req.active_catalog
            .providers
            .iter()
            .map(|p| p.id.clone())
            .collect::<Vec<_>>()
    } else {
        req.state.provider_order.clone()
    };

    let mut providers = Vec::new();
    let mut emitted_bases = HashSet::new();
    for local_id in &ordered_locals {
        let Some(&base_id) = base_by_local.get(local_id.as_str()) else {
            continue;
        };
        if !emitted_bases.insert(base_id) {
            continue;
        }
        let Some(active_provider) = active_by_id.get(local_id.as_str()) else {
            continue;
        };
        let metric_order = req
            .state
            .metric_order_by_provider
            .get(local_id)
            .cloned()
            .unwrap_or_else(|| {
                active_provider
                    .metrics
                    .iter()
                    .map(|m| m.id.clone())
                    .collect()
            });
        let active_metric_ids: HashSet<&str> = active_provider
            .metrics
            .iter()
            .map(|m| m.id.as_str())
            .collect();

        let mut metrics = Vec::new();
        for metric_id in metric_order {
            if !active_metric_ids.contains(metric_id.as_str()) {
                continue;
            }
            let Some((pid, raw_suffix)) = req.metric_separator.split(&metric_id) else {
                continue;
            };
            if pid != local_id {
                continue;
            }
            let canonical_suffix = match req.metric_separator {
                MetricSeparator::Dot => {
                    if cat.metric_spec(base_id, raw_suffix).is_some() {
                        Some(raw_suffix.to_string())
                    } else {
                        None
                    }
                }
                MetricSeparator::DoubleColon => cat
                    .metric_key_for_label(base_id, raw_suffix)
                    .map(String::from),
            };
            let Some(suffix) = canonical_suffix else {
                continue;
            };
            let visible = visible_set.contains(metric_id.as_str());
            let on_demand = req.state.on_demand_metric_ids.contains(&metric_id)
                || req
                    .state
                    .on_demand_overrides
                    .get(&metric_id)
                    .copied()
                    .unwrap_or(false);
            let is_pinnable = cat
                .metric_spec(base_id, &suffix)
                .map(|m| m.pinnable)
                .unwrap_or(false);
            let pinned = is_pinnable && req.state.pinned_metric_ids.contains(&metric_id);
            let on_demand_on_enable =
                if !visible && !on_demand && req.state.expand_on_enable_ids.contains(&metric_id) {
                    Some(true)
                } else {
                    None
                };
            let explicitly_enabled =
                if visible && req.state.explicitly_enabled_metric_ids.contains(&metric_id) {
                    Some(true)
                } else {
                    None
                };

            metrics.push(PortableMetric {
                id: format!("{base_id}.{suffix}"),
                title: None,
                visible,
                on_demand,
                pinned,
                on_demand_on_enable,
                explicitly_enabled,
            });
        }

        providers.push(PortableProvider {
            id: base_id.to_string(),
            enabled: !req.state.disabled_provider_ids.contains(local_id),
            menu_bar_visible: !req.state.hidden_menu_bar_provider_ids.contains(local_id),
            metrics,
        });
    }

    PortableDocument {
        schema: PORTABLE_SCHEMA_V1.to_string(),
        settings: if settings.is_empty() {
            None
        } else {
            Some(settings)
        },
        menu_bar_usage_shown: None,
        all_codex_accounts_hidden: None,
        windows_default_spend_periods: req.windows_default_spend_periods,
        providers: Some(providers),
        unknown_fields: Map::new(),
    }
}

pub fn preview_portable(req: &PortablePreviewRequest) -> Result<PortablePreview, String> {
    validate_document_syntax(&req.document)?;
    let cat = catalog();
    let max_days = req.max_spend_period_days.unwrap_or(match req.platform {
        Platform::Macos => 3653,
        Platform::Windows => 90,
    });
    let max_pins = cat.max_pins_per_provider;

    let mut supported_settings: BTreeMap<String, String> = BTreeMap::new();
    let mut skipped: usize = 0;
    let mut dormant: Vec<DormantEntry> = Vec::new();
    let mut notes: Vec<String> = Vec::new();

    if req.document.menu_bar_usage_shown.is_some() {
        skipped += 1;
    }
    if req.document.all_codex_accounts_hidden.is_some() {
        skipped += 1;
    }

    if let Some(incoming_settings) = &req.document.settings {
        let has_explicit_period = ["first-period", "middle-period", "last-period"]
            .iter()
            .any(|k| incoming_settings.contains_key(*k));
        if req.document.windows_default_spend_periods == Some(true) && has_explicit_period {
            return Err("The profile mixes fixed and custom spend periods.".to_string());
        }

        for (key, value) in incoming_settings {
            let Some(spec) = cat.setting(key) else {
                skipped += 1;
                dormant.push(DormantEntry {
                    kind: "setting".into(),
                    id: key.clone(),
                });
                continue;
            };
            if spec.portability != super::catalog::SettingPortability::Portable {
                skipped += 1;
                dormant.push(DormantEntry {
                    kind: "setting".into(),
                    id: key.clone(),
                });
                continue;
            }
            match spec.kind {
                SettingKind::Enum => {
                    if !spec.options.iter().any(|opt| opt == value) {
                        return Err(format!(
                            "The profile has an invalid {} setting.",
                            key.replace('-', " ")
                        ));
                    }
                    supported_settings.insert(key.clone(), value.clone());
                }
                SettingKind::Bool => {
                    let lower = value.to_ascii_lowercase();
                    if !matches!(
                        lower.as_str(),
                        "on" | "off" | "true" | "false" | "yes" | "no"
                    ) {
                        return Err(format!(
                            "The profile has an invalid {} setting.",
                            key.replace('-', " ")
                        ));
                    }
                    let normalized = if matches!(lower.as_str(), "on" | "true" | "yes") {
                        "on"
                    } else {
                        "off"
                    };
                    supported_settings.insert(key.clone(), normalized.to_string());
                }
                SettingKind::Period => match parse_period_token(value, max_days) {
                    PeriodParse::Valid(normalized) => {
                        supported_settings.insert(key.clone(), normalized);
                    }
                    PeriodParse::ExceedsPlatformMax => {
                        skipped += 1;
                        notes.push(format!(
                            "Skipped {key} ({value}) because it exceeds this platform's {max_days}-day limit."
                        ));
                    }
                    PeriodParse::Invalid => {
                        return Err("The profile has an invalid spend period.".to_string());
                    }
                },
            }
        }
    }

    let local_by_base = map_portable_providers(cat, &req.active_catalog);
    let active_by_id: HashMap<&str, &super::model::ActiveProvider> = req
        .active_catalog
        .providers
        .iter()
        .map(|p| (p.id.as_str(), p))
        .collect();

    let mut mapped_providers: Vec<PortableProvider> = Vec::new();
    let mut supported_metrics_count: usize = 0;

    for provider in req.document.providers.as_deref().unwrap_or(&[]) {
        let Some(local_id) = local_by_base.get(&provider.id) else {
            skipped += 1 + provider.metrics.len();
            dormant.push(DormantEntry {
                kind: "provider".into(),
                id: provider.id.clone(),
            });
            continue;
        };
        let Some(active_provider) = active_by_id.get(local_id.as_str()) else {
            skipped += 1 + provider.metrics.len();
            continue;
        };
        let active_metrics_map: HashMap<&str, &super::model::ActiveMetric> = active_provider
            .metrics
            .iter()
            .map(|m| (m.id.as_str(), m))
            .collect();

        let prefix = format!("{}.", provider.id);
        let mut mapped_metrics = Vec::new();
        let mut listed_local_ids: BTreeSet<String> = BTreeSet::new();
        let mut requested_pins = 0usize;

        for metric in &provider.metrics {
            let suffix = metric.id.strip_prefix(&prefix);
            let local_metric_id = suffix.and_then(|s| {
                let spec = cat.metric_spec(&provider.id, s)?;
                Some(match req.metric_separator {
                    MetricSeparator::Dot => format!("{local_id}.{}", spec.key),
                    MetricSeparator::DoubleColon => format!("{local_id}::{}", spec.label),
                })
            });

            let Some(local_metric_id) = local_metric_id else {
                skipped += 1;
                dormant.push(DormantEntry {
                    kind: "metric".into(),
                    id: metric.id.clone(),
                });
                continue;
            };
            let Some(active_metric) = active_metrics_map.get(local_metric_id.as_str()) else {
                skipped += 1;
                dormant.push(DormantEntry {
                    kind: "metric".into(),
                    id: metric.id.clone(),
                });
                continue;
            };

            listed_local_ids.insert(local_metric_id.clone());
            let mut effective_pin = metric.pinned;
            if effective_pin && !active_metric.pinnable {
                effective_pin = false;
                skipped += 1;
            }
            if effective_pin {
                requested_pins += 1;
            }
            mapped_metrics.push(PortableMetric {
                id: local_metric_id,
                title: None,
                visible: metric.visible,
                on_demand: metric.on_demand,
                pinned: effective_pin,
                on_demand_on_enable: metric.on_demand_on_enable,
                explicitly_enabled: metric.explicitly_enabled,
            });
        }

        // Enforce pin cap cleanly (clipping excess pins with a diagnostic note rather than
        // aborting an otherwise valid cross-platform import).
        let kept_existing_pins = req
            .current_state
            .pinned_metric_ids
            .iter()
            .filter(|id| {
                req.metric_separator
                    .split(id)
                    .is_some_and(|(p, _)| p == local_id)
                    && !listed_local_ids.contains(*id)
            })
            .count();
        if requested_pins + kept_existing_pins > max_pins {
            let mut allowed_new = max_pins.saturating_sub(kept_existing_pins);
            for metric in &mut mapped_metrics {
                if metric.pinned {
                    if allowed_new > 0 {
                        allowed_new -= 1;
                    } else {
                        metric.pinned = false;
                        skipped += 1;
                    }
                }
            }
            notes.push(format!(
                "Clipped pins for {} to {max_pins} per provider.",
                provider.id
            ));
        }

        supported_metrics_count += mapped_metrics.len();
        mapped_providers.push(PortableProvider {
            id: local_id.clone(),
            enabled: provider.enabled,
            menu_bar_visible: provider.menu_bar_visible,
            metrics: mapped_metrics,
        });
    }

    let settings_count = supported_settings.len()
        + usize::from(req.document.windows_default_spend_periods == Some(true));
    let out_doc = PortableDocument {
        schema: PORTABLE_SCHEMA_V1.to_string(),
        settings: if supported_settings.is_empty() {
            None
        } else {
            Some(supported_settings)
        },
        menu_bar_usage_shown: None,
        all_codex_accounts_hidden: None,
        windows_default_spend_periods: req.document.windows_default_spend_periods,
        providers: Some(mapped_providers.clone()),
        unknown_fields: Map::new(),
    };

    let fingerprint_payload = serde_json::json!({
        "document": &out_doc,
        "skipped": skipped,
        "activeProviderIds": req.active_catalog.providers.iter().map(|p| &p.id).collect::<Vec<_>>(),
    });
    let apply_fingerprint = sha256_hex(&canonical_json_bytes(&fingerprint_payload));

    Ok(PortablePreview {
        document: out_doc,
        supported: SupportedCounts {
            settings: settings_count,
            providers: mapped_providers.len(),
            metrics: supported_metrics_count,
        },
        skipped,
        dormant,
        notes,
        apply_fingerprint,
    })
}

fn map_portable_providers(
    cat: &CustomizationCatalog,
    active: &ActiveCatalog,
) -> BTreeMap<String, String> {
    let ids: Vec<&str> = active.providers.iter().map(|p| p.id.as_str()).collect();
    let mut matching = BTreeMap::new();
    for spec in &cat.providers {
        if ids.contains(&spec.id.as_str()) {
            matching.insert(spec.id.clone(), spec.id.clone());
        } else if let Some(win_id) = spec.windows_id.as_deref() {
            if ids.contains(&win_id) {
                matching.insert(spec.id.clone(), win_id.to_string());
            }
        } else if spec.id == "claude" || spec.id == "codex" {
            let accounts: Vec<&str> = ids
                .iter()
                .copied()
                .filter(|id| provider_family_prefix(id) == spec.id)
                .collect();
            if accounts.len() == 1 {
                matching.insert(spec.id.clone(), accounts[0].to_string());
            }
        }
    }
    matching
}

enum PeriodParse {
    Valid(String),
    ExceedsPlatformMax,
    Invalid,
}

fn parse_period_token(raw: &str, max_days: u32) -> PeriodParse {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed == "today" {
        return PeriodParse::Valid("today".to_string());
    }
    if trimmed == "yesterday" {
        return PeriodParse::Valid("yesterday".to_string());
    }
    let stripped = trimmed
        .strip_prefix("last-")
        .or_else(|| trimmed.strip_prefix("last "))
        .unwrap_or(&trimmed)
        .trim();
    let number_part = stripped
        .strip_suffix("-days")
        .or_else(|| stripped.strip_suffix(" days"))
        .or_else(|| stripped.strip_suffix("-day"))
        .or_else(|| stripped.strip_suffix(" day"))
        .or_else(|| stripped.strip_suffix("days"))
        .or_else(|| stripped.strip_suffix("day"))
        .unwrap_or(stripped)
        .trim();
    if number_part.is_empty() || !number_part.bytes().all(|b| b.is_ascii_digit()) {
        return PeriodParse::Invalid;
    }
    let Ok(days) = number_part.parse::<u32>() else {
        return PeriodParse::Invalid;
    };
    if days == 0 {
        return PeriodParse::Invalid;
    }
    if days == 1 {
        return PeriodParse::Valid("today".to_string());
    }
    if days > max_days {
        return PeriodParse::ExceedsPlatformMax;
    }
    PeriodParse::Valid(format!("{days}-days"))
}

fn is_short_single_line(text: &str) -> bool {
    !text.is_empty()
        && text.len() <= MAX_ARGUMENT_BYTES
        && !text.contains('\n')
        && !text.contains('\r')
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::customization::model::{ActiveMetric, ActiveProvider};

    #[test]
    fn portable_preview_handles_show_provider_breakdown_and_preserves_dormant_entries() {
        let raw = r#"{
          "schema": "quotabar.layout.v1",
          "settings": {
            "density": "compact",
            "show-provider-breakdown": "on",
            "middle-period": "14 days",
            "hide-account-names": "off"
          },
          "allCodexAccountsHidden": true,
          "providers": [
            {
              "id": "claude",
              "enabled": true,
              "menuBarVisible": false,
              "metrics": [
                { "id": "claude.weekly", "visible": true, "onDemand": true, "pinned": true, "explicitlyEnabled": true },
                { "id": "claude.session", "visible": false, "onDemand": false, "pinned": false, "onDemandOnEnable": true },
                { "id": "claude.futureMetric", "visible": true, "onDemand": false, "pinned": false }
              ]
            },
            {
              "id": "zai",
              "enabled": false,
              "menuBarVisible": true,
              "metrics": []
            }
          ]
        }"#;
        let doc = parse_portable(raw).unwrap();
        let active = ActiveCatalog {
            providers: vec![ActiveProvider {
                id: "claude".into(),
                family: "claude".into(),
                metrics: vec![
                    ActiveMetric {
                        id: "claude.session".into(),
                        pinnable: true,
                        hides_when_empty: false,
                        default_on_demand: false,
                    },
                    ActiveMetric {
                        id: "claude.weekly".into(),
                        pinnable: true,
                        hides_when_empty: false,
                        default_on_demand: false,
                    },
                ],
            }],
        };

        let preview = preview_portable(&PortablePreviewRequest {
            document: doc,
            current_state: CustomizationState::default(),
            active_catalog: active,
            platform: Platform::Macos,
            metric_separator: MetricSeparator::Dot,
            max_spend_period_days: None,
        })
        .unwrap();

        assert_eq!(preview.supported.settings, 3);
        assert_eq!(preview.supported.providers, 1);
        assert_eq!(preview.supported.metrics, 2);
        assert_eq!(preview.skipped, 4); // hide-account-names, allCodexAccountsHidden, futureMetric, zai
        assert_eq!(
            preview
                .document
                .settings
                .as_ref()
                .unwrap()
                .get("show-provider-breakdown")
                .map(String::as_str),
            Some("on")
        );
        assert_eq!(
            preview
                .document
                .settings
                .as_ref()
                .unwrap()
                .get("middle-period")
                .map(String::as_str),
            Some("14-days")
        );
        // Preserves macOS plan flags through preview!
        let metrics = &preview.document.providers.as_ref().unwrap()[0].metrics;
        assert_eq!(metrics[0].explicitly_enabled, Some(true));
        assert_eq!(metrics[1].on_demand_on_enable, Some(true));
        // Dormant entries recorded instead of silently dropped.
        assert!(preview
            .dormant
            .iter()
            .any(|d| d.kind == "provider" && d.id == "zai"));
        assert!(preview
            .dormant
            .iter()
            .any(|d| d.kind == "metric" && d.id == "claude.futureMetric"));
    }
}

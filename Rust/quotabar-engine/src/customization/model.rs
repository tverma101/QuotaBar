use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub enum Platform {
    #[default]
    Macos,
    Windows,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub enum MetricSeparator {
    #[default]
    Dot,
    DoubleColon,
}

impl MetricSeparator {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Dot => ".",
            Self::DoubleColon => "::",
        }
    }

    pub fn split<'a>(self, metric_id: &'a str) -> Option<(&'a str, &'a str)> {
        let sep = self.as_str();
        let idx = metric_id.find(sep)?;
        let provider = &metric_id[..idx];
        let rest = &metric_id[idx + sep.len()..];
        if provider.is_empty() || rest.is_empty() {
            return None;
        }
        Some((provider, rest))
    }

    pub fn join(self, provider_id: &str, suffix: &str) -> String {
        format!("{provider_id}{}{suffix}", self.as_str())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct SeededMarkers {
    #[serde(default)]
    pub defaults: BTreeSet<String>,
    #[serde(default)]
    pub account_pins: BTreeSet<String>,
    #[serde(default)]
    pub account_layouts: BTreeSet<String>,
    #[serde(default)]
    pub default_pins: BTreeSet<String>,
    #[serde(default)]
    pub expand_on_enable: BTreeSet<String>,
}

/// Canonical customization state translated to/from macOS (`UserDefaults` / `LayoutStore`)
/// and Windows (`settings.json` / `PluginSettings` + `ModernLayoutState`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct CustomizationState {
    #[serde(default)]
    pub visible_metric_ids: Vec<String>,
    #[serde(default)]
    pub provider_order: Vec<String>,
    #[serde(default)]
    pub metric_order_by_provider: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub pinned_metric_ids: BTreeSet<String>,
    #[serde(default)]
    pub on_demand_metric_ids: BTreeSet<String>,
    #[serde(default)]
    pub on_demand_overrides: BTreeMap<String, bool>,
    #[serde(default)]
    pub expand_on_enable_ids: BTreeSet<String>,
    #[serde(default)]
    pub expanded_provider_ids: BTreeSet<String>,
    #[serde(default)]
    pub explicitly_enabled_metric_ids: BTreeSet<String>,
    #[serde(default)]
    pub hidden_menu_bar_provider_ids: BTreeSet<String>,
    #[serde(default)]
    pub suppress_codex_menu_bar: bool,
    #[serde(default)]
    pub disabled_provider_ids: BTreeSet<String>,
    #[serde(default)]
    pub tray_focus_provider_id: Option<String>,
    #[serde(default)]
    pub cost_focused_provider_ids: BTreeSet<String>,
    #[serde(default)]
    pub excluded_retained_history_ids: BTreeSet<String>,
    #[serde(default)]
    pub snooze_excluded_provider_ids: BTreeSet<String>,
    #[serde(default)]
    pub seeded_markers: SeededMarkers,
    #[serde(default)]
    pub platform_extras: Map<String, Value>,
}

/// Saved customizations for providers, accounts, or metrics not currently registered in the
/// active catalog. Kept out of active UI/caps while absent and re-merged on persist.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct PreservedState {
    #[serde(default)]
    pub visible_metric_ids: Vec<String>,
    #[serde(default)]
    pub metric_order_by_provider: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub pinned_metric_ids: BTreeSet<String>,
    #[serde(default)]
    pub on_demand_metric_ids: BTreeSet<String>,
    #[serde(default)]
    pub on_demand_overrides: BTreeMap<String, bool>,
    #[serde(default)]
    pub expand_on_enable_ids: BTreeSet<String>,
    #[serde(default)]
    pub expanded_provider_ids: BTreeSet<String>,
    #[serde(default)]
    pub explicitly_enabled_metric_ids: BTreeSet<String>,
    #[serde(default)]
    pub hidden_menu_bar_provider_ids: BTreeSet<String>,
    #[serde(default)]
    pub disabled_provider_ids: BTreeSet<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ActiveCatalog {
    #[serde(default)]
    pub providers: Vec<ActiveProvider>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ActiveProvider {
    pub id: String,
    pub family: String,
    #[serde(default)]
    pub metrics: Vec<ActiveMetric>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ActiveMetric {
    pub id: String,
    #[serde(default)]
    pub pinnable: bool,
    #[serde(default)]
    pub hides_when_empty: bool,
    #[serde(default)]
    pub default_on_demand: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReconcilePolicy {
    #[serde(default)]
    pub fresh_install: bool,
    #[serde(default)]
    pub has_stored_layout: bool,
    #[serde(default)]
    pub has_stored_seeded_defaults: bool,
    #[serde(default)]
    pub has_stored_seeded_default_pins: bool,
    #[serde(default)]
    pub has_stored_seeded_expand_on_enable: bool,
    #[serde(default)]
    pub has_stored_on_demand: bool,
    #[serde(default = "default_true")]
    pub seed_new_defaults: bool,
    #[serde(default = "default_max_pins")]
    pub max_pins_per_provider: usize,
    #[serde(default)]
    pub platform: Platform,
    #[serde(default)]
    pub metric_separator: MetricSeparator,
}

fn default_true() -> bool {
    true
}

fn default_max_pins() -> usize {
    2
}

impl Default for ReconcilePolicy {
    fn default() -> Self {
        Self {
            fresh_install: false,
            has_stored_layout: true,
            has_stored_seeded_defaults: true,
            has_stored_seeded_default_pins: true,
            has_stored_seeded_expand_on_enable: true,
            has_stored_on_demand: true,
            seed_new_defaults: true,
            max_pins_per_provider: 2,
            platform: Platform::Macos,
            metric_separator: MetricSeparator::Dot,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct DerivedProjection {
    /// Providers where every visible metric was marked On Demand; rendered above the fold without
    /// mutating the user's persisted `onDemandMetricIds`.
    #[serde(default)]
    pub promoted_always_visible_by_provider: BTreeMap<String, Vec<String>>,
    /// Effective active pins per provider after applying the pin cap.
    #[serde(default)]
    pub effective_pins_by_provider: BTreeMap<String, Vec<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct PersistFlags {
    pub visible_metrics: bool,
    pub provider_order: bool,
    pub metric_order: bool,
    pub pins: bool,
    pub on_demand: bool,
    pub expand_on_enable: bool,
    #[serde(default)]
    pub expanded_provider_ids: bool,
    #[serde(default)]
    pub explicitly_enabled_metric_ids: bool,
    #[serde(default)]
    pub hidden_menu_bar_provider_ids: bool,
    #[serde(default)]
    pub disabled_provider_ids: bool,
    pub seeded_defaults: bool,
    pub seeded_account_pins: bool,
    pub seeded_default_pins: bool,
    pub seeded_expand_on_enable: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReconcileDiagnostic {
    pub kind: String,
    pub id: String,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReconcileResult {
    pub state: CustomizationState,
    pub preserved: PreservedState,
    pub derived: DerivedProjection,
    pub diagnostics: Vec<ReconcileDiagnostic>,
    pub persist_flags: PersistFlags,
}

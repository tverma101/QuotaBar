use super::catalog::{catalog, CustomizationCatalog};
use super::merge::normalize_metric_ids;
use super::model::{
    ActiveCatalog, ActiveMetric, CustomizationState, DerivedProjection, MetricSeparator,
    PersistFlags, PreservedState, ReconcileDiagnostic, ReconcilePolicy, ReconcileResult,
    SeededMarkers,
};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

pub fn reconcile(
    state: &CustomizationState,
    active: &ActiveCatalog,
    policy: &ReconcilePolicy,
) -> ReconcileResult {
    reconcile_with_catalog(state, active, policy, catalog())
}

pub fn reconcile_with_catalog(
    state: &CustomizationState,
    active: &ActiveCatalog,
    policy: &ReconcilePolicy,
    cat: &CustomizationCatalog,
) -> ReconcileResult {
    let retired_metrics = cat.retired_metric_set();
    let retired_providers = cat.retired_provider_set();
    let max_pins = if policy.max_pins_per_provider == 0 {
        cat.max_pins_per_provider
    } else {
        policy.max_pins_per_provider
    };

    let mut active_providers: HashMap<&str, &super::model::ActiveProvider> = HashMap::new();
    let mut active_metrics: HashMap<&str, (&str, &ActiveMetric)> = HashMap::new();
    for provider in &active.providers {
        active_providers.insert(provider.id.as_str(), provider);
        for metric in &provider.metrics {
            active_metrics.insert(metric.id.as_str(), (provider.id.as_str(), metric));
        }
    }

    let mut diagnostics: Vec<ReconcileDiagnostic> = Vec::new();
    let mut persist_flags = PersistFlags::default();
    let mut preserved = PreservedState::default();

    // 1. Visible metrics: prune ONLY retired IDs; preserve absent metrics.
    let mut active_visible: Vec<String> = Vec::new();
    let mut seen_active_visible: HashSet<String> = HashSet::new();
    let mut seen_preserved_visible: HashSet<String> = HashSet::new();
    for id in &state.visible_metric_ids {
        if retired_metrics.contains(id.as_str()) {
            persist_flags.visible_metrics = true;
            diagnostics.push(diag(
                "prunedRetiredMetric",
                id,
                "Removed retired visible metric",
            ));
            continue;
        }
        if active_metrics.contains_key(id.as_str()) {
            if seen_active_visible.insert(id.clone()) {
                active_visible.push(id.clone());
            }
        } else if seen_preserved_visible.insert(id.clone()) {
            preserved.visible_metric_ids.push(id.clone());
        }
    }

    if !policy.has_stored_layout && policy.fresh_install && active_visible.is_empty() {
        for id in &cat.defaults.metric_ids {
            if active_metrics.contains_key(id.as_str()) && seen_active_visible.insert(id.clone()) {
                active_visible.push(id.clone());
            }
        }
    }

    // 2. One-time default metric seeding.
    let known_defaults: Vec<String> = cat
        .defaults
        .metric_ids
        .iter()
        .filter(|id| active_metrics.contains_key(id.as_str()))
        .cloned()
        .collect();
    let mut seeded_defaults: BTreeSet<String>;
    let mut newly_placed: Vec<String> = Vec::new();
    if policy.seed_new_defaults {
        if policy.has_stored_seeded_defaults {
            seeded_defaults = state
                .seeded_markers
                .defaults
                .iter()
                .filter(|id| !retired_metrics.contains(id.as_str()))
                .cloned()
                .collect();
            if seeded_defaults.len() != state.seeded_markers.defaults.len() {
                persist_flags.seeded_defaults = true;
            }
        } else if policy.has_stored_layout {
            seeded_defaults = cat
                .defaults
                .migration_baseline_metric_ids
                .iter()
                .filter(|id| active_metrics.contains_key(id.as_str()))
                .cloned()
                .collect();
            persist_flags.seeded_defaults = true;
        } else {
            seeded_defaults = known_defaults.iter().cloned().collect();
            persist_flags.seeded_defaults = true;
        }

        for id in &known_defaults {
            if !seeded_defaults.contains(id) && !seen_active_visible.contains(id) {
                active_visible.push(id.clone());
                seen_active_visible.insert(id.clone());
                newly_placed.push(id.clone());
                persist_flags.visible_metrics = true;
            }
            if seeded_defaults.insert(id.clone()) {
                persist_flags.seeded_defaults = true;
            }
        }
    } else {
        seeded_defaults = state
            .seeded_markers
            .defaults
            .iter()
            .filter(|id| !retired_metrics.contains(id.as_str()))
            .cloned()
            .collect();
    }

    // 3. Provider order: preserve unknown/dormant providers, apply retired aliases, insert new accounts next to family.
    let mut provider_order = reconcile_provider_order(
        &state.provider_order,
        active,
        &retired_providers,
        &cat.retired.provider_aliases,
        &mut diagnostics,
    );
    if provider_order != state.provider_order && !state.provider_order.is_empty() {
        persist_flags.provider_order = true;
    }

    // 4. Metric order by provider: normalize active providers, preserve absent providers/metrics.
    let mut metric_order_by_provider: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for (provider_id, saved_ids) in &state.metric_order_by_provider {
        if retired_providers.contains(provider_id.as_str()) {
            persist_flags.metric_order = true;
            diagnostics.push(diag(
                "prunedRetiredProvider",
                provider_id,
                "Removed retired provider metric order",
            ));
            continue;
        }
        let sanitized: Vec<String> = saved_ids
            .iter()
            .filter(|id| !retired_metrics.contains(id.as_str()))
            .cloned()
            .collect();
        if sanitized.len() != saved_ids.len() {
            persist_flags.metric_order = true;
        }
        if !active_providers.contains_key(provider_id.as_str()) {
            preserved
                .metric_order_by_provider
                .insert(provider_id.clone(), sanitized);
        } else if sanitized
            .iter()
            .any(|id| !active_metrics.contains_key(id.as_str()))
        {
            preserved
                .metric_order_by_provider
                .insert(provider_id.clone(), sanitized);
        }
    }
    for provider in &active.providers {
        let valid_ids: Vec<String> = provider.metrics.iter().map(|m| m.id.clone()).collect();
        let saved = state
            .metric_order_by_provider
            .get(&provider.id)
            .map(|ids| {
                ids.iter()
                    .filter(|id| !retired_metrics.contains(id.as_str()))
                    .cloned()
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        metric_order_by_provider.insert(
            provider.id.clone(),
            normalize_metric_ids(&saved, &valid_ids),
        );
    }

    // 5. On Demand membership & overrides (preserving dormant entries without mutating intent).
    let mut on_demand_metric_ids: BTreeSet<String> = BTreeSet::new();
    if policy.has_stored_on_demand {
        for id in &state.on_demand_metric_ids {
            if retired_metrics.contains(id.as_str()) {
                persist_flags.on_demand = true;
                continue;
            }
            if active_metrics.contains_key(id.as_str()) {
                on_demand_metric_ids.insert(id.clone());
            } else {
                preserved.on_demand_metric_ids.insert(id.clone());
            }
        }
    } else if !policy.has_stored_layout {
        for id in &cat.defaults.expanded_metric_ids {
            if active_metrics.contains_key(id.as_str()) {
                on_demand_metric_ids.insert(id.clone());
            }
        }
        for provider in &active.providers {
            for metric in &provider.metrics {
                if metric.default_on_demand {
                    on_demand_metric_ids.insert(metric.id.clone());
                }
            }
        }
        persist_flags.on_demand = true;
    }

    let mut on_demand_overrides: BTreeMap<String, bool> = BTreeMap::new();
    for (id, &flag) in &state.on_demand_overrides {
        if retired_metrics.contains(id.as_str()) {
            persist_flags.on_demand = true;
            continue;
        }
        if active_metrics.contains_key(id.as_str()) {
            on_demand_overrides.insert(id.clone(), flag);
            if flag {
                on_demand_metric_ids.insert(id.clone());
            } else {
                on_demand_metric_ids.remove(id);
            }
        } else {
            preserved.on_demand_overrides.insert(id.clone(), flag);
        }
    }

    let default_expanded_set: HashSet<&str> = cat
        .defaults
        .expanded_metric_ids
        .iter()
        .map(String::as_str)
        .collect();
    for id in &newly_placed {
        if default_expanded_set.contains(id.as_str()) {
            if on_demand_metric_ids.insert(id.clone()) {
                persist_flags.on_demand = true;
            }
        } else if on_demand_metric_ids.remove(id) {
            persist_flags.on_demand = true;
        }
    }

    // 6. Pins: preserve dormant pins, seed default pins once, trim active pins to cap in strip order.
    let mut active_pins: BTreeSet<String> = BTreeSet::new();
    if policy.has_stored_layout || !state.pinned_metric_ids.is_empty() {
        for id in &state.pinned_metric_ids {
            if retired_metrics.contains(id.as_str()) {
                persist_flags.pins = true;
                diagnostics.push(diag(
                    "prunedRetiredPin",
                    id,
                    "Removed retired pinned metric",
                ));
                continue;
            }
            if let Some((_, metric)) = active_metrics.get(id.as_str()) {
                if metric.pinnable {
                    active_pins.insert(id.clone());
                } else {
                    persist_flags.pins = true;
                }
            } else {
                preserved.pinned_metric_ids.insert(id.clone());
            }
        }
    } else if policy.fresh_install {
        for id in &cat.defaults.pinned_metric_ids {
            if active_metrics
                .get(id.as_str())
                .is_some_and(|(_, m)| m.pinnable)
            {
                active_pins.insert(id.clone());
            }
        }
    }

    // Seed newly shipped default pins once.
    let mut seeded_default_pins = state.seeded_markers.default_pins.clone();
    if policy.seed_new_defaults {
        let mut previously_offered = seeded_default_pins.clone();
        for id in &cat.defaults.migration_baseline_pinned_metric_ids {
            previously_offered.insert(id.clone());
        }
        if !policy.has_stored_seeded_default_pins || previously_offered != seeded_default_pins {
            seeded_default_pins = previously_offered.clone();
            persist_flags.seeded_default_pins = true;
        }
        for id in &cat.defaults.pinned_metric_ids {
            let Some((provider_id, metric)) = active_metrics.get(id.as_str()) else {
                continue;
            };
            if !metric.pinnable {
                continue;
            }
            if !seeded_default_pins.insert(id.clone()) {
                continue;
            }
            persist_flags.seeded_default_pins = true;
            if policy.has_stored_layout
                && count_provider_pins(&active_pins, provider_id, &active_metrics) < max_pins
                && active_pins.insert(id.clone())
            {
                persist_flags.pins = true;
            }
        }
    }

    let (capped_pins, effective_pins_by_provider, trimmed_ids) = trim_pins_to_cap(
        &active_pins,
        active,
        &metric_order_by_provider,
        &on_demand_metric_ids,
        max_pins,
    );
    if !trimmed_ids.is_empty() {
        persist_flags.pins = true;
        for id in trimmed_ids {
            diagnostics.push(diag(
                "trimmedOverCapPin",
                &id,
                "Trimmed pin exceeding per-provider limit",
            ));
        }
    }
    let active_pins = capped_pins;

    // 7. Expand-on-enable queue and seeded marker.
    let mut expand_on_enable_ids: BTreeSet<String> = BTreeSet::new();
    for id in &state.expand_on_enable_ids {
        if retired_metrics.contains(id.as_str()) {
            persist_flags.expand_on_enable = true;
            continue;
        }
        if active_metrics.contains_key(id.as_str()) {
            if !on_demand_metric_ids.contains(id) && !seen_active_visible.contains(id) {
                expand_on_enable_ids.insert(id.clone());
            } else {
                persist_flags.expand_on_enable = true;
            }
        } else {
            preserved.expand_on_enable_ids.insert(id.clone());
        }
    }
    let mut seeded_expand_on_enable: BTreeSet<String> = state
        .seeded_markers
        .expand_on_enable
        .iter()
        .filter(|id| !retired_metrics.contains(id.as_str()))
        .cloned()
        .collect();
    if seeded_expand_on_enable.len() != state.seeded_markers.expand_on_enable.len() {
        persist_flags.seeded_expand_on_enable = true;
    }
    if policy.seed_new_defaults {
        if !policy.has_stored_seeded_expand_on_enable {
            for id in &cat.defaults.expanded_metric_ids {
                if active_metrics.contains_key(id.as_str()) {
                    seeded_expand_on_enable.insert(id.clone());
                }
            }
            persist_flags.seeded_expand_on_enable = true;
        } else {
            for id in &cat.defaults.expanded_metric_ids {
                if !active_metrics.contains_key(id.as_str()) {
                    continue;
                }
                if seeded_expand_on_enable.insert(id.clone()) {
                    persist_flags.seeded_expand_on_enable = true;
                    if !on_demand_metric_ids.contains(id) && !seen_active_visible.contains(id) {
                        expand_on_enable_ids.insert(id.clone());
                        persist_flags.expand_on_enable = true;
                    }
                }
            }
        }
    }

    // 8. Expanded providers, explicitly enabled metrics, hidden menu bar & disabled providers.
    let mut expanded_provider_ids: BTreeSet<String> = BTreeSet::new();
    for raw_id in &state.expanded_provider_ids {
        let id = resolve_provider_alias(raw_id, &cat.retired.provider_aliases, active);
        if id != raw_id.as_str() {
            persist_flags.expanded_provider_ids = true;
        }
        if retired_providers.contains(id) {
            persist_flags.expanded_provider_ids = true;
            continue;
        }
        if active_providers.contains_key(id) {
            expanded_provider_ids.insert(id.to_string());
        } else {
            preserved.expanded_provider_ids.insert(id.to_string());
        }
    }

    let mut explicitly_enabled_metric_ids: BTreeSet<String> = BTreeSet::new();
    for id in &state.explicitly_enabled_metric_ids {
        if retired_metrics.contains(id.as_str()) {
            persist_flags.explicitly_enabled_metric_ids = true;
            continue;
        }
        if active_metrics.contains_key(id.as_str()) {
            if seen_active_visible.contains(id) {
                explicitly_enabled_metric_ids.insert(id.clone());
            } else {
                persist_flags.explicitly_enabled_metric_ids = true;
            }
        } else if seen_preserved_visible.contains(id) {
            preserved.explicitly_enabled_metric_ids.insert(id.clone());
        } else {
            persist_flags.explicitly_enabled_metric_ids = true;
        }
    }

    let mut hidden_menu_bar_provider_ids: BTreeSet<String> = BTreeSet::new();
    for raw_id in &state.hidden_menu_bar_provider_ids {
        let id = resolve_provider_alias(raw_id, &cat.retired.provider_aliases, active);
        if id != raw_id.as_str() {
            persist_flags.hidden_menu_bar_provider_ids = true;
        }
        if retired_providers.contains(id) {
            persist_flags.hidden_menu_bar_provider_ids = true;
            continue;
        }
        if active_providers.contains_key(id) {
            hidden_menu_bar_provider_ids.insert(id.to_string());
        } else {
            preserved
                .hidden_menu_bar_provider_ids
                .insert(id.to_string());
        }
    }

    let mut disabled_provider_ids: BTreeSet<String> = BTreeSet::new();
    for raw_id in &state.disabled_provider_ids {
        let id = resolve_provider_alias(raw_id, &cat.retired.provider_aliases, active);
        if id != raw_id.as_str() {
            persist_flags.disabled_provider_ids = true;
        }
        if retired_providers.contains(id) {
            persist_flags.disabled_provider_ids = true;
            continue;
        }
        if active_providers.contains_key(id) {
            disabled_provider_ids.insert(id.to_string());
        } else {
            preserved.disabled_provider_ids.insert(id.to_string());
        }
    }

    // 9. Derived active-metric promotion (when all visible metrics for a provider are On Demand)
    // WITHOUT mutating persisted `on_demand_metric_ids`.
    let promoted_always_visible_by_provider = compute_promoted_always_visible(
        active,
        &active_visible,
        &metric_order_by_provider,
        &on_demand_metric_ids,
        policy.metric_separator,
    );

    if provider_order.is_empty() {
        provider_order = active.providers.iter().map(|p| p.id.clone()).collect();
    }

    diagnostics.sort_by(|a, b| a.kind.cmp(&b.kind).then_with(|| a.id.cmp(&b.id)));

    let next_state = CustomizationState {
        visible_metric_ids: active_visible,
        provider_order,
        metric_order_by_provider,
        pinned_metric_ids: active_pins,
        on_demand_metric_ids,
        on_demand_overrides,
        expand_on_enable_ids,
        expanded_provider_ids,
        explicitly_enabled_metric_ids,
        hidden_menu_bar_provider_ids,
        suppress_codex_menu_bar: state.suppress_codex_menu_bar,
        disabled_provider_ids,
        tray_focus_provider_id: state.tray_focus_provider_id.clone(),
        cost_focused_provider_ids: state.cost_focused_provider_ids.clone(),
        excluded_retained_history_ids: state.excluded_retained_history_ids.clone(),
        snooze_excluded_provider_ids: state.snooze_excluded_provider_ids.clone(),
        seeded_markers: SeededMarkers {
            defaults: seeded_defaults,
            account_pins: state.seeded_markers.account_pins.clone(),
            account_layouts: state.seeded_markers.account_layouts.clone(),
            default_pins: seeded_default_pins,
            expand_on_enable: seeded_expand_on_enable,
        },
        platform_extras: state.platform_extras.clone(),
    };

    ReconcileResult {
        state: next_state,
        preserved,
        derived: DerivedProjection {
            promoted_always_visible_by_provider,
            effective_pins_by_provider,
        },
        diagnostics,
        persist_flags,
    }
}

fn resolve_provider_alias<'a>(
    id: &'a str,
    aliases: &'a BTreeMap<String, String>,
    active: &ActiveCatalog,
) -> &'a str {
    if let Some(target) = aliases.get(id) {
        let alias_still_active = active.providers.iter().any(|p| p.id == id);
        let target_active = active.providers.iter().any(|p| p.id == target.as_str());
        if !alias_still_active && target_active {
            return target.as_str();
        }
    }
    id
}

fn reconcile_provider_order(
    saved_order: &[String],
    active: &ActiveCatalog,
    retired_providers: &BTreeSet<&str>,
    provider_aliases: &BTreeMap<String, String>,
    diagnostics: &mut Vec<ReconcileDiagnostic>,
) -> Vec<String> {
    let mut result: Vec<String> = Vec::with_capacity(saved_order.len().max(active.providers.len()));
    let mut seen: HashSet<String> = HashSet::new();

    for raw_id in saved_order {
        let id = resolve_provider_alias(raw_id, provider_aliases, active);
        if retired_providers.contains(id) {
            diagnostics.push(diag(
                "prunedRetiredProvider",
                id,
                "Removed retired provider",
            ));
            continue;
        }
        if seen.insert(id.to_string()) {
            result.push(id.to_string());
        }
    }

    // Insert missing active providers: account-scoped cards join adjacent to their family.
    let family_by_id: HashMap<&str, &str> = active
        .providers
        .iter()
        .map(|p| (p.id.as_str(), p.family.as_str()))
        .collect();

    for provider in &active.providers {
        if seen.contains(&provider.id) {
            continue;
        }
        seen.insert(provider.id.clone());
        let family_match = result.iter().rposition(|existing| {
            family_by_id
                .get(existing.as_str())
                .copied()
                .unwrap_or_else(|| provider_family_prefix(existing))
                == provider.family
        });
        if let Some(pos) = family_match {
            result.insert(pos + 1, provider.id.clone());
        } else {
            result.push(provider.id.clone());
        }
    }

    result
}

pub(crate) fn provider_family_prefix(id: &str) -> &str {
    if let Some((family, _)) = id.split_once('@') {
        return family;
    }
    if let Some((family, _)) = id.split_once(':') {
        return family;
    }
    id
}

fn count_provider_pins(
    pins: &BTreeSet<String>,
    provider_id: &str,
    active_metrics: &HashMap<&str, (&str, &ActiveMetric)>,
) -> usize {
    pins.iter()
        .filter(|id| {
            active_metrics
                .get(id.as_str())
                .is_some_and(|(pid, _)| *pid == provider_id)
        })
        .count()
}

pub fn trim_pins_to_cap(
    active_pins: &BTreeSet<String>,
    active: &ActiveCatalog,
    metric_order_by_provider: &BTreeMap<String, Vec<String>>,
    on_demand_metric_ids: &BTreeSet<String>,
    max_pins: usize,
) -> (BTreeSet<String>, BTreeMap<String, Vec<String>>, Vec<String>) {
    let mut kept_set = active_pins.clone();
    let mut effective_by_provider: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let mut trimmed = Vec::new();

    for provider in &active.providers {
        let ordered: Vec<String> = metric_order_by_provider
            .get(&provider.id)
            .cloned()
            .unwrap_or_else(|| provider.metrics.iter().map(|m| m.id.clone()).collect());
        let pinned_in_order: Vec<String> = ordered
            .into_iter()
            .filter(|id| active_pins.contains(id))
            .collect();
        let mut render_ordered: Vec<String> = pinned_in_order
            .iter()
            .filter(|id| !on_demand_metric_ids.contains(*id))
            .cloned()
            .collect();
        render_ordered.extend(
            pinned_in_order
                .into_iter()
                .filter(|id| on_demand_metric_ids.contains(id)),
        );

        let mut kept_for_provider = Vec::new();
        for (idx, id) in render_ordered.into_iter().enumerate() {
            if idx < max_pins {
                kept_for_provider.push(id);
            } else {
                kept_set.remove(&id);
                trimmed.push(id);
            }
        }
        if !kept_for_provider.is_empty() {
            effective_by_provider.insert(provider.id.clone(), kept_for_provider);
        }
    }

    (kept_set, effective_by_provider, trimmed)
}

fn compute_promoted_always_visible(
    active: &ActiveCatalog,
    active_visible: &[String],
    metric_order_by_provider: &BTreeMap<String, Vec<String>>,
    on_demand_metric_ids: &BTreeSet<String>,
    _separator: MetricSeparator,
) -> BTreeMap<String, Vec<String>> {
    let visible_set: HashSet<&str> = active_visible.iter().map(String::as_str).collect();
    let mut promoted = BTreeMap::new();
    for provider in &active.providers {
        let ordered = metric_order_by_provider
            .get(&provider.id)
            .cloned()
            .unwrap_or_else(|| provider.metrics.iter().map(|m| m.id.clone()).collect());
        let visible: Vec<String> = ordered
            .into_iter()
            .filter(|id| visible_set.contains(id.as_str()))
            .collect();
        if visible.is_empty() {
            continue;
        }
        let has_always_visible = visible.iter().any(|id| !on_demand_metric_ids.contains(id));
        if !has_always_visible {
            promoted.insert(provider.id.clone(), visible);
        }
    }
    promoted
}

fn diag(kind: &str, id: &str, detail: &str) -> ReconcileDiagnostic {
    ReconcileDiagnostic {
        kind: kind.to_string(),
        id: id.to_string(),
        detail: detail.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::customization::model::{ActiveMetric, ActiveProvider};

    fn catalog_with_claude() -> ActiveCatalog {
        ActiveCatalog {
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
                    ActiveMetric {
                        id: "claude.sonnet".into(),
                        pinnable: true,
                        hides_when_empty: false,
                        default_on_demand: true,
                    },
                ],
            }],
        }
    }

    #[test]
    fn reconcile_preserves_dormant_provider_prunes_retired_and_caps_active_pins() {
        let mut state = CustomizationState::default();
        state.provider_order = vec!["factory".into(), "claude".into()];
        state.visible_metric_ids = vec![
            "factory.today".into(),
            "claude.session".into(),
            "claude.weekly".into(),
            "claude.sonnet".into(),
            "zai.zcodeTokens".into(),
        ];
        state.pinned_metric_ids = [
            "factory.today",
            "claude.session",
            "claude.weekly",
            "claude.sonnet",
            "antigravity.geminiFlash",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        state.on_demand_metric_ids = ["claude.sonnet", "factory.today"]
            .into_iter()
            .map(String::from)
            .collect();
        state.explicitly_enabled_metric_ids = ["factory.today", "claude.sonnet"]
            .into_iter()
            .map(String::from)
            .collect();

        let policy = ReconcilePolicy {
            seed_new_defaults: false,
            ..Default::default()
        };
        let result = reconcile(&state, &catalog_with_claude(), &policy);

        // Retired metrics stripped, dormant factory preserved verbatim.
        assert_eq!(result.preserved.visible_metric_ids, vec!["factory.today"]);
        assert!(result.preserved.pinned_metric_ids.contains("factory.today"));
        assert!(!result
            .preserved
            .pinned_metric_ids
            .contains("antigravity.geminiFlash"));
        assert!(result
            .preserved
            .explicitly_enabled_metric_ids
            .contains("factory.today"));
        assert_eq!(result.state.provider_order, vec!["factory", "claude"]);

        // Active Claude pins capped at 2, preferring Always Visible (session, weekly) over On Demand (sonnet).
        assert_eq!(
            result.state.pinned_metric_ids,
            ["claude.session", "claude.weekly"]
                .into_iter()
                .map(String::from)
                .collect()
        );
    }

    #[test]
    fn reconcile_promotes_all_on_demand_provider_in_derived_without_mutating_state() {
        let mut state = CustomizationState::default();
        state.visible_metric_ids = vec!["claude.session".into(), "claude.sonnet".into()];
        state.on_demand_metric_ids = ["claude.session", "claude.sonnet"]
            .into_iter()
            .map(String::from)
            .collect();
        let policy = ReconcilePolicy {
            seed_new_defaults: false,
            ..Default::default()
        };
        let result = reconcile(&state, &catalog_with_claude(), &policy);

        // Persisted intent stays On Demand; derived view promotes for rendering.
        assert!(result.state.on_demand_metric_ids.contains("claude.session"));
        assert!(result.state.on_demand_metric_ids.contains("claude.sonnet"));
        assert_eq!(
            result
                .derived
                .promoted_always_visible_by_provider
                .get("claude")
                .cloned(),
            Some(vec!["claude.session".into(), "claude.sonnet".into()])
        );
    }

    #[test]
    fn reconcile_resolves_retired_provider_aliases_and_sets_persist_flags() {
        let mut state = CustomizationState::default();
        state.provider_order = vec!["windsurf".into(), "claude".into()];
        state.expanded_provider_ids.insert("windsurf".into());
        state.hidden_menu_bar_provider_ids.insert("windsurf".into());
        state.disabled_provider_ids.insert("windsurf".into());
        state.visible_metric_ids = vec!["claude.session".into()];
        state
            .explicitly_enabled_metric_ids
            .insert("claude.sonnet".into());
        state.expand_on_enable_ids.insert("claude.session".into());

        let active = ActiveCatalog {
            providers: vec![
                ActiveProvider {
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
                            id: "claude.sonnet".into(),
                            pinnable: true,
                            hides_when_empty: false,
                            default_on_demand: true,
                        },
                    ],
                },
                ActiveProvider {
                    id: "devin".into(),
                    family: "devin".into(),
                    metrics: vec![ActiveMetric {
                        id: "devin.daily".into(),
                        pinnable: true,
                        hides_when_empty: false,
                        default_on_demand: false,
                    }],
                },
            ],
        };
        let policy = ReconcilePolicy {
            seed_new_defaults: false,
            ..Default::default()
        };
        let result = reconcile(&state, &active, &policy);

        assert_eq!(result.state.provider_order, vec!["devin", "claude"]);
        assert!(result.state.expanded_provider_ids.contains("devin"));
        assert!(result.state.hidden_menu_bar_provider_ids.contains("devin"));
        assert!(result.state.disabled_provider_ids.contains("devin"));
        assert!(result.persist_flags.provider_order);
        assert!(result.persist_flags.expanded_provider_ids);
        assert!(result.persist_flags.hidden_menu_bar_provider_ids);
        assert!(result.persist_flags.disabled_provider_ids);
        assert!(result.persist_flags.explicitly_enabled_metric_ids);
        assert!(result.persist_flags.expand_on_enable);
    }
}

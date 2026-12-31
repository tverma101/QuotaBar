use super::merge::merge_preserved_ids;
use super::model::{CustomizationState, MetricSeparator};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashSet};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum TransitionKind {
    /// Move all customization references from `from` to `to`, merging deterministically on collision.
    Move,
    /// Copy family-level customization defaults (layout, pins, On Demand, preferences) once to a
    /// newly discovered scoped account without deleting the original family entry.
    CopyFamilyToAccount,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct IdentityTransition {
    pub from: String,
    pub to: String,
    pub kind: TransitionKind,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct IdentityMigrationRequest {
    pub state: CustomizationState,
    pub transitions: Vec<IdentityTransition>,
    #[serde(default)]
    pub metric_separator: MetricSeparator,
    #[serde(default = "default_max_pins")]
    pub max_pins_per_provider: usize,
}

fn default_max_pins() -> usize {
    2
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct IdentityMigrationResult {
    pub state: CustomizationState,
    pub changed: bool,
    pub migrated_ids: Vec<String>,
}

/// Migrate ALL provider-keyed and metric-keyed customization fields across account-identity
/// transitions (`claude` <-> `claude@hash`, `codex` <-> `codex@hash`, `codex:work` <-> `codex`,
/// `antigravity-cli` -> `antigravity`, etc.) without dropping or duplicating entries.
pub fn migrate_identities(req: &IdentityMigrationRequest) -> IdentityMigrationResult {
    let mut state = req.state.clone();
    let sep = req.metric_separator;
    let max_pins = req.max_pins_per_provider.max(1);
    let mut migrated_ids: BTreeSet<String> = BTreeSet::new();

    for transition in &req.transitions {
        if transition.from.is_empty()
            || transition.to.is_empty()
            || transition.from == transition.to
        {
            continue;
        }
        match transition.kind {
            TransitionKind::Move => {
                apply_move(
                    &mut state,
                    &transition.from,
                    &transition.to,
                    sep,
                    &mut migrated_ids,
                );
            }
            TransitionKind::CopyFamilyToAccount => {
                apply_copy_family(
                    &mut state,
                    &transition.from,
                    &transition.to,
                    sep,
                    max_pins,
                    &mut migrated_ids,
                );
            }
        }
    }

    let changed = state != req.state;
    IdentityMigrationResult {
        state,
        changed,
        migrated_ids: migrated_ids.into_iter().collect(),
    }
}

fn rewrite_metric(id: &str, from: &str, to: &str, sep: MetricSeparator) -> Option<String> {
    let (provider, suffix) = sep.split(id)?;
    if provider == from {
        Some(sep.join(to, suffix))
    } else {
        None
    }
}

fn apply_move(
    state: &mut CustomizationState,
    from: &str,
    to: &str,
    sep: MetricSeparator,
    migrated: &mut BTreeSet<String>,
) {
    // 1. Provider order: if target already exists keep its position and drop source duplicate;
    // otherwise rename source in place.
    let target_in_order = state.provider_order.iter().any(|id| id == to);
    let mut next_order = Vec::with_capacity(state.provider_order.len());
    let mut seen = HashSet::new();
    for id in &state.provider_order {
        let mapped = if id == from {
            migrated.insert(format!("{from}->{to}"));
            if target_in_order {
                continue;
            }
            to.to_string()
        } else {
            id.clone()
        };
        if seen.insert(mapped.clone()) {
            next_order.push(mapped);
        }
    }
    state.provider_order = next_order;

    // 2. Visible metric IDs.
    let mut next_visible = Vec::with_capacity(state.visible_metric_ids.len());
    let mut seen_visible = HashSet::new();
    for id in &state.visible_metric_ids {
        let mapped = if let Some(rewritten) = rewrite_metric(id, from, to, sep) {
            migrated.insert(rewritten.clone());
            rewritten
        } else {
            id.clone()
        };
        if seen_visible.insert(mapped.clone()) {
            next_visible.push(mapped);
        }
    }
    state.visible_metric_ids = next_visible;

    // 3. Metric order by provider: merge deterministically with `merge_preserved_ids` on collision.
    if let Some(source_metrics) = state.metric_order_by_provider.remove(from) {
        let rewritten_source: Vec<String> = source_metrics
            .iter()
            .map(|id| rewrite_metric(id, from, to, sep).unwrap_or_else(|| id.clone()))
            .collect();
        migrated.insert(format!("metricOrder:{from}->{to}"));
        let merged = if let Some(target_metrics) = state.metric_order_by_provider.get(to) {
            merge_preserved_ids(target_metrics, &rewritten_source)
        } else {
            rewritten_source
        };
        state
            .metric_order_by_provider
            .insert(to.to_string(), merged);
    }

    // 4. Metric-keyed sets.
    move_metric_set(&mut state.pinned_metric_ids, from, to, sep, migrated);
    move_metric_set(&mut state.on_demand_metric_ids, from, to, sep, migrated);
    move_metric_set(&mut state.expand_on_enable_ids, from, to, sep, migrated);
    move_metric_set(
        &mut state.explicitly_enabled_metric_ids,
        from,
        to,
        sep,
        migrated,
    );
    move_metric_set(&mut state.seeded_markers.defaults, from, to, sep, migrated);
    move_metric_set(
        &mut state.seeded_markers.account_pins,
        from,
        to,
        sep,
        migrated,
    );
    move_metric_set(
        &mut state.seeded_markers.default_pins,
        from,
        to,
        sep,
        migrated,
    );
    move_metric_set(
        &mut state.seeded_markers.expand_on_enable,
        from,
        to,
        sep,
        migrated,
    );

    // 5. On-demand overrides (two-pass so existing target entries always win on collision,
    // regardless of lexicographical iteration order between `from` and `to`).
    let mut next_overrides: BTreeMap<String, bool> = BTreeMap::new();
    let mut rewritten_from_source: Vec<(String, bool)> = Vec::new();
    for (id, &flag) in &state.on_demand_overrides {
        if let Some(rewritten) = rewrite_metric(id, from, to, sep) {
            rewritten_from_source.push((rewritten, flag));
        } else {
            next_overrides.insert(id.clone(), flag);
        }
    }
    for (rewritten, flag) in rewritten_from_source {
        if !next_overrides.contains_key(&rewritten) {
            migrated.insert(rewritten.clone());
            next_overrides.insert(rewritten, flag);
        }
    }
    state.on_demand_overrides = next_overrides;

    // 6. Provider-keyed sets and optional focus.
    move_provider_set(&mut state.expanded_provider_ids, from, to, migrated);
    move_provider_set(&mut state.hidden_menu_bar_provider_ids, from, to, migrated);
    move_provider_set(&mut state.disabled_provider_ids, from, to, migrated);
    move_provider_set(&mut state.cost_focused_provider_ids, from, to, migrated);
    move_provider_set(&mut state.excluded_retained_history_ids, from, to, migrated);
    move_provider_set(&mut state.snooze_excluded_provider_ids, from, to, migrated);
    if state.tray_focus_provider_id.as_deref() == Some(from) {
        state.tray_focus_provider_id = Some(to.to_string());
        migrated.insert(format!("trayFocus:{from}->{to}"));
    }
}

fn apply_copy_family(
    state: &mut CustomizationState,
    from: &str,
    to: &str,
    sep: MetricSeparator,
    max_pins: usize,
    migrated: &mut BTreeSet<String>,
) {
    // Copy layout-level slices (metric order, visible metrics, On Demand, expand-on-enable,
    // explicit opt-ins) AT MOST ONCE per target account via `seeded_markers.account_layouts`,
    // so an account whose user intentionally cleared all metrics or moved all metrics to Always
    // Visible never has family defaults resurrected on a subsequent launch.
    let copy_layout_once = state.seeded_markers.account_layouts.insert(to.to_string());

    if copy_layout_once {
        // Copy metric order if target does not yet have one.
        if !state.metric_order_by_provider.contains_key(to) {
            if let Some(family_order) = state.metric_order_by_provider.get(from).cloned() {
                let copied: Vec<String> = family_order
                    .iter()
                    .map(|id| rewrite_metric(id, from, to, sep).unwrap_or_else(|| id.clone()))
                    .collect();
                state
                    .metric_order_by_provider
                    .insert(to.to_string(), copied);
                migrated.insert(format!("metricOrder:{from}=>{to}"));
            }
        }

        // Copy visible metrics only if target has no visible metrics yet.
        let target_has_visible = state
            .visible_metric_ids
            .iter()
            .any(|id| sep.split(id).is_some_and(|(p, _)| p == to));
        if !target_has_visible {
            let additions: Vec<String> = state
                .visible_metric_ids
                .iter()
                .filter_map(|id| rewrite_metric(id, from, to, sep))
                .collect();
            for id in additions {
                if !state.visible_metric_ids.contains(&id) {
                    state.visible_metric_ids.push(id.clone());
                    migrated.insert(id);
                }
            }
        }

        // Copy On Demand & expand-on-enable & explicit opt-in flags if target has no entries yet.
        copy_metric_set_if_target_empty(&mut state.on_demand_metric_ids, from, to, sep, migrated);
        copy_metric_set_if_target_empty(&mut state.expand_on_enable_ids, from, to, sep, migrated);
        copy_metric_set_if_target_empty(
            &mut state.explicitly_enabled_metric_ids,
            from,
            to,
            sep,
            migrated,
        );

        // Copy provider-level booleans if absent on target.
        for set in [
            &mut state.hidden_menu_bar_provider_ids,
            &mut state.cost_focused_provider_ids,
            &mut state.excluded_retained_history_ids,
            &mut state.snooze_excluded_provider_ids,
        ] {
            if set.contains(from) && set.insert(to.to_string()) {
                migrated.insert(format!("{from}=>{to}"));
            }
        }
    }

    // Copy pins once per target metric, honoring `seeded_markers.account_pins` so explicit unpins stick.
    let family_pins: Vec<String> = state
        .pinned_metric_ids
        .iter()
        .filter_map(|id| rewrite_metric(id, from, to, sep))
        .collect();
    for target_pin in family_pins {
        if !state.seeded_markers.account_pins.insert(target_pin.clone()) {
            continue;
        }
        let target_pin_count = state
            .pinned_metric_ids
            .iter()
            .filter(|id| sep.split(id).is_some_and(|(p, _)| p == to))
            .count();
        if target_pin_count < max_pins && state.pinned_metric_ids.insert(target_pin.clone()) {
            migrated.insert(target_pin);
        }
    }
}

fn move_metric_set(
    set: &mut BTreeSet<String>,
    from: &str,
    to: &str,
    sep: MetricSeparator,
    migrated: &mut BTreeSet<String>,
) {
    let mut additions = Vec::new();
    let mut removals = Vec::new();
    for id in set.iter() {
        if let Some(rewritten) = rewrite_metric(id, from, to, sep) {
            removals.push(id.clone());
            additions.push(rewritten);
        }
    }
    for id in removals {
        set.remove(&id);
    }
    for id in additions {
        migrated.insert(id.clone());
        set.insert(id);
    }
}

fn copy_metric_set_if_target_empty(
    set: &mut BTreeSet<String>,
    from: &str,
    to: &str,
    sep: MetricSeparator,
    migrated: &mut BTreeSet<String>,
) {
    let target_present = set
        .iter()
        .any(|id| sep.split(id).is_some_and(|(p, _)| p == to));
    if target_present {
        return;
    }
    let additions: Vec<String> = set
        .iter()
        .filter_map(|id| rewrite_metric(id, from, to, sep))
        .collect();
    for id in additions {
        if set.insert(id.clone()) {
            migrated.insert(id);
        }
    }
}

fn move_provider_set(
    set: &mut BTreeSet<String>,
    from: &str,
    to: &str,
    migrated: &mut BTreeSet<String>,
) {
    if set.remove(from) {
        set.insert(to.to_string());
        migrated.insert(format!("{from}->{to}"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn move_migrates_all_provider_and_metric_fields_across_family_to_scoped_id() {
        let mut state = CustomizationState::default();
        state.provider_order = vec!["claude".into(), "cursor".into()];
        state.visible_metric_ids = vec!["claude.session".into(), "claude.weekly".into()];
        state.metric_order_by_provider.insert(
            "claude".into(),
            vec!["claude.weekly".into(), "claude.session".into()],
        );
        state.pinned_metric_ids.insert("claude.weekly".into());
        state.on_demand_metric_ids.insert("claude.sonnet".into());
        state.hidden_menu_bar_provider_ids.insert("claude".into());
        state.cost_focused_provider_ids.insert("claude".into());
        state.excluded_retained_history_ids.insert("claude".into());
        state.snooze_excluded_provider_ids.insert("claude".into());
        state.expanded_provider_ids.insert("claude".into());
        state.tray_focus_provider_id = Some("claude".into());

        let result = migrate_identities(&IdentityMigrationRequest {
            state,
            transitions: vec![IdentityTransition {
                from: "claude".into(),
                to: "claude@0000000a".into(),
                kind: TransitionKind::Move,
            }],
            metric_separator: MetricSeparator::Dot,
            max_pins_per_provider: 2,
        });

        assert!(result.changed);
        assert_eq!(
            result.state.provider_order,
            vec!["claude@0000000a", "cursor"]
        );
        assert_eq!(
            result.state.visible_metric_ids,
            vec!["claude@0000000a.session", "claude@0000000a.weekly"]
        );
        assert_eq!(
            result.state.metric_order_by_provider.get("claude@0000000a"),
            Some(&vec![
                "claude@0000000a.weekly".into(),
                "claude@0000000a.session".into()
            ])
        );
        assert!(result
            .state
            .pinned_metric_ids
            .contains("claude@0000000a.weekly"));
        assert!(result
            .state
            .on_demand_metric_ids
            .contains("claude@0000000a.sonnet"));
        assert!(result
            .state
            .hidden_menu_bar_provider_ids
            .contains("claude@0000000a"));
        assert!(result
            .state
            .cost_focused_provider_ids
            .contains("claude@0000000a"));
        assert!(result
            .state
            .excluded_retained_history_ids
            .contains("claude@0000000a"));
        assert!(result
            .state
            .snooze_excluded_provider_ids
            .contains("claude@0000000a"));
        assert!(result
            .state
            .expanded_provider_ids
            .contains("claude@0000000a"));
        assert_eq!(
            result.state.tray_focus_provider_id.as_deref(),
            Some("claude@0000000a")
        );
    }

    #[test]
    fn copy_family_respects_seeded_account_pins_on_second_run() {
        let mut state = CustomizationState::default();
        state.pinned_metric_ids.insert("codex.session".into());
        state.pinned_metric_ids.insert("codex.weekly".into());

        let first = migrate_identities(&IdentityMigrationRequest {
            state,
            transitions: vec![IdentityTransition {
                from: "codex".into(),
                to: "codex@0000000b".into(),
                kind: TransitionKind::CopyFamilyToAccount,
            }],
            metric_separator: MetricSeparator::Dot,
            max_pins_per_provider: 2,
        });
        assert!(first
            .state
            .pinned_metric_ids
            .contains("codex@0000000b.session"));
        assert!(first
            .state
            .pinned_metric_ids
            .contains("codex@0000000b.weekly"));

        // User explicitly unpins session on the scoped account; re-running must not re-pin it.
        let mut after_unpin = first.state;
        after_unpin
            .pinned_metric_ids
            .remove("codex@0000000b.session");
        let second = migrate_identities(&IdentityMigrationRequest {
            state: after_unpin,
            transitions: vec![IdentityTransition {
                from: "codex".into(),
                to: "codex@0000000b".into(),
                kind: TransitionKind::CopyFamilyToAccount,
            }],
            metric_separator: MetricSeparator::Dot,
            max_pins_per_provider: 2,
        });
        assert!(!second
            .state
            .pinned_metric_ids
            .contains("codex@0000000b.session"));
        assert!(second
            .state
            .pinned_metric_ids
            .contains("codex@0000000b.weekly"));
    }

    #[test]
    fn move_on_demand_overrides_target_always_wins_regardless_of_sort_order() {
        // Case 1: from ("antigravity-cli") > to ("antigravity") lexicographically.
        let mut state_a = CustomizationState::default();
        state_a
            .on_demand_overrides
            .insert("antigravity::Session".into(), false);
        state_a
            .on_demand_overrides
            .insert("antigravity-cli::Session".into(), true);
        state_a
            .on_demand_overrides
            .insert("antigravity-cli::Weekly".into(), true);

        let res_a = migrate_identities(&IdentityMigrationRequest {
            state: state_a,
            transitions: vec![IdentityTransition {
                from: "antigravity-cli".into(),
                to: "antigravity".into(),
                kind: TransitionKind::Move,
            }],
            metric_separator: MetricSeparator::DoubleColon,
            max_pins_per_provider: 2,
        });
        assert_eq!(
            res_a.state.on_demand_overrides.get("antigravity::Session"),
            Some(&false),
            "existing target override must win even when source sorts after target"
        );
        assert_eq!(
            res_a.state.on_demand_overrides.get("antigravity::Weekly"),
            Some(&true)
        );

        // Case 2: from ("codex") < to ("codex@acct1") lexicographically.
        let mut state_b = CustomizationState::default();
        state_b
            .on_demand_overrides
            .insert("codex.session".into(), true);
        state_b
            .on_demand_overrides
            .insert("codex@acct1.session".into(), false);

        let res_b = migrate_identities(&IdentityMigrationRequest {
            state: state_b,
            transitions: vec![IdentityTransition {
                from: "codex".into(),
                to: "codex@acct1".into(),
                kind: TransitionKind::Move,
            }],
            metric_separator: MetricSeparator::Dot,
            max_pins_per_provider: 2,
        });
        assert_eq!(
            res_b.state.on_demand_overrides.get("codex@acct1.session"),
            Some(&false),
            "existing target override must win even when source sorts before target"
        );
    }

    #[test]
    fn copy_family_gates_layout_copy_once_via_account_layouts_marker() {
        let mut state = CustomizationState::default();
        state.visible_metric_ids = vec!["codex.session".into(), "codex.weekly".into()];
        state.on_demand_metric_ids.insert("codex.weekly".into());

        let first = migrate_identities(&IdentityMigrationRequest {
            state,
            transitions: vec![IdentityTransition {
                from: "codex".into(),
                to: "codex@0000000c".into(),
                kind: TransitionKind::CopyFamilyToAccount,
            }],
            metric_separator: MetricSeparator::Dot,
            max_pins_per_provider: 2,
        });
        assert!(first
            .state
            .seeded_markers
            .account_layouts
            .contains("codex@0000000c"));
        assert!(first
            .state
            .visible_metric_ids
            .contains(&"codex@0000000c.session".to_string()));
        assert!(first
            .state
            .on_demand_metric_ids
            .contains("codex@0000000c.weekly"));

        // User intentionally clears all metrics and moves everything Always Visible on the account.
        let mut emptied = first.state;
        emptied
            .visible_metric_ids
            .retain(|id| !id.starts_with("codex@0000000c."));
        emptied
            .on_demand_metric_ids
            .retain(|id| !id.starts_with("codex@0000000c."));

        let second = migrate_identities(&IdentityMigrationRequest {
            state: emptied,
            transitions: vec![IdentityTransition {
                from: "codex".into(),
                to: "codex@0000000c".into(),
                kind: TransitionKind::CopyFamilyToAccount,
            }],
            metric_separator: MetricSeparator::Dot,
            max_pins_per_provider: 2,
        });
        assert!(!second
            .state
            .visible_metric_ids
            .iter()
            .any(|id| id.starts_with("codex@0000000c.")));
        assert!(!second
            .state
            .on_demand_metric_ids
            .iter()
            .any(|id| id.starts_with("codex@0000000c.")));
    }
}

use std::collections::HashSet;

/// Weave IDs present in `previous` (such as disabled providers/metrics or temporarily absent
/// dormant items) back into `ordered` at their prior relative positions.
///
/// Invariants:
/// - Every unique ID in `ordered` appears in the exact relative order of `ordered`.
/// - Every unique ID only in `previous` stays anchored between the same neighboring items from
///   `previous` whenever possible, rather than being pushed to the end.
/// - Duplicates in either input collapse on first occurrence.
pub fn merge_preserved_ids(ordered: &[String], previous: &[String]) -> Vec<String> {
    let ordered_set: HashSet<&str> = ordered.iter().map(String::as_str).collect();
    let mut result = Vec::with_capacity(ordered.len().max(previous.len()));
    let mut emitted: HashSet<&str> = HashSet::with_capacity(ordered.len() + previous.len());
    let mut ordered_index = 0usize;

    for id in previous {
        if ordered_set.contains(id.as_str()) {
            if emitted.contains(id.as_str()) {
                continue;
            }
            while ordered_index < ordered.len() {
                let next = &ordered[ordered_index];
                ordered_index += 1;
                if emitted.insert(next.as_str()) {
                    result.push(next.clone());
                }
                if next == id {
                    break;
                }
            }
        } else if emitted.insert(id.as_str()) {
            result.push(id.clone());
        }
    }

    while ordered_index < ordered.len() {
        let next = &ordered[ordered_index];
        ordered_index += 1;
        if emitted.insert(next.as_str()) {
            result.push(next.clone());
        }
    }

    result
}

/// Filter `saved` to IDs present in `valid_ids` (deduped in saved order), then append any missing
/// `valid_ids` in their catalog order.
pub fn normalize_metric_ids(saved: &[String], valid_ids: &[String]) -> Vec<String> {
    let valid_set: HashSet<&str> = valid_ids.iter().map(String::as_str).collect();
    let mut seen: HashSet<&str> = HashSet::with_capacity(valid_ids.len());
    let mut ordered = Vec::with_capacity(valid_ids.len());
    for id in saved {
        if valid_set.contains(id.as_str()) && seen.insert(id.as_str()) {
            ordered.push(id.clone());
        }
    }
    for id in valid_ids {
        if seen.insert(id.as_str()) {
            ordered.push(id.clone());
        }
    }
    ordered
}

/// Apply a new order for a visible subset (for example, enabled providers dragged on the dashboard
/// or Customize list) inside `full_order` without displacing disabled or dormant providers.
///
/// The slots originally occupied by members of `reordered_subset` receive the reordered items in
/// sequence; all other items stay at their exact original indices, and any new subset items not
/// previously in `full_order` are appended at the end.
pub fn reorder_subset_preserving_rest(
    full_order: &[String],
    reordered_subset: &[String],
) -> Vec<String> {
    let mut deduped_subset = Vec::with_capacity(reordered_subset.len());
    let mut subset_set: HashSet<&str> = HashSet::with_capacity(reordered_subset.len());
    for id in reordered_subset {
        if subset_set.insert(id.as_str()) {
            deduped_subset.push(id.clone());
        }
    }

    let mut result = Vec::with_capacity(full_order.len().max(deduped_subset.len()));
    let mut emitted: HashSet<&str> =
        HashSet::with_capacity(full_order.len() + deduped_subset.len());
    let mut subset_index = 0usize;

    for id in full_order {
        if subset_set.contains(id.as_str()) {
            if let Some(replacement) = deduped_subset.get(subset_index) {
                subset_index += 1;
                if emitted.insert(replacement.as_str()) {
                    result.push(replacement.clone());
                }
            }
        } else if emitted.insert(id.as_str()) {
            result.push(id.clone());
        }
    }

    while let Some(remaining) = deduped_subset.get(subset_index) {
        subset_index += 1;
        if emitted.insert(remaining.as_str()) {
            result.push(remaining.clone());
        }
    }

    result
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|v| (*v).to_string()).collect()
    }

    #[test]
    fn merge_keeps_dormant_items_in_relative_position_when_active_items_reorder() {
        let previous = s(&["a", "dormant1", "b", "dormant2", "c"]);
        let ordered = s(&["c", "a", "b"]);
        // When `previous` encounters `a`, `emit_desired("a")` emits `c`, `a`.
        // Then `dormant1` stays right after `a`; `b` emits `b`; `dormant2` stays right after `b`;
        // `c` was already emitted so it is skipped instead of scanning past `dormant2`!
        assert_eq!(
            merge_preserved_ids(&ordered, &previous),
            s(&["c", "a", "dormant1", "b", "dormant2"])
        );
    }

    #[test]
    fn merge_dedupes_and_handles_empty_inputs() {
        assert_eq!(
            merge_preserved_ids(&[], &s(&["a", "b", "a"])),
            s(&["a", "b"])
        );
        assert_eq!(
            merge_preserved_ids(&s(&["a", "b", "a"]), &[]),
            s(&["a", "b"])
        );
        assert_eq!(
            merge_preserved_ids(&s(&["x", "y"]), &s(&["x", "z", "y", "z"])),
            s(&["x", "z", "y"])
        );
    }

    #[test]
    fn reorder_subset_keeps_disabled_providers_at_exact_indices() {
        let full = s(&["disabled_first", "b", "disabled_mid", "c", "disabled_last"]);
        let subset = s(&["c", "b"]);
        assert_eq!(
            reorder_subset_preserving_rest(&full, &subset),
            s(&["disabled_first", "c", "disabled_mid", "b", "disabled_last"])
        );
    }

    #[test]
    fn normalize_metric_ids_preserves_saved_order_and_appends_missing() {
        let saved = s(&["m3", "retired", "m1", "m3"]);
        let valid = s(&["m1", "m2", "m3"]);
        assert_eq!(normalize_metric_ids(&saved, &valid), s(&["m3", "m1", "m2"]));
    }
}

import Foundation

/// A value snapshot of every piece of layout state a user action can change — the unit the undo
/// stack stores. Rather than record a bespoke inverse per action type (remove vs. reorder vs. pin vs.
/// reset), undo snapshots this whole slice before each change and restores it wholesale, so every
/// action kind is undoable through one code path and the restore is always exact (interlocking state —
/// order, expanded membership, pins, dormant preserved state, and menu bar toggles all move together).
///
/// Equatable so the store can skip pushing a snapshot when an action turned out to be a no-op.
struct LayoutSnapshot: Equatable {
    var placed: [PlacedWidget]
    var providerOrder: [String]
    var metricOrderByProvider: [String: [String]]
    var pinnedMetricIDs: Set<String>
    var expandedMetricIDs: Set<String>
    var defaultExpandedOnEnableIDs: Set<String>
    /// Hand-enabled metrics. Part of the snapshot because a `hidesWhenEmpty` row's visibility depends on
    /// it: undoing the "turn it on" action has to undo the opt-in too, or the row comes back still
    /// pinned visible with no data.
    var explicitlyEnabledMetricIDs: Set<String>
    var preserved: PreservedLayoutState = PreservedLayoutState()
    var hiddenMenuBarProviderIDs: Set<String> = []
    var showsMenuBarUsage: Bool = true
    var suppressCodexMenuBar: Bool = false
    var showsDisabledProviderUsage: Bool = true
    var seededDefaults: Set<String>? = nil
    var seededAccountPins: Set<String>? = nil
    var seededAccountLayouts: Set<String>? = nil
    var seededDefaultPins: Set<String>? = nil
    var seededExpandOnEnable: Set<String>? = nil
}

/// A small, bounded undo stack of `LayoutSnapshot`s — the machinery behind `LayoutStore`'s app-wide
/// ⌘Z. Kept as its own type so the history logic doesn't push `LayoutStore` past the ~500 LOC
/// guideline. Session-scoped (the store never persists it). Covers every customization action that
/// flows through the store's user-facing mutations, including Reset Metrics and Reset All.
struct LayoutUndoHistory {
    /// How many steps ⌘Z can walk back. Deep enough to cover a real editing session (prune a few rows,
    /// reorder, pin, or undo an accidental reset) without growing unbounded.
    static let maxDepth = 40

    private(set) var snapshots: [LayoutSnapshot] = []

    var canUndo: Bool { !snapshots.isEmpty }

    /// Push a pre-change snapshot as the newest undo step, dropping the oldest once the cap is reached.
    mutating func record(_ snapshot: LayoutSnapshot) {
        snapshots.append(snapshot)
        if snapshots.count > Self.maxDepth {
            snapshots.removeFirst(snapshots.count - Self.maxDepth)
        }
    }

    /// Pop the most recent snapshot to restore, or `nil` when there's nothing to undo.
    mutating func popLast() -> LayoutSnapshot? {
        snapshots.popLast()
    }

    mutating func clear() {
        snapshots.removeAll()
    }
}

import os
import XCTest
@testable import QuotaBar

@MainActor
final class LayoutStoreTests: XCTestCase {
    func testRemoveClearsDragStateAndAllowsRepeatedRemoval() {
        let store = makeStore("RepeatedRemoval")
        let first = PlacedWidget(id: UUID(), descriptorID: DefaultLayout.metricIDs[0])
        let second = PlacedWidget(id: UUID(), descriptorID: DefaultLayout.metricIDs[1])
        store.placed = [first, second]
        store.draggingID = first.id

        store.remove(first.id)

        XCTAssertNil(store.draggingID)
        XCTAssertEqual(store.placed, [second])

        store.remove(second.id)

        XCTAssertTrue(store.placed.isEmpty)
    }

    func testCodexMenuBarOverrideIncludesNewAccountsAndPreservesIndividualChoices() {
        let defaults = makeDefaults("CodexFamilySuppression")
        func registry(codexIDs: [String]) -> WidgetRegistry {
            let providers = (codexIDs + ["claude"]).map {
                Provider(id: $0, displayName: $0, icon: .providerMark("codex"))
            }
            return WidgetRegistry(providers: providers, descriptors: [])
        }

        let store = LayoutStore(
            registry: registry(codexIDs: ["codex@first", "codex@second"]),
            defaults: defaults,
            storageKey: "layout"
        )
        store.setMenuBarProviderVisible(false, for: "codex@first")
        store.setSuppressCodexMenuBar(true)
        XCTAssertTrue(store.effectiveHiddenMenuBarProviderIDs.contains("codex@first"))
        XCTAssertTrue(store.effectiveHiddenMenuBarProviderIDs.contains("codex@second"))
        XCTAssertFalse(store.effectiveHiddenMenuBarProviderIDs.contains("claude"))

        let recreated = LayoutStore(
            registry: registry(codexIDs: ["codex@first", "codex@second", "codex@third"]),
            defaults: defaults,
            storageKey: "layout"
        )
        XCTAssertTrue(recreated.effectiveHiddenMenuBarProviderIDs.contains("codex@third"))

        recreated.setSuppressCodexMenuBar(false)
        XCTAssertTrue(recreated.effectiveHiddenMenuBarProviderIDs.contains("codex@first"))
        XCTAssertFalse(recreated.effectiveHiddenMenuBarProviderIDs.contains("codex@second"))
        XCTAssertFalse(recreated.effectiveHiddenMenuBarProviderIDs.contains("codex@third"))
    }

    // MARK: - Undo (#603)

    func testUndoRestoresRemovedMetricToSamePosition() {
        let store = makeStore("UndoRestoresPosition")
        // Enable Claude's full set so the order is well-defined and the removed metric has neighbours.
        for id in ["claude.session", "claude.weekly", "claude.extra", "claude.today"] {
            store.setMetricEnabled(id, true)
        }
        let orderBefore = store.orderedSupportedMetrics(for: "claude").map(\.id)
        let enabledBefore = store.placed.filter { $0.descriptorID.hasPrefix("claude.") }.map(\.descriptorID)

        // Remove a middle metric, then undo it.
        store.setMetricEnabled("claude.weekly", false)
        XCTAssertFalse(store.isMetricEnabled("claude.weekly"))
        XCTAssertTrue(store.canUndo)

        XCTAssertTrue(store.undo())

        // Re-enabled and back in its exact slot, with the enabled placed order unchanged.
        XCTAssertTrue(store.isMetricEnabled("claude.weekly"))
        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude").map(\.id), orderBefore)
        XCTAssertEqual(
            store.placed.filter { $0.descriptorID.hasPrefix("claude.") }.map(\.descriptorID),
            enabledBefore
        )
    }

    func testUndoReversesEnable() {
        let store = makeStore("UndoEnable")
        // cursor.credits is not in DefaultLayout.metricIDs, so it starts disabled in the mock.
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))

        store.setMetricEnabled("cursor.credits", true)
        XCTAssertTrue(store.isMetricEnabled("cursor.credits"))
        XCTAssertTrue(store.canUndo)

        XCTAssertTrue(store.undo())
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"), "undo turns an enabled metric back off")
        XCTAssertFalse(store.canUndo, "undo must not record itself")
    }

    func testUndoReversesMetricReorder() {
        let store = makeStore("UndoReorderMetric")
        for id in ["claude.session", "claude.weekly", "claude.extra", "claude.today"] {
            store.setMetricEnabled(id, true)
        }
        let orderBefore = store.orderedSupportedMetrics(for: "claude").map(\.id)

        XCTAssertTrue(store.reorderMetric(dragged: "claude.today", target: "claude.session", in: "claude"))
        XCTAssertNotEqual(store.orderedSupportedMetrics(for: "claude").map(\.id), orderBefore)

        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude").map(\.id), orderBefore,
                       "undo restores the exact prior metric order")
    }

    func testUndoReversesProviderReorder() {
        let store = makeStore("UndoReorderProvider")
        let orderBefore = store.customizeGroups.map(\.provider.id)

        XCTAssertTrue(store.reorderProvider(dragged: "cursor", target: "claude"))
        XCTAssertNotEqual(store.customizeGroups.map(\.provider.id), orderBefore)

        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.customizeGroups.map(\.provider.id), orderBefore,
                       "undo restores the exact prior provider order")
    }

    func testCompactProviderOrderIncludesDisabledProvidersAndPersists() {
        let defaults = makeDefaults("CompactProviderOrder")
        let make = { LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout",
                                 isProviderEnabled: { $0 != "codex" }) }
        let store = make()
        let original = store.orderedProviderIDs()
        XCTAssertTrue(store.reorderAnyProvider(dragged: "codex", target: "claude"))
        XCTAssertNotEqual(store.orderedProviderIDs(), original)
        XCTAssertEqual(make().orderedProviderIDs(), store.orderedProviderIDs())
        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.orderedProviderIDs(), original)
        store.showProviderReorder()
        XCTAssertTrue(store.isProviderReorderMode)
        XCTAssertEqual(store.screen, .customize)
        store.resetForPopoverClose()
        XCTAssertFalse(store.isProviderReorderMode)
        XCTAssertEqual(store.screen, .dashboard)
    }

    func testUndoReversesPinAndUnpin() {
        let store = makeStore("UndoPin")
        // cursor.usage is enabled by default but not pinned (cursor's default pins aren't in the mock).
        XCTAssertTrue(store.isMetricEnabled("cursor.usage"))
        XCTAssertFalse(store.isPinned("cursor.usage"))

        // Pin, then undo → back to unpinned.
        store.setPinned(true, for: "cursor.usage")
        XCTAssertTrue(store.isPinned("cursor.usage"))
        XCTAssertTrue(store.undo())
        XCTAssertFalse(store.isPinned("cursor.usage"), "undo reverses a pin")

        // Unpin a default-pinned metric, then undo → back to pinned.
        XCTAssertTrue(store.isPinned("claude.session"))
        store.setPinned(false, for: "claude.session")
        XCTAssertFalse(store.isPinned("claude.session"))
        XCTAssertTrue(store.undo())
        XCTAssertTrue(store.isPinned("claude.session"), "undo reverses an unpin")
    }

    func testUndoReversesExpandedMove() {
        let store = makeStore("UndoExpandedMove")
        // claude.session stays above the fold by default (not in DefaultLayout.expandedMetricIDs).
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.session"))

        XCTAssertTrue(moveMetric("claude.session", expanded: true, in: store))
        XCTAssertTrue(store.expandedMetricIDs.contains("claude.session"))

        XCTAssertTrue(store.undo())
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.session"), "undo moves the metric back above the caret")
    }

    func testUndoDoesNotRestoreProviderCardCaretState() {
        // Provider card expand/collapse is transient view state, not a layout edit, so undo must leave
        // the caret where the user last put it — not rewind it to whatever was open when the undone
        // step was recorded. Regression test for the snapshot wrongly capturing expandedProviderIDs.
        let store = makeStore("UndoLeavesProviderCaret")
        XCTAssertFalse(store.isProviderExpanded("codex"))

        // Open Codex's card, then make an undoable layout edit. The pre-edit snapshot must not capture
        // the open caret.
        XCTAssertTrue(store.setProviderExpanded(true, for: "codex"))
        XCTAssertTrue(store.isProviderExpanded("codex"))
        store.setMetricEnabled("cursor.credits", true)
        XCTAssertTrue(store.canUndo)

        // Collapse the card after the step was recorded, then undo the enable.
        XCTAssertTrue(store.setProviderExpanded(false, for: "codex"))
        XCTAssertFalse(store.isProviderExpanded("codex"))

        XCTAssertTrue(store.undo())
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))
        XCTAssertFalse(store.isProviderExpanded("codex"), "undo must not restore provider card caret state")
    }

    func testUndoWalksBackMultipleMixedSteps() {
        let store = makeStore("UndoMultiStep")
        // Distinct, real changes: enable an off metric, pin an unpinned one, remove an on metric.
        store.setMetricEnabled("cursor.credits", true)  // step 1: enable
        store.setPinned(true, for: "cursor.usage")      // step 2: pin
        store.setMetricEnabled("claude.session", false) // step 3: remove

        // Walk back in reverse order, one step per ⌘Z.
        XCTAssertTrue(store.undo())                      // undo remove
        XCTAssertTrue(store.isMetricEnabled("claude.session"))
        XCTAssertTrue(store.isPinned("cursor.usage"))

        XCTAssertTrue(store.undo())                      // undo pin
        XCTAssertFalse(store.isPinned("cursor.usage"))
        XCTAssertTrue(store.isMetricEnabled("cursor.credits"))

        XCTAssertTrue(store.undo())                      // undo enable
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))

        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(store.undo())
    }

    func testUndoStackIsCappedAtMaxDepth() {
        let store = makeStore("UndoMaxDepth")
        // Drive more distinct, recordable changes than the cap by toggling a pin on and off repeatedly.
        store.setMetricEnabled("claude.weekly", true)
        var pinned = false
        for _ in 0..<(LayoutUndoHistory.maxDepth + 10) {
            pinned.toggle()
            store.setPinned(pinned, for: "claude.weekly")
        }
        // Undo can only walk back the cap's worth of steps, then stops.
        var steps = 0
        while store.undo() { steps += 1 }
        XCTAssertEqual(steps, LayoutUndoHistory.maxDepth)
    }

    func testNoOpActionDoesNotRecordUndoStep() {
        let store = makeStore("UndoNoOp")
        store.setMetricEnabled("cursor.credits", true)  // one real step
        // Re-enabling an already-on metric, or a self-target reorder, changes nothing → no step.
        store.setMetricEnabled("cursor.credits", true)
        store.reorderMetric(dragged: "claude.weekly", target: "claude.weekly", in: "claude")

        // Exactly one undoable step (the original enable).
        XCTAssertTrue(store.undo())
        XCTAssertFalse(store.canUndo)
    }

    func testUndoWithEmptyHistoryIsNoOp() {
        let store = makeStore("UndoEmpty")
        let before = store.placed.map(\.descriptorID)

        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(store.undo())
        XCTAssertEqual(store.placed.map(\.descriptorID), before)
    }

    func testGlobalAndProviderResetsClearUndoHistory() {
        for providerOnly in [false, true] {
            let store = makeStore(providerOnly ? "UndoResetProvider" : "UndoResetAll")
            store.setMetricEnabled("cursor.credits", true)
            XCTAssertTrue(store.canUndo)

            if providerOnly {
                store.resetProvider("claude")
            } else {
                store.resetToDefault()
            }

            XCTAssertFalse(store.canUndo)
            XCTAssertFalse(store.undo())
        }
    }

    func testSavedEmptyLayoutDoesNotRestoreDefaults() {
        let defaults = makeDefaults("EmptyLayout")
        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")

        for widget in store.placed {
            store.remove(widget.id)
        }

        let reloaded = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertTrue(reloaded.placed.isEmpty)
    }

    func testUnreadableStoredLayoutIsNotMistakenForFreshInstall() {
        let defaults = makeDefaults("UnreadableExistingLayout")
        defaults.set(Data("not valid layout data".utf8), forKey: "layout")

        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultExpandedMetricIDs: ["claude.weekly"]
        )

        XCTAssertFalse(
            store.expandedMetricIDs.contains("claude.weekly"),
            "present but damaged data is still an existing layout, so fresh-only defaults must stay off"
        )
    }

    func testUnreadableSeedMarkerKeepsExistingUserBaseline() {
        let defaults = makeDefaults("UnreadableSeedMarker")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        defaults.set(Data("not valid seeded-default data".utf8), forKey: "layout.seededDefaults")

        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly"],
            migrationBaselineMetricIDs: ["claude.session", "claude.weekly"]
        )

        XCTAssertEqual(store.placed.map(\.descriptorID), ["claude.session"])
    }

    func testExistingLayoutAutoSeedsOnlyDefaultsAddedAfterBaseline() {
        let defaults = makeDefaults("SeedNewDefault")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)

        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly", "claude.today"],
            migrationBaselineMetricIDs: ["claude.session", "claude.weekly"]
        )

        XCTAssertEqual(store.placed.map(\.descriptorID), ["claude.session", "claude.today"])
        XCTAssertFalse(store.isMetricEnabled("claude.weekly"), "baseline defaults the user already removed stay off")
    }

    func testDisablingAutoSeededDefaultDoesNotReAddOnReload() {
        let defaults = makeDefaults("SeedOnce")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: ["claude.session"]
        )
        guard let seeded = store.placed.first(where: { $0.descriptorID == "claude.today" }) else {
            return XCTFail("new default was not seeded")
        }

        store.remove(seeded.id)

        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: ["claude.session"]
        )
        XCTAssertEqual(reloaded.placed.map(\.descriptorID), ["claude.session"])
    }

    func testZAIAndFreebuffDefaultMetricChoicesSurviveRelaunch() {
        let defaults = makeDefaults("ProviderDefaultMetricChoices")
        let registry = WidgetRegistry.from([ZAIProvider(), FreebuffProvider()])
        let store = LayoutStore(registry: registry, defaults: defaults, storageKey: "layout")
        for id in ["zai.weekendBuild", "zai.yesterday", "freebuff.trend"] {
            XCTAssertTrue(store.isMetricEnabled(id), id)
            store.setMetricEnabled(id, false)
        }
        XCTAssertTrue(store.expandedMetricIDs.contains("zai.today"))
        XCTAssertTrue(moveMetric("zai.today", expanded: false, in: store))
        let reloaded = LayoutStore(registry: registry, defaults: defaults, storageKey: "layout")
        for id in ["zai.weekendBuild", "zai.yesterday", "freebuff.trend"] {
            XCTAssertFalse(reloaded.isMetricEnabled(id), id)
        }
        XCTAssertFalse(reloaded.expandedMetricIDs.contains("zai.today"))
    }

    func testFreshLayoutTreatsCurrentDefaultsAsAlreadySeeded() {
        let defaults = makeDefaults("FreshSeeded")
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: []
        )
        guard let today = store.placed.first(where: { $0.descriptorID == "claude.today" }) else {
            return XCTFail("fresh store did not include all current defaults")
        }

        store.remove(today.id)

        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: []
        )
        XCTAssertEqual(reloaded.placed.map(\.descriptorID), ["claude.session"])
    }

    func testAutoSeedingIgnoresUnknownDefaultIDs() {
        let defaults = makeDefaults("UnknownSeed")
        saveStored([PlacedWidget](), forKey: "layout", in: defaults)

        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["missing.metric", "claude.session"],
            migrationBaselineMetricIDs: []
        )

        XCTAssertEqual(store.placed.map(\.descriptorID), ["claude.session"])
    }

    func testExistingLayoutEnablesDefaultExpandedOptionalBelowCaret() {
        let defaults = makeDefaults("LegacyEnableExpanded")
        saveStored([PlacedWidget(descriptorID: "cursor.usage")], forKey: "layout", in: defaults)
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage"],
            migrationBaselineMetricIDs: ["cursor.usage"],
            defaultExpandedMetricIDs: ["cursor.requests"]
        )

        XCTAssertFalse(store.isMetricEnabled("cursor.requests"))
        XCTAssertFalse(store.expandedMetricIDs.contains("cursor.requests"))

        store.setMetricEnabled("cursor.requests", true)

        XCTAssertTrue(store.isMetricEnabled("cursor.requests"))
        XCTAssertTrue(store.expandedMetricIDs.contains("cursor.requests"))
    }

    func testNewlySeededDefaultExpandedMetricEntersBelowCaretForExistingLayout() {
        let defaults = makeDefaults("SeedNewExpanded")
        // An existing layout from before the new metric shipped, with a saved expanded set that can't
        // know about it yet.
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        defaults.set(["claude.weekly"], forKey: "layout.expandedMetrics")

        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: ["claude.session"],
            defaultExpandedMetricIDs: ["claude.today"]
        )

        // The new default is auto-enabled by migration AND tucked below the caret, not surfaced primary.
        XCTAssertTrue(store.isMetricEnabled("claude.today"))
        XCTAssertTrue(store.expandedMetricIDs.contains("claude.today"))
        // A metric the user already lived with stays always-shown.
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.session"))

        // The new expanded membership persists across reloads.
        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: ["claude.session"],
            defaultExpandedMetricIDs: ["claude.today"]
        )
        XCTAssertTrue(reloaded.expandedMetricIDs.contains("claude.today"))
    }

    func testNewlySeededAlwaysVisibleMetricLeavesPreviouslySavedOnDemandSection() {
        let defaults = makeDefaults("SeedNewAlwaysVisible")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        defaults.set(["claude.today"], forKey: "layout.expandedMetrics")
        defaults.set(["claude.today", "cursor.requests"], forKey: "layout.expandOnEnable")

        let makeStore = {
            LayoutStore(
                registry: .mock,
                defaults: defaults,
                storageKey: "layout",
                defaultMetricIDs: ["claude.session", "claude.today"],
                migrationBaselineMetricIDs: ["claude.session"],
                defaultExpandedMetricIDs: ["cursor.requests"]
            )
        }

        let store = makeStore()
        XCTAssertTrue(store.isMetricEnabled("claude.today"))
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.today"))
        XCTAssertEqual(store.defaultExpandedOnEnableIDs, ["cursor.requests"])
        XCTAssertEqual(defaults.stringArray(forKey: "layout.expandOnEnable"), ["cursor.requests"])

        store.setMetricEnabled("claude.today", false)

        let reloaded = makeStore()
        XCTAssertFalse(reloaded.expandedMetricIDs.contains("claude.today"))
        reloaded.setMetricEnabled("claude.today", true)
        XCTAssertFalse(reloaded.expandedMetricIDs.contains("claude.today"))
        XCTAssertEqual(reloaded.defaultExpandedOnEnableIDs, ["cursor.requests"])
    }

    func testMigrationPersistKeepsLegacyOptionalMetricExpandOnEnableAfterReload() {
        let defaults = makeDefaults("SeedExpandedKeepsFallback")
        // Legacy layout: predates the expanded feature (no saved expanded set).
        saveStored([PlacedWidget(descriptorID: "cursor.usage")], forKey: "layout", in: defaults)

        let args: (UserDefaults) -> LayoutStore = { d in
            LayoutStore(
                registry: .mock,
                defaults: d,
                storageKey: "layout",
                defaultMetricIDs: ["cursor.usage", "claude.today"],
                migrationBaselineMetricIDs: ["cursor.usage"],
                // claude.today is a brand-new default (auto-enabled + tucked, persisting an expanded set);
                // cursor.requests is an optional default-expanded metric the user hasn't enabled yet.
                defaultExpandedMetricIDs: ["claude.today", "cursor.requests"]
            )
        }

        // First launch performs the migration and persists the expanded set.
        _ = args(defaults)

        // Second launch now sees a saved expanded set — the legacy optional metric must still enter below
        // the caret when first enabled (regression: persisting the migration zeroed the on-enable queue).
        let reloaded = args(defaults)
        XCTAssertFalse(reloaded.expandedMetricIDs.contains("cursor.requests"))
        reloaded.setMetricEnabled("cursor.requests", true)
        XCTAssertTrue(reloaded.expandedMetricIDs.contains("cursor.requests"))
    }

    func testConsumedExpandOnEnableStaysConsumedAcrossRelaunch() {
        let defaults = makeDefaults("ExpandOnEnablePersists")
        saveStored([PlacedWidget(descriptorID: "cursor.usage")], forKey: "layout", in: defaults)

        let args: (UserDefaults) -> LayoutStore = { d in
            LayoutStore(
                registry: .mock,
                defaults: d,
                storageKey: "layout",
                defaultMetricIDs: ["cursor.usage"],
                migrationBaselineMetricIDs: ["cursor.usage"],
                defaultExpandedMetricIDs: ["cursor.requests"]
            )
        }

        // The user drags the still-disabled optional metric above the divider — an explicit placement
        // that consumes its expand-on-enable default.
        let store = args(defaults)
        XCTAssertTrue(store.reorderMetric(dragged: "cursor.requests", target: "cursor.usage", in: "cursor"))
        XCTAssertFalse(store.expandedMetricIDs.contains("cursor.requests"))

        // After a relaunch the consumed default must stay consumed — enabling it leaves it above the fold
        // (regression: the queue was recomputed each launch and resurrected the consumed entry).
        let reloaded = args(defaults)
        reloaded.setMetricEnabled("cursor.requests", true)
        XCTAssertTrue(reloaded.isMetricEnabled("cursor.requests"))
        XCTAssertFalse(reloaded.expandedMetricIDs.contains("cursor.requests"))
    }

    func testExplicitDividerMoveOverridesDefaultExpandedOnEnable() {
        let defaults = makeDefaults("LegacyEnableExpandedOverride")
        saveStored([PlacedWidget(descriptorID: "cursor.usage")], forKey: "layout", in: defaults)
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage"],
            migrationBaselineMetricIDs: ["cursor.usage"],
            defaultExpandedMetricIDs: ["cursor.requests"]
        )
        let divider = "cursor::expanded-divider"

        XCTAssertTrue(store.applyMetricDividerOrder([
            "cursor.usage",
            "cursor.requests",
            divider,
            "cursor.credits",
            "cursor.today"
        ], dragged: "cursor.requests", dividerID: divider, in: "cursor"))
        store.setMetricEnabled("cursor.requests", true)

        XCTAssertTrue(store.isMetricEnabled("cursor.requests"))
        XCTAssertFalse(store.expandedMetricIDs.contains("cursor.requests"))

        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage"],
            migrationBaselineMetricIDs: ["cursor.usage"],
            defaultExpandedMetricIDs: ["cursor.requests"]
        )
        reloaded.setMetricEnabled("cursor.requests", true)
        XCTAssertFalse(reloaded.expandedMetricIDs.contains("cursor.requests"))
    }

    func testPrimaryDividerReorderDoesNotConsumeHiddenDefaultExpandedOnEnable() {
        let defaults = makeDefaults("LegacyPrimaryReorderKeepsFallback")
        saveStored([
            PlacedWidget(descriptorID: "cursor.usage"),
            PlacedWidget(descriptorID: "cursor.today")
        ], forKey: "layout", in: defaults)
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage", "cursor.today"],
            migrationBaselineMetricIDs: ["cursor.usage", "cursor.today"],
            defaultExpandedMetricIDs: ["cursor.requests"]
        )
        let divider = "cursor::expanded-divider"

        XCTAssertTrue(store.applyMetricDividerOrder([
            "cursor.today",
            "cursor.usage",
            divider
        ], dragged: "cursor.today", dividerID: divider, in: "cursor"))
        store.setMetricEnabled("cursor.requests", true)

        XCTAssertTrue(store.expandedMetricIDs.contains("cursor.requests"))
    }

    func testCustomizeReorderDoesNotConsumeUnmovedDisabledExpandOnEnable() {
        let defaults = makeDefaults("CustomizePrimaryReorderKeepsUnmovedFallback")
        saveStored([
            PlacedWidget(descriptorID: "cursor.usage"),
            PlacedWidget(descriptorID: "cursor.today")
        ], forKey: "layout", in: defaults)
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage", "cursor.today"],
            migrationBaselineMetricIDs: ["cursor.usage", "cursor.today"],
            defaultExpandedMetricIDs: ["cursor.requests"]
        )
        let divider = "cursor::expanded-divider"

        // Customize passes the full metric list (metricOrderWithDivider includes the disabled
        // cursor.requests before the divider) even when only reordering primary rows. The dragged
        // metric is cursor.today, not cursor.requests — so cursor.requests' below-caret default must
        // survive the reorder and still place it below the caret when later enabled.
        XCTAssertTrue(store.applyMetricDividerOrder([
            "cursor.today",
            "cursor.usage",
            "cursor.requests",
            divider
        ], dragged: "cursor.today", dividerID: divider, in: "cursor"))
        store.setMetricEnabled("cursor.requests", true)

        XCTAssertTrue(store.expandedMetricIDs.contains("cursor.requests"))
    }

    func testAddAndResetCancelDragState() {
        let store = makeStore("CancelDrag")
        let first = store.placed[0]

        store.draggingID = first.id
        store.remove(first.id)
        XCTAssertNil(store.draggingID)

        store.draggingID = UUID()
        store.add(first.descriptorID)
        XCTAssertNil(store.draggingID)

        store.draggingID = UUID()
        store.resetToDefault()
        XCTAssertNil(store.draggingID)
    }

    func testAddAndRemoveTogglePlacement() {
        let store = makeStore("Toggle")
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))

        store.add("cursor.credits")
        XCTAssertTrue(store.isMetricEnabled("cursor.credits"))

        guard let widget = store.placed.first(where: { $0.descriptorID == "cursor.credits" }) else {
            return XCTFail("missing widget")
        }
        store.remove(widget.id)
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))
    }

    func testTogglingMetricDoesNotChangeCustomizeOrder() {
        let store = makeStore("ToggleKeepsOrder")
        let before = store.orderedSupportedMetrics(for: "cursor").map(\.id)
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))

        store.setMetricEnabled("cursor.credits", true)
        XCTAssertEqual(store.orderedSupportedMetrics(for: "cursor").map(\.id), before)

        store.setMetricEnabled("cursor.credits", false)
        XCTAssertEqual(store.orderedSupportedMetrics(for: "cursor").map(\.id), before)
    }

    func testFreshCustomizeOrderFollowsProviderDeclarations() {
        let providers: [ProviderRuntime] = [
            ClaudeProvider(),
            CodexProvider(),
            DevinProvider(),
            GrokProvider(),
            CursorProvider()
        ]
        let store = LayoutStore(
            registry: WidgetRegistry.from(providers), defaults: makeDefaults("FreshCustomizeOrder"), storageKey: "layout"
        )

        for provider in providers {
            XCTAssertEqual(
                store.orderedSupportedMetrics(for: provider.provider.id).map(\.id),
                provider.widgetDescriptors.map(\.id),
                provider.provider.id
            )
        }
    }

    func testFreshDefaultLayoutMatchesRecommendedMetricSections() {
        let registry = WidgetRegistry.from([
            ClaudeProvider(),
            CodexProvider(),
            DevinProvider(),
            GrokProvider(),
            CursorProvider()
        ])
        let store = LayoutStore(registry: registry, defaults: makeDefaults("RecommendedDefaults"), storageKey: "layout")

        XCTAssertEqual(Set(store.placed.map(\.descriptorID)), Set([
            "claude.session", "claude.weekly", "claude.fable", "claude.trend",
            "claude.extra", "claude.today", "claude.yesterday", "claude.last30",
            "codex.session", "codex.weekly", "codex.spark", "codex.sparkWeekly", "codex.trend",
            "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30",
            "devin.daily", "devin.weekly", "devin.extra", "devin.trend",
            "devin.today", "devin.yesterday", "devin.last30",
            "grok.weekly", "grok.trend",
            "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30",
            // Cursor spend tiles + usage trend are enabled, joining its live meters in the default layout.
            "cursor.usage", "cursor.auto", "cursor.api", "cursor.grokBot", "cursor.trend",
            "cursor.onDemand", "cursor.today", "cursor.yesterday", "cursor.last30"
        ]))
        XCTAssertTrue(store.isMetricEnabled("claude.fable"))
        XCTAssertFalse(store.isPinned("claude.fable"))
        XCTAssertFalse(store.isMetricEnabled("claude.sonnet"))
        XCTAssertTrue(store.isMetricEnabled("codex.session"))
        XCTAssertTrue(store.isPinned("codex.session"))
        XCTAssertTrue(store.isPinned("codex.weekly"))
        XCTAssertTrue(store.isMetricEnabled("cursor.grokBot"))
        XCTAssertFalse(store.isMetricEnabled("cursor.requests"))
        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))
        XCTAssertFalse(store.isPinned("cursor.grokBot"))

        let primaryByProvider = Dictionary(uniqueKeysWithValues: store.customizeGroups.map {
            ($0.provider.id, $0.alwaysShownMetrics.map(\.id))
        })
        let expandedByProvider = Dictionary(uniqueKeysWithValues: store.customizeGroups.map {
            ($0.provider.id, $0.expandedMetrics.map(\.id))
        })

        // Claude's core meters keep Fable directly below Weekly; optional Sonnet and spend-history
        // rows go below the caret.
        XCTAssertEqual(primaryByProvider["claude"], [
            "claude.session", "claude.weekly", "claude.fable", "claude.extra", "claude.trend"
        ])
        XCTAssertEqual(expandedByProvider["claude"], [
            "claude.sonnet", "claude.today", "claude.yesterday", "claude.last30"
        ])
        XCTAssertEqual(primaryByProvider["codex"], ["codex.session", "codex.weekly", "codex.trend"])
        // Spark (the optional model-specific limits) leads the On Demand section, before credits.
        XCTAssertEqual(expandedByProvider["codex"], [
            "codex.spark", "codex.sparkWeekly",
            "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30"
        ])
        XCTAssertEqual(primaryByProvider["devin"], ["devin.daily", "devin.weekly", "devin.trend"])
        XCTAssertEqual(expandedByProvider["devin"], ["devin.extra", "devin.today", "devin.yesterday", "devin.last30"])
        for id in ["devin.trend", "devin.today", "devin.yesterday", "devin.last30"] {
            XCTAssertFalse(store.isPinned(id))
        }
        XCTAssertEqual(primaryByProvider["grok"], ["grok.weekly", "grok.trend"])
        XCTAssertEqual(expandedByProvider["grok"], [
            "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30"
        ])
        // Cursor spend tiles + usage trend are enabled: the trend joins the primary rows, and the
        // today/yesterday/last30 rows sit below the caret alongside the other secondary metrics.
        XCTAssertEqual(primaryByProvider["cursor"], ["cursor.usage", "cursor.auto", "cursor.api", "cursor.trend"])
        XCTAssertEqual(expandedByProvider["cursor"], [
            "cursor.grokBot", "cursor.onDemand", "cursor.requests", "cursor.credits",
            "cursor.today", "cursor.yesterday", "cursor.last30"
        ])
    }

    func testMetricOrderPersistsWhileMetricIsDisabled() {
        let defaults = makeDefaults("DisabledMetricOrder")
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session"],
            defaultExpandedMetricIDs: []
        )
        let original = store.orderedSupportedMetrics(for: "claude").map(\.id)
        guard let first = original.first else { return XCTFail("missing Claude metrics") }
        XCTAssertFalse(store.isMetricEnabled("claude.extra"))

        store.reorderMetric(dragged: "claude.extra", target: first, in: "claude")

        XCTAssertEqual(store.orderedSupportedMetrics(for: "claude").map(\.id).first, "claude.extra")
        XCTAssertFalse(store.isMetricEnabled("claude.extra"))

        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session"],
            defaultExpandedMetricIDs: []
        )
        XCTAssertEqual(reloaded.orderedSupportedMetrics(for: "claude").map(\.id).first, "claude.extra")

        reloaded.setMetricEnabled("claude.extra", true)
        XCTAssertEqual(reloaded.orderedSupportedMetrics(for: "claude").map(\.id).first, "claude.extra")
    }

    func testFreshStoreSeedsDefaultPins() {
        let store = makeStore("SeedPins")
        let expected = Set(DefaultLayout.pinnedMetricIDs.filter { MockData.descriptor($0) != nil })

        XCTAssertFalse(expected.isEmpty, "fixture registry should know some default-pinned metrics")
        XCTAssertEqual(store.pinnedMetricIDs, expected)
    }

    func testUnpinningEverythingPersistsAndIsNotReseeded() {
        let defaults = makeDefaults("UnpinAll")
        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertFalse(store.pinnedMetricIDs.isEmpty)

        for id in store.pinnedMetricIDs { store.setPinned(false, for: id) }
        XCTAssertTrue(store.pinnedMetricIDs.isEmpty)

        let reloaded = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertTrue(reloaded.pinnedMetricIDs.isEmpty, "an explicitly emptied pin set must not be reseeded")
    }

    func testResetToDefaultRestoresDefaultPins() {
        let store = makeStore("ResetPins")
        for id in store.pinnedMetricIDs { store.setPinned(false, for: id) }
        XCTAssertTrue(store.pinnedMetricIDs.isEmpty)

        store.resetToDefault()

        let expected = Set(DefaultLayout.pinnedMetricIDs.filter { MockData.descriptor($0) != nil })
        XCTAssertEqual(store.pinnedMetricIDs, expected)
    }

    func testResetToDefaultRestoresProviderOrderAndMarksDefaultsSeeded() {
        let defaults = makeDefaults("ResetSeeded")
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: []
        )
        XCTAssertTrue(store.reorderProvider(dragged: "cursor", target: "claude"))

        store.resetToDefault()
        XCTAssertEqual(store.customizeGroups.map(\.provider.id), MockData.providers.map(\.id))
        guard let today = store.placed.first(where: { $0.descriptorID == "claude.today" }) else {
            return XCTFail("reset did not restore current defaults")
        }

        store.remove(today.id)

        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.today"],
            migrationBaselineMetricIDs: []
        )
        XCTAssertEqual(reloaded.placed.map(\.descriptorID), ["claude.session"])
    }

    // MARK: - On Demand membership

    func testDividerDragMovesMetricBelowDividerAndPersists() {
        let defaults = makeDefaults("ExpandMove")
        // Hermetic: start with nothing below the caret (independent of DefaultLayout's seeding).
        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout", defaultExpandedMetricIDs: [])
        guard let first = store.orderedSupportedMetrics(for: "claude").map(\.id).first else {
            return XCTFail("missing Claude metrics")
        }
        XCTAssertFalse(store.expandedMetricIDs.contains(first))

        XCTAssertTrue(moveMetric(first, expanded: true, in: store))
        XCTAssertTrue(store.expandedMetricIDs.contains(first))

        let group = store.customizeGroups.first { $0.provider.id == "claude" }
        XCTAssertEqual(group?.expandedMetrics.map(\.id).first, first)
        XCTAssertFalse(group?.alwaysShownMetrics.map(\.id).contains(first) ?? true)

        let reloaded = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertTrue(reloaded.expandedMetricIDs.contains(first))
    }

    func testDividerDragIsNoOpWhenAlreadyInSection() {
        let store = LayoutStore(registry: .mock, defaults: makeDefaults("ExpandNoOp"), storageKey: "layout", defaultExpandedMetricIDs: [])
        guard let id = store.orderedSupportedMetrics(for: "claude").map(\.id).first else {
            return XCTFail("missing Claude metrics")
        }
        XCTAssertFalse(moveMetric(id, expanded: false, in: store), "already always-shown")
        XCTAssertTrue(moveMetric(id, expanded: true, in: store))
        XCTAssertFalse(moveMetric(id, expanded: true, in: store), "already expanded")
    }

    func testDraggingMetricOntoExpandedRowTucksItAway() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DragAcross"),
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage", "cursor.requests", "cursor.today"],
            defaultExpandedMetricIDs: []
        )
        let dragged = "cursor.usage"
        let target = "cursor.requests"
        XCTAssertTrue(moveMetric(target, expanded: true, in: store))
        XCTAssertFalse(store.expandedMetricIDs.contains(dragged))

        XCTAssertTrue(store.reorderMetric(dragged: dragged, target: target, in: "cursor"))

        XCTAssertTrue(store.expandedMetricIDs.contains(dragged), "dropping onto an expanded row moves the dragged row across")
        let expanded = store.customizeGroups.first { $0.provider.id == "cursor" }?.expandedMetrics.map(\.id) ?? []
        XCTAssertTrue(expanded.contains(dragged) && expanded.contains(target))
    }

    func testDraggingExpandedMetricOntoAlwaysShownRowBringsItBack() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DragBack"),
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage", "cursor.today"],
            defaultExpandedMetricIDs: []
        )
        let ids = store.orderedSupportedMetrics(for: "cursor").map(\.id)
        guard ids.count >= 2, let target = ids.first, let dragged = ids.last else {
            return XCTFail("need at least two Cursor metrics")
        }
        XCTAssertTrue(moveMetric(dragged, expanded: true, in: store))

        XCTAssertTrue(store.reorderMetric(dragged: dragged, target: target, in: "cursor"))
        XCTAssertFalse(store.expandedMetricIDs.contains(dragged), "dropping onto an always-shown row brings the dragged row back")
    }

    func testApplyingDividerOrderMovesMetricBelowFold() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DividerDown"),
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage", "cursor.today"],
            defaultExpandedMetricIDs: []
        )
        let divider = "cursor::expanded-divider"

        XCTAssertTrue(store.applyMetricDividerOrder([
            "cursor.usage",
            divider,
            "cursor.requests",
            "cursor.credits",
            "cursor.today"
        ], dragged: "cursor.requests", dividerID: divider, in: "cursor"))

        XCTAssertFalse(store.expandedMetricIDs.contains("cursor.usage"))
        XCTAssertTrue(store.expandedMetricIDs.contains("cursor.requests"))
    }

    func testApplyingDividerOrderMovesMetricAboveFold() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DividerUp"),
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage", "cursor.today"],
            defaultExpandedMetricIDs: []
        )
        let divider = "cursor::expanded-divider"
        XCTAssertTrue(moveMetric("cursor.requests", expanded: true, in: store))

        XCTAssertTrue(store.applyMetricDividerOrder([
            "cursor.usage",
            "cursor.requests",
            divider,
            "cursor.credits",
            "cursor.today"
        ], dragged: "cursor.requests", dividerID: divider, in: "cursor"))

        XCTAssertFalse(store.expandedMetricIDs.contains("cursor.requests"))
    }

    func testApplyingVisibleDividerOrderKeepsDisabledMetricsInPlace() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("VisibleDividerKeepsDisabled"),
            storageKey: "layout",
            defaultMetricIDs: ["cursor.usage", "cursor.today"],
            defaultExpandedMetricIDs: ["cursor.requests", "cursor.today"]
        )
        let divider = "cursor::expanded-divider"

        XCTAssertFalse(store.isMetricEnabled("cursor.credits"))
        XCTAssertFalse(store.isMetricEnabled("cursor.requests"))
        XCTAssertTrue(store.applyMetricDividerOrder([
            "cursor.usage",
            "cursor.today",
            divider
        ], dragged: "cursor.today", dividerID: divider, in: "cursor"))
        XCTAssertEqual(store.orderedSupportedMetrics(for: "cursor").map(\.id), [
            "cursor.usage", "cursor.credits", "cursor.today", "cursor.requests"
        ])
        XCTAssertFalse(store.expandedMetricIDs.contains("cursor.today"))
        XCTAssertTrue(store.expandedMetricIDs.contains("cursor.requests"))
    }

    func testDisabledMetricKeepsExpandedMembership() {
        let defaults = makeDefaults("DisabledExpanded")
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session"],
            defaultExpandedMetricIDs: []
        )
        XCTAssertFalse(store.isMetricEnabled("claude.extra"))

        XCTAssertTrue(moveMetric("claude.extra", expanded: true, in: store))
        XCTAssertTrue(store.expandedMetricIDs.contains("claude.extra"))
        XCTAssertFalse(store.isMetricEnabled("claude.extra"))

        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session"],
            defaultExpandedMetricIDs: []
        )
        XCTAssertTrue(reloaded.expandedMetricIDs.contains("claude.extra"))
    }

    func testFreshLayoutSeedsDefaultExpanded() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("FreshExpanded"),
            storageKey: "layout",
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        XCTAssertTrue(store.expandedMetricIDs.contains("claude.weekly"))
    }

    func testExistingLayoutDoesNotSeedExpanded() {
        let defaults = makeDefaults("ExistingNoExpand")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.weekly"), "an existing layout keeps every metric always-shown")
    }

    func testResetRestoresDefaultExpanded() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("ResetExpand"),
            storageKey: "layout",
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        XCTAssertTrue(moveMetric("claude.weekly", expanded: false, in: store))
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.weekly"))

        store.resetToDefault()
        XCTAssertTrue(store.expandedMetricIDs.contains("claude.weekly"))
    }

    func testInvalidPersistedExpandedIDsAreDropped() {
        let defaults = makeDefaults("InvalidExpand")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        defaults.set(["claude.session", "missing.metric"], forKey: "layout.expandedMetrics")

        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertTrue(store.expandedMetricIDs.contains("claude.session"))
        XCTAssertFalse(store.expandedMetricIDs.contains("missing.metric"))
    }

    func testDisplayGroupsPartitionEnabledMetrics() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DisplayPartition"),
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly"],
            defaultExpandedMetricIDs: []
        )
        XCTAssertTrue(store.isMetricEnabled("claude.session"))
        XCTAssertTrue(store.isMetricEnabled("claude.weekly"))

        XCTAssertTrue(moveMetric("claude.weekly", expanded: true, in: store))

        let group = store.displayGroups.first { $0.provider.id == "claude" }
        XCTAssertEqual(group?.alwaysShownWidgets.compactMap { store.descriptor(for: $0)?.id }, ["claude.session"])
        XCTAssertEqual(group?.expandedWidgets.compactMap { store.descriptor(for: $0)?.id }, ["claude.weekly"])
        XCTAssertEqual(group?.hasExpandedMetrics, true)
    }

    func testProviderWithOnlyExpandedMetricsStillShowsRows() {
        // A persisted/seeded all-expanded layout must still render on upgrade.
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("AllExpanded"),
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly"],
            defaultExpandedMetricIDs: ["claude.session", "claude.weekly"]
        )

        let group = store.displayGroups.first { $0.provider.id == "claude" }
        XCTAssertNotNil(group)
        XCTAssertFalse(group?.alwaysShownWidgets.isEmpty ?? true, "all-expanded metrics are promoted so the card is never empty")
        XCTAssertTrue(group?.expandedWidgets.isEmpty ?? false)
    }

    func testKeepingLastAlwaysVisibleMetricRejectsEditsUntilAnotherIsMovedUp() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("LastAlwaysVisible"),
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly"],
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        XCTAssertFalse(moveMetric("claude.session", expanded: true, in: store))
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.session"))
        XCTAssertNotNil(store.customizationNotice)

        store.setMetricEnabled("claude.session", false)
        XCTAssertTrue(store.isMetricEnabled("claude.session"))
        XCTAssertNotNil(store.metricHideDenial("claude.session"))

        XCTAssertTrue(moveMetric("claude.weekly", expanded: false, in: store))
        store.setMetricEnabled("claude.session", false)
        XCTAssertFalse(store.isMetricEnabled("claude.session"))
        store.setMetricEnabled("claude.weekly", false)
        XCTAssertFalse(store.isMetricEnabled("claude.weekly"), "Removing the final metric entirely is still allowed")
    }

    func testFirstEnabledOnDemandMetricIsPersistedAsAlwaysVisible() {
        let defaults = makeDefaults("FirstMetricAlwaysVisible")
        func makePersistenceFixture() -> LayoutStore {
            LayoutStore(
                registry: .mock,
                defaults: defaults,
                storageKey: "layout",
                defaultMetricIDs: ["claude.session", "claude.weekly"],
                defaultExpandedMetricIDs: ["claude.weekly"]
            )
        }
        let store = makePersistenceFixture()
        store.setMetricEnabled("claude.weekly", false)
        store.setMetricEnabled("claude.session", false)
        store.setMetricEnabled("claude.weekly", true)

        XCTAssertTrue(store.isMetricEnabled("claude.weekly"))
        XCTAssertFalse(store.expandedMetricIDs.contains("claude.weekly"))
        XCTAssertEqual(store.customizationNotice, "The first enabled metric is Always Visible.")
        XCTAssertEqual(
            store.displayGroups.first(where: { $0.id == "claude" })?.alwaysShownWidgets.map(\.descriptorID),
            ["claude.weekly"]
        )
        XCTAssertFalse(makePersistenceFixture().expandedMetricIDs.contains("claude.weekly"))
    }

    func testPanelRebuildRetainsBackRouteWithoutStartingSlide() {
        let previous = makeStore("ReturnRouteBeforeRebuild")
        previous.screen = .history
        previous.screen = .customize
        previous.openMenuBarMetrics()

        let restored = makeStore("ReturnRouteAfterRebuild")
        restored.presentWithoutSlide(previous.screen)
        restored.settingsPage = previous.settingsPage
        restored.restoreConfigurationReturnRoute(previous.configurationReturnRoute)
        XCTAssertEqual(restored.screenSlideID, 0)
        XCTAssertTrue(restored.navigateBack())
        XCTAssertEqual(restored.screen, .customize)
        XCTAssertTrue(restored.navigateBack())
        XCTAssertEqual(restored.screen, .history)
    }

    func testProviderExpandedAndCollapsedStatesPersistAcrossReload() {
        let defaults = makeDefaults("ProviderExpanded")
        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")

        XCTAssertTrue(store.setProviderExpanded(true, for: "codex"))
        XCTAssertTrue(LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout").isProviderExpanded("codex"))

        XCTAssertTrue(store.setProviderExpanded(false, for: "codex"))
        XCTAssertFalse(LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout").isProviderExpanded("codex"))
    }

    func testInvalidPersistedExpandedProviderIDsAreDropped() {
        let defaults = makeDefaults("InvalidProviderExpanded")
        defaults.set(["codex", "missing"], forKey: "layout.expandedProviders")

        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertTrue(store.isProviderExpanded("codex"))
        XCTAssertFalse(store.isProviderExpanded("missing"))
    }

    func testResetClearsProviderExpandedState() {
        let store = LayoutStore(registry: .mock, defaults: makeDefaults("ResetProviderExpanded"), storageKey: "layout")
        XCTAssertTrue(store.setProviderExpanded(true, for: "codex"))

        store.resetToDefault()

        XCTAssertFalse(store.isProviderExpanded("codex"))
    }

    func testResetProviderRestoresOneProviderAndLeavesOthersAndOrderUntouched() {
        let defaults = makeDefaults("ResetOneProvider")
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "codex.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["claude.session", "codex.session"],
            defaultExpandedMetricIDs: []
        )

        // Reorder providers first, so we can prove a per-provider reset leaves provider order alone.
        store.reorderProvider(dragged: "cursor", target: "claude")
        let orderBefore = store.customizeGroups.map(\.provider.id)

        // Diverge Claude from its defaults in every dimension a reset should restore.
        store.setMetricEnabled("claude.weekly", true)
        store.setPinned(true, for: "claude.weekly")
        store.setProviderExpanded(true, for: "claude")
        store.reorderMetric(dragged: "claude.extra", target: "claude.session", in: "claude")

        // Diverge Codex too — a Claude reset must not touch it.
        store.setMetricEnabled("codex.weekly", true)
        store.setPinned(true, for: "codex.weekly")

        store.resetProvider("claude")

        // Claude restored: enabled set, metric order, pins, and expanded state back to default.
        XCTAssertTrue(store.isMetricEnabled("claude.session"))
        XCTAssertFalse(store.isMetricEnabled("claude.weekly"))
        XCTAssertTrue(store.isPinned("claude.session"))
        XCTAssertFalse(store.isPinned("claude.weekly"))
        XCTAssertFalse(store.isProviderExpanded("claude"))
        XCTAssertEqual(
            store.orderedSupportedMetrics(for: "claude").map(\.id),
            MockData.descriptors(for: "claude").map(\.id)
        )

        // Codex untouched by a Claude-only reset.
        XCTAssertTrue(store.isMetricEnabled("codex.weekly"))
        XCTAssertTrue(store.isPinned("codex.weekly"))

        // Provider order untouched — contents-only reset.
        XCTAssertEqual(store.customizeGroups.map(\.provider.id), orderBefore)
    }

    func testResetProviderIsNoOpForUnknownProvider() {
        let store = makeStore("ResetUnknownProvider")
        let before = store.placed.map(\.descriptorID)
        store.resetProvider("nope")
        XCTAssertEqual(store.placed.map(\.descriptorID), before)
    }

    // MARK: - Customize master/detail (L1 list + L2 detail)

    func testCustomizeProviderRowsIncludesAllProvidersRegardlessOfEnablement() {
        // Disable Codex; L1 must still list it (greyed), in the registry's provider order.
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("RowsIncludeDisabled"),
            storageKey: "layout",
            isProviderEnabled: { id in id != "codex" }
        )
        XCTAssertEqual(store.customizeProviderRows.map(\.id), MockData.providers.map(\.id))
        let codex = store.customizeProviderRows.first { $0.id == "codex" }
        XCTAssertNotNil(codex, "disabled provider stays visible in L1")
        XCTAssertFalse(codex?.isEnabled ?? true, "disabled provider row reports isEnabled false")
        XCTAssertTrue(store.customizeProviderRows.first { $0.id == "claude" }?.isEnabled ?? false)
    }

    func testCustomizeProviderRowsCarriesMetricCounts() {
        let store = makeStore("RowCounts")
        for row in store.customizeProviderRows {
            XCTAssertEqual(row.metricCount, MockData.descriptors(for: row.id).count)
            XCTAssertEqual(store.metricCount(for: row.id), row.metricCount)
        }
        XCTAssertEqual(store.metricCount(for: "missing"), 0)
    }

    func testCustomizeDetailReturnsMetricsEvenWhenDisabled() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DetailWhenDisabled"),
            storageKey: "layout",
            isProviderEnabled: { id in id != "codex" }
        )
        // customizeGroups drops the disabled provider; customizeDetail does not.
        XCTAssertNil(store.customizeGroups.first { $0.provider.id == "codex" })
        let detail = store.customizeDetail(for: "codex")
        XCTAssertNotNil(detail, "disabled provider still has a detail to render dimmed")
        XCTAssertEqual(detail?.metrics.map(\.id), store.orderedSupportedMetrics(for: "codex").map(\.id))
    }

    func testCustomizeDetailSplitsAcrossDivider() {
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DetailSplit"),
            storageKey: "layout",
            defaultMetricIDs: ["claude.session", "claude.weekly"],
            defaultExpandedMetricIDs: ["claude.weekly"]
        )
        let detail = store.customizeDetail(for: "claude")
        XCTAssertEqual(detail?.expandedMetrics.map(\.id), ["claude.weekly"])
        XCTAssertEqual(detail?.alwaysShownMetrics.map(\.id), ["claude.session", "claude.extra", "claude.today"])
    }

    func testCustomizeDetailIsNilForUnknownProvider() {
        let store = makeStore("DetailUnknown")
        XCTAssertNil(store.customizeDetail(for: "nope"))
    }

    func testCustomizeProviderIDClearsWhenLeavingCustomize() {
        let store = makeStore("RouteClears")
        store.screen = .customize
        store.customizeProviderID = "claude"
        XCTAssertEqual(store.customizeProviderID, "claude")

        store.screen = .dashboard
        XCTAssertNil(store.customizeProviderID, "leaving Customize resets the L2 selection back to the list")

        // A direct jump to Settings also clears it — never strand a detail selection on another screen.
        store.screen = .customize
        store.customizeProviderID = "codex"
        store.screen = .settings
        XCTAssertNil(store.customizeProviderID)
    }

    // MARK: - Share confirmation

    /// `clearShareConfirmation` hides the pill immediately and cancels the auto-clear task, so a
    /// confirmation mid-countdown can't reappear stale after the popover closes and reopens.
    func testClearShareConfirmationHidesPillAndCancelsTimer() {
        let store = makeStore("ShareConfirmationClear")
        XCTAssertFalse(store.shareConfirmation)

        store.presentShareConfirmation()
        XCTAssertTrue(store.shareConfirmation, "present sets the confirmation the pill reads")

        store.clearShareConfirmation()
        XCTAssertFalse(store.shareConfirmation, "clear hides the pill immediately")
    }

    /// Move a metric through the same divider-reorder route used by both dashboard and Customize
    /// drags. Tests use this only when they need to perform that real user action as setup.
    private func moveMetric(_ descriptorID: String, expanded: Bool, in store: LayoutStore) -> Bool {
        guard store.expandedMetricIDs.contains(descriptorID) != expanded,
              let providerID = descriptorID.split(separator: ".", maxSplits: 1).first.map(String.init)
        else { return false }
        let dividerID = "\(providerID)::test-expanded-divider"
        let current = store.metricOrderWithDivider(for: providerID, dividerID: dividerID)
        guard let reordered = LayoutStore.reordered(current, dragged: descriptorID, target: dividerID) else {
            return false
        }
        return store.applyMetricDividerOrder(
            reordered,
            dragged: descriptorID,
            dividerID: dividerID,
            in: providerID
        )
    }

    // MARK: - Conditional rows (hidesWhenEmpty)

    /// Builds a descriptor that mirrors the real conditional rows: a `hidesWhenEmpty` metric,
    /// alongside an ordinary one that is never hidden. Borrows a real mock descriptor's sample so the
    /// fixture cannot drift from how the app actually builds a row.
    /// A store whose registry actually contains the conditional descriptor.
    ///
    /// Necessary because `showsRow` reads the descriptor from the store's *registry*, not from a
    /// caller-supplied one: `conditionalDescriptor()` alone leaves the mock registry's `claude.extra`
    /// in place, and that one has `hidesWhenEmpty == false`, so the filter never engages and the test
    /// silently asserts nothing. This is also true of the shipped view — it can only ever filter rows
    /// the registry marks conditional.
    private func makeStoreWithConditionalRow(
        _ name: String,
        _ conditional: WidgetDescriptor
    ) throws -> LayoutStore {
        let provider = try XCTUnwrap(
            MockData.providers.first { $0.id == conditional.providerID },
            "the mock registry must know this provider"
        )
        return LayoutStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [conditional]),
            defaults: makeDefaults(name),
            storageKey: "layout"
        )
    }

    private func conditionalDescriptor(
        id: String = "claude.extra",
        provider: String = "claude",
        hidesWhenEmpty: Bool = true
    ) throws -> WidgetDescriptor {
        let base = try XCTUnwrap(MockData.descriptors.first { $0.id == "claude.extra" })
        return WidgetDescriptor(
            id: id,
            providerID: provider,
            metricLabel: "Extra usage",
            sample: base.sample,
            hidesWhenEmpty: hidesWhenEmpty
        )
    }

    func testConditionalRowHidesItselfWhileItHasNoData() throws {
        let store = makeStore("ConditionalHidesEmpty")
        let descriptor = try conditionalDescriptor()
        XCTAssertTrue(descriptor.hidesWhenEmpty)
        XCTAssertFalse(
            store.showsRow(descriptor, hasData: false),
            "an empty feature/plan-dependent row is noise and should hide"
        )
    }

    func testConditionalRowAppearsAsSoonAsItHasData() throws {
        let store = makeStore("ConditionalShowsWithData")
        XCTAssertTrue(store.showsRow(try conditionalDescriptor(), hasData: true))
    }

    /// The whole point of persisting the opt-in: hiding a row the user deliberately switched on would
    /// silently undo their choice.
    func testExplicitlyEnabledConditionalRowStaysVisibleWithoutData() throws {
        let store = makeStore("ConditionalExplicitOptIn")
        let descriptor = try conditionalDescriptor()
        XCTAssertFalse(store.showsRow(descriptor, hasData: false))

        store.setMetricEnabled(descriptor.id, true)

        XCTAssertTrue(
            store.showsRow(descriptor, hasData: false),
            "turning the row on is a statement of intent that outranks the data"
        )
    }

    func testExplicitOptInSurvivesRelaunchAndClearsOnDisable() throws {
        let descriptor = try conditionalDescriptor()
        // Share one defaults suite across both stores: `makeDefaults` mints a fresh UUID per call, so
        // two `makeStore` calls would not actually model a relaunch.
        let defaults = makeDefaults("ConditionalOptInPersists")
        LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
            .setMetricEnabled(descriptor.id, true)

        let relaunched = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertEqual(relaunched.explicitlyEnabledMetricIDs, [descriptor.id])
        XCTAssertTrue(relaunched.showsRow(descriptor, hasData: false))

        relaunched.setMetricEnabled(descriptor.id, false)
        XCTAssertEqual(relaunched.explicitlyEnabledMetricIDs, [])
        XCTAssertFalse(relaunched.showsRow(descriptor, hasData: false))
    }

    /// Core quota meters must never auto-hide: a session meter reading empty means "we don't know
    /// yet", and hiding it would read as "you're fine" at the moment the user wants to know.
    func testNonConditionalRowIsNeverHidden() throws {
        let store = makeStore("ConditionalNeverHidesCore")
        let core = try conditionalDescriptor(id: "claude.session", hidesWhenEmpty: false)
        XCTAssertTrue(store.showsRow(core, hasData: false))
    }

    /// `placed` is observable and drives the dashboard grouping and the refresh loop's provider
    /// selection, so a layout change that does not alter the order must not republish it.
    func testSyncPlacedOrderDoesNotRepublishAnUnchangedOrder() {
        let store = makeStore("SyncPlacedOrderNoRepublish")
        store.syncPlacedOrder()

        let republished = RepublishFlag()
        withObservationTracking {
            _ = store.placed
        } onChange: {
            republished.set()
        }

        store.syncPlacedOrder()

        XCTAssertFalse(republished.value, "an unchanged order must not be republished")
    }
    /// A metric the user just enabled is appended to `placed`; the sync moves it into place. That
    /// change *is* published, and the enabled metric must still be persisted.
    func testSyncPlacedOrderPublishesAChangedOrderAndPersistsIt() {
        let defaults = makeDefaults("SyncPlacedOrderChanged")
        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        store.setMetricEnabled("claude.weekly", false)
        store.setMetricEnabled("claude.weekly", true)

        XCTAssertTrue(store.placed.contains { $0.descriptorID == "claude.weekly" })
        let persisted = LayoutPersistence(defaults: defaults, storageKey: "layout").loadPlaced()
        XCTAssertTrue(
            persisted?.contains { $0.descriptorID == "claude.weekly" } == true,
            "the enabled metric must reach the persisted layout"
        )
    }

    /// A flag the observation callback can set from any executor.
    private final class RepublishFlag: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)
        var value: Bool { state.withLock { $0 } }
        func set() { state.withLock { $0 = true } }
    }

    private func makeStore(_ name: String) -> LayoutStore {
        LayoutStore(registry: .mock, defaults: makeDefaults(name), storageKey: "layout")
    }

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suiteName = "OpenUsageTests.LayoutStore.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func saveStored<T: Encodable>(_ value: T, forKey key: String, in defaults: UserDefaults) {
        defaults.set(try! JSONEncoder().encode(value), forKey: key)
    }
}

extension LayoutStoreTests {
    /// A conditional row's visibility depends on the opt-in, so undoing the "turn it on" action has to
    /// undo the opt-in too. Otherwise the row returns to `placed` still pinned visible with no data —
    /// and because the Customize switch reads `placed`, not the opt-in, the stale entry becomes
    /// unreachable: the switch shows OFF and toggling it never clears the record.
    func testUndoOfAnEnableAlsoUndoesTheConditionalOptIn() throws {
        let store = makeStore("UndoConditionalOptIn")
        let descriptor = try conditionalDescriptor()

        store.setMetricEnabled(descriptor.id, true)
        XCTAssertTrue(store.explicitlyEnabledMetricIDs.contains(descriptor.id))

        store.undo()
        XCTAssertFalse(
            store.explicitlyEnabledMetricIDs.contains(descriptor.id),
            "undoing the enable must not leave the row pinned visible with no data"
        )
        XCTAssertFalse(store.showsRow(descriptor, hasData: false))
    }

    /// A full reset means "back to defaults", so a hand-enabled opt-in must not outlive it — otherwise a
    /// default-on conditional row renders a permanent "— / No data" row.
    func testResetToDefaultClearsConditionalOptIns() throws {
        let store = makeStore("ResetClearsConditionalOptIn")
        let descriptor = try conditionalDescriptor()
        store.setMetricEnabled(descriptor.id, true)
        XCTAssertTrue(store.explicitlyEnabledMetricIDs.contains(descriptor.id))

        store.resetToDefault()

        XCTAssertEqual(store.explicitlyEnabledMetricIDs, [])
        XCTAssertFalse(store.showsRow(descriptor, hasData: false))
    }

    /// A per-provider reset is scoped, like its sibling sets: another provider's opt-in survives.
    func testResetProviderOnlyClearsThatProvidersOptIns() throws {
        let claudeRow = try conditionalDescriptor(id: "claude.extra", provider: "claude")
        let codexRow = try conditionalDescriptor(id: "codex.rateLimitResets", provider: "codex")
        let store = LayoutStore(
            registry: WidgetRegistry(providers: [MockData.claude, MockData.codex], descriptors: [claudeRow, codexRow]),
            defaults: makeDefaults("ResetProviderScopesOptIns"),
            storageKey: "layout",
            defaultMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        store.setMetricEnabled(claudeRow.id, true)
        store.setMetricEnabled(codexRow.id, true)
        XCTAssertEqual(store.explicitlyEnabledMetricIDs, [claudeRow.id, codexRow.id])

        store.resetProvider("claude")

        XCTAssertFalse(store.explicitlyEnabledMetricIDs.contains(claudeRow.id))
        XCTAssertTrue(
            store.explicitlyEnabledMetricIDs.contains(codexRow.id),
            "resetting one provider must not strip another provider's opt-ins"
        )
    }
}

extension LayoutStoreTests {
    /// A card that has lost every visible row must not linger as a shell.
    ///
    /// `displayGroups` only drops a provider when it has no *placed* widgets, and that check runs
    /// before the `hidesWhenEmpty` filter. So a provider whose last non-conditional row was switched off
    /// in Customize still produced a group, which then rendered as an empty rounded card — or, when the
    /// provider had On Demand content, a lone caret above nothing. The group's own doc comment states the
    /// intent: "providers with no visible metric are dropped so the dashboard only shows groups that have
    /// something to show". This pins the *inputs* to that decision: the filter can empty a group, and the
    /// row model then reports no metric.
    func testAFilteredToEmptyGroupReportsNoMetricRows() throws {
        let conditional = try conditionalDescriptor()
        let store = try makeStoreWithConditionalRow("FilteredToEmptyGroup", conditional)
        // Leave this provider with the conditional row as its only metric, so the filter can empty the
        // group outright. With the provider's other (non-conditional) metrics placed, hiding one row
        // would leave the card with something to show and the bug would not reproduce.
        // Turn off every *other* metric for this provider and leave the conditional row placed, but
        // never opt in: `setMetricEnabled(_, true)` records the opt-in, and an opted-in row stays
        // visible without data by design, so enabling it here would defeat the filter.
        XCTAssertFalse(
            store.showsRow(conditional, hasData: false),
            "precondition: the only row is conditional and has no data, so the filter hides it"
        )

        let group = try XCTUnwrap(
            store.displayGroups.first { $0.provider.id == conditional.providerID },
            "the group is built from placed widgets, before the visibility filter runs"
        )
        XCTAssertEqual(
            group.widgets.map(\.descriptorID), [conditional.id],
            "precondition: the conditional row is the group's only metric"
        )
        let filtered = { (widget: PlacedWidget) in
            guard let descriptor = store.descriptor(for: widget) else { return false }
            return store.showsRow(descriptor, hasData: false)
        }
        XCTAssertFalse(
            group.hasVisibleRow(keeping: filtered),
            "with its only row filtered out the group must report nothing to show, so the card is dropped"
        )
    }

    /// The decision the dashboard now branches on, driven through the same seam it uses.
    /// The filter is the *only* thing that can empty a group: it runs after placement, so the same
    /// provider shows when its row has data and vanishes when it does not. That pair is the bug.
    func testGroupVisibilityFollowsTheDataNotThePlacement() throws {
        let conditional = try conditionalDescriptor()
        let store = try makeStoreWithConditionalRow("HasVisibleRow", conditional)
        // Turn off every *other* metric for this provider and leave the conditional row placed, but
        // never opt in: `setMetricEnabled(_, true)` records the opt-in, and an opted-in row stays
        // visible without data by design, so enabling it here would defeat the filter.
        for id in MockData.descriptors(for: conditional.providerID).map(\.id)
        where id != conditional.id {
            store.setMetricEnabled(id, false)
        }
        let group = try XCTUnwrap(
            store.displayGroups.first { $0.provider.id == conditional.providerID }
        )
        XCTAssertEqual(group.widgets.map(\.descriptorID), [conditional.id])

        let kept = { [store] (widget: PlacedWidget) in
            guard let descriptor = try? XCTUnwrap(store.descriptor(for: widget)) else { return false }
            return store.showsRow(descriptor, hasData: descriptor.id == conditional.id)
        }
        XCTAssertTrue(
            group.hasVisibleRow(keeping: kept),
            "the row has data, so the group has something to render"
        )

        let filtered = { [store] (widget: PlacedWidget) in
            guard let descriptor = try? XCTUnwrap(store.descriptor(for: widget)) else { return false }
            return store.showsRow(descriptor, hasData: false)
        }
        XCTAssertFalse(
            group.hasVisibleRow(keeping: filtered),
            "same placement, no data: the group must report nothing so the card is dropped"
        )
        let keptRows = group.visibleRows(keeping: filtered)
        XCTAssertTrue(keptRows.alwaysShown.isEmpty && keptRows.expanded.isEmpty)
    }
}

extension LayoutStoreTests {
    /// One continuous drag is one user action and must cost one ⌘Z.
    ///
    /// `reorderDragGesture` fires its `reorder` action on every `onChanged` that clears the next row's
    /// threshold, and each of those is a `recordingUndoStep`. Dragging one row past four positions
    /// therefore recorded four entries, and the user had to press ⌘Z four times to get back. Worse, the
    /// 40-deep stack filled after about eight such gestures, silently discarding older history — so the
    /// symptom was "undo stopped working", not "undo needs more presses".
    func testOneCoalescedDragRecordsOneUndoStep() throws {
        let store = makeStore("CoalescedDrag")
        let ids = MockData.descriptors(for: "claude").map(\.id)
        XCTAssertGreaterThanOrEqual(ids.count, 3, "need at least three rows to drag across")
        let dragged = ids[0]

        store.beginCoalescedEdit()
        // Four intermediate positions, as four `onChanged` crossings would produce.
        for target in ids.dropFirst().prefix(4) {
            XCTAssertTrue(
                store.reorderMetric(dragged: dragged, target: target, in: "claude"),
                "precondition: the drag actually moves at \(target)"
            )
        }
        store.endCoalescedEdit()

        // A single undo must return to the pre-drag order.
        XCTAssertTrue(store.undo(), "one drag must leave something to undo")
        XCTAssertEqual(
            store.placed.map(\.descriptorID).prefix(3).map { $0 },
            Array(ids.prefix(3)),
            "one undo must restore the whole pre-drag order"
        )
        XCTAssertFalse(
            store.canUndo || store.undo(),
            "and the drag must not have left extra undo steps behind"
        )
    }

    /// A drag that ends where it started must not consume a stack slot, or a user fiddling with a row
    /// would silently push older history out of the 40-deep stack.
    func testCoalescedDragWithNoNetChangeRecordsNothing() throws {
        let store = makeStore("CoalescedNoop")
        let ids = MockData.descriptors(for: "claude").map(\.id)
        let before = store.undoDepthForTesting

        store.beginCoalescedEdit()
        for target in ids.dropFirst().prefix(2) {
            _ = store.reorderMetric(dragged: ids[0], target: target, in: "claude")
        }
        // Walk it back to where it started.
        for target in ids.dropFirst().prefix(2).reversed() {
            _ = store.reorderMetric(dragged: ids[0], target: target, in: "claude")
        }
        store.endCoalescedEdit()

        XCTAssertEqual(
            store.undoDepthForTesting, before,
            "a drag with no net change must not push an undo entry"
        )
    }

    func testLeavingCustomizeDetailClosesInterruptedDragAndPreservesUndo() {
        let store = makeStore("CoalescedDetailBack")
        store.screen = .customize
        store.customizeProviderID = "claude"
        let original = store.metricOrder(for: "claude")

        store.beginCoalescedEdit()
        XCTAssertTrue(store.reorderMetric(dragged: original[0], target: original[1], in: "claude"))
        XCTAssertTrue(store.navigateBack())

        XCTAssertNil(store.customizeProviderID)
        XCTAssertFalse(store.isCoalescedEditOpen)
        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.metricOrder(for: "claude"), original)
    }

    func testPopoverCloseClosesInterruptedDragAndPreservesUndo() {
        let store = makeStore("CoalescedPopoverClose")
        let original = store.metricOrder(for: "claude")
        store.beginCoalescedEdit()
        XCTAssertTrue(store.reorderMetric(dragged: original[0], target: original[1], in: "claude"))

        store.resetForPopoverClose()

        XCTAssertFalse(store.isCoalescedEditOpen)
        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.metricOrder(for: "claude"), original)
    }

    /// Undo must refuse while a scope is open: the entry for the in-flight drag has not been pushed yet,
    /// so popping would restore a snapshot from before an unrelated earlier step and discard the work
    /// done since.
    func testUndoRefusesWhileACoalescedEditIsOpen() throws {
        let store = makeStore("CoalescedUndoGuard")
        let ids = MockData.descriptors(for: "claude").map(\.id)
        store.reorderMetric(dragged: ids[0], target: ids[1], in: "claude")
        XCTAssertTrue(store.canUndo, "precondition: there is an earlier step to undo")

        store.beginCoalescedEdit()
        _ = store.reorderMetric(dragged: ids[1], target: ids[2], in: "claude")
        XCTAssertTrue(store.isCoalescedEditOpen)
        XCTAssertFalse(
            store.undo(),
            "undo must refuse mid-gesture rather than restore a stale snapshot"
        )
        XCTAssertFalse(
            store.canUndo,
            "and canUndo must agree, or the Undo button would offer a no-op"
        )

        store.endCoalescedEdit()
        XCTAssertTrue(store.canUndo, "undo works again once the gesture closes its scope")
        XCTAssertTrue(store.undo())
    }

    /// An unmatched `end` must be harmless, and a nested `begin` must not close the outer scope early —
    /// otherwise a nested mutation that cancels could strand the store in a scope that swallows undo.
    func testCoalescedScopeIsReentrantAndSafeToOverClose() throws {
        let store = makeStore("CoalescedReentrancy")
        store.endCoalescedEdit() // unmatched close before any open
        XCTAssertFalse(store.isCoalescedEditOpen)

        let ids = MockData.descriptors(for: "claude").map(\.id)
        store.beginCoalescedEdit()
        store.beginCoalescedEdit() // nested: ignored
        _ = store.reorderMetric(dragged: ids[0], target: ids[1], in: "claude")
        store.endCoalescedEdit()
        XCTAssertFalse(
            store.isCoalescedEditOpen,
            "the outer scope closes with the first end, and the inner one was never opened"
        )
        XCTAssertTrue(store.canUndo, "the coalesced drag recorded exactly one entry")
    }
}

extension LayoutStoreTests {
    /// The opt-in set is persisted, so it has to be pruned on load like every other persisted id set.
    ///
    /// Pins, expanded metrics, and expanded providers are all filtered through the registry at load. This
    /// one was not, so a descriptor id that a later version renamed or removed accumulated forever: the
    /// blob grew across upgrades, and an id that ever reappeared would silently re-arm the opt-in for a row
    /// the user had never chosen. It is also unreachable from Customize, because the switch there reads
    /// `placed` rather than the opt-in, so nothing in the UI could clear it.
    func testOptInsForUnknownDescriptorsAreDroppedOnLoad() throws {
        let defaults = makeDefaults("OptInFilteredOnLoad")
        // Seed the same garbage the audit used, alongside a real id, to show only the stale ones go.
        defaults.set(
            ["totally.gone.metric", "claude.extra", "also.removed"],
            forKey: "layout.explicitlyEnabledMetrics"
        )
        // Garbage in the other sets too, so this is demonstrably the one that was unfiltered.
        defaults.set(["nope.pinned"], forKey: "layout.pins")

        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")

        XCTAssertEqual(
            store.explicitlyEnabledMetricIDs, ["claude.extra"],
            "only ids the registry still knows may survive"
        )
        XCTAssertFalse(store.pinnedMetricIDs.contains("nope.pinned"), "sanity: pins are filtered too")
    }

    /// Pruning must be written back, or the blob keeps every dead id it ever accumulated and the
    /// in-memory filter just hides the growth.
    func testPrunedOptInsArePersistedBack() throws {
        let suiteName = "OpenUsageTests.LayoutStore.OptInPrunedPersist.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "layout.explicitlyEnabledMetrics"
        defaults.set(["totally.gone.metric", "claude.extra"], forKey: key)

        _ = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")

        XCTAssertEqual(
            defaults.stringArray(forKey: key), ["claude.extra"],
            "the dead id must be removed from storage, not just from memory"
        )
    }

    /// A registry that legitimately knows the id must keep the opt-in — the filter must not throw away
    /// real opt-ins for accounts whose descriptors only appear once their credentials are read.
    func testOptInForAKnownDescriptorSurvives() throws {
        let defaults = makeDefaults("OptInKnownSurvives")
        defaults.set(["claude.extra"], forKey: "layout.explicitlyEnabledMetrics")

        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")

        XCTAssertEqual(store.explicitlyEnabledMetricIDs, ["claude.extra"])
    }

    func testUpgradeInfersManualConditionalRowsOutsideTheHistoricalDefaultSet() throws {
        let defaults = makeDefaults("InferLegacyConditionalOptIn")
        let conditional = try conditionalDescriptor()
        let descriptors = MockData.descriptors.filter { $0.id != conditional.id } + [conditional]
        let registry = WidgetRegistry(providers: MockData.providers, descriptors: descriptors)
        saveStored([
            PlacedWidget(id: UUID(), descriptorID: "claude.session"),
            PlacedWidget(id: UUID(), descriptorID: "claude.extra")
        ], forKey: "layout", in: defaults)
        saveStored(["claude.session"], forKey: "layout.seededDefaults", in: defaults)

        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.session"],
            migrationBaselineMetricIDs: ["claude.session"]
        )

        XCTAssertTrue(store.explicitlyEnabledMetricIDs.contains("claude.extra"))
        XCTAssertTrue(store.showsRow(conditional, hasData: false))
        XCTAssertEqual(defaults.stringArray(forKey: "layout.explicitlyEnabledMetrics"), ["claude.extra"])
    }

    func testUpgradeDoesNotInferAManualOptInFromAnAmbiguousDefaultRow() throws {
        let defaults = makeDefaults("DoNotInferDefaultOptIn")
        let conditional = try conditionalDescriptor()
        let descriptors = MockData.descriptors.filter { $0.id != conditional.id } + [conditional]
        let registry = WidgetRegistry(providers: MockData.providers, descriptors: descriptors)
        saveStored([PlacedWidget(id: UUID(), descriptorID: "claude.extra")], forKey: "layout", in: defaults)
        saveStored(["claude.extra"], forKey: "layout.seededDefaults", in: defaults)

        let store = LayoutStore(
            registry: registry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["claude.extra"],
            migrationBaselineMetricIDs: ["claude.extra"]
        )

        XCTAssertFalse(store.explicitlyEnabledMetricIDs.contains("claude.extra"))
        XCTAssertFalse(store.showsRow(conditional, hasData: false))
    }
}

// MARK: - Derived-collection caches

extension LayoutStoreTests {
    /// The derived collections are memoized; these pin that every mutation path still refreshes
    /// them — a stale cache would fail exactly one of these.
    func testDisplayGroupsRefreshAfterMetricToggle() {
        let store = makeStore("DerivedCacheToggle")
        XCTAssertTrue(store.displayGroups.contains { $0.provider.id == "claude" })

        store.setMetricEnabled("claude.session", false)
        let claude = store.displayGroups.first { $0.provider.id == "claude" }
        XCTAssertFalse(claude?.widgets.map(\.descriptorID).contains("claude.session") ?? true)

        store.setMetricEnabled("claude.session", true)
        XCTAssertTrue(
            store.displayGroups.first { $0.provider.id == "claude" }?
                .widgets.map(\.descriptorID).contains("claude.session") ?? false
        )
    }

    func testDisplayGroupsRefreshAfterMetricReorder() {
        let store = makeStore("DerivedCacheMetricReorder")
        for id in ["claude.session", "claude.weekly", "claude.extra", "claude.today"] {
            store.setMetricEnabled(id, true)
        }
        _ = store.displayGroups // warm the cache
        XCTAssertTrue(store.reorderMetric(dragged: "claude.today", target: "claude.session", in: "claude"))
        XCTAssertEqual(
            store.displayGroups.first { $0.provider.id == "claude" }?.widgets.map(\.descriptorID),
            store.metricOrder(for: "claude").filter { store.isMetricEnabled($0) }
        )
    }

    func testDisplayGroupsRefreshAfterExpandMove() {
        let store = makeStore("DerivedCacheExpandMove")
        _ = store.displayGroups
        XCTAssertTrue(moveMetric("claude.weekly", expanded: true, in: store))
        let group = store.displayGroups.first { $0.provider.id == "claude" }
        XCTAssertTrue(group?.expandedWidgets.map(\.descriptorID).contains("claude.weekly") ?? false)
        XCTAssertFalse(group?.alwaysShownWidgets.map(\.descriptorID).contains("claude.weekly") ?? true)
    }

    func testDisplayGroupsRefreshAfterProviderReorder() {
        let store = makeStore("DerivedCacheProviderReorder")
        _ = store.displayGroups
        XCTAssertTrue(store.reorderProvider(dragged: "cursor", target: "claude"))
        XCTAssertEqual(
            store.displayGroups.map(\.provider.id),
            store.customizeGroups.map(\.provider.id).filter { id in
                store.displayGroups.contains { $0.provider.id == id }
            }
        )
        XCTAssertEqual(store.displayGroups.first?.provider.id, "cursor")
    }

    func testPinnedGroupsRefreshAfterPinAndEnablement() {
        var enabled: Set<String> = ["claude", "codex", "cursor"]
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DerivedCachePins"),
            storageKey: "layout",
            isProviderEnabled: { enabled.contains($0) }
        )
        _ = store.pinnedGroups
        store.setPinned(false, for: "claude.session")
        XCTAssertFalse(
            store.pinnedGroups.flatMap { $0.metrics.map(\.id) }.contains("claude.session"),
            "unpinning must refresh the pinned groups"
        )

        enabled.remove("claude")
        XCTAssertFalse(
            store.pinnedGroups.contains { $0.provider.id == "claude" },
            "disabling a provider must refresh the pinned groups even though no layout property changed"
        )
        XCTAssertFalse(
            store.customizeGroups.contains { $0.provider.id == "claude" },
            "the enablement signature must refresh customizeGroups too"
        )
        XCTAssertTrue(
            store.customizeProviderRows.first { $0.id == "claude" }?.isEnabled == false,
            "the L1 row must still list the provider, marked disabled"
        )
        XCTAssertFalse(store.visiblePlaced.contains { $0.descriptorID.hasPrefix("claude.") })
    }

    func testDerivedCollectionsTrackProviderEnablementBothWays() {
        var enabled: Set<String> = ["claude", "codex", "cursor"]
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DerivedCacheEnablement"),
            storageKey: "layout",
            isProviderEnabled: { enabled.contains($0) }
        )
        // This pins the enablement-driven cache refresh, which is what the user sees with
        // Show Turned-Off Providers off; the default-on behavior has its own test below.
        store.showsDisabledProviderUsage = false
        XCTAssertTrue(store.displayGroups.contains { $0.provider.id == "codex" })

        enabled.remove("codex")
        XCTAssertFalse(store.displayGroups.contains { $0.provider.id == "codex" })

        enabled.insert("codex")
        XCTAssertTrue(store.displayGroups.contains { $0.provider.id == "codex" })
    }

    func testTurnedOffProviderGroupsStayVisibleByDefaultAndFollowTheSetting() {
        var enabled: Set<String> = ["claude", "codex", "cursor"]
        let defaults = makeDefaults("DisabledProviderUsage")
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            isProviderEnabled: { enabled.contains($0) }
        )
        enabled.remove("codex")

        XCTAssertTrue(store.showsDisabledProviderUsage, "showing turned-off usage is the default")
        XCTAssertTrue(store.displayGroups.contains { $0.provider.id == "codex" })
        XCTAssertFalse(store.visiblePlaced.contains { $0.descriptorID.hasPrefix("codex.") },
                       "showing a turned-off provider's card must not make it refresh-eligible")
        XCTAssertFalse(store.pinnedGroups.contains { $0.provider.id == "codex" },
                       "the menu-bar strip stays enabled-only")

        store.showsDisabledProviderUsage = false
        XCTAssertFalse(store.displayGroups.contains { $0.provider.id == "codex" })

        let reloaded = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            isProviderEnabled: { enabled.contains($0) }
        )
        XCTAssertFalse(reloaded.showsDisabledProviderUsage, "the choice persists across launches")

        reloaded.showsDisabledProviderUsage = true
        XCTAssertTrue(reloaded.displayGroups.contains { $0.provider.id == "codex" })
    }

    func testTurnedOffProviderUsageSettingNotifiesDerivedStoresAndResets() {
        let defaults = makeDefaults("DisabledProviderUsageCallback")
        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        var callbacks = 0
        store.onShowsDisabledProviderUsageChange = { callbacks += 1 }

        store.showsDisabledProviderUsage = false
        XCTAssertEqual(callbacks, 1, "the data store rebuilds its published totals")
        store.showsDisabledProviderUsage = false
        XCTAssertEqual(callbacks, 1, "an unchanged value must not rebuild")

        store.resetToDefault()
        XCTAssertTrue(store.showsDisabledProviderUsage)
        XCTAssertEqual(callbacks, 2)
        let reloaded = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertTrue(reloaded.showsDisabledProviderUsage, "the reset is persisted")
    }

    func testProviderEnablementDidChangeHookRefreshesCaches() {
        var enabled: Set<String> = ["claude", "codex", "cursor"]
        let store = LayoutStore(
            registry: .mock,
            defaults: makeDefaults("DerivedCacheHook"),
            storageKey: "layout",
            isProviderEnabled: { enabled.contains($0) }
        )
        store.showsDisabledProviderUsage = false
        _ = store.displayGroups
        // Flip enablement *inside* the closure without changing the signature shape the per-access
        // check sees — the explicit hook must still force a refresh on the next read.
        enabled.remove("codex")
        store.providerEnablementDidChange()
        XCTAssertFalse(store.displayGroups.contains { $0.provider.id == "codex" })
    }

    func testSpendCapableProvidersRefreshAfterEnablement() throws {
        var spendTile = try XCTUnwrap(MockData.descriptors.first { $0.id == "claude.today" })
        spendTile.isSpendTile = true
        let registry = WidgetRegistry(
            providers: MockData.providers,
            descriptors: MockData.descriptors.filter { $0.id != spendTile.id } + [spendTile]
        )
        var enabled: Set<String> = ["claude", "codex", "cursor"]
        let store = LayoutStore(
            registry: registry,
            defaults: makeDefaults("DerivedCacheSpend"),
            storageKey: "layout",
            isProviderEnabled: { enabled.contains($0) }
        )
        XCTAssertEqual(store.spendCapableProviders.map(\.id), ["claude"])
        XCTAssertTrue(store.hasSpendCapableProvider)
        XCTAssertTrue(store.dormantSpendCapableProviders.isEmpty)

        enabled.remove("claude")
        XCTAssertTrue(store.spendCapableProviders.isEmpty)
        XCTAssertFalse(store.hasSpendCapableProvider)
        XCTAssertEqual(store.dormantSpendCapableProviders.map(\.id), ["claude"])
    }
}

// MARK: - Seeding newly shipped optional metrics

extension LayoutStoreTests {
    /// An existing layout already has a saved expand-on-enable queue from the previous version. When an
    /// update ships a brand-new optional metric whose default placement is On Demand, that metric was
    /// never offered to the saved queue, so the queue-wins rule alone left it out forever: it showed in
    /// Always Visible in Customize and entered above the fold when first enabled, instead of starting
    /// below the caret like every other optional metric. The seeded marker records which
    /// default-expanded ids were already offered, so only genuinely new ids join — a consumed entry
    /// (dragged above the divider while still disabled) must not be resurrected, which the existing
    /// consumed-default test above already pins.
    func testNewOptionalDefaultExpandedMetricIsSeededOnceForExistingLayout() {
        let defaults = makeDefaults("SeedNewOptionalExpandOnEnable")
        saveStored([PlacedWidget(descriptorID: "cursor.usage")], forKey: "layout", in: defaults)

        let previousVersion: () -> LayoutStore = {
            LayoutStore(
                registry: .mock,
                defaults: defaults,
                storageKey: "layout",
                defaultMetricIDs: ["cursor.usage"],
                migrationBaselineMetricIDs: ["cursor.usage"],
                defaultExpandedMetricIDs: ["cursor.requests"]
            )
        }
        // Previous version launches once, saving its queue and offered marker.
        _ = previousVersion()

        // The update ships cursor.credits as a new optional On Demand metric.
        let upgradedVersion: () -> LayoutStore = {
            LayoutStore(
                registry: .mock,
                defaults: defaults,
                storageKey: "layout",
                defaultMetricIDs: ["cursor.usage"],
                migrationBaselineMetricIDs: ["cursor.usage"],
                defaultExpandedMetricIDs: ["cursor.requests", "cursor.credits"]
            )
        }
        let upgraded = upgradedVersion()
        XCTAssertTrue(
            upgraded.defaultExpandedOnEnableIDs.contains("cursor.credits"),
            "a newly shipped optional metric joins the queue once"
        )
        XCTAssertTrue(upgraded.defaultExpandedOnEnableIDs.contains("cursor.requests"))

        upgraded.setMetricEnabled("cursor.credits", true)
        XCTAssertTrue(
            upgraded.expandedMetricIDs.contains("cursor.credits"),
            "the new optional metric enters below the caret when first enabled"
        )

        // Seeding is once-only: after enabling, the queue entry is consumed and stays consumed.
        let reloaded = upgradedVersion()
        XCTAssertFalse(reloaded.defaultExpandedOnEnableIDs.contains("cursor.credits"))
        XCTAssertTrue(reloaded.expandedMetricIDs.contains("cursor.credits"))
    }
}

// MARK: - Pin cap on load

extension LayoutStoreTests {
    /// Every live pin path enforces the per-provider cap (`canPin`, the automatic seeders), but saved
    /// pins loaded straight from defaults bypassed it. A saved set over the cap for one provider —
    /// for example providers merged or a metric reassigned in an update — rendered every excess star
    /// in the menu-bar strip. Loading now keeps the first pins in the order the strip renders
    /// (always-visible pins, then expanded On Demand pins) up to the cap and persists the trim,
    /// leaving other providers untouched.
    func testSavedPinsOverProviderCapAreTrimmedOnLoad() {
        let defaults = makeDefaults("PinCapTrimOnLoad")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        defaults.set(
            ["claude.session", "claude.weekly", "claude.extra", "claude.today", "cursor.usage"],
            forKey: "layout.menuBarPins"
        )

        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertEqual(store.pinnedCount(forProvider: "claude"), LayoutStore.maxPinsPerProvider)
        XCTAssertEqual(
            Set(store.pinnedMetricIDs.filter { store.registry.descriptor(id: $0)?.providerID == "claude" }),
            ["claude.session", "claude.weekly"],
            "the first pins in metric order are kept"
        )
        XCTAssertTrue(store.isPinned("cursor.usage"), "other providers are untouched")

        let reloaded = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertEqual(reloaded.pinnedCount(forProvider: "claude"), LayoutStore.maxPinsPerProvider)
        XCTAssertEqual(Set(defaults.stringArray(forKey: "layout.menuBarPins") ?? []), reloaded.pinnedMetricIDs)
    }

    func testSavedPinCapKeepsAlwaysVisiblePinsBeforeExpandedPins() {
        let defaults = makeDefaults("PinCapTrimExpandedOrder")
        saveStored([PlacedWidget(descriptorID: "claude.session")], forKey: "layout", in: defaults)
        defaults.set(["claude.session", "claude.extra"], forKey: "layout.expandedMetrics")
        defaults.set(
            ["claude.extra", "claude.session", "claude.today"],
            forKey: "layout.menuBarPins"
        )

        let store = LayoutStore(registry: .mock, defaults: defaults, storageKey: "layout")
        XCTAssertEqual(store.pinnedCount(forProvider: "claude"), LayoutStore.maxPinsPerProvider)
        XCTAssertEqual(
            Set(store.pinnedMetricIDs.filter { store.registry.descriptor(id: $0)?.providerID == "claude" }),
            ["claude.session", "claude.today"],
            "expanded pins sit below always-visible pins in the strip, so the cap drops them first"
        )
    }
}

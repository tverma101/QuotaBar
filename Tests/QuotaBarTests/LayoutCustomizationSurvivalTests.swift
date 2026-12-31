import XCTest
@testable import QuotaBar

@MainActor
final class LayoutCustomizationSurvivalTests: XCTestCase {
    func testAbsentProviderCustomizationsSurviveStartupAndUnrelatedEdits() throws {
        let defaults = makeDefaults("AbsentProviderSurvival")
        let fullRegistry = makeRegistry(
            providers: [
                ("claude", ["session", "weekly", "extra"]),
                ("codex@acct1", ["session", "weekly", "extra", "spark"]),
                ("cursor", ["usage", "api"]),
                ("devin", ["daily", "weekly"])
            ]
        )
        let defaultMetrics = [
            "claude.session", "claude.weekly",
            "codex@acct1.session", "codex@acct1.weekly", "codex@acct1.extra",
            "cursor.usage", "cursor.api",
            "devin.daily", "devin.weekly"
        ]
        let defaultPins = ["claude.session", "codex@acct1.session", "cursor.usage"]
        let defaultExpanded = ["codex@acct1.weekly"]

        // 1. User sets up rich customizations across all providers, including an expand-on-enable
        // entry for an optional metric (`codex@acct1.spark`) queued when it ships on an existing layout.
        let initial = LayoutStore(
            registry: fullRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: defaultMetrics,
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: defaultPins,
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: defaultExpanded
        )
        // Reorder providers so codex@acct1 sits between claude and devin.
        initial.applyProviderOrder(["cursor", "claude", "codex@acct1", "devin"])
        XCTAssertEqual(initial.orderedProviderIDs(), ["cursor", "claude", "codex@acct1", "devin"])

        // Customize codex@acct1: disable default `extra`, explicitly enable `session`, reorder
        // `weekly` Always Visible and `session` On Demand, pin `weekly` + `session`, expand card.
        initial.setMetricEnabled("codex@acct1.extra", false)
        initial.setMetricEnabled("codex@acct1.session", false)
        initial.setMetricEnabled("codex@acct1.session", true)
        XCTAssertTrue(initial.explicitlyEnabledMetricIDs.contains("codex@acct1.session"))

        let codexDivider = "codex@acct1::divider"
        XCTAssertTrue(initial.applyMetricDividerOrder(
            ["codex@acct1.weekly", "codex@acct1.spark", codexDivider, "codex@acct1.session", "codex@acct1.extra"],
            dragged: "codex@acct1.weekly",
            dividerID: codexDivider,
            in: "codex@acct1"
        ))
        initial.setPinned(true, for: "codex@acct1.weekly")
        XCTAssertTrue(initial.setProviderExpanded(true, for: "codex@acct1"))

        // Reload once with `codex@acct1.spark` newly added to `defaultExpandedMetricIDs` so it enters
        // the `defaultExpandedOnEnableIDs` queue on this existing layout (it is disabled and not yet expanded).
        let expandedWithSpark = ["codex@acct1.weekly", "codex@acct1.spark"]
        let withQueuedSpark = LayoutStore(
            registry: fullRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: defaultMetrics,
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: defaultPins,
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: expandedWithSpark
        )
        XCTAssertTrue(withQueuedSpark.defaultExpandedOnEnableIDs.contains("codex@acct1.spark"))

        let savedCodexPlaced = withQueuedSpark.placed.filter { $0.descriptorID.hasPrefix("codex@acct1.") }
        XCTAssertEqual(Set(savedCodexPlaced.map(\.descriptorID)), ["codex@acct1.session", "codex@acct1.weekly"])

        // 2. Relaunch without codex@acct1 registered (e.g. deferred account discovery or branch switch).
        let reducedRegistry = makeRegistry(
            providers: [
                ("claude", ["session", "weekly", "extra"]),
                ("cursor", ["usage", "api"]),
                ("devin", ["daily", "weekly"])
            ]
        )
        let absentStore = LayoutStore(
            registry: reducedRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: defaultMetrics,
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: defaultPins,
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: expandedWithSpark
        )

        // Active UI state must stay clean and hide the absent provider.
        XCTAssertEqual(absentStore.orderedProviderIDs(), ["cursor", "claude", "devin"])
        XCTAssertFalse(absentStore.isMetricEnabled("codex@acct1.session"))
        XCTAssertFalse(absentStore.isPinned("codex@acct1.weekly"))
        XCTAssertFalse(absentStore.isProviderExpanded("codex@acct1"))
        XCTAssertFalse(absentStore.expandedMetricIDs.contains("codex@acct1.session"))

        // Perform edits on active providers so EVERY persist* path runs while codex@acct1 is absent.
        absentStore.setMetricEnabled("claude.extra", true)
        absentStore.setPinned(true, for: "claude.weekly")
        XCTAssertTrue(absentStore.reorderMetric(dragged: "claude.weekly", target: "claude.session", in: "claude"))
        XCTAssertTrue(absentStore.setProviderExpanded(true, for: "claude"))
        // Swap cursor & claude above codex@acct1: codex@acct1 must keep its exact slot before devin.
        XCTAssertTrue(absentStore.reorderAnyProvider(dragged: "claude", target: "cursor"))
        XCTAssertTrue(absentStore.reorderProvider(dragged: "cursor", target: "claude"))

        // 3. Relaunch with codex@acct1 back in the registry.
        let restored = LayoutStore(
            registry: fullRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: defaultMetrics,
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: defaultPins,
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: expandedWithSpark
        )

        // Every customization for codex@acct1 must survive intact.
        XCTAssertEqual(restored.orderedProviderIDs(), ["cursor", "claude", "codex@acct1", "devin"])
        XCTAssertTrue(restored.isMetricEnabled("codex@acct1.session"))
        XCTAssertTrue(restored.isMetricEnabled("codex@acct1.weekly"))
        XCTAssertFalse(restored.isMetricEnabled("codex@acct1.extra"), "disabled default must NOT resurrect")
        XCTAssertFalse(restored.isMetricEnabled("codex@acct1.spark"))
        XCTAssertEqual(
            Set(restored.placed.filter { $0.descriptorID.hasPrefix("codex@acct1.") }.map(\.id)),
            Set(savedCodexPlaced.map(\.id)),
            "original PlacedWidget IDs should survive round-trip"
        )
        XCTAssertEqual(
            restored.orderedSupportedMetrics(for: "codex@acct1").map(\.id),
            ["codex@acct1.weekly", "codex@acct1.spark", "codex@acct1.session", "codex@acct1.extra"]
        )
        XCTAssertTrue(restored.isPinned("codex@acct1.session"))
        XCTAssertTrue(restored.isPinned("codex@acct1.weekly"))
        XCTAssertFalse(restored.expandedMetricIDs.contains("codex@acct1.weekly"))
        XCTAssertTrue(restored.expandedMetricIDs.contains("codex@acct1.session"))
        XCTAssertTrue(restored.isProviderExpanded("codex@acct1"))
        XCTAssertTrue(restored.explicitlyEnabledMetricIDs.contains("codex@acct1.session"))
        XCTAssertTrue(restored.defaultExpandedOnEnableIDs.contains("codex@acct1.spark"))
    }

    func testAbsentMetricsInsideRegisteredProviderSurviveBuildSwitchAndReorders() {
        let defaults = makeDefaults("AbsentMetricsInRegisteredProvider")
        let fullFactoryRegistry = makeRegistry(
            providers: [
                ("factory", ["session", "weekly", "today", "last30", "trend"])
            ]
        )
        let fullDefaults = ["factory.session", "factory.weekly", "factory.today", "factory.last30", "factory.trend"]
        let fullExpanded = ["factory.today", "factory.last30"]

        // 1. User customizes Factory on a build that has local spend tiles.
        let store1 = LayoutStore(
            registry: fullFactoryRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: fullDefaults,
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["factory.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: fullExpanded
        )
        // Turn off `trend` (a default), explicitly enable `today` Always Visible, order weekly -> today -> session -> last30 -> trend.
        store1.setMetricEnabled("factory.trend", false)
        store1.setMetricEnabled("factory.today", false)
        store1.setMetricEnabled("factory.today", true)
        let divider = "factory::divider"
        XCTAssertTrue(store1.applyMetricDividerOrder(
            ["factory.weekly", "factory.today", "factory.session", divider, "factory.last30", "factory.trend"],
            dragged: "factory.today",
            dividerID: divider,
            in: "factory"
        ))
        XCTAssertTrue(store1.explicitlyEnabledMetricIDs.contains("factory.today"))

        // 2. Launch a build where Factory only ships `session` and `weekly`, and make edits on Factory.
        let slimFactoryRegistry = makeRegistry(
            providers: [
                ("factory", ["session", "weekly"])
            ]
        )
        let store2 = LayoutStore(
            registry: slimFactoryRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["factory.session", "factory.weekly"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["factory.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        XCTAssertTrue(store2.reorderMetric(dragged: "factory.session", target: "factory.weekly", in: "factory"))
        store2.setPinned(true, for: "factory.weekly")

        // 3. Return to the full build with Factory spend tiles restored.
        let store3 = LayoutStore(
            registry: fullFactoryRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: fullDefaults,
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["factory.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: fullExpanded
        )
        XCTAssertTrue(store3.isMetricEnabled("factory.today"))
        XCTAssertTrue(store3.explicitlyEnabledMetricIDs.contains("factory.today"))
        XCTAssertFalse(store3.expandedMetricIDs.contains("factory.today"))
        XCTAssertTrue(store3.expandedMetricIDs.contains("factory.last30"))
        XCTAssertFalse(store3.isMetricEnabled("factory.trend"), "disabled default must stay off across build switches")
        XCTAssertEqual(
            store3.orderedSupportedMetrics(for: "factory").map(\.id),
            ["factory.session", "factory.weekly", "factory.today", "factory.last30", "factory.trend"],
            "active reorder (`session` moved above `weekly`) is respected while dormant metrics keep their relative order"
        )
    }

    func testRetiredDescriptorsArePurgedFromStorageWhileDormantOnesSurvive() throws {
        let defaults = makeDefaults("RetiredPurgedDormantKept")
        let registry = makeRegistry(providers: [("antigravity", ["geminiPro"])])
        let encodedPlaced = try JSONEncoder().encode([
            PlacedWidget(descriptorID: "antigravity.geminiPro"),
            PlacedWidget(descriptorID: "antigravity.geminiFlash"),
            PlacedWidget(descriptorID: "zai.zcodeTokens"),
            PlacedWidget(descriptorID: "factory.today")
        ])
        defaults.set(encodedPlaced, forKey: "layout")
        defaults.set(
            try JSONEncoder().encode([
                "antigravity": ["antigravity.geminiFlash", "antigravity.geminiPro"],
                "factory": ["factory.today"]
            ]),
            forKey: "layout.metricOrderByProvider"
        )
        defaults.set(["antigravity.geminiPro", "antigravity.geminiFlash", "factory.today"], forKey: "layout.menuBarPins")
        defaults.set(["antigravity.geminiFlash", "zai.zcodeTokens", "factory.today"], forKey: "layout.expandedMetrics")
        defaults.set(
            try JSONEncoder().encode(["antigravity.geminiPro", "antigravity.geminiFlash", "factory.today"]),
            forKey: "layout.seededDefaults"
        )

        let store = LayoutStore(registry: registry, defaults: defaults, storageKey: "layout")
        XCTAssertFalse(store.isMetricEnabled("antigravity.geminiFlash"))
        XCTAssertFalse(store.isMetricEnabled("zai.zcodeTokens"))

        let storedPlaced = try JSONDecoder().decode(
            [PlacedWidget].self,
            from: XCTUnwrap(defaults.data(forKey: "layout"))
        ).map(\.descriptorID)
        XCTAssertEqual(storedPlaced, ["antigravity.geminiPro", "factory.today"])

        let storedPins = Set(defaults.stringArray(forKey: "layout.menuBarPins") ?? [])
        XCTAssertEqual(storedPins, ["antigravity.geminiPro", "factory.today"])

        let storedExpanded = Set(defaults.stringArray(forKey: "layout.expandedMetrics") ?? [])
        XCTAssertEqual(storedExpanded, ["factory.today"])

        let storedOrder = try JSONDecoder().decode(
            [String: [String]].self,
            from: XCTUnwrap(defaults.data(forKey: "layout.metricOrderByProvider"))
        )
        XCTAssertEqual(storedOrder["antigravity"], ["antigravity.geminiPro"])
        XCTAssertEqual(storedOrder["factory"], ["factory.today"])

        let storedSeeded = Set(try JSONDecoder().decode(
            [String].self,
            from: XCTUnwrap(defaults.data(forKey: "layout.seededDefaults"))
        ))
        XCTAssertFalse(storedSeeded.contains("antigravity.geminiFlash"))
        XCTAssertTrue(storedSeeded.contains("factory.today"))
    }

    func testResetProviderClearsOnlyItsDormantEntriesAndResetAllClearsEverything() throws {
        let defaults = makeDefaults("ResetPreservedScope")
        let fullRegistry = makeRegistry(
            providers: [
                ("factory", ["session", "today"]),
                ("codex@acct1", ["session"])
            ]
        )
        let initial = LayoutStore(
            registry: fullRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["factory.session", "factory.today", "codex@acct1.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: ["factory.today", "codex@acct1.session"],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        initial.setMetricEnabled("factory.today", false)
        initial.setMetricEnabled("factory.today", true)
        // Persist user pins explicitly so menuBarPins is stored on disk before reload.
        initial.setPinned(true, for: "factory.session")
        initial.setPinned(false, for: "factory.session")

        let reducedRegistry = makeRegistry(providers: [("factory", ["session"])])
        let reduced = LayoutStore(
            registry: reducedRegistry,
            defaults: defaults,
            storageKey: "layout",
            defaultMetricIDs: ["factory.session"],
            migrationBaselineMetricIDs: [],
            defaultPinnedMetricIDs: [],
            migrationBaselinePinnedMetricIDs: [],
            defaultExpandedMetricIDs: []
        )
        reduced.resetProvider("factory")

        let afterFactoryResetPins = Set(defaults.stringArray(forKey: "layout.menuBarPins") ?? [])
        XCTAssertFalse(afterFactoryResetPins.contains("factory.today"), "resetProvider must clear its own dormant pins")
        XCTAssertTrue(afterFactoryResetPins.contains("codex@acct1.session"), "other absent providers must stay intact")

        reduced.resetToDefault()
        let afterGlobalResetPins = Set(defaults.stringArray(forKey: "layout.menuBarPins") ?? [])
        XCTAssertTrue(afterGlobalResetPins.isEmpty, "resetToDefault must clear all preserved state")
    }

    func testApplyLayoutEditPreservesAbsentProvidersInProviderOrder() {
        let defaults = makeDefaults("ApplyLayoutEditOrder")
        defaults.set(
            try? JSONEncoder().encode(["cursor", "claude", "codex@acct1", "devin"]),
            forKey: "layout.providerOrder"
        )
        let reducedRegistry = makeRegistry(
            providers: [("claude", ["session"]), ("cursor", ["usage"]), ("devin", ["daily"])]
        )
        let store = LayoutStore(registry: reducedRegistry, defaults: defaults, storageKey: "layout")
        store.applyLayoutEdit { next in
            next.providerOrder = ["claude", "cursor", "devin"]
        }
        XCTAssertEqual(store.providerOrder, ["claude", "cursor", "codex@acct1", "devin"])
    }

    // MARK: - Helpers

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suite = "OpenUsageTests.LayoutCustomizationSurvival.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeRegistry(providers: [(String, [String])]) -> WidgetRegistry {
        let models = providers.map { id, _ in
            Provider(id: id, displayName: id, icon: .providerMark("claude"))
        }
        let descriptors = providers.flatMap { id, metrics -> [WidgetDescriptor] in
            let provider = Provider(id: id, displayName: id, icon: .providerMark("claude"))
            return metrics.map { metric in
                WidgetDescriptor(
                    id: "\(id).\(metric)",
                    providerID: id,
                    metricLabel: metric,
                    sample: WidgetData(
                        title: metric,
                        icon: provider.icon,
                        kind: .percent,
                        used: 20,
                        limit: 100
                    )
                )
            }
        }
        return WidgetRegistry(providers: models, descriptors: descriptors)
    }
}

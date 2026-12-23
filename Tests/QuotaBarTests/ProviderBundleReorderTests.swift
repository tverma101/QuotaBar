import XCTest
@testable import QuotaBar

/// Combined Codex accounts render as one dashboard card, so reordering must move them as one unit.
/// Before this, Reorder Providers listed each account as its own row and let other providers land
/// between them, which split the combined card's accounts apart.
@MainActor
final class ProviderBundleReorderTests: XCTestCase {
    private let codexKey: (String) -> String? = { $0.hasPrefix("codex") ? "codex" : nil }

    // MARK: - ProviderBundles

    func testUnitsCollapseScatteredMembersAtTheFirstMember() {
        XCTAssertEqual(
            ProviderBundles.units(["claude", "codex", "cursor", "codex@b"], key: codexKey),
            [["claude"], ["codex", "codex@b"], ["cursor"]]
        )
    }

    func testDraggingAMemberPastAnotherProviderMovesTheWholeBundle() {
        XCTAssertEqual(
            ProviderBundles.reordered(["codex", "codex@b", "cursor", "grok"],
                                      dragged: "codex@b", target: "cursor", key: codexKey),
            ["cursor", "codex", "codex@b", "grok"]
        )
    }

    func testDroppingAProviderOnAMemberLandsOutsideTheBundle() {
        XCTAssertEqual(
            ProviderBundles.reordered(["claude", "codex", "codex@b", "cursor"],
                                      dragged: "cursor", target: "codex@b", key: codexKey),
            ["claude", "cursor", "codex", "codex@b"]
        )
        XCTAssertEqual(
            ProviderBundles.reordered(["claude", "codex", "codex@b", "cursor"],
                                      dragged: "claude", target: "codex", key: codexKey),
            ["codex", "codex@b", "claude", "cursor"]
        )
    }

    func testDraggingOntoAFellowMemberReordersInsideTheBundle() {
        XCTAssertEqual(
            ProviderBundles.reordered(["claude", "codex", "codex@b", "cursor"],
                                      dragged: "codex@b", target: "codex", key: codexKey),
            ["claude", "codex@b", "codex", "cursor"]
        )
    }

    func testNoOpMovesReturnNil() {
        XCTAssertNil(ProviderBundles.reordered(["codex", "codex@b"], dragged: "codex", target: "codex", key: codexKey))
        XCTAssertNil(ProviderBundles.reordered(["claude", "cursor"], dragged: "claude", target: "missing", key: codexKey))
    }

    func testWithoutBundlesItMatchesThePlainReorder() {
        let ids = ["claude", "codex", "codex@b", "cursor"]
        for dragged in ids {
            for target in ids {
                XCTAssertEqual(
                    ProviderBundles.reordered(ids, dragged: dragged, target: target, key: { _ in nil }),
                    LayoutStore.reordered(ids, dragged: dragged, target: target),
                    "\(dragged) onto \(target)"
                )
            }
        }
    }

    // MARK: - LayoutStore

    func testReorderProvidersMovesCombinedAccountsTogether() {
        let store = makeStore(defaults: makeDefaults("Together"))
        XCTAssertTrue(store.reorderAnyProvider(dragged: "cursor", target: "codex@b"))
        XCTAssertEqual(store.orderedProviderIDs(), ["claude", "cursor", "codex", "codex@b"])

        XCTAssertTrue(store.reorderAnyProvider(dragged: "codex", target: "claude"))
        XCTAssertEqual(store.orderedProviderIDs(), ["codex", "codex@b", "claude", "cursor"])
    }

    func testCustomizeListReordersAccountsWithinTheBundle() {
        let store = makeStore(defaults: makeDefaults("Within"))
        XCTAssertTrue(store.reorderProvider(dragged: "codex@b", target: "codex"))
        XCTAssertEqual(store.orderedProviderIDs(), ["claude", "codex@b", "codex", "cursor"])
    }

    func testSeparateCardsMoveIndependently() {
        let defaults = makeDefaults("Separate")
        defaults.set(false, forKey: CodexAccountPoolSetting.key)
        let store = makeStore(defaults: defaults)
        XCTAssertTrue(store.reorderAnyProvider(dragged: "cursor", target: "codex@b"))
        XCTAssertEqual(store.orderedProviderIDs(), ["claude", "codex", "cursor", "codex@b"])
    }

    func testScatteredAccountsRegroupOnTheNextMoveAfterCombiningTurnsOn() {
        let defaults = makeDefaults("Regroup")
        defaults.set(false, forKey: CodexAccountPoolSetting.key)
        let store = makeStore(defaults: defaults)
        XCTAssertTrue(store.reorderAnyProvider(dragged: "cursor", target: "codex@b"))

        defaults.set(true, forKey: CodexAccountPoolSetting.key)
        XCTAssertTrue(store.reorderAnyProvider(dragged: "claude", target: "cursor"))
        XCTAssertEqual(store.orderedProviderIDs(), ["codex", "codex@b", "cursor", "claude"])
    }

    // MARK: - Helpers

    private func makeStore(defaults: UserDefaults) -> LayoutStore {
        let providers = ["claude", "codex", "codex@b", "cursor"].map {
            Provider(id: $0, displayName: $0, icon: .providerMark($0))
        }
        let descriptors = providers.map { provider in
            WidgetDescriptor(
                id: "\(provider.id).session",
                providerID: provider.id,
                metricLabel: "Session",
                sample: WidgetData(title: "Session", icon: provider.icon, kind: .percent, used: 50, limit: 100)
            )
        }
        let registry = WidgetRegistry(providers: providers, descriptors: descriptors)
        let store = LayoutStore(registry: registry, defaults: defaults, storageKey: "layout",
                                defaultMetricIDs: descriptors.map(\.id), migrationBaselineMetricIDs: [])
        XCTAssertEqual(store.orderedProviderIDs(), ["claude", "codex", "codex@b", "cursor"])
        return store
    }

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suiteName = "QuotaBarTests.ProviderBundleReorder.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

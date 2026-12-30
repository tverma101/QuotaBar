import XCTest
@testable import QuotaBar

@MainActor
final class CustomizationCLIStressTests: XCTestCase {
    private typealias CLI = ProviderCustomizationCLI
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "CustomizationCLIStressTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func stores(
        _ registry: WidgetRegistry, initiallyVisible: [String] = [], initiallyOnDemand: [String] = []
    ) -> CustomizationStores {
        let enablement = ProviderEnablementStore(defaults: defaults)
        let layout = LayoutStore(
            registry: registry, defaults: defaults, defaultMetricIDs: initiallyVisible, defaultPinnedMetricIDs: [],
            defaultExpandedMetricIDs: initiallyOnDemand, isProviderEnabled: enablement.isEnabled
        )
        return .testing(registry: registry, layout: layout, enablement: enablement, defaults: defaults)
    }

    private func apply(_ document: CustomizationDocument, to stores: CustomizationStores, check: Bool = false) throws {
        _ = try CLI.apply(.parse([check ? "check-import" : "import"], document: document), to: stores)
    }

    func testLargeProfilesRoundTripAcrossRepeatedImportsAndRestarts() throws {
        let providers = (0..<24).map { i in
            Provider(id: "test\(i)", displayName: "Provider \(i)", icon: .providerMark("codex"))
        }
        let registry = WidgetRegistry(providers: providers, descriptors: providers.flatMap { provider in
            (0..<32).map { i in
                WidgetDescriptor.percent(id: "\(provider.id).m\(i)", provider: provider, title: "Metric \(i)")
                    .hidingWhenEmpty()
            }
        })
        let app = stores(registry)
        let baseline = CustomizationDocument(app)
        let entries = try XCTUnwrap(baseline.providers)
        let encoder = JSONEncoder()
        for round in 1...12 {
            let before = CustomizationDocument(app)
            let undoDepth = app.layout.undoDepthForTesting
            var expected = baseline
            let pivot = round % entries.count
            expected.providers = (Array(entries[pivot...]) + Array(entries[..<pivot])).map { provider in
                let rows = provider.metrics.reversed().enumerated().map { i, row in
                    let tranche = (i + round) % 5
                    return CustomizationDocument.MetricLayout(
                        id: row.id, title: row.title, visible: tranche < 3, onDemand: tranche == 1 || tranche == 3,
                        pinned: i == round || i == round + 1, onDemandOnEnable: tranche == 4,
                        explicitlyEnabled: tranche == 2
                    )
                }
                return .init(id: provider.id, enabled: provider.enabled, menuBarVisible: provider.menuBarVisible,
                             metrics: rows.filter { !$0.onDemand } + rows.filter(\.onDemand))
            }
            let decoded = try CustomizationDocument.read(encoder.encode(expected))
            try apply(decoded, to: app, check: true)
            XCTAssertEqual(CustomizationDocument(app), before)
            XCTAssertEqual(app.layout.undoDepthForTesting, undoDepth)

            try apply(decoded, to: app)
            XCTAssertEqual(CustomizationDocument(app), expected, "round \(round)")
            XCTAssertEqual(CustomizationDocument(stores(registry)), expected, "reopened round \(round)")
            XCTAssertEqual(app.layout.undoDepthForTesting, undoDepth + 1)
            XCTAssertEqual(Set(app.layout.placed.map(\.descriptorID)).count, app.layout.placed.count)

            let placed = app.layout.placed
            let saved = defaults.persistentDomain(forName: suite) ?? [:]
            try apply(decoded, to: app)
            XCTAssertEqual(app.layout.placed, placed)
            XCTAssertEqual(app.layout.undoDepthForTesting, undoDepth + 1)
            XCTAssertEqual(NSDictionary(dictionary: defaults.persistentDomain(forName: suite) ?? [:]),
                           NSDictionary(dictionary: saved))

            if round.isMultiple(of: 3) {
                XCTAssertTrue(app.layout.undo())
                XCTAssertEqual(CustomizationDocument(app), before)
            }
        }
    }

    func testProfileRestoresTheNextEnableAndEmptyRowChoices() throws {
        let provider = Provider(id: "test", displayName: "Test", icon: .providerMark("codex"))
        let rows = ["queued", "always", "empty"].map {
            WidgetDescriptor.percent(id: "test.\($0)", provider: provider, title: $0).hidingWhenEmpty()
        }
        let registry = WidgetRegistry(providers: [provider], descriptors: rows)
        let app = stores(registry, initiallyVisible: ["test.empty"], initiallyOnDemand: ["test.queued", "test.always"])
        _ = try CLI.apply(.parse(["metric", "test.always", "always"]), to: app)
        let saved = CustomizationDocument(app)
        app.layout.setMetricEnabled("test.queued", true)
        app.layout.setMetricEnabled("test.empty", true)
        XCTAssertTrue(app.layout.showsRow(rows[2], hasData: false))
        try apply(saved, to: app)

        let reopened = stores(registry, initiallyVisible: ["test.empty"], initiallyOnDemand: ["test.queued", "test.always"])
        XCTAssertFalse(reopened.layout.showsRow(rows[2], hasData: false))
        reopened.layout.setMetricEnabled("test.queued", true)
        reopened.layout.setMetricEnabled("test.always", true)
        XCTAssertTrue(reopened.layout.expandedMetricIDs.contains("test.queued"))
        XCTAssertFalse(reopened.layout.expandedMetricIDs.contains("test.always"))
    }

    func testAmbiguousMetricBlocksTheWholeFamilyChange() throws {
        let first = Provider(id: "codex@11111111", displayName: "Codex — First", icon: .providerMark("codex"))
        let second = Provider(id: "codex@22222222", displayName: "Codex — Second", icon: .providerMark("codex"))
        let rows: [WidgetDescriptor] = [
            .percent(id: "\(first.id).session", provider: first, title: "Session"),
            .percent(id: "\(second.id).session", provider: second, title: "Session"),
            .percent(id: "\(second.id).alternate", provider: second, title: "Session"),
        ]
        let app = stores(WidgetRegistry(providers: [first, second], descriptors: rows))
        let before = CustomizationDocument(app)
        let ambiguous = try CLI.Request.parse(["metric", "codex-family", "Session", "pin"])
        XCTAssertThrowsError(try CLI.apply(ambiguous, to: app)) {
            XCTAssertTrue($0.localizedDescription.contains("more than once"))
        }
        XCTAssertEqual(CustomizationDocument(app), before)
        let exact = try CLI.Request.parse(["metric", "codex-family", rows[0].id, "pin"])
        _ = try CLI.apply(exact, to: app)
        XCTAssertEqual(app.layout.pinnedMetricIDs, [rows[0].id])
    }

    func testConcurrentCLIRequestsApplyOnceAndKeepIndependentChanges() async throws {
        let provider = Provider(id: "test", displayName: "Test", icon: .providerMark("codex"))
        let rows: [WidgetDescriptor] = (0..<64).map {
            .percent(id: "test.m\($0)", provider: provider, title: "Metric \($0)")
        }
        let app = stores(WidgetRegistry(providers: [provider], descriptors: rows))
        var delivered = 0
        let execute: @MainActor @Sendable (CLI.Request) throws -> CLI.Response = { request in
            delivered += 1
            return try CLI.apply(request, to: app)
        }
        let center = DistributedNotificationCenter.default()
        let first = CLI.observe(bundleIdentifier: suite, apply: execute)
        let second = CLI.observe(bundleIdentifier: suite, apply: execute)
        defer {
            center.removeObserver(first)
            center.removeObserver(second)
        }

        let bundleID = suite
        for start in stride(from: 0, to: rows.count, by: 8) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for row in rows[start..<(start + 8)] {
                    let id = row.id
                    group.addTask {
                        _ = try await CLI.run(["metric", id, "show"], bundleIdentifier: bundleID)
                    }
                }
                try await group.waitForAll()
            }
        }
        XCTAssertEqual(delivered, rows.count)
        XCTAssertEqual(Set(app.layout.placed.map(\.descriptorID)), Set(rows.map(\.id)))
        XCTAssertEqual(app.layout.undoDepthForTesting, LayoutUndoHistory.maxDepth)
        XCTAssertEqual(CustomizationDocument(stores(app.registry)), CustomizationDocument(app))
    }
}

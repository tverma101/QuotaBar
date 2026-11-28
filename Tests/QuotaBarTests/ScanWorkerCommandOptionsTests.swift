import XCTest
@testable import QuotaBar

final class ScanWorkerCommandOptionsTests: XCTestCase {
    func testParsesProvidersScopeAndPacing() throws {
        let options = try ScanWorkerCommand.Options.parse(
            ["--scan-worker", "--providers", "codex,claude", "--scope", "local-accounting", "--paced", "--return-only"]
        )
        XCTAssertEqual(options.providerIDs, ["codex", "claude"])
        XCTAssertEqual(options.scope, .localAccounting)
        XCTAssertTrue(options.paced)
        XCTAssertTrue(options.returnOnly)
    }

    func testDefaultsArePanelAccountingUnpaced() throws {
        let options = try ScanWorkerCommand.Options.parse(
            ["--scan-worker", "--providers", "freebuff"]
        )
        XCTAssertEqual(options.scope, .panelAccounting)
        XCTAssertFalse(options.paced)
        XCTAssertFalse(options.returnOnly)
        XCTAssertEqual(options.providerIDs, ["freebuff"])
    }

    @MainActor
    func testDelegatedFoldLeavesParentAsTheSnapshotWriter() async throws {
        // The delegated worker must not open a second snapshot transaction: the parent reserved
        // the refresh order and is the only writer allowed to publish the fold's result.
        let suiteName = "quotabar-scan-worker-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = ProviderSnapshotCache(userDefaults: defaults)
        let order = try XCTUnwrap(cache.beginRefreshOrder(providerID: "opencode"))

        let options = try ScanWorkerCommand.Options.parse(["--providers", "opencode", "--return-only"])
        let response = await ScanWorkerCommand.collectUnpublishedSnapshots(
            options: options,
            providers: [UnpublishedWorkerTestProvider()],
            defaultIdentityKeys: ["opencode": "fallback"]
        )

        let snapshot = try XCTUnwrap(response.snapshots["opencode"])
        XCTAssertNotNil(snapshot.usageHistory)
        XCTAssertEqual(response.identityKeys["opencode"], "actual")
        XCTAssertTrue(response.errors.isEmpty)
        XCTAssertTrue(cache.loadSnapshots(providerIDs: ["opencode"]).isEmpty)
        XCTAssertTrue(cache.isCurrentRefresh(
            providerID: "opencode",
            order: order,
            scope: .panelAccounting,
            hasHistoryDomain: true
        ))
    }

    @MainActor
    func testBatchDeadlineReturnsCompletedFoldsAndSkipsRemainingWork() async throws {
        let cursor = UnpublishedWorkerTestProvider(id: "cursor")
        let slowProvider = UnpublishedWorkerTestProvider(id: "claude", delay: .seconds(10))
        let deferredProvider = UnpublishedWorkerTestProvider(id: "codex")
        let options = try ScanWorkerCommand.Options.parse(
            ["--providers", "cursor,claude,codex", "--return-only"]
        )
        let response = await ScanWorkerCommand.collectUnpublishedSnapshots(
            options: options,
            providers: [cursor, slowProvider, deferredProvider],
            batchDeadline: .now + .seconds(2),
            defaultIdentityKey: { _ in nil }
        )

        XCTAssertNotNil(response.snapshots["cursor"]?.usageHistory)
        XCTAssertEqual(response.identityKeys["cursor"], "actual")
        XCTAssertEqual(response.errors["claude"], "Accounting refresh timed out")
        XCTAssertEqual(response.errors["codex"], "Accounting refresh timed out")
        XCTAssertEqual(deferredProvider.refreshCount, 0)
    }

    func testRejectsMissingProviders() {
        XCTAssertThrowsError(try ScanWorkerCommand.Options.parse(["--scan-worker"]))
        XCTAssertThrowsError(try ScanWorkerCommand.Options.parse(["--scan-worker", "--providers", ""]))
    }

    func testRejectsUnknownScopeAndFlags() {
        XCTAssertThrowsError(try ScanWorkerCommand.Options.parse(
            ["--scan-worker", "--providers", "codex", "--scope", "full"]
        ))
        XCTAssertThrowsError(try ScanWorkerCommand.Options.parse(
            ["--scan-worker", "--providers", "codex", "--force"]
        ))
    }
}

@MainActor
private final class UnpublishedWorkerTestProvider: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor] = []
    let delay: Duration
    private(set) var refreshCount = 0

    init(id: String = "opencode", delay: Duration = .zero) {
        provider = Provider(id: id, displayName: id, icon: .providerMark(id))
        self.delay = delay
    }

    func hasLocalCredentials() async -> Bool { false }

    func refresh() async -> ProviderSnapshot {
        refreshCount += 1
        if delay > .zero { try? await Task.sleep(for: delay) }
        ProviderRefreshContext.cacheIdentityResult?.set("actual")
        return .make(
            provider: provider,
            plan: nil,
            lines: [],
            refreshedAt: Date(),
            usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: []))
        )
    }
}

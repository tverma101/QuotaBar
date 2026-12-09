import XCTest
@testable import QuotaBar

final class HistoryScanQueueTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testModeAndUnknownProviderSurviveQueueReopen() throws {
        try withQueue { queue, directory in
            XCTAssertEqual(try queue.mode(), .automatic)
            try queue.setMode(.onDemand)
            let future = try queue.enqueue(providerID: "future-provider", now: now)
            let known = try queue.enqueue(providerID: "codex", now: now.addingTimeInterval(1))
            XCTAssertEqual(try queue.enqueue(providerID: "codex", now: now).id, known.id)

            let reopened = HistoryScanQueue(directory: directory)
            XCTAssertEqual(try reopened.mode(), .onDemand)
            let first = try XCTUnwrap(reopened.claim(availableIDs: ["codex"], now: now.addingTimeInterval(1)))
            XCTAssertEqual(first.id, known.id)
            try reopened.finish(first, successfulIDs: ["codex"], now: now)
            XCTAssertEqual(try reopened.status().jobs.map(\.id), [future.id])
            XCTAssertNil(try reopened.claim(availableIDs: ["codex"], now: now))
            XCTAssertEqual(try reopened.claim(availableIDs: ["future-provider"], now: now)?.id, future.id)
        }
    }

    func testInterruptedClaimWaitsAndFencesPreviousAttempt() throws {
        try withQueue { queue, directory in
            let job = try queue.enqueue(providerID: nil, now: now)
            let interrupted = try XCTUnwrap(queue.claim(availableIDs: ["claude"], now: now))
            let reopened = HistoryScanQueue(directory: directory)
            try reopened.recoverInterrupted()
            XCTAssertNil(try reopened.claim(availableIDs: ["claude"], now: now.addingTimeInterval(299)))
            let resumed = try XCTUnwrap(reopened.claim(availableIDs: ["claude"], now: now.addingTimeInterval(300)))
            XCTAssertEqual(resumed.id, job.id)
            XCTAssertNotEqual(resumed.attempt, interrupted.attempt)
            try reopened.finish(interrupted, successfulIDs: ["claude"], now: now)
            XCTAssertEqual(try reopened.status().jobs.first?.attempt, resumed.attempt)
            try reopened.finish(resumed, successfulIDs: ["claude"], now: now)
            XCTAssertTrue(try reopened.status().jobs.isEmpty)
        }
    }

    func testPartialFailureRetriesOnlyRemainingProvidersAndParksAfterThreeFailures() throws {
        try withQueue { queue, _ in
            let job = try queue.enqueue(providerID: nil, now: now)
            let providers: Set<String> = ["codex", "claude"]
            var claim = try XCTUnwrap(queue.claim(availableIDs: providers, now: now))
            try queue.finish(claim, successfulIDs: ["codex"], now: now)
            XCTAssertNil(try queue.claim(availableIDs: providers, now: now.addingTimeInterval(899)))
            for retry in [900.0, 4_500.0] {
                let time = now.addingTimeInterval(retry)
                claim = try XCTUnwrap(queue.claim(availableIDs: providers, now: time))
                XCTAssertEqual(claim.providerIDs, ["claude"])
                try queue.finish(claim, successfulIDs: [], now: time)
            }
            XCTAssertNil(try queue.claim(availableIDs: providers, now: now.addingTimeInterval(100_000)))
            XCTAssertEqual(try queue.status().jobs.first?.failures, 3)
            _ = try queue.retry(id: job.id)
            XCTAssertEqual(try queue.claim(availableIDs: providers, now: now)?.providerIDs, ["claude"])
        }
    }

    func testUnreadableAndFutureVersionFilesStayIntactAndDoNotBlockValidJobs() throws {
        try withQueue { queue, directory in
            let valid = try queue.enqueue(providerID: "codex", now: now)
            var future = HistoryScanQueue.Job(providerID: nil, requestedAt: now)
            future.version = 2
            let futureName = future.id.uuidString + ".json"
            let futureURL = directory.appendingPathComponent(futureName)
            let brokenURL = directory.appendingPathComponent("broken.json")
            let futureData = try JSONEncoder().encode(future)
            let brokenData = Data("{unfinished".utf8)
            try futureData.write(to: futureURL)
            try brokenData.write(to: brokenURL)

            let claim = try XCTUnwrap(queue.claim(availableIDs: ["codex"], now: now))
            XCTAssertEqual(claim.id, valid.id)
            try queue.finish(claim, successfulIDs: ["codex"], now: now)
            XCTAssertEqual(Set(try queue.status().unreadableEntries), [futureName, "broken.json"])
            XCTAssertEqual(try Data(contentsOf: futureURL), futureData)
            XCTAssertEqual(try Data(contentsOf: brokenURL), brokenData)
        }
    }

    @MainActor
    func testQueuedHermesHistoryRunsInAccountingScopeAndCompletesFromItsPublishedOutcome() async throws {
        let name = "QuotaBarTests.QueuedHermes.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let provider = HermesProvider()
        let snapshot = ProviderSnapshot(
            providerID: provider.provider.id, displayName: provider.provider.displayName,
            lines: [.values(label: "Today", values: [.init(number: 42, kind: .count)])],
            usageHistory: ProviderUsageHistory(series: .init(daily: []))
        )
        let runtime = SequenceProviderRuntime(
            provider: provider.provider, descriptors: provider.widgetDescriptors, snapshots: [snapshot],
            panelMetersRefreshIncludesHistory: true
        )
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: runtime.widgetDescriptors),
            providers: [runtime], defaults: defaults
        )
        store.schedulesHistorySeparately = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = HistoryScanQueue(directory: directory)
        try queue.setMode(.onDemand)
        let job = try queue.enqueue(providerID: runtime.provider.id, now: now)

        await ProviderRefreshContext.$scope.withValue(.panelMeters) { await store.refreshAll() }
        XCTAssertEqual(runtime.refreshCount, 0)
        let claim = try XCTUnwrap(queue.claim(availableIDs: store.enabledHistoryScanProviderIDs, now: now))
        XCTAssertEqual(claim.id, job.id)
        let results = await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            await store.refreshAllWithOutcomes(bypassSnapshotCache: true, onlyProviderIDs: claim.providerIDs)
        }
        XCTAssertEqual(runtime.observedScopes, [.panelAccounting])
        XCTAssertEqual(results[runtime.provider.id], .refreshed)
        XCTAssertEqual(store.localSnapshots[runtime.provider.id]?.usageHistory, snapshot.usageHistory)
        let successfulIDs = Set(results.compactMap { $0.value == .refreshed ? $0.key : nil })
        try queue.finish(claim, successfulIDs: successfulIDs, now: now)
        XCTAssertTrue(try queue.status().jobs.isEmpty)
    }

    private func withQueue(_ body: (HistoryScanQueue, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaBarQueueTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(HistoryScanQueue(directory: directory), directory)
    }
}

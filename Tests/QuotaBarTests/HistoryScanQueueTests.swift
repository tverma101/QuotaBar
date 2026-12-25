import XCTest
@testable import QuotaBar

final class HistoryScanQueueTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRetryUnknownIDNamesTheMissingRequest() throws {
        try withQueue { queue, _ in
            XCTAssertThrowsError(try queue.retry(id: UUID())) { error in
                XCTAssertTrue(error.localizedDescription.contains("No scan request with that ID."))
                XCTAssertTrue(error.localizedDescription.contains("quotabar scan status"))
            }
        }
    }

    func testExplicitScansCanDrainBackToBackWithoutBackgroundPacing() throws {
        try withQueue { queue, _ in
            for id in ["devin", "codex"] {
                _ = try queue.enqueue(providerID: id, now: now)
            }
            var seen = Set<String>()
            for _ in 0..<2 {
                let claim = try XCTUnwrap(queue.claim(availableIDs: ["devin", "codex"], now: now))
                XCTAssertFalse(claim.paced)
                seen.formUnion(claim.providerIDs)
                try queue.finish(claim, successfulIDs: claim.providerIDs, now: now)
            }
            XCTAssertEqual(seen, ["codex", "devin"])
        }
    }

    func testRouterArchiveBackfillRunsOnceAndOnlyForEnabledRouterCards() throws {
        try withQueue { queue, directory in
            let enabled: Set<String> = ["codex", "codex@work", "opencode", "claude"]
            try queue.enqueueRouterArchiveBackfill(enabledHistoryIDs: enabled, mode: .onDemand, now: now)
            XCTAssertTrue(try queue.status().jobs.isEmpty)
            try queue.enqueueRouterArchiveBackfill(enabledHistoryIDs: ["claude"], mode: .automatic, now: now)
            XCTAssertTrue(try queue.status().jobs.isEmpty)

            try queue.enqueueRouterArchiveBackfill(enabledHistoryIDs: enabled, mode: .automatic, now: now)
            let reopened = HistoryScanQueue(directory: directory)
            try reopened.enqueueRouterArchiveBackfill(enabledHistoryIDs: enabled, mode: .automatic, now: now)
            XCTAssertEqual(try reopened.status().jobs.count, 1)
            XCTAssertNil(try reopened.claim(availableIDs: enabled, now: now, mode: .onDemand))
            let manual = try reopened.enqueue(providerID: "claude", now: now)
            let manualClaim = try XCTUnwrap(reopened.claim(availableIDs: enabled, now: now, mode: .onDemand))
            XCTAssertEqual(manualClaim.id, manual.id)
            try reopened.finish(manualClaim, successfulIDs: ["claude"], now: now)
            let claim = try XCTUnwrap(reopened.claim(availableIDs: enabled.union(["codex@disabled"]), now: now))
            XCTAssertTrue(claim.paced)
            XCTAssertEqual(claim.providerIDs, ["codex", "codex@work", "opencode"])
            try reopened.finish(claim, successfulIDs: ["codex", "codex@work"], now: now)
            let retry = try XCTUnwrap(reopened.claim(availableIDs: enabled, now: now.addingTimeInterval(900)))
            XCTAssertEqual(retry.providerIDs, ["opencode"])
            try reopened.finish(retry, successfulIDs: ["opencode"], now: now)
            try reopened.enqueueRouterArchiveBackfill(enabledHistoryIDs: enabled, mode: .automatic, now: now)
            XCTAssertTrue(try reopened.status().jobs.isEmpty)
        }
    }

    @MainActor
    func testRouterBackfillPublishesOlderUsageIntoAllTimeReport() async throws {
        let name = "QuotaBarTests.RouterArchiveBackfill.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let day = Calendar.current.date(byAdding: .day, value: -60, to: now)!
        let date = DailyUsageAccumulator.dayKey(from: day)
        let codex = CodexProvider()
        let id = codex.provider.id
        func snapshot(tokens: Int, refreshedAt: Date) -> ProviderSnapshot {
            ProviderSnapshot(
                providerID: id, displayName: "Codex", lines: [], refreshedAt: refreshedAt,
                usageHistory: ProviderUsageHistory(series: .init(daily: [
                    DailyUsageEntry(date: date, totalTokens: tokens, costUSD: 2.50)
                ]))
            )
        }
        let cache = ProviderSnapshotCache(userDefaults: defaults, now: { self.now })
        let old = snapshot(tokens: 100, refreshedAt: now.addingTimeInterval(-10))
        _ = cache.store(old)
        let runtime = SequenceProviderRuntime(
            provider: codex.provider, descriptors: codex.widgetDescriptors,
            snapshots: [snapshot(tokens: 400, refreshedAt: now)]
        )
        let store = WidgetDataStore(
            registry: WidgetRegistry.from([runtime]), providers: [runtime],
            cache: cache, defaults: defaults, now: { self.now }
        )
        func report() -> HistoryReport {
            HistoryDashboardAggregator.report(.init(
                enabledProviderIDs: [id], displayNameByProviderID: [id: "Codex"],
                historyByProviderID: store.snapshots.compactMapValues(\.usageHistory)
            ), now: now, range: .allTime)
        }
        XCTAssertEqual(report().lifetime.tokens, 100)
        let revisionBefore = store.historyPresentationRevision
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = HistoryScanQueue(directory: directory)
        try queue.enqueueRouterArchiveBackfill(enabledHistoryIDs: store.enabledHistoryScanProviderIDs, mode: .automatic, now: now)
        let claim = try XCTUnwrap(queue.claim(availableIDs: store.enabledHistoryScanProviderIDs, now: now))
        let outcomes = await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            await store.refreshAllWithOutcomes(bypassSnapshotCache: true, onlyProviderIDs: claim.providerIDs)
        }
        XCTAssertEqual(outcomes[id], .refreshed)
        XCTAssertGreaterThan(store.historyPresentationRevision, revisionBefore)
        XCTAssertEqual(report().lifetime.tokens, 400)
        XCTAssertEqual(report().lifetime.cost, 2.50)
        XCTAssertEqual(report().last30.tokens, 0)
        XCTAssertEqual(cache.loadSnapshots(providerIDs: [id])[id]?.usageHistory, store.snapshots[id]?.usageHistory)
    }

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

    func testSuccessfulScanDuringBackoffDropsOnlySucceededProvidersFromOlderJob() throws {
        try withQueue { queue, directory in
            let older = try queue.enqueue(providerID: nil, now: now)
            let providers: Set<String> = ["codex", "claude"]
            let first = try XCTUnwrap(queue.claim(availableIDs: providers, now: now))
            try queue.finish(first, successfulIDs: [], now: now)

            // Enqueued during the older job's backoff, this scan runs immediately and succeeds
            // for one of the providers the older job still owes.
            let retryRequest = try queue.enqueue(providerID: "codex", now: now.addingTimeInterval(60))
            XCTAssertNotEqual(retryRequest.id, older.id)
            let retry = try XCTUnwrap(queue.claim(availableIDs: providers, now: now.addingTimeInterval(60)))
            XCTAssertEqual(retry.id, retryRequest.id)
            XCTAssertEqual(retry.providerIDs, ["codex"])
            try queue.finish(retry, successfulIDs: ["codex"], now: now.addingTimeInterval(60))

            // The durable remainder keeps only the uncovered provider, on its original failure
            // count, deadline, and priority.
            let reopened = HistoryScanQueue(directory: directory)
            let remaining = try XCTUnwrap(reopened.status().jobs.first)
            XCTAssertEqual(remaining.id, older.id)
            XCTAssertEqual(try XCTUnwrap(remaining.remainingIDs), ["claude"])
            XCTAssertEqual(remaining.failures, 1)
            XCTAssertEqual(remaining.nextAttemptAt, now.addingTimeInterval(900))
            XCTAssertEqual(remaining.requestedAt, now)
            XCTAssertNil(try reopened.claim(availableIDs: providers, now: now.addingTimeInterval(899)))

            // When the older job becomes due it retries only the uncovered provider, not the
            // provider the backoff-period scan already completed.
            let resumed = try XCTUnwrap(reopened.claim(availableIDs: providers, now: now.addingTimeInterval(900)))
            XCTAssertEqual(resumed.providerIDs, ["claude"])
            try reopened.finish(resumed, successfulIDs: ["claude"], now: now.addingTimeInterval(900))
            XCTAssertTrue(try reopened.status().jobs.isEmpty)

            // A request queued while a scan is in flight is newer work, not a retry remainder,
            // so the in-flight scan's success must not satisfy it.
            let running = try reopened.enqueue(providerID: "devin", now: now.addingTimeInterval(1_000))
            let runningClaim = try XCTUnwrap(reopened.claim(availableIDs: ["devin"], now: now.addingTimeInterval(1_000)))
            XCTAssertEqual(runningClaim.id, running.id)
            let queuedDuringRun = try reopened.enqueue(providerID: "devin", now: now.addingTimeInterval(1_010))
            XCTAssertNotEqual(queuedDuringRun.id, running.id)
            try reopened.finish(runningClaim, successfulIDs: ["devin"], now: now.addingTimeInterval(1_020))
            XCTAssertEqual(try reopened.status().jobs.map(\.id), [queuedDuringRun.id])
            let queuedClaim = try XCTUnwrap(reopened.claim(availableIDs: ["devin"], now: now.addingTimeInterval(1_020)))
            XCTAssertEqual(queuedClaim.id, queuedDuringRun.id)
            try reopened.finish(queuedClaim, successfulIDs: ["devin"], now: now.addingTimeInterval(1_020))
            XCTAssertTrue(try reopened.status().jobs.isEmpty)
        }
    }

    func testRepeatedFinishIsNoOpOnceTheJobIsRemoved() throws {
        try withQueue { queue, _ in
            _ = try queue.enqueue(providerID: nil, now: now)
            let providers: Set<String> = ["codex", "claude"]
            let first = try XCTUnwrap(queue.claim(availableIDs: providers, now: now))
            try queue.finish(first, successfulIDs: ["codex"], now: now)
            // The scheduler retries a failed finish with the same claim. A repeat must
            // neither count the failure twice nor disturb the remaining work.
            try queue.finish(first, successfulIDs: ["codex"], now: now)
            let remaining = try XCTUnwrap(queue.status().jobs.first)
            XCTAssertEqual(remaining.remainingIDs, ["claude"])
            XCTAssertEqual(remaining.failures, 1)

            let resumed = try XCTUnwrap(queue.claim(availableIDs: providers, now: now.addingTimeInterval(900)))
            try queue.finish(resumed, successfulIDs: ["claude"], now: now.addingTimeInterval(900))
            XCTAssertTrue(try queue.status().jobs.isEmpty)
            // The job file is gone now. Repeating the finish — as the scheduler's retry
            // loop does after any failure past the removal — must be a no-op, not a
            // file-not-found throw that retries forever and blocks every later claim.
            XCTAssertNoThrow(try queue.finish(resumed, successfulIDs: ["claude"], now: now.addingTimeInterval(900)))
            XCTAssertTrue(try queue.status().jobs.isEmpty)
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

    func testWorkerActorForwardsQueueOperations() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarQueueWorkerTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = HistoryScanQueueWorker(queue: HistoryScanQueue(directory: directory))

        try await worker.recoverInterrupted()
        let initialMode = try await worker.mode()
        XCTAssertEqual(initialMode, .automatic)
        try await worker.enqueueRouterArchiveBackfill(
            enabledHistoryIDs: ["codex"], mode: .automatic, now: now
        )
        let claimed = try await worker.claim(availableIDs: ["codex"], now: now, mode: .automatic)
        let claim = try XCTUnwrap(claimed)
        XCTAssertEqual(claim.providerIDs, ["codex"])
        try await worker.finish(claim, successfulIDs: ["codex"], now: now)
        XCTAssertTrue(try HistoryScanQueue(directory: directory).status().jobs.isEmpty)
    }

    func testCancelledWorkerRecoveryAfterAcquiringTheLockPreservesLiveAttempt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarQueueCancelledRecoveryTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = HistoryScanQueue(directory: directory)
        _ = try queue.enqueue(providerID: "codex", now: now)
        let claim = try XCTUnwrap(queue.claim(availableIDs: ["codex"], now: now))
        let before = try XCTUnwrap(queue.status().jobs.first)
        let worker = HistoryScanQueueWorker(queue: queue)
        let task = Task {
            try await worker.recoverInterrupted(didAcquireLock: {
                // Simulate cancellation while waiting for the lock, without a timing race.
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        try await task.value
        let preserved = try XCTUnwrap(queue.status().jobs.first)
        XCTAssertEqual(preserved.attempt, claim.attempt)
        XCTAssertEqual(preserved.nextAttemptAt, before.nextAttemptAt)
        XCTAssertEqual(preserved.remainingIDs, before.remainingIDs)
        XCTAssertEqual(preserved.failures, before.failures)

        // A fresh, noncancelled scheduler still recovers an interrupted attempt as before.
        try await worker.recoverInterrupted()
        let recovered = try XCTUnwrap(queue.status().jobs.first)
        XCTAssertNil(recovered.attempt)
        XCTAssertEqual(recovered.nextAttemptAt, before.nextAttemptAt)
    }

    func testWorkerDoesNotPersistAClaimWhenCancelledBeforeItStarts() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarQueueCancelledTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = HistoryScanQueue(directory: directory)
        let now = self.now
        _ = try queue.enqueue(providerID: "codex", now: now)
        let worker = HistoryScanQueueWorker(queue: queue)
        let (gate, continuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
            return try await worker.claim(availableIDs: ["codex"], now: now)
        }
        task.cancel()
        continuation.finish()
        let claimed = try await task.value
        XCTAssertNil(claimed)
        let job = try XCTUnwrap(queue.status().jobs.first)
        XCTAssertNil(job.attempt)
        XCTAssertNil(job.remainingIDs, "a cancelled call must not modify the job")
        XCTAssertNil(job.nextAttemptAt)
    }

    func testWorkerCancellationAfterPersistingClaimReleasesItWithoutFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarQueueCancelledTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = HistoryScanQueue(directory: directory)
        let now = self.now
        let issued = try queue.enqueue(providerID: "codex", now: now)
        let worker = HistoryScanQueueWorker(queue: queue, didClaim: {
            // Deterministically cancel the worker's caller between persisting and returning.
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let task = Task { try await worker.claim(availableIDs: ["codex"], now: now) }
        let cancelledClaim = try await task.value
        XCTAssertNil(cancelledClaim)
        let status = try XCTUnwrap(queue.status().jobs.first)
        XCTAssertEqual(status.id, issued.id)
        XCTAssertNil(status.attempt)
        XCTAssertEqual(status.failures, 0)
        XCTAssertNil(status.nextAttemptAt)
        let replacement = try XCTUnwrap(queue.claim(availableIDs: ["codex"], now: now))
        XCTAssertEqual(replacement.id, issued.id)
    }

    func testReleaseUnstartedClaimDoesNotClearAReplacementOrOtherAttempt() throws {
        try withQueue { queue, _ in
            let firstJob = try queue.enqueue(providerID: "codex", now: now)
            let secondJob = try queue.enqueue(providerID: "devin", now: now)
            let first = try XCTUnwrap(queue.claim(availableIDs: ["codex"], now: now))
            let second = try XCTUnwrap(queue.claim(availableIDs: ["devin"], now: now))
            XCTAssertEqual(first.id, firstJob.id)
            XCTAssertEqual(second.id, secondJob.id)
            try queue.releaseUnstartedClaim(first)
            let jobs = try queue.status().jobs
            XCTAssertNil(try XCTUnwrap(jobs.first { $0.id == first.id }).attempt)
            XCTAssertEqual(jobs.first { $0.id == second.id }?.attempt, second.attempt)

            let replacement = try XCTUnwrap(queue.claim(availableIDs: ["codex"], now: now))
            XCTAssertNotEqual(replacement.attempt, first.attempt)
            // Cancellation from the old scheduler arrives late after the new claim.
            try queue.releaseUnstartedClaim(first)
            let current = try queue.status().jobs
            XCTAssertEqual(current.first { $0.id == first.id }?.attempt, replacement.attempt)
            XCTAssertEqual(current.first { $0.id == second.id }?.attempt, second.attempt)
        }
    }

    private func withQueue(_ body: (HistoryScanQueue, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaBarQueueTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(HistoryScanQueue(directory: directory), directory)
    }
}

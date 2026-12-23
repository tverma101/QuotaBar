import XCTest
@testable import QuotaBar

/// Regression: the batched engine fold used to hold its members in `refreshingProviderIDs` while
/// `runningProviderRefreshScopes` stayed empty for the whole child lifetime, so meter passes
/// deferred for the full fold (105–145s on a deep corpus) and then triggered a redundant fold.
/// The batch now holds a real fold-scope reservation per stale member: meter scopes overlap it
/// (independent quota/history domains), conflicting folds still serialize, and an already-computed
/// worker snapshot may commit while only meter scopes are active. Deferred requests emit only when
/// a provider's last real scope ends — never on the engine returns.
@MainActor
final class DeferredRefreshFoldWindowTests: XCTestCase {
    private final class RecordingRuntime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        private(set) var refreshCount = 0
        /// Identity reported on meter-scope refreshes; nil leaves the request's identity unset.
        var meterIdentityKey: String?
        /// When true, meter-scope refreshes park inside the provider until `releaseMeters()`.
        var holdMeters = false
        private(set) var meterStarted = false
        private var meterWaiters: [CheckedContinuation<Void, Never>] = []

        init(id: String) {
            let provider = Provider(id: id, displayName: id.uppercased(), icon: .providerMark("codex"))
            self.provider = provider
            self.widgetDescriptors = [
                WidgetDescriptor.percent(id: "\(id).session", provider: provider, title: "Session")
                    .exportingHistory(scope: .machineLocal, estimatedCost: true, sourceNote: "test"),
            ]
        }

        func releaseMeters() {
            holdMeters = false
            let waiters = meterWaiters
            meterWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func refresh() async -> ProviderSnapshot {
            refreshCount += 1
            if ProviderRefreshContext.scope.skipsLocalAccounting {
                if let meterIdentityKey {
                    ProviderRefreshContext.cacheIdentityResult?.set(meterIdentityKey)
                }
                if holdMeters {
                    meterStarted = true
                    await withCheckedContinuation { meterWaiters.append($0) }
                }
            }
            return ProviderSnapshot.make(
                provider: provider,
                plan: "in-process-\(provider.id)",
                lines: [.progress(label: "Session", used: 44, limit: 100, format: .percent)],
                refreshedAt: Date()
            )
        }
    }

    @MainActor
    private final class BlockingBatch {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        private let response: RustEngine.BatchResponse

        init(response: RustEngine.BatchResponse) {
            self.response = response
        }

        func execute(
            items: [RustEngine.BatchItem], scope: ProviderRefreshContext.Scope, paced: Bool
        ) async throws -> RustEngine.BatchResponse {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                entered = true
            }
            return response
        }

        func open() {
            continuation?.resume()
            continuation = nil
        }
    }

    private func makeStore(
        runtimes: [RecordingRuntime],
        identityKeys: [String: String] = [:]
    ) -> WidgetDataStore {
        let suiteName = "OpenUsageTests.FoldWindow.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return WidgetDataStore(
            registry: WidgetRegistry(
                providers: runtimes.map(\.provider),
                descriptors: runtimes.flatMap(\.widgetDescriptors)
            ),
            providers: runtimes,
            cache: ProviderSnapshotCache(userDefaults: suite, storageKey: "snapshots", ttl: 600),
            defaults: suite,
            isProviderEnabled: { _ in true },
            providerIdentityKeys: identityKeys
        )
    }

    private func workerResponse(
        runtimes: [RecordingRuntime],
        identityKeys: [String: String] = [:]
    ) -> RustEngine.BatchResponse {
        RustEngine.BatchResponse(
            snapshots: Dictionary(uniqueKeysWithValues: runtimes.map { runtime in
                (runtime.provider.id, ProviderSnapshot.make(
                    provider: runtime.provider,
                    plan: nil,
                    lines: [],
                    refreshedAt: Date(),
                    usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: []))
                ))
            }),
            errors: [:],
            identityKeys: identityKeys
        )
    }

    func testMetersRunWhileBatchedFoldIsInFlight() async throws {
        let runtimes = [RecordingRuntime(id: "a"), RecordingRuntime(id: "b")]
        let runtimesByID = Dictionary(uniqueKeysWithValues: runtimes.map { ($0.provider.id, $0) })
        // b's meter pass resolves a newer account identity while the engine fold is still running;
        // the worker's older "old-b" answer must lose the identity fence when it is consumed.
        runtimesByID["b"]?.meterIdentityKey = "new-b"
        // Seed b's launch identity to the meter's answer: the meter then confirms the same account
        // (no cache tombstone fencing both domains), while still stamping its newer request order —
        // so the worker's older "old-b" loses the in-process identity fence, not the cache fence.
        let store = makeStore(runtimes: runtimes, identityKeys: ["b": "new-b"])
        let runner = BlockingBatch(response: workerResponse(
            runtimes: runtimes,
            identityKeys: ["b": "old-b"]
        ))
        store.foldBatch = EngineFoldBatchClient(batchExecutor: runner.execute)

        var ready: [WidgetDataStore.DeferredRefreshRequest] = []
        store.onDeferredRefreshReady = { ready.append($0) }

        let fold = Task {
            await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
                await store.refreshAll(force: true)
            }
        }
        await waitUntil(
            { runner.entered && store.refreshingProviderIDs.contains("a") && store.refreshingProviderIDs.contains("b") },
            "the fold reservations hold the engine window open"
        )

        // Meter passes overlap the fold reservations: independent quota/history domains, so both
        // publish while the engine is still blocked.
        let outcomeA = await ProviderRefreshContext.$scope.withValue(.panelMeters) {
            await store.refresh(providerID: "a")
        }
        let outcomeB = await ProviderRefreshContext.$scope.withValue(.menuBar) {
            await store.refresh(providerID: "b")
        }
        XCTAssertEqual(outcomeA, .refreshed)
        XCTAssertEqual(outcomeB, .refreshed)
        XCTAssertTrue(store.refreshingProviderIDs.contains("a"), "the reservation outlives the meter pass")
        XCTAssertTrue(store.refreshingProviderIDs.contains("b"), "the reservation outlives the meter pass")
        XCTAssertTrue(ready.isEmpty)

        // A conflicting fold-scope request still defers behind the reservation.
        let conflicting = await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            await store.refresh(providerID: "a", bypassSnapshotCache: true)
        }
        XCTAssertEqual(conflicting, .inFlight)
        XCTAssertTrue(ready.isEmpty, "a request the gate would re-defer must stay queued, not spin the scheduler")

        runner.open()
        await fold.value

        // Exactly one .panelAccounting request resumes per provider: a's queued conflict, and b's
        // stale-identity re-fold (the worker's "old-b" lost to the meter's "new-b").
        XCTAssertEqual(ready.count, 2)
        XCTAssertEqual(Set(ready.map(\.providerID)), ["a", "b"])
        XCTAssertTrue(ready.allSatisfy { $0.scope == .panelAccounting })
        XCTAssertTrue(store.refreshingProviderIDs.isEmpty)

        // a's in-process meters and the worker's history coexist on the final snapshot.
        let snapshotA = try XCTUnwrap(store.localSnapshots["a"])
        XCTAssertEqual(snapshotA.plan, "in-process-a")
        XCTAssertNotNil(snapshotA.usageHistory)
        XCTAssertNotNil(snapshotA.line(label: "Session"))
        // b's newer in-process meters survived; its stale worker fold was discarded wholesale.
        let snapshotB = try XCTUnwrap(store.localSnapshots["b"])
        XCTAssertEqual(snapshotB.plan, "in-process-b")
        XCTAssertNotNil(snapshotB.line(label: "Session"))
        XCTAssertNil(snapshotB.usageHistory)
        // Child-covered members never folded in-process: only the meter calls reached the runtime.
        XCTAssertEqual(runtimesByID["a"]?.refreshCount, 1)
        XCTAssertEqual(runtimesByID["b"]?.refreshCount, 1)
    }

    func testPrefetchedFoldCommitsWhileASingleMeterScopeIsHeld() async throws {
        let runtimes = [RecordingRuntime(id: "a")]
        let store = makeStore(runtimes: runtimes)
        let runner = BlockingBatch(response: workerResponse(runtimes: runtimes))
        store.foldBatch = EngineFoldBatchClient(batchExecutor: runner.execute)

        var ready: [WidgetDataStore.DeferredRefreshRequest] = []
        store.onDeferredRefreshReady = { ready.append($0) }

        runtimes[0].holdMeters = true
        defer { runtimes[0].releaseMeters() }
        let fold = Task {
            await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
                // Non-forced: a regression defers/fails fast instead of force-waiting out the
                // provider deadline while the meter stays parked.
                await store.refreshAll(bypassSnapshotCache: true)
            }
        }
        await waitUntil(
            { runner.entered && store.refreshingProviderIDs.contains("a") },
            "the fold reservation holds the engine window open"
        )

        // A meter pass overlaps the reservation and parks inside the provider, so its scope is
        // still registered when the worker's answer arrives.
        let meter = Task {
            await ProviderRefreshContext.$scope.withValue(.panelMeters) {
                await store.refresh(providerID: "a")
            }
        }
        await waitUntil({ runtimes[0].meterStarted }, "the meter refresh reached the provider")

        // Release the worker while the meter is still held: the member pass must commit its
        // already-computed fold rather than deferring behind the meter-only scope.
        runner.open()
        await fold.value

        let folded = try XCTUnwrap(store.localSnapshots["a"])
        XCTAssertNotNil(folded.usageHistory, "the prefetched fold committed while the meter was still running")
        XCTAssertTrue(store.refreshingProviderIDs.contains("a"), "the held meter keeps the provider marked in flight")

        runtimes[0].releaseMeters()
        let meterOutcome = await meter.value
        XCTAssertEqual(meterOutcome, .refreshed)

        // The meter's quota merge preserved the committed history: both domains survive.
        let final = try XCTUnwrap(store.localSnapshots["a"])
        XCTAssertEqual(final.plan, "in-process-a")
        XCTAssertNotNil(final.usageHistory, "the meter merge preserved the committed fold history")
        XCTAssertNotNil(final.line(label: "Session"))
        XCTAssertTrue(ready.isEmpty, "no deferred or duplicate fold was emitted")
        XCTAssertEqual(runtimes[0].refreshCount, 1, "the fold consumed the worker snapshot; only the meter ran in-process")
        XCTAssertTrue(store.refreshingProviderIDs.isEmpty)
    }
}

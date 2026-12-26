import Foundation
import XCTest
@testable import QuotaBar

/// The snapshot blob is shared by two processes (the app and `quotabar-cli`), so every write path
/// has to re-read it — but re-*decoding* it on every provider store made each refresh pass pay a
/// full JSON parse of every provider's snapshot, several times, on the MainActor.
///
/// The mirror exists for exactly that. These tests count the whole-blob reads, decodes and writes a
/// cache performs so a regression (a write path that bypasses the mirror) fails loudly.
final class ProviderSnapshotCachePersistenceTests: XCTestCase {
    /// A blob written before the native-source switch (or by a build without the marker) still
    /// holds foreign-source Antigravity rows; decoding drops only that provider's data.
    func testPreNativeSourcePayloadDropsAntigravityRows() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        cache.store(snapshot("antigravity", used: 10, now: now))
        cache.store(snapshot("codex", used: 20, now: now))

        let data = try XCTUnwrap(defaults.data(forKey: "k"))
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "antigravityUsesNativeSources")
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "k")

        let reloaded = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let survivors = reloaded.loadSnapshots(providerIDs: ["antigravity", "codex"])
        XCTAssertNil(survivors["antigravity"], "foreign-source antigravity rows must not load")
        XCTAssertNotNil(survivors["codex"], "other providers are untouched")

        // A native store writes the marker back and does not resurrect the dropped row.
        reloaded.store(snapshot("antigravity", used: 30, now: now))
        let again = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        XCTAssertEqual(again.loadSnapshots(providerIDs: ["antigravity"]).count, 1)
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "providerSnapshotCache.persistence.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func snapshot(_ id: String, used: Double, now: Date) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id,
            displayName: id.capitalized,
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            refreshedAt: now
        )
    }

    /// Every provider store used to re-decode the whole all-providers blob. With the mirror the
    /// blob is parsed once — and only again when another process changed it.
    func testStoringSeveralProvidersDoesNotReparseTheBlob() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let metrics = ProviderSnapshotCacheMetrics()
        let cache = ProviderSnapshotCache(
            userDefaults: defaults,
            storageKey: "k",
            ttl: 9_999,
            now: { now },
            metrics: metrics
        )

        cache.store(snapshot("alpha", used: 10, now: now))
        cache.store(snapshot("beta", used: 20, now: now))
        cache.store(snapshot("gamma", used: 30, now: now))

        XCTAssertEqual(
            metrics.decodes, 0,
            "the blob must be parsed once, not once per provider store"
        )
        XCTAssertEqual(metrics.writes, 3, "one blob write per provider store")
        XCTAssertEqual(cache.loadSnapshots(providerIDs: ["alpha", "beta", "gamma"]).count, 3)
    }

    func testMeterWritesOnlyEncodeChangedProviderEntriesAndKeepTheLegacyObjectFormat() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let metrics = ProviderSnapshotCacheMetrics()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", metrics: metrics)
        let providers = ["codex", "claude", "a\"b", "opencode"]
        for provider in providers { cache.store(snapshot(provider, used: 10, now: now)) }
        XCTAssertEqual(metrics.snapshotEncodes, 4)

        let updated = snapshot("codex", used: 45, now: now.addingTimeInterval(60))
        cache.store(updated, producedByIdentityKey: "known-account", refreshOrder: 7)
        XCTAssertEqual(metrics.snapshotEncodes, 5)
        cache.store(updated, producedByIdentityKey: "known-account", refreshOrder: 8)
        XCTAssertEqual(metrics.snapshotEncodes, 5, "an order-only commit reuses snapshot bytes")

        let bytes = try XCTUnwrap(defaults.data(forKey: "k"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let entries = try XCTUnwrap(object["snapshots"] as? [String: Any])
        XCTAssertEqual(Set(entries.keys), Set(providers))
        XCTAssertEqual((object["storedQuotaOrders"] as? [String: Int])?["codex"], 8)
        let reopened = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k")
        let loaded = reopened.loadSnapshots(providerIDs: providers)
        XCTAssertEqual(loaded["codex"], updated)
        XCTAssertEqual(loaded["a\"b"], snapshot("a\"b", used: 10, now: now))
        XCTAssertFalse(reopened.hasStaleAccountStamp(providerID: "codex", currentIdentityKey: "known-account"))
    }

    /// The mirror is only trusted while the blob's bytes are unchanged: the other process writes the
    /// same key, so the next read has to decode the new blob instead of trusting the stale mirror.
    func testExternalWriteInvalidatesTheMirrorExactlyOnce() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let metrics = ProviderSnapshotCacheMetrics()
        let cache = ProviderSnapshotCache(
            userDefaults: defaults,
            storageKey: "k",
            ttl: 9_999,
            now: { now },
            metrics: metrics
        )
        cache.store(snapshot("alpha", used: 10, now: now))

        // Another process (the CLI) writes the same blob.
        let other = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        other.store(snapshot("beta", used: 20, now: now))

        cache.store(snapshot("gamma", used: 30, now: now))

        XCTAssertEqual(
            metrics.decodes, 1,
            "the changed blob must be decoded once — and only once"
        )
        XCTAssertEqual(
            cache.loadSnapshots(providerIDs: ["alpha", "beta", "gamma"]).count, 3,
            "the other process's entry must survive our write"
        )
    }

    /// Allocating a refresh order must not rewrite the snapshot blob: it only bumps a counter, and
    /// the blob is the largest thing this cache writes.
    func testAllocatingARefreshOrderDoesNotRewriteTheBlob() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let metrics = ProviderSnapshotCacheMetrics()
        let cache = ProviderSnapshotCache(
            userDefaults: defaults,
            storageKey: "k",
            ttl: 9_999,
            now: { now },
            metrics: metrics
        )
        cache.store(snapshot("alpha", used: 10, now: now))

        let writesBefore = metrics.writes
        let order = cache.beginRefreshOrder(providerID: "alpha")
        XCTAssertNotNil(order)
        XCTAssertEqual(
            metrics.writes, writesBefore,
            "allocating an order must not rewrite the snapshot blob"
        )
    }

    /// The cross-process lock file was re-created (mkdir + chmod + open) on every cache operation.
    /// It is opened once per process and reused, so the number of opens must not grow with the
    /// number of operations.
    func testTheLockFileIsOpenedOnceAndReused() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })

        let opensBefore = PersistentStoreLock.openCount.withLock { $0 }
        for index in 0..<5 {
            cache.store(snapshot("alpha", used: Double(index), now: now))
            cache.beginRefreshOrder(providerID: "alpha")
            cache.isCurrentRefresh(
                providerID: "alpha",
                order: 1,
                scope: .full,
                hasHistoryDomain: false
            )
        }
        let opensAfter = PersistentStoreLock.openCount.withLock { $0 }
        XCTAssertLessThanOrEqual(
            opensAfter - opensBefore, 1,
            "the lock file must be opened once and reused"
        )
    }

    /// A write whose refresh order could not be allocated used to be dropped: the provider's fresh
    /// meters, plan and history never reached the cache while the store kept showing them. The write
    /// must be persisted instead.
    func testASnapshotIsPersistedEvenWithoutARefreshOrder() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })

        let result = cache.store(
            snapshot("alpha", used: 42, now: now),
            refreshOrder: nil,
            scope: .full,
            now: now
        )
        guard case .stored(let stored) = result, let stored else {
            return XCTFail("the snapshot must be persisted even without a refresh order")
        }
        XCTAssertEqual(
            stored.lines.first,
            .progress(label: "Session", used: 42, limit: 100, format: .percent)
        )

        // A later reader — another process, or the next launch — must see it.
        let reader = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        XCTAssertNotNil(reader.loadSnapshots(providerIDs: ["alpha"])["alpha"])
    }

    /// An Antigravity fold is history-only and machine-local: it can never prove which Google
    /// account owns the cached quota. A fold committed by a process whose launch identity differs
    /// from the stamped account must still merge its history under the ORIGINAL stamp — while its
    /// own returned view shows no quota at all, so the other account's meters never paint.
    func testAntigravityFoldPreservesStampedQuotaFromMismatchedCaller() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let quotaStamp = Date(timeIntervalSince1970: 1_800_000_000)
        let foldStamp = Date(timeIntervalSince1970: 1_900_000_000)
        let now = Date(timeIntervalSince1970: 1_950_000_000)
        let writer = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        // A second cache instance stands in for the other process sharing the blob.
        let reader = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })

        var quotaSnapshot = snapshot("antigravity", used: 30, now: quotaStamp)
        quotaSnapshot.plan = "Pro"
        quotaSnapshot.quotaRefreshedAt = quotaStamp
        writer.store(quotaSnapshot, producedByIdentityKey: "google-acct-A")

        let historyDescriptor = UsageHistoryDescriptor(
            scope: .machineLocal, estimatedCost: true, sourceNote: "test"
        )
        let fold = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            lines: [],
            refreshedAt: foldStamp,
            usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-10-14", totalTokens: 500, costUSD: 5)
            ]))
        )
        let order = try XCTUnwrap(reader.beginRefreshOrder(providerID: "antigravity"))
        let result = reader.store(
            fold,
            producedByIdentityKey: "google-acct-B",
            refreshOrder: order,
            scope: .localAccounting,
            historyDescriptor: historyDescriptor,
            now: foldStamp
        )

        guard case .stored(let stored) = result, let stored else {
            return XCTFail("the history fold must still commit its history")
        }
        // The mismatched caller is handed local history only — never the other account's meters.
        XCTAssertNil(stored.plan)
        XCTAssertNil(stored.line(label: "Session"))
        XCTAssertEqual(stored.quotaRefreshedAt, .distantPast)
        XCTAssertEqual(stored.usageHistory?.series.daily.first?.totalTokens, 500)

        // The persisted blob keeps the original account's quota, stamp and freshness.
        let persisted = reader.loadSnapshots(providerIDs: ["antigravity"])["antigravity"]
        XCTAssertEqual(persisted?.plan, "Pro")
        XCTAssertEqual(
            persisted?.line(label: "Session"),
            .progress(label: "Session", used: 30, limit: 100, format: .percent)
        )
        XCTAssertEqual(persisted?.quotaRefreshedAt, quotaStamp)
        XCTAssertEqual(reader.producedByIdentityKey(providerID: "antigravity"), "google-acct-A")
        XCTAssertEqual(persisted?.usageHistory?.series.daily.first?.totalTokens, 500)

        // A fold that produced no history is `.unchanged`; the mismatched caller still sees no quota.
        let emptyOrder = try XCTUnwrap(reader.beginRefreshOrder(providerID: "antigravity"))
        let noHistory = reader.store(
            ProviderSnapshot(
                providerID: "antigravity",
                displayName: "Antigravity",
                lines: [],
                refreshedAt: foldStamp
            ),
            producedByIdentityKey: "google-acct-B",
            refreshOrder: emptyOrder,
            scope: .localAccounting,
            historyDescriptor: historyDescriptor,
            now: foldStamp
        )
        guard case .unchanged(let unchanged) = noHistory, let unchanged else {
            return XCTFail("a fold without history must leave the persisted entry unchanged")
        }
        XCTAssertNil(unchanged.plan)
        XCTAssertNil(unchanged.line(label: "Session"))
        XCTAssertEqual(reader.producedByIdentityKey(providerID: "antigravity"), "google-acct-A")
    }

    /// The refresh order fences a late result against a newer one, so it has to keep growing across
    /// the processes that share the blob — even though the counter no longer lives in the blob.
    func testRefreshOrdersStayMonotonicAcrossCaches() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let app = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let cli = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })

        let appOrder = try XCTUnwrap(app.beginRefreshOrder(providerID: "alpha"))
        let cliOrder = try XCTUnwrap(cli.beginRefreshOrder(providerID: "alpha"))
        XCTAssertGreaterThan(cliOrder, appOrder, "the second process must not reuse the first's order")

        let nextOrder = try XCTUnwrap(app.beginRefreshOrder(providerID: "alpha"))
        XCTAssertGreaterThan(nextOrder, cliOrder)
    }

    /// Background preparation cannot write anything; two prepared snapshots are still merged
    /// under the ordinary process fence and use the prepared bytes only on an exact match.
    @MainActor
    func testPreparedSnapshotsHaveNoSideEffectsAndReuseMatchingFragments() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let metrics = ProviderSnapshotCacheMetrics()
        let cache = ProviderSnapshotCache(
            userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now }, metrics: metrics
        )
        let alphaOrder = try XCTUnwrap(cache.beginRefreshOrder(providerID: "alpha"))
        let betaOrder = try XCTUnwrap(cache.beginRefreshOrder(providerID: "beta"))
        let alphaSnapshot = snapshot("alpha", used: 10, now: now)
        let betaSnapshot = snapshot("beta", used: 20, now: now)
        async let alphaPrepared = cache.prepareSnapshotOffMain(alphaSnapshot)
        async let betaPrepared = cache.prepareSnapshotOffMain(betaSnapshot)
        let (alpha, beta) = await (alphaPrepared, betaPrepared)
        XCTAssertNotNil(alpha)
        XCTAssertNotNil(beta)
        XCTAssertNil(defaults.data(forKey: "k"))
        XCTAssertEqual(metrics.writes, 0)
        XCTAssertNil(cache.snapshot(providerID: "alpha"))
        cache.store(alphaSnapshot, refreshOrder: alphaOrder, scope: .full, now: now, prepared: alpha)
        cache.store(betaSnapshot, refreshOrder: betaOrder, scope: .full, now: now, prepared: beta)
        let fresh = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now })
        let reloaded = fresh.loadSnapshots(providerIDs: ["alpha", "beta"])
        XCTAssertEqual(progressUsed(reloaded["alpha"]), 10)
        XCTAssertEqual(progressUsed(reloaded["beta"]), 20)
        XCTAssertEqual(metrics.decodes, 0)
        XCTAssertEqual(metrics.preparedSnapshotReuses, 2)
        XCTAssertEqual(metrics.snapshotEncodes, 0, "the final store must not encode matching fragments again")
    }

    /// A prepared fragment neither supersedes a newer fence nor bypasses the final value check.
    /// The foreign writer and the prepared snapshot can race without resurrecting an older quota.
    @MainActor
    func testPreparedSnapshotRespectsNewerFenceAndMergedContent() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let metrics = ProviderSnapshotCacheMetrics()
        let cache = ProviderSnapshotCache(
            userDefaults: defaults, storageKey: "k", ttl: 9_999, now: { now }, metrics: metrics
        )
        let old = snapshot("alpha", used: 10, now: now)
        let new = snapshot("alpha", used: 90, now: now)
        let oldOrder = try XCTUnwrap(cache.beginRefreshOrder(providerID: "alpha"))
        let prepared = await cache.prepareSnapshotOffMain(old)
        XCTAssertNotNil(prepared)
        let foreign = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", now: { now })
        let newOrder = try XCTUnwrap(foreign.beginRefreshOrder(providerID: "alpha"))
        foreign.store(new, refreshOrder: newOrder, scope: .full, now: now)
        let rejected = cache.store(old, refreshOrder: oldOrder, scope: .full, now: now, prepared: prepared)
        guard case .superseded(let newer) = rejected else { return XCTFail("old commit must be fenced") }
        XCTAssertEqual(newer, new)
        XCTAssertEqual(metrics.writes, 0)
        XCTAssertEqual(metrics.preparedSnapshotReuses, 0)

        // Even an accepted transaction must encode its true final content, not stale prepared bytes.
        let next = try XCTUnwrap(cache.beginRefreshOrder(providerID: "alpha"))
        cache.store(new, refreshOrder: next, now: now, prepared: prepared)
        let fresh = ProviderSnapshotCache(userDefaults: defaults, storageKey: "k", now: { now })
        XCTAssertEqual(fresh.loadSnapshots(providerIDs: ["alpha"])["alpha"], new)
        XCTAssertEqual(metrics.preparedSnapshotReuses, 0)
        XCTAssertEqual(metrics.snapshotEncodes, 1)
    }

    private func progressUsed(_ snapshot: ProviderSnapshot?) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _, _)? = snapshot?.line(label: "Session") else {
            return nil
        }
        return used
    }
}

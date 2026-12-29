import XCTest
@testable import QuotaBar

@MainActor
final class CodexAccountLinkPolicyTests: XCTestCase {
    private let firstCheck = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    func testFreeLinkExpiresOnceAcrossRelaunchAndCanBeRestored() throws {
        let defaults = try scratchDefaults()
        let policy = CodexAccountLinkPolicy(defaults: defaults)
        XCTAssertTrue(policy.observe(snapshot(plan: "Free", at: firstCheck), identity: "first", now: firstCheck))
        XCTAssertEqual(policy.status(identity: "first", now: firstCheck).state, .linkOnly)
        let later = firstCheck.addingTimeInterval(15 * day)
        XCTAssertFalse(policy.observe(snapshot(plan: "Free", at: later), identity: "first", now: later))

        let relaunched = CodexAccountLinkPolicy(defaults: defaults)
        let expiry = firstCheck.addingTimeInterval(30 * day)
        XCTAssertEqual(relaunched.status(identity: "first", now: expiry.addingTimeInterval(-1)).state, .linkOnly)
        XCTAssertEqual(relaunched.status(identity: "first", now: expiry).state, .removed)
        XCTAssertFalse(relaunched.shouldProbe(identity: "first", now: expiry))
        XCTAssertEqual(relaunched.status(identity: "replacement", now: expiry).state, .dashboard)

        relaunched.restore(identity: "first", now: expiry)
        let restored = relaunched.status(identity: "first", now: expiry)
        XCTAssertEqual(restored.state, .linkOnly)
        XCTAssertEqual(restored.expiresAt, expiry.addingTimeInterval(30 * day))
        XCTAssertTrue(relaunched.shouldProbe(identity: "first", now: expiry))
    }

    func testOnlyNewVerifiedPlanChangesReleaseFreeClassification() throws {
        let policy = CodexAccountLinkPolicy(defaults: try scratchDefaults())
        policy.observe(snapshot(plan: "Free", at: firstCheck), identity: "account", now: firstCheck)
        let next = firstCheck.addingTimeInterval(day)
        let oldPaid = snapshot(plan: "Plus", at: firstCheck.addingTimeInterval(-1))
        XCTAssertFalse(policy.observe(oldPaid, identity: "account", now: next))
        XCTAssertFalse(policy.observe(snapshot(plan: nil, at: next), identity: "account", now: next))
        var failed = snapshot(plan: "Plus", at: next)
        failed.errorCategory = .network
        XCTAssertFalse(policy.observe(failed, identity: "account", now: next))
        XCTAssertEqual(policy.status(identity: "account", now: next).state, .linkOnly)

        XCTAssertTrue(policy.observe(snapshot(plan: "Plus", at: next), identity: "account", now: next))
        XCTAssertNil(policy.status(identity: "account", now: next).expiresAt)
        XCTAssertEqual(policy.status(identity: "account", now: next).state, .dashboard)
        policy.setMode(.linkOnly, identity: "account")
        XCTAssertEqual(policy.status(identity: "account", now: next).state, .linkOnly)
        policy.setMode(.automatic, identity: "account")
        XCTAssertEqual(policy.status(identity: "account", now: next).state, .dashboard)
    }

    func testReadOnlyCacheHidesOnlyTheVerifiedOwnerAndKeepsTheTimerUnstarted() throws {
        let defaults = try scratchDefaults()
        let policy = CodexAccountLinkPolicy(defaults: defaults)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "codex-links-test-cache")
        cache.store(snapshot(plan: "Free", at: firstCheck), producedByIdentityKey: "original")
        XCTAssertEqual(policy.backendOnlyIDs(for: ["codex": "original"], readingCache: cache, now: firstCheck), ["codex"])
        XCTAssertTrue(policy.backendOnlyIDs(for: ["codex": "replacement"], readingCache: cache, now: firstCheck).isEmpty)
        XCTAssertEqual(policy.status(identity: "original", now: firstCheck).state, .dashboard)

        policy.seedFromCache(identities: ["codex": "original"], cache: cache, now: firstCheck)
        XCTAssertEqual(policy.status(identity: "original", now: firstCheck).freeSince, firstCheck)
    }

    func testLayoutHidesBackendLinksEvenWhenDisabledCardsAreShown() throws {
        let defaults = try scratchDefaults()
        let catalog = ["codex", "codex@plus"].map { id in
            CodexProvider.makeProvider(id: id)
        }
        let tiles = catalog.flatMap { WidgetDescriptor.spendTiles(provider: $0) }
        let layout = LayoutStore(
            registry: WidgetRegistry(providers: catalog, descriptors: tiles),
            defaults: defaults, defaultMetricIDs: tiles.map(\.id), backendOnlyProviderIDs: ["codex"]
        )
        layout.showsDisabledProviderUsage = true
        XCTAssertEqual(layout.displayGroups.map(\.id), ["codex@plus"])
        XCTAssertEqual(layout.spendCapableProviders.map(\.id), ["codex@plus"])
        XCTAssertTrue(layout.dormantSpendCapableProviders.isEmpty)
        XCTAssertNil(layout.customizeDetail(for: "codex"))
        XCTAssertFalse(layout.visiblePlaced.contains { $0.descriptorID.hasPrefix("codex.") })
        XCTAssertTrue(layout.placed.contains { $0.descriptorID.hasPrefix("codex.") })
    }

    func testSavedUsageCountsWhileAFreeLinkIsHiddenAndAfterItExpires() throws {
        let defaults = try scratchDefaults()
        let policy = CodexAccountLinkPolicy(defaults: defaults)
        let provider = CodexProvider.makeProvider(id: "codex")
        let identity = "former-paid-account"
        let identities = [provider.id: identity]
        let records = [ProviderAccountRecord(id: provider.id, family: "codex", identityKey: identity, sources: [])]
        let tokens = 36_000_000_000
        let usage = ProviderUsageHistory(series: .init(daily: [
            .init(date: DailyUsageAccumulator.dayKey(from: firstCheck), totalTokens: tokens, costUSD: 12)
        ]))
        let cached = ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName, plan: "Free",
            lines: [.progress(label: "Weekly", used: 50, limit: 100, format: .percent)],
            refreshedAt: firstCheck, usageHistory: usage
        )
        let cache = ProviderSnapshotCache(userDefaults: defaults, now: { self.firstCheck })
        cache.store(cached, producedByIdentityKey: identity, now: firstCheck)
        policy.seedFromCache(identities: identities, cache: cache, now: firstCheck)

        func makeStore(at date: Date, discovered: Bool = true) -> WidgetDataStore {
            let backendOnlyIDs = policy.backendOnlyIDs(for: discovered ? identities : [:], now: date)
            let registry = WidgetRegistry(
                providers: discovered ? [provider] : [],
                descriptors: discovered ? WidgetDescriptor.spendTiles(provider: provider) : []
            )
            return WidgetDataStore(
                registry: registry, providers: [], cache: cache, defaults: defaults,
                isProviderEnabled: { !backendOnlyIDs.contains($0) }, now: { date },
                providerIdentityKeys: discovered ? identities : [:], savedAccountRecords: records,
                backendOnlyProviderIDs: backendOnlyIDs
            )
        }

        XCTAssertEqual(policy.status(identity: identity, now: firstCheck).state, .linkOnly)
        let linked = makeStore(at: firstCheck)
        linked.startPeriodicRenderRefresh()
        XCTAssertNil(linked.snapshots[provider.id])
        XCTAssertEqual(linked.includedRetainedHistory.map(\.usage.series.daily), [usage.series.daily])
        XCTAssertEqual(linked.totalSpendByPeriod[.today]?.totalTokens, Double(tokens))
        XCTAssertEqual(linked.totalSpendByPeriod[.today]?.totalUSD, 12)

        let expiry = firstCheck.addingTimeInterval(30 * day)
        XCTAssertEqual(policy.status(identity: identity, now: expiry).state, .removed)
        for discovered in [true, false] {
            let expired = makeStore(at: expiry, discovered: discovered)
            XCTAssertNil(expired.snapshots[provider.id])
            XCTAssertEqual(expired.includedRetainedHistory.map(\.usage.series.daily), [usage.series.daily])
        }

        policy.observe(snapshot(plan: "Plus", at: expiry), identity: identity, now: expiry)
        let upgraded = makeStore(at: expiry)
        XCTAssertEqual(upgraded.snapshots[provider.id]?.usageHistory?.series.daily, usage.series.daily)
        XCTAssertTrue(upgraded.includedRetainedHistory.isEmpty)
    }

    private func scratchDefaults() throws -> UserDefaults {
        let suite = "QuotaBarTests.CodexAccountLinkPolicy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func snapshot(plan: String?, at date: Date) -> ProviderSnapshot {
        ProviderSnapshot(providerID: "codex", displayName: "Codex", plan: plan, lines: [], refreshedAt: date)
    }
}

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

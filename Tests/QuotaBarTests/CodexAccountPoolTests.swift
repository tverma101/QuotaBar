import XCTest
@testable import QuotaBar

@MainActor
final class CodexAccountPoolTests: XCTestCase {
    func testBlockingWeeklyMeterOnlyBlocksSessionBeforeWeeklyReset() {
        let now = Date(timeIntervalSince1970: 1_000)
        let reset = Date(timeIntervalSince1970: 2_000)
        let weekly: MetricLine = .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: reset)
        let account = PooledAccountQuota(id: 1, name: "Fixture", plan: nil, meters: [
            .progress(label: "Session", used: 20, limit: 100, format: .percent),
            weekly
        ], notice: nil)

        XCTAssertEqual(account.blockingWeeklyMeter(for: "Session", now: now), weekly)
        XCTAssertNil(account.blockingWeeklyMeter(for: "Weekly", now: now))
        XCTAssertNil(account.blockingWeeklyMeter(for: "Session", now: reset))

        let withoutWeekly = PooledAccountQuota(id: 2, name: "Fixture", plan: nil, meters: [
            .progress(label: "Session", used: 100, limit: 100, format: .percent)
        ], notice: nil)
        XCTAssertNil(withoutWeekly.blockingWeeklyMeter(for: "Session", now: now))
    }

    func testResetCreditsStayScopedToTheirOwnAccountsAndMetricEnablement() {
        let ids = ["codex@work", "codex@personal", "codex@missing"]
        let providers = ids.map { id in
            Provider(id: id, displayName: "Codex — \(id)", icon: .providerMark("codex"))
        }
        let descriptors = providers.map { provider in
            WidgetDescriptor.values(
                id: CodexAccountPool.resetMetricID(for: provider.id),
                provider: provider,
                title: "Rate Limit Resets",
                metricLabel: "Rate Limit Resets",
                showsResetExpiries: true
            )
        }
        let suiteName = "CodexAccountPoolTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: providers, descriptors: descriptors),
            providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults
        )

        func snapshot(_ provider: Provider, resetCount: Int?) -> ProviderSnapshot {
            let lines: [MetricLine] = resetCount.map { count in
                [.values(label: "Rate Limit Resets", values: [
                    MetricValue(number: Double(count), kind: .count, label: "available")
                ])]
            } ?? []
            return ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: lines)
        }
        store.snapshots = [
            ids[0]: snapshot(providers[0], resetCount: 0),
            ids[1]: snapshot(providers[1], resetCount: 2),
            ids[2]: snapshot(providers[2], resetCount: nil)
        ]
        let displayNames = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0.displayName) })

        let accounts = CodexAccountPool.accounts(
            poolIDs: ids,
            displayNames: displayNames,
            dataStore: store,
            isMetricEnabled: { _ in true }
        )

        XCTAssertEqual(accounts.compactMap { $0.providerID }, ids)
        XCTAssertEqual(accounts.map { $0.resetCredits?.resetCreditCount }, [0, 2, nil])

        let personalMetricID = CodexAccountPool.resetMetricID(for: ids[1])
        let filtered = CodexAccountPool.accounts(
            poolIDs: ids,
            displayNames: displayNames,
            dataStore: store,
            isMetricEnabled: { $0 != personalMetricID }
        )
        XCTAssertEqual(filtered.map { $0.resetCredits?.resetCreditCount }, [0, nil, nil])
    }

    func testPooledNoticesRespectAccountNamePrivacy() {
        let ids = ["codex@first", "codex@second"]
        let providers = [
            Provider(id: ids[0], displayName: "Codex — alice@example.com", icon: .providerMark("codex")),
            Provider(id: ids[1], displayName: "Codex — bob@example.com", icon: .providerMark("codex"))
        ]
        let suiteName = "CodexAccountPoolPrivacyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: providers, descriptors: []),
            providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults
        )
        let displayNames = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0.displayName) })

        let masked = CodexAccountPool.accounts(
            poolIDs: ids,
            displayNames: displayNames,
            dataStore: store,
            isMetricEnabled: { _ in false },
            maskAccountNames: true
        )
        XCTAssertEqual(masked[0].notice, "Account 1: no limits read yet.")
        XCTAssertEqual(masked[1].notice, "Account 2: no limits read yet.")

        let visible = CodexAccountPool.accounts(
            poolIDs: ids,
            displayNames: displayNames,
            dataStore: store,
            isMetricEnabled: { _ in false },
            maskAccountNames: false
        )
        XCTAssertEqual(visible[0].notice, "alice@example.com: no limits read yet.")
        XCTAssertEqual(visible[1].notice, "bob@example.com: no limits read yet.")
    }
}

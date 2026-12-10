import XCTest
@testable import QuotaBar

@MainActor
final class CodexAccountPoolTests: XCTestCase {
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
}

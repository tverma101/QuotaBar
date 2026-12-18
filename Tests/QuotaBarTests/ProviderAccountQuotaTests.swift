import XCTest
@testable import QuotaBar

final class ProviderAccountQuotaTests: XCTestCase {
    private func accountSnapshot() -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(providerID: "antigravity", displayName: "Antigravity", lines: [])
        snapshot.accountQuotas = (1...3).map { id in
            ProviderAccountQuota(
                id: id, name: "Account \(id)", plan: nil, meters: [],
                notice: id == 2 ? "Sign in again." : nil
            )
        }
        return snapshot
    }

    func testAccountRowsSurviveRoundTripAndHistoryOnlyRefresh() throws {
        let previous = accountSnapshot()
        let encoded = try JSONEncoder().encode(previous)
        let restored = try JSONDecoder().decode(ProviderSnapshot.self, from: encoded)
        XCTAssertEqual(restored.accountQuotas?.count, 3)
        var historyOnly = restored
        historyOnly.accountQuotas = nil
        historyOnly.refreshedAt = previous.refreshedAt.addingTimeInterval(60)
        historyOnly.quotaRefreshedAt = historyOnly.refreshedAt

        let merged = historyOnly.mergingMenuBarUpdate(over: restored)
        XCTAssertEqual(merged.accountQuotas, previous.accountQuotas)
        XCTAssertEqual(merged.quotaRefreshedAt, previous.quotaRefreshedAt)
    }

    func testRemovingOrInvalidatingAccountsClearsPriorRows() async {
        let previous = accountSnapshot()
        var incoming = previous
        incoming.accountQuotas = []
        XCTAssertEqual(incoming.mergingMenuBarUpdate(over: previous).accountQuotas, [])

        incoming.accountQuotas = nil
        incoming.clearsPriorMenuBarQuotaState = true
        XCTAssertNil(incoming.mergingMenuBarUpdate(over: previous).accountQuotas)

        await MainActor.run {
            XCTAssertNil(WidgetDataStore.snapshotByClearingQuotaState(previous).accountQuotas)
        }
    }
}

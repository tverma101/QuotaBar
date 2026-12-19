import XCTest
@testable import QuotaBar

/// The Show Turned-Off Providers decision on each surface, exercised in both setting states so the
/// OFF path (the old enabled-only behavior) cannot regress silently.
@MainActor
final class ProviderUsageVisibilityTests: XCTestCase {
    private func provider(_ id: String) -> Provider {
        Provider(id: id, displayName: id.capitalized, icon: .providerMark("codex"))
    }

    private func group(_ id: String) -> ProviderGroup {
        ProviderGroup(provider: provider(id), alwaysShownWidgets: [], expandedWidgets: [])
    }

    func testDashboardGroupsKeepATurnedOffProviderOnlyWithASnapshot() {
        let groups = [group("claude"), group("zai")]

        func shown(_ setting: Bool, snapshotIDs: Set<String> = ["zai"]) -> [String] {
            ProviderUsageVisibility.dashboardGroups(
                groups,
                showsDisabledProviderUsage: setting,
                isProviderEnabled: { $0 == "claude" },
                hasSnapshot: { snapshotIDs.contains($0) }
            ).map(\.provider.id)
        }

        XCTAssertEqual(shown(true), ["claude", "zai"])
        XCTAssertEqual(shown(false), ["claude"], "off restores the enabled-only dashboard")
        XCTAssertEqual(
            shown(true, snapshotIDs: []), ["claude"],
            "a turned-off provider that never refreshed stays hidden"
        )
    }

    func testDormantSpendProvidersFollowTheSettingAndKeepRetainedHistory() {
        let turnedOff = [provider("zai")]
        let retained = [provider("removed-source")]

        XCTAssertEqual(
            ProviderUsageVisibility.dormantSpendProviders(
                turnedOff: turnedOff, retained: retained, showsDisabledProviderUsage: true
            ).map(\.id),
            ["zai", "removed-source"]
        )
        XCTAssertEqual(
            ProviderUsageVisibility.dormantSpendProviders(
                turnedOff: turnedOff, retained: retained, showsDisabledProviderUsage: false
            ).map(\.id),
            ["removed-source"],
            "removed providers' retained history keeps its own include/exclude"
        )
    }

    func testHistoryProviderIDsFollowTheSetting() {
        let ids = ["claude", "zai"]
        let enabled: (String) -> Bool = { $0 == "claude" }

        XCTAssertEqual(
            ProviderUsageVisibility.historyProviderIDs(
                ids, showsDisabledProviderUsage: true, isProviderEnabled: enabled
            ),
            ["claude", "zai"]
        )
        XCTAssertEqual(
            ProviderUsageVisibility.historyProviderIDs(
                ids, showsDisabledProviderUsage: false, isProviderEnabled: enabled
            ),
            ["claude"]
        )
    }
}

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
        XCTAssertEqual(
            ProviderUsageVisibility.dormantSpendProviders(
                turnedOff: turnedOff, retained: retained, showsDisabledProviderUsage: true,
                hasSavedHistory: { _ in false }
            ).map(\.id),
            ["removed-source"],
            "a turned-off provider with nothing saved must not appear in or prop up Total Spend, while retained history is never filtered"
        )
        XCTAssertFalse(ProviderUsageVisibility.hasSavedDailyUsage(nil))
        XCTAssertFalse(ProviderUsageVisibility.hasSavedDailyUsage(
            ProviderUsageHistory(series: DailyUsageSeries(daily: []))
        ), "an empty history contributes nothing")
        XCTAssertTrue(ProviderUsageVisibility.hasSavedDailyUsage(
            ProviderUsageHistory(series: DailyUsageSeries(daily: [
                DailyUsageEntry(date: "2026-11-25", totalTokens: 5, costUSD: 1, costIsComplete: true)
            ]))
        ))
    }

    func testIndividualSavedUsageExclusionAppliesAcrossSurfacesOnlyWhileOff() {
        let ids = ["claude", "zai", "devin"]
        let excluded: Set<String> = ["claude", "devin"]
        let enabled: (String) -> Bool = { $0 == "claude" }
        XCTAssertEqual(
            ProviderUsageVisibility.dashboardGroups(
                ids.map(group), showsDisabledProviderUsage: true,
                excludedSavedUsageIDs: excluded, isProviderEnabled: enabled, hasSnapshot: { _ in true }
            ).map(\.id),
            ["claude", "zai"]
        )
        XCTAssertEqual(
            ProviderUsageVisibility.historyProviderIDs(
                ids, showsDisabledProviderUsage: true, excludedSavedUsageIDs: excluded,
                isProviderEnabled: enabled
            ),
            ["claude", "zai"]
        )
        XCTAssertEqual(
            ProviderUsageVisibility.dormantSpendProviders(
                turnedOff: [provider("zai"), provider("devin")],
                retained: [provider("removed")], showsDisabledProviderUsage: true,
                excludedSavedUsageIDs: excluded
            ).map(\.id),
            ["zai", "removed"]
        )
        XCTAssertEqual(
            ProviderUsageVisibility.historyProviderIDs(
                ids, showsDisabledProviderUsage: false, excludedSavedUsageIDs: excluded,
                isProviderEnabled: enabled
            ),
            ["claude"]
        )
        XCTAssertEqual(
            ProviderUsageVisibility.dashboardGroups(
                ids.map(group), showsDisabledProviderUsage: true,
                excludedSavedUsageIDs: excluded, isProviderEnabled: { _ in true }, hasSnapshot: { _ in false }
            ).map(\.id),
            ids,
            "restoring a provider to enabled ignores its dormant preference immediately"
        )
    }

    func testClaudeCombinedHostStaysOnAnEnabledGroup() {
        let dormant = group("claude-dormant")
        let historyOnly = group("claude-history")

        // The dormant group comes first and has a visible row; order alone must not let it host the
        // enabled history-only group's history under an Off card.
        let result = ProviderUsageVisibility.claudeCombinedHistoryHost(
            claudeGroups: [dormant, historyOnly],
            isProviderEnabled: { $0 != "claude-dormant" },
            isHistoryOnly: { $0 == "claude-history" },
            hasVisibleHistoryRow: { _ in true }
        )
        XCTAssertEqual(result.host?.provider.id, "claude-history")
        XCTAssertEqual(result.extraHistoryIDs, [])

        let live = group("claude-live")
        let withLiveHost = ProviderUsageVisibility.claudeCombinedHistoryHost(
            claudeGroups: [live, historyOnly],
            isProviderEnabled: { _ in true },
            isHistoryOnly: { $0 == "claude-history" },
            hasVisibleHistoryRow: { $0.provider.id == "claude-live" }
        )
        XCTAssertEqual(withLiveHost.host?.provider.id, "claude-live")
        XCTAssertEqual(withLiveHost.extraHistoryIDs, ["claude-history"])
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

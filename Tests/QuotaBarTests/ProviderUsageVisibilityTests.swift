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

    func testDashboardGroupsAlwaysHideTurnedOffProviders() {
        let groups = [group("claude"), group("zai")]

        let shown = ProviderUsageVisibility.dashboardGroups(
            groups,
            isProviderEnabled: { $0 == "claude" }
        ).map(\.provider.id)

        XCTAssertEqual(shown, ["claude"], "turning a provider off always removes its dashboard card")
    }

    func testDashboardCardsFilterDisabledPoolCodexAndFoldClaudeHistory() {
        let codex1 = ProviderGroup(
            provider: Provider(id: "codex", displayName: "Codex — first@example.com", icon: .providerMark("codex")),
            alwaysShownWidgets: [], expandedWidgets: []
        )
        let codex2 = ProviderGroup(
            provider: Provider(id: "codex@2", displayName: "Codex — second@example.com", icon: .providerMark("codex")),
            alwaysShownWidgets: [], expandedWidgets: []
        )
        let claudeMain = group("claude")
        let claudeHistory = group("claude@hist")
        let zai = group("zai")

        let cards = ProviderUsageVisibility.dashboardCards(
            from: [claudeMain, claudeHistory, codex1, codex2, zai],
            combinesCodexAccounts: true,
            isProviderEnabled: { $0 != "zai" },
            isClaudeHistoryOnly: { $0 == "claude@hist" },
            hasVisibleHistoryRow: { $0.id == "claude" }
        )

        XCTAssertEqual(cards.map(\.id), ["claude", "codex"])
        XCTAssertEqual(cards[0].additionalClaudeHistoryIDs, ["claude@hist"])
        XCTAssertEqual(cards[1].codexPoolIDs, ["codex", "codex@2"])
        XCTAssertEqual(cards[1].displayProvider.displayName, "Codex")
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
                ids.map(group), isProviderEnabled: enabled
            ).map(\.id),
            ["claude"]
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
                ids.map(group), isProviderEnabled: { _ in true }
            ).map(\.id),
            ids,
            "restoring a provider to enabled returns its dashboard card immediately"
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

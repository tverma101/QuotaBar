import XCTest
@testable import QuotaBar

final class ProviderUsageHistoryRetentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_000_000)
    private let descriptor = UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: false, sourceNote: "Test Logs")
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    private let providerID = "codex"

    func testShorterScanRetainsWholeDaysAndRefreshesUnchangedAndNewTotals() throws {
        let defaults = TestUserDefaults()
        let savedHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                entry("2026-12-22", 200, 2), entry("2026-12-21", 100, 1), entry("2026-09-20", 50, 0.5),
                entry("2015-12-22", 25, 0.25)
            ]),
            modelUsage: ModelUsageSeries(daily: [model("2026-12-22", "Saved Model", 200, 2)]),
            unknownModelsByDay: ["2026-09-20": ["Unknown"]],
            apiEstimateByDay: ["2026-12-22": 3, "2026-12-21": 4],
            apiEstimateIncompleteDays: ["2026-09-20"],
            partialDays: ["2026-12-22"],
            estimatedCostDays: ["2026-12-22", "2026-12-21"]
        )
        let firstCache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        // Existing installs have records from before history grouping was stamped.
        firstCache.store(snapshot(savedHistory), producedByIdentityKey: "account")
        let cache = ProviderSnapshotCache(userDefaults: defaults.reopen(), storageKey: "snapshots")
        let smallerHistory = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [entry("2026-12-23", 25, 0.25), entry("2026-12-22", 40, 0.4),
                                            entry("2026-12-21", 100, 1.5)]),
            modelUsage: ModelUsageSeries(daily: [model("2026-12-22", "Partial Scan Model", 40, 0.4)]),
            apiEstimateByDay: ["2026-12-22": 0.6],
            estimatedCostDays: []
        )

        guard case .stored(let result) = commit(smallerHistory, to: cache, order: 1) else {
            return XCTFail("The accepted scan should be persisted")
        }
        let stored = try XCTUnwrap(result?.usageHistory)
        XCTAssertEqual(stored.series.daily, [entry("2026-12-23", 25, 0.25), entry("2026-12-22", 200, 2),
                                            entry("2026-12-21", 100, 1.5), entry("2026-09-20", 50, 0.5)])
        XCTAssertEqual(stored.modelUsage, savedHistory.modelUsage)
        XCTAssertEqual(stored.unknownModelsByDay, ["2026-09-20": ["Unknown"]])
        XCTAssertEqual(stored.apiEstimateByDay, ["2026-12-22": 3])
        XCTAssertEqual(stored.apiEstimateIncompleteDays, ["2026-09-20"])
        XCTAssertEqual(stored.partialDays, ["2026-12-22"])
        XCTAssertEqual(stored.estimatedCostDays, ["2026-12-22"])
        XCTAssertNotNil(result?.historyWarning)
        let report = HistoryDashboardAggregator.report(.init(
            enabledProviderIDs: [providerID],
            displayNameByProviderID: [providerID: "Codex"],
            historyByProviderID: [providerID: stored]
        ), now: now, calendar: calendar, range: .allTime)
        XCTAssertEqual(report.lifetime.tokens, 375)
        XCTAssertEqual(report.last30.tokens, 325)

        let reopened = ProviderSnapshotCache(userDefaults: defaults.reopen(), storageKey: "snapshots")
        let recovered = ProviderUsageHistory(series: DailyUsageSeries(daily: [entry("2026-12-22", 250, 2.5)]))
        guard case .stored(let later) = commit(recovered, to: reopened, order: 2) else {
            return XCTFail("The later scan should be persisted")
        }
        XCTAssertEqual(later?.usageHistory?.series.daily.map(\.totalTokens), [25, 250, 100, 50])
        XCTAssertNil(later?.usageHistory?.modelUsage)
        XCTAssertNil(later?.usageHistory?.partialDays)
        XCTAssertNil(later?.historyWarning)
    }

    func testAccountOrDayGroupingChangesStartANewBaseline() throws {
        for change in ["account", "time zone", "source"] {
            let defaults = TestUserDefaults(change)
            let first = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
            let saved = ProviderUsageHistory(series: DailyUsageSeries(daily: [entry("2026-12-22", 200, 2)]))
            _ = commit(saved, to: first, order: 1)

            let reopened = ProviderSnapshotCache(userDefaults: defaults.reopen(), storageKey: "snapshots")
            let updated = ProviderUsageHistory(series: DailyUsageSeries(daily: [entry("2026-12-22", 30, 0.3)]))
            var groupingCalendar = calendar
            if change == "time zone" { groupingCalendar.timeZone = TimeZone(secondsFromGMT: 3600)! }
            let result = commit(updated, to: reopened, order: 2,
                                account: change == "account" ? "other-account" : "account",
                                sourceIDs: change == "source" ? ["codex", "codex-2"] : ["codex"],
                                calendar: groupingCalendar)
            guard case .stored(let value) = result else { return XCTFail("Expected a committed \(change) change") }
            XCTAssertEqual(value?.usageHistory, updated, change)
            XCTAssertNil(value?.historyWarning)
        }
    }

    func testCompactionRetainsARecordedDayWhenMovingToAnEarlierTimeZone() throws {
        let now = try XCTUnwrap(OpenUsageISO8601.date(from: "2026-12-12T02:00:00Z"))
        var original = calendar
        original.timeZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Auckland"))
        var local = calendar
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let savedDay = DailyUsageAccumulator.dayKey(from: now, calendar: original)
        XCTAssertEqual(savedDay, "2026-12-12")
        XCTAssertEqual(DailyUsageAccumulator.dayKey(from: now, calendar: local), "2026-12-11")

        let defaults = TestUserDefaults()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [entry(savedDay, 100, 1)]))
        cache.store(snapshot(history), producedByIdentityKey: "account", refreshOrder: 1,
                    scope: .panelAccounting, historyDescriptor: descriptor, now: now, calendar: original)

        let reopened = ProviderSnapshotCache(userDefaults: defaults.reopen(), storageKey: "snapshots")
        reopened.compactHistories(through: now, calendar: local)
        reopened.compactHistory(providerID: providerID, through: now, calendar: local)
        let stored = try XCTUnwrap(reopened.loadSnapshots(providerIDs: [providerID])[providerID]?.usageHistory)
        XCTAssertEqual(stored.series.daily, history.series.daily)
        XCTAssertTrue(stored.retainingHistory(through: now, calendar: local).series.daily.isEmpty)
    }

    private func commit(
        _ history: ProviderUsageHistory,
        to cache: ProviderSnapshotCache,
        order: UInt64,
        account: String = "account",
        sourceIDs: [String] = ["codex"],
        calendar: Calendar? = nil
    ) -> ProviderSnapshotCache.StoreResult {
        cache.store(snapshot(history), producedByIdentityKey: account, refreshOrder: order, scope: .panelAccounting,
                    historyDescriptor: descriptor, historySourceIDs: sourceIDs, now: now, calendar: calendar ?? self.calendar)
    }

    private func snapshot(_ history: ProviderUsageHistory) -> ProviderSnapshot {
        ProviderSnapshot(providerID: providerID, displayName: "Codex", lines: [], refreshedAt: now, usageHistory: history)
    }

    private func entry(_ date: String, _ tokens: Int, _ cost: Double) -> DailyUsageEntry {
        DailyUsageEntry(date: date, totalTokens: tokens, costUSD: cost)
    }

    private func model(_ date: String, _ name: String, _ tokens: Int, _ cost: Double) -> DailyModelUsageEntry {
        DailyModelUsageEntry(date: date, models: [ModelUsageEntry(model: name, totalTokens: tokens, costUSD: cost)])
    }
}

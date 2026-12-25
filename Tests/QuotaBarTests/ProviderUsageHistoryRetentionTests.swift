import XCTest
@testable import QuotaBar

final class ProviderUsageHistoryRetentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_000_000) // 2026-12-23 UTC
    private let descriptor = UsageHistoryDescriptor(scope: .machineLocal, estimatedCost: false, sourceNote: "Test Logs")
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    func testShorterScanKeepsWholeDaysAndTakesEqualAndHigherOnes() throws {
        let saved = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                entry("2026-12-22", 200, 2), entry("2026-12-21", 100, 1), entry("2026-09-20", 50, 0.5)
            ]),
            modelUsage: ModelUsageSeries(daily: [model("2026-12-22", "Saved Model", 200, 2)]),
            unknownModelsByDay: ["2026-09-20": ["Unknown"]],
            apiEstimateByDay: ["2026-12-22": 3, "2026-12-21": 4],
            partialDays: ["2026-12-22"]
        )
        let defaults = makeDefaults()
        // Existing installs have records from before grouping was stamped.
        makeCache(defaults).store(snapshot(saved), producedByIdentityKey: "account")

        let shorter = ProviderUsageHistory(
            series: DailyUsageSeries(daily: [
                entry("2026-12-23", 25, 0.25), entry("2026-12-22", 40, 0.4), entry("2026-12-21", 100, 1.5)
            ]),
            modelUsage: ModelUsageSeries(daily: [model("2026-12-22", "Partial Model", 40, 0.4)]),
            apiEstimateByDay: ["2026-12-22": 0.6]
        )
        // A new instance reads the persisted blob, as a relaunch does.
        let result = try commit(shorter, to: makeCache(defaults), order: 1)
        let stored = try XCTUnwrap(result.usageHistory)
        XCTAssertEqual(stored.series.daily, [
            entry("2026-12-23", 25, 0.25), entry("2026-12-22", 200, 2),
            entry("2026-12-21", 100, 1.5), entry("2026-09-20", 50, 0.5)
        ])
        XCTAssertEqual(stored.modelUsage, saved.modelUsage)
        XCTAssertEqual(stored.unknownModelsByDay, ["2026-09-20": ["Unknown"]])
        XCTAssertEqual(stored.apiEstimateByDay, ["2026-12-22": 3])
        XCTAssertEqual(stored.partialDays, ["2026-12-22"])
        XCTAssertNil(result.historyWarning)
        XCTAssertNil(result.carriesPriorHistory)

        let higher = history([entry("2026-12-22", 250, 2.5)])
        let later = try commit(higher, to: makeCache(defaults), order: 2)
        XCTAssertEqual(later.usageHistory?.series.daily.map(\.totalTokens), [25, 250, 100, 50])
        XCTAssertNil(later.usageHistory?.modelUsage)
    }

    func testEmptyScanKeepsRecordedDays() throws {
        let defaults = makeDefaults()
        let saved = history([entry("2026-12-22", 200, 2)])
        _ = try commit(saved, to: makeCache(defaults), order: 1)
        let result = try commit(history([]), to: makeCache(defaults), order: 2)
        XCTAssertEqual(result.usageHistory?.series, saved.series)
    }

    func testRegroupingKeepsOnlyDaysOlderThanTheScan() throws {
        for change in ["time zone", "source"] {
            let defaults = makeDefaults()
            _ = try commit(history([entry("2026-12-22", 200, 2), entry("2026-12-20", 70, 1), entry("2026-11-01", 90, 1)]),
                           to: makeCache(defaults), order: 1)
            let result = try commit(
                history([entry("2026-12-22", 30, 0.3), entry("2026-12-19", 10, 0.1)]), to: makeCache(defaults), order: 2,
                sourceIDs: change == "source" ? ["codex", "codex@2"] : ["codex"],
                zone: change == "time zone" ? 3600 : 0
            )
            XCTAssertEqual(result.usageHistory?.series.daily.map(\.date), ["2026-12-22", "2026-12-19", "2026-11-01"], change)
            XCTAssertEqual(result.usageHistory?.series.daily.map(\.totalTokens), [30, 10, 90], change)
        }
    }

    func testEmptyScanAfterSourcesChangeStartsOver() throws {
        let defaults = makeDefaults()
        _ = try commit(history([entry("2026-12-22", 200, 2)]), to: makeCache(defaults), order: 1)
        let result = try commit(history([]), to: makeCache(defaults), order: 2, sourceIDs: ["codex", "codex@2"])
        XCTAssertEqual(result.usageHistory?.series.daily, [])
    }

    func testAnotherAccountStartsOverExceptForMachineOwnedHistory() throws {
        for (id, expected) in [("codex", [30]), ("opencode", [200]), ("antigravity", [200])] {
            let defaults = makeDefaults()
            _ = try commit(history([entry("2026-12-22", 200, 2)]), to: makeCache(defaults), order: 1, id: id)
            let result = try commit(history([entry("2026-12-22", 30, 0.3)]), to: makeCache(defaults), order: 2,
                                    id: id, account: "other")
            XCTAssertEqual(result.usageHistory?.series.daily.map(\.totalTokens), expected, id)
        }
    }

    private func commit(
        _ history: ProviderUsageHistory, to cache: ProviderSnapshotCache, order: UInt64, id: String = "codex",
        account: String = "account", sourceIDs: [String] = ["codex"], zone: Int = 0
    ) throws -> ProviderSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: zone))
        let result = cache.store(
            snapshot(history, id: id), producedByIdentityKey: account, refreshOrder: order, scope: .panelAccounting,
            historyDescriptor: descriptor, historySourceIDs: sourceIDs, now: now, calendar: calendar
        )
        guard case .stored(let value) = result else {
            XCTFail("Expected the scan to be stored")
            throw CancellationError()
        }
        return try XCTUnwrap(value)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "ProviderUsageHistoryRetentionTests-\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeCache(_ defaults: UserDefaults) -> ProviderSnapshotCache {
        ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
    }

    private func snapshot(_ history: ProviderUsageHistory, id: String = "codex") -> ProviderSnapshot {
        ProviderSnapshot(providerID: id, displayName: id, lines: [], refreshedAt: now, usageHistory: history)
    }

    private func history(_ days: [DailyUsageEntry]) -> ProviderUsageHistory {
        ProviderUsageHistory(series: DailyUsageSeries(daily: days))
    }

    private func entry(_ date: String, _ tokens: Int, _ cost: Double) -> DailyUsageEntry {
        DailyUsageEntry(date: date, totalTokens: tokens, costUSD: cost)
    }

    private func model(_ date: String, _ name: String, _ tokens: Int, _ cost: Double) -> DailyModelUsageEntry {
        DailyModelUsageEntry(date: date, models: [ModelUsageEntry(model: name, totalTokens: tokens, costUSD: cost)])
    }
}

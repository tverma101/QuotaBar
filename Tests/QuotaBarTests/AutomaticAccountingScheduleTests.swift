import XCTest
@testable import QuotaBar

@MainActor
final class AutomaticAccountingScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testIdleDayRunsSixSweepsInsteadOfNinetySix() async {
        let defaults = TestUserDefaults()
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedFullStart: nil, now: start, uptime: 0)
        var launches: [TimeInterval] = []
        for minute in 0..<1_440 {
            let uptime = Double(minute * 60)
            if schedule.maintenanceWait(at: uptime, iCloudSyncEnabled: false) == 0 {
                launches.append(uptime)
                schedule.recordStart(full: true, now: start.addingTimeInterval(uptime), uptime: uptime)
            }
        }
        XCTAssertEqual(launches, [0, 14_400, 28_800, 43_200, 57_600, 72_000])
    }

    func testRepeatedWritesAndRelaunchesShareTheHourlyBudget() async {
        let defaults = TestUserDefaults()
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedFullStart: start, now: start, uptime: 0)
        var launches = [0.0]
        for minute in 1..<1_440 {
            let uptime = Double(minute * 60)
            let now = start.addingTimeInterval(uptime)
            if minute.isMultiple(of: 11) {
                schedule = AutomaticAccountingSchedule(defaults: defaults, cachedFullStart: start, now: now, uptime: uptime)
            }
            schedule.queueLedger(now: now, uptime: uptime)
            let full = schedule.maintenanceWait(at: uptime, iCloudSyncEnabled: false) == 0
            if full || schedule.ledgerWait(at: uptime, iCloudSyncEnabled: false) == 0 {
                launches.append(uptime)
                schedule.recordStart(full: full, now: now, uptime: uptime)
            }
        }
        XCTAssertEqual(launches.count, 18)
        XCTAssertTrue(zip(launches.dropFirst(), launches).allSatisfy { $0 - $1 >= 3_600 })
    }

    func testLastAppendAndDeadlineSurviveReboot() async {
        let defaults = TestUserDefaults()
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedFullStart: nil, now: start, uptime: 42_000)
        schedule.recordStart(full: true, now: start, uptime: 42_000)
        schedule.queueLedger(now: start.addingTimeInterval(25), uptime: 42_025)
        schedule = AutomaticAccountingSchedule(
            defaults: defaults, cachedFullStart: nil, now: start.addingTimeInterval(100), uptime: 10
        )
        XCTAssertEqual(schedule.ledgerWait(at: 10, iCloudSyncEnabled: false), 3_500)
        XCTAssertEqual(schedule.ledgerWait(at: 3_510, iCloudSyncEnabled: false), 0)
        schedule.recordStart(full: false, now: start.addingTimeInterval(3_600), uptime: 3_510)
        XCTAssertNil(schedule.ledgerWait(at: 7_110, iCloudSyncEnabled: false))
    }

    func testWarmCacheDefersLaunchAndNearDueFullSweepCoversLedger() async {
        let defaults = TestUserDefaults()
        let now = start.addingTimeInterval(12_600)
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedFullStart: start, now: now, uptime: 0)
        schedule.queueLedger(now: now, uptime: 0)
        XCTAssertEqual(schedule.maintenanceWait(at: 0, iCloudSyncEnabled: false), 1_800)
        XCTAssertNil(schedule.ledgerWait(at: 60, iCloudSyncEnabled: false))
    }

    func testExplicitlyEnabledCloudSyncRetainsItsFiveMinuteDeadline() async {
        let defaults = TestUserDefaults()
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedFullStart: nil, now: start, uptime: 0)
        schedule.recordStart(full: true, now: start, uptime: 0)
        XCTAssertEqual(schedule.maintenanceWait(at: 0, iCloudSyncEnabled: true), 300)
        XCTAssertEqual(schedule.maintenanceWait(at: 0, iCloudSyncEnabled: false), 14_400)
    }

    func testRecentSingleProviderScanLimitsTheWorkerWithoutPostponingTheSweep() {
        let defaults = TestUserDefaults()
        let now = start
        let codex = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let freebuff = Provider(id: "freebuff", displayName: "Freebuff", icon: .providerMark("freebuff"))
        let providers = [codex, freebuff]
        let descriptors = providers.map {
            WidgetDescriptor.usageTrend(provider: $0).exportingHistory(
                scope: .machineLocal, estimatedCost: true, sourceNote: "Local Logs"
            )
        }
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        for (provider, age) in [(codex, 18_000.0), (freebuff, 900.0)] {
            cache.store(ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName, lines: [],
                refreshedAt: start.addingTimeInterval(-age),
                usageHistory: ProviderUsageHistory(series: DailyUsageSeries(daily: []))
            ))
        }
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: providers, descriptors: descriptors),
            providers: [], cache: cache, defaults: defaults, now: { now }
        )
        let starts = store.cachedAccountingStarts
        let schedule = AutomaticAccountingSchedule(
            defaults: defaults, cachedFullStart: starts.full, cachedWorkerStart: starts.worker,
            now: start, uptime: 0
        )

        XCTAssertEqual(schedule.maintenanceWait(at: 0, iCloudSyncEnabled: false), 2_700)
        XCTAssertEqual(schedule.maintenanceWait(at: 2_700, iCloudSyncEnabled: false), 0)
    }
}

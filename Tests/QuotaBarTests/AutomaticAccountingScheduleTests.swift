import XCTest
@testable import QuotaBar

@MainActor
final class AutomaticAccountingScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testIdleDayRunsSixSweepsInsteadOfNinetySix() async {
        let name = "QuotaBarTests.AutomaticAccounting.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedHistoryAt: nil, now: start, uptime: 0)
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

    func testRepeatedWritesAndRelaunchesShareTheCooldownBudget() async {
        let name = "QuotaBarTests.AutomaticAccounting.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedHistoryAt: start, now: start, uptime: 0)
        var launches = [0.0]
        for minute in 1..<1_440 {
            let uptime = Double(minute * 60)
            let now = start.addingTimeInterval(uptime)
            if minute.isMultiple(of: 11) {
                schedule = AutomaticAccountingSchedule(defaults: defaults, cachedHistoryAt: start, now: now, uptime: uptime)
            }
            schedule.queueLedger(now: now, uptime: uptime)
            let full = schedule.maintenanceWait(at: uptime, iCloudSyncEnabled: false) == 0
            if full || schedule.ledgerWait(at: uptime, iCloudSyncEnabled: false) == 0 {
                launches.append(uptime)
                schedule.recordStart(full: full, now: now, uptime: uptime)
            }
        }
        let cooldown = RefreshSetting.automaticAccountingCooldown
        XCTAssertTrue(zip(launches.dropFirst(), launches).allSatisfy { $0 - $1 >= cooldown })
        XCTAssertLessThan(launches.count, 300, "cooldown must coalesce 1,440 per-minute writes")
        XCTAssertGreaterThan(launches.count, 100, "five-minute cooldown must not stall active ledger updates for an hour")
    }

    func testLastAppendAndDeadlineSurviveReboot() async {
        let name = "QuotaBarTests.AutomaticAccounting.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedHistoryAt: nil, now: start, uptime: 42_000)
        schedule.recordStart(full: true, now: start, uptime: 42_000)
        schedule.queueLedger(now: start.addingTimeInterval(25), uptime: 42_025)
        schedule = AutomaticAccountingSchedule(
            defaults: defaults, cachedHistoryAt: nil, now: start.addingTimeInterval(100), uptime: 10
        )
        XCTAssertEqual(schedule.ledgerWait(at: 10, iCloudSyncEnabled: false), 200)
        XCTAssertEqual(schedule.ledgerWait(at: 210, iCloudSyncEnabled: false), 0)
        schedule.recordStart(full: false, now: start.addingTimeInterval(300), uptime: 210)
        XCTAssertNil(schedule.ledgerWait(at: 510, iCloudSyncEnabled: false))
    }

    func testWarmCacheDefersLaunchAndNearDueFullSweepCoversLedger() async {
        let name = "QuotaBarTests.AutomaticAccounting.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let now = start.addingTimeInterval(14_200)
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedHistoryAt: start, now: now, uptime: 0)
        schedule.queueLedger(now: now, uptime: 0)
        XCTAssertEqual(schedule.maintenanceWait(at: 0, iCloudSyncEnabled: false), 200)
        XCTAssertNil(schedule.ledgerWait(at: 60, iCloudSyncEnabled: false))
    }

    func testExplicitlyEnabledCloudSyncRetainsItsFiveMinuteDeadline() async {
        let name = "QuotaBarTests.AutomaticAccounting.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var schedule = AutomaticAccountingSchedule(defaults: defaults, cachedHistoryAt: nil, now: start, uptime: 0)
        schedule.recordStart(full: true, now: start, uptime: 0)
        XCTAssertEqual(schedule.maintenanceWait(at: 0, iCloudSyncEnabled: true), 300)
        XCTAssertEqual(schedule.maintenanceWait(at: 0, iCloudSyncEnabled: false), 14_400)
    }
}

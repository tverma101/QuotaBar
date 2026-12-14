import Foundation

/// Admission control for recurring and ledger-driven history workers. Quota checks and
/// explicit refreshes have independent entry points. Use uptime for decisions during a run
/// and persist wall-clock checkpoints so relaunching the app cannot reset the budget.
@MainActor
struct AutomaticAccountingSchedule {
    private static let storageKey = "QuotaBar.automaticAccountingSchedule"

    private let defaults: UserDefaults
    private var dates: [String: Date]
    private var lastFullStart: TimeInterval?
    private var lastWorkerStart: TimeInterval?
    private var pendingLedgerSince: TimeInterval?

    init(
        defaults: UserDefaults,
        cachedFullStart: Date?,
        cachedWorkerStart: Date? = nil,
        now: Date,
        uptime: TimeInterval
    ) {
        self.defaults = defaults
        var dates = defaults.dictionary(forKey: Self.storageKey) as? [String: Date] ?? [:]
        if dates["full"] == nil {
            dates["full"] = cachedFullStart
        }
        if dates["worker"] == nil {
            dates["worker"] = [cachedWorkerStart, dates["full"]].compactMap { $0 }.max()
        }
        self.dates = dates
        lastFullStart = Self.restoredUptime(dates["full"], now: now, uptime: uptime)
        lastWorkerStart = Self.restoredUptime(dates["worker"], now: now, uptime: uptime)
        pendingLedgerSince = Self.restoredUptime(dates["ledger"], now: now, uptime: uptime)
    }

    func maintenanceWait(at uptime: TimeInterval, iCloudSyncEnabled: Bool) -> TimeInterval {
        let interval = RefreshSetting.scheduledHistoryInterval(iCloudSyncEnabled: iCloudSyncEnabled)
        let untilSweep = remaining(since: lastFullStart, interval: interval, at: uptime)
        return iCloudSyncEnabled ? untilSweep : max(untilSweep, workerWait(at: uptime))
    }

    /// A near-due full sweep covers the same ledger work. Leave the request queued for that
    /// sweep instead of spending the only slot on a narrower scan just before it.
    func ledgerWait(at uptime: TimeInterval, iCloudSyncEnabled: Bool) -> TimeInterval? {
        guard let pendingLedgerSince else { return nil }
        let wait = max(
            workerWait(at: uptime),
            remaining(since: pendingLedgerSince, interval: RefreshSetting.ledgerCollectionInterval, at: uptime)
        )
        let maintenance = maintenanceWait(at: uptime, iCloudSyncEnabled: iCloudSyncEnabled)
        return maintenance <= wait + RefreshSetting.automaticAccountingCooldown ? nil : wait
    }

    mutating func queueLedger(now: Date, uptime: TimeInterval) {
        guard pendingLedgerSince == nil else { return }
        pendingLedgerSince = uptime
        dates["ledger"] = now
        persist()
    }

    mutating func dropLedger() {
        guard pendingLedgerSince != nil else { return }
        pendingLedgerSince = nil
        dates["ledger"] = nil
        persist()
    }

    mutating func recordStart(full: Bool, now: Date, uptime: TimeInterval) {
        lastWorkerStart = uptime
        dates["worker"] = now
        if full {
            lastFullStart = uptime
            dates["full"] = now
        }
        pendingLedgerSince = nil
        dates["ledger"] = nil
        persist()
    }

    private func workerWait(at uptime: TimeInterval) -> TimeInterval {
        remaining(since: lastWorkerStart, interval: RefreshSetting.automaticAccountingCooldown, at: uptime)
    }

    private func remaining(since: TimeInterval?, interval: TimeInterval, at uptime: TimeInterval) -> TimeInterval {
        since.map { max(0, $0 + interval - uptime) } ?? 0
    }

    private static func restoredUptime(_ date: Date?, now: Date, uptime: TimeInterval) -> TimeInterval? {
        date.map { uptime - max(0, now.timeIntervalSince($0)) }
    }

    private func persist() {
        defaults.set(dates, forKey: Self.storageKey)
    }
}

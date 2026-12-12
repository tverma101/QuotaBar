import Foundation

/// Cloud runs write nothing on this Mac, so no file watcher can notice them. The routine quota read
/// already shows when Freebuff is in use; this turns that signal into an occasional history fold
/// instead of leaving new cloud tokens until the next full history sweep.
@MainActor
final class FreebuffHistoryTrigger {
    static let didChangeNotification = Notification.Name("QuotaBar.FreebuffHistoryDidChange")

    private struct Spend: Equatable {
        var daily: Double?
        var balance: Double?
    }

    private let center: NotificationCenter
    private let minimumInterval: TimeInterval
    private var accountToken: String?
    private var spend: Spend?
    private var lastFold: Date?
    private var hasNewActivity = false

    init(center: NotificationCenter = .default, minimumInterval: TimeInterval = 15 * 60) {
        self.center = center
        self.minimumInterval = minimumInterval
    }

    /// Call after each successful quota read. The first read of an account also counts as activity,
    /// which catches up with runs that finished while QuotaBar was closed.
    func quotaWasRead(
        _ observation: FreebuffQuotaObservation, hasActiveSession: Bool, accountToken: String, now: Date
    ) {
        let current = Spend(daily: observation.dailySpentFreebucks, balance: observation.combinedFreebucks)
        // A run reports its tokens late, so activity stays latched until a fold has followed it.
        if hasActiveSession || current != spend || accountToken != self.accountToken { hasNewActivity = true }
        spend = current
        self.accountToken = accountToken
        guard hasNewActivity else { return }
        // A clock moved backwards must not postpone the fold.
        if let lastFold, now >= lastFold, now.timeIntervalSince(lastFold) < minimumInterval { return }
        historyWasFolded(now: now)
        center.post(name: Self.didChangeNotification, object: nil)
    }

    /// Any fold that reads hosted history restarts the interval, whatever caused it.
    func historyWasFolded(now: Date) {
        lastFold = now
        hasNewActivity = false
    }
}

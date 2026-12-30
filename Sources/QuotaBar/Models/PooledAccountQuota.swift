import Foundation

/// One account's slice of a pooled provider card (today: several Codex sign-ins shown as one card).
/// Display-safe: it carries the account's card label and meters, never a sign-in address or token.
struct PooledAccountQuota: Hashable, Identifiable, Sendable {
    /// 1-based position in the pool. Keys the legend number and the account's color.
    let id: Int
    /// The account's card label ("Work", "C2", "Account 1").
    let name: String
    let plan: String?
    let meters: [MetricLine]
    /// A short status line shown under the pooled windows, e.g. "Work needs to sign in again."
    let notice: String?
    /// The provider runtime whose home a fresh sign-in should repair. nil keeps the notice as
    /// passive text.
    var reauthProviderID: String? = nil
    /// Whether repairing the notice needs the browser sign-in. A network or credential-read failure
    /// can retry in place instead.
    var reauthRequiresBrowser = true
    var providerID: String? = nil
    var resetCredits: WidgetData? = nil
    var quotaObservedAt: Date? = nil

    func blockingWeeklyMeter(for meterLabel: String, now: Date = Date()) -> MetricLine? {
        guard meterLabel == "Session",
              let weekly = meters.first(where: { $0.label == "Weekly" }),
              case .progress(_, let used, let limit, .percent, let reset, _, _, _) = weekly,
              limit > 0, used >= limit, reset.map({ $0 > now }) ?? true
        else { return nil }
        return weekly
    }
}

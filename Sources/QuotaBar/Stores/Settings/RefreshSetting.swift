import Foundation

/// Single source of truth for the refresh cadence.
///
/// `interval` is the full-detail cadence and cache age for local accounting. Quota meters use a
/// separate power-aware one-/two-minute cache/deadline because menu-bar passes skip heavy history
/// folds. Scheduled history folds always use `backgroundHistoryInterval` unless iCloud Sync keeps
/// the five-minute cadence. Opening the panel neither enqueues provider work nor shortens a deadline.
enum RefreshSetting {
    static let defaultMinutes = 5
    static let quotaMinutes = 1
    /// Menu-bar cadence while unplugged or in Low Power Mode; this scope avoids full history scans.
    static let onBatteryBackgroundMinutes = 2
    /// Background history is the app's largest recurring CPU consumer.
    static let backgroundHistoryMinutes = 4 * 60
    /// Cooldown between automatic history worker starts (ledger, local-history changes, and narrow
    /// resumes) so active usage updates within minutes while rapid writes coalesce into one worker
    /// instead of spawning a worker per write.
    static let automaticAccountingCooldown: TimeInterval = 5 * 60
    static let ledgerCollectionInterval: TimeInterval = 60

    /// Cache TTL / full-refresh wait while the panel is open. Fixed at 5 minutes so tests and
    /// snapshot freshness stay stable regardless of power source.
    static var interval: TimeInterval {
        TimeInterval(defaultMinutes * 60)
    }

    /// Freshness window for live quota meters in `.menuBar` and `.panelMeters` scopes.
    static var quotaInterval: TimeInterval {
        TimeInterval(quotaMinutes * 60)
    }

    /// The meter cache expires before the scheduler's one-minute deadline. Using the exact same
    /// boundary made fast providers miss the next refresh by a second (or cache-hit at 59s), so
    /// live subscriptions only fetched on every other tick. The 10s margin absorbs request and
    /// clock-boundary jitter without adding extra scheduled passes.
    static var quotaCacheInterval: TimeInterval {
        max(1, quotaInterval - 10)
    }

    /// Sleep between periodic passes when the popover is closed (menu-bar / icons-only scope).
    static var backgroundInterval: TimeInterval {
        if ProcessInfo.processInfo.isLowPowerModeEnabled || PowerSourceInfo.isOnBattery {
            return TimeInterval(onBatteryBackgroundMinutes * 60)
        }
        return quotaInterval
    }

    /// The next regular quota tick at or after this interval also checks unpinned providers.
    static let backgroundAllMeterInterval: TimeInterval = 5 * 60

    /// Maintenance history folds use this deadline whether the panel is open or closed.
    static var backgroundHistoryInterval: TimeInterval {
        TimeInterval(backgroundHistoryMinutes * 60)
    }

    /// The one scheduled history cadence. Panel visibility never shortens it; iCloud Sync keeps the
    /// five-minute cadence so peer machines see fresh machine history.
    static func scheduledHistoryInterval(iCloudSyncEnabled: Bool) -> TimeInterval {
        iCloudSyncEnabled ? interval : backgroundHistoryInterval
    }
}

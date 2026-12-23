import Darwin
import Foundation

/// Monotonic seconds from `mach_continuous_time`, which advances while the Mac is asleep.
/// Unlike `ProcessInfo.systemUptime` (and `mach_absolute_time`), elapsed time therefore counts
/// sleep — the right base for deadlines that must not go stale at wake. Wall-clock jumps do not
/// move it. Differences, not the absolute origin, are what callers compare.
enum SleepAwareMonotonicClock {
    private static let nanosecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        precondition(mach_timebase_info(&info) == KERN_SUCCESS, "mach_timebase_info failed")
        return Double(info.denom) / Double(info.numer)
    }()

    static func now() -> TimeInterval {
        Double(mach_continuous_time()) / nanosecondsPerTick / 1_000_000_000
    }
}

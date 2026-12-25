import Darwin
import Foundation

/// How much CPU a scan process and everything it starts may use together.
struct ScanCPUBudget: Sendable, Equatable {
    /// 1.0 is one whole core, whatever the Mac has.
    var coreFraction: Double
    /// CPU seconds available at once after an idle spell, so a warm refresh is not delayed.
    var burst: TimeInterval

    /// Someone opened the panel or pressed refresh and is waiting.
    static let interactive = ScanCPUBudget(coreFraction: 1, burst: 0.5)

    /// Scheduled scans. Halved when macOS asks apps to do less.
    static var background: ScanCPUBudget {
        let info = ProcessInfo.processInfo
        let conserve = info.isLowPowerModeEnabled
            || info.thermalState == .serious || info.thermalState == .critical
        return background(conserving: conserve)
    }

    static func background(conserving: Bool) -> ScanCPUBudget {
        ScanCPUBudget(coreFraction: conserving ? 0.125 : 0.25, burst: 0.1)
    }

    /// Tells a child that its CPU is limited from outside. Its own pacing then stands aside, and its
    /// wall-clock limits allow for the pauses. Read by `cpu_budget.rs` too.
    static let environmentKey = "QUOTABAR_CPU_GOVERNED"

    var childEnvironment: [String: String] { [Self.environmentKey: String(coreFraction)] }

    /// The fraction an outside governor enforces on this process, if any.
    static let enforcedFraction: Double? = fraction(in: ProcessInfo.processInfo.environment)

    static func fraction(in environment: [String: String]) -> Double? {
        guard let value = environment[environmentKey].flatMap(Double.init), value > 0 else { return nil }
        return min(1, max(0.1, value))
    }

    /// A wall-clock limit for work that spends part of its time paused.
    static func stretched(_ timeout: TimeInterval, by fraction: Double? = enforcedFraction) -> TimeInterval {
        fraction.map { timeout / $0 } ?? timeout
    }
}

/// Decides when a process has spent its allowance. Holds no process of its own, so the arithmetic
/// is testable without spawning anything.
struct ScanCPUMeter {
    /// Pause until there is enough to run for a moment, instead of toggling on every sample.
    private static let resumeCredit: TimeInterval = 0.01
    private static let minimumWait: TimeInterval = 0.01
    private static let maximumWait: TimeInterval = 0.05

    let budget: ScanCPUBudget
    private(set) var isPaused = false
    private var credit: TimeInterval
    private var lastUsed: TimeInterval = 0
    private var lastSample: TimeInterval

    init(budget: ScanCPUBudget, now: TimeInterval) {
        self.budget = budget
        credit = budget.burst
        lastSample = now
    }

    /// Record the total CPU seconds used so far. Returns how long to wait before the next sample.
    mutating func sample(used: TimeInterval, now: TimeInterval) -> TimeInterval {
        credit = min(budget.burst, credit + max(0, now - lastSample) * budget.coreFraction)
        credit -= max(0, used - lastUsed)
        // A child that exits can briefly vanish from the total; never charge its time twice.
        lastUsed = max(lastUsed, used)
        lastSample = now
        isPaused = credit < (isPaused ? Self.resumeCredit : 0)
        // While running, look again before several threads could overspend by much.
        let wait = isPaused
            ? (Self.resumeCredit - credit) / budget.coreFraction
            : credit / 4
        return min(Self.maximumWait, max(Self.minimumWait, wait))
    }
}

/// Holds a child process and its descendants to a `ScanCPUBudget` by pausing them when they
/// overspend. Nothing in the child has to cooperate, so a scanner that forgets to pace itself, spins
/// in a loop or starts a busy helper is limited all the same.
///
/// If QuotaBar dies while the child is paused, macOS continues and hangs up the orphaned process.
final class ScanCPUGovernor {
    private let rootPID: pid_t
    private var meter: ScanCPUMeter
    private var paused: [pid_t] = []
    var isPaused: Bool { meter.isPaused }

    init(rootPID: pid_t, budget: ScanCPUBudget) {
        self.rootPID = rootPID
        meter = ScanCPUMeter(budget: budget, now: Self.now)
    }

    /// Apply the budget and return how long to wait before calling again.
    func tick() -> TimeInterval {
        let tree = ProcessTree.pids(root: rootPID)
        let used = tree.reduce(0) { $0 + ProcessTree.cpuSeconds(of: $1) }
        let wait = meter.sample(used: used, now: Self.now)
        if meter.isPaused {
            pause(tree)
        } else {
            release()
        }
        return wait
    }

    /// Continue every paused process. Call before signalling the child to quit: a stopped process
    /// cannot act on SIGTERM.
    func release() {
        for pid in paused.reversed() { kill(pid, SIGCONT) }
        paused.removeAll()
    }

    private func pause(_ tree: [pid_t]) {
        // Parents first, so nothing new is started while its children are being paused. A helper
        // started just before is caught by the second look.
        // Repeated on every sample, even for processes already paused: macOS drops a SIGSTOP that
        // lands while a process is replacing itself (`/bin/sh` becoming `bash`), and one that slipped
        // through would otherwise run without a limit. Stopping a stopped process does nothing.
        for pid in tree + ProcessTree.pids(root: rootPID) {
            if kill(pid, SIGSTOP) == 0, !paused.contains(pid) { paused.append(pid) }
        }
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
}

/// Ends a scan worker whose app has gone: nobody is left to limit it or to read its result.
enum ScanWorkerOrphanGuard {
    nonisolated(unsafe) private static var source: (any DispatchSourceProcess)?

    @MainActor
    static func install() {
        guard ScanCPUBudget.enforcedFraction != nil, source == nil else { return }
        let parent = getppid()
        source = watch(parent) { _exit(1) }
        // The app may have quit before the watch was in place.
        if getppid() != parent || parent == 1 { _exit(1) }
    }

    /// `onExit` runs on a background queue. It must stay `@Sendable`: a plain closure written in
    /// main-actor code belongs to the main actor, and Swift traps when Dispatch runs it elsewhere.
    static func watch(_ pid: pid_t, onExit: @escaping @Sendable () -> Void) -> any DispatchSourceProcess {
        let watch = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        watch.setEventHandler(handler: onExit)
        watch.resume()
        return watch
    }
}

enum ProcessTree {
    /// The process and its living descendants, parents before children.
    static func pids(root: pid_t) -> [pid_t] {
        var tree = [root]
        var index = 0
        while index < tree.count {
            tree += children(of: tree[index]).filter { !tree.contains($0) }
            index += 1
        }
        return tree
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 64)
        while true {
            let count = Int(proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.stride)))
            guard count > 0 else { return [] }
            if count < buffer.count { return Array(buffer[..<count]) }
            buffer = [pid_t](repeating: 0, count: buffer.count * 2)
        }
    }

    /// CPU time of the process plus the children it has already reaped.
    static func cpuSeconds(of pid: pid_t) -> TimeInterval {
        var usage = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard status == 0 else { return 0 }
        let ticks = usage.ri_user_time + usage.ri_system_time
            + usage.ri_child_user_time + usage.ri_child_system_time
        return Double(ticks) * secondsPerTick
    }

    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()
}

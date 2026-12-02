import Foundation
import Darwin

/// Shares a small CPU allowance across token-history indexing and folding. A process-wide lock keeps
/// simultaneous provider scans from multiplying the allowance; work runs in short synchronous slices
/// and pauses according to process CPU time, so disk wait does not consume the CPU budget. Background
/// menu-bar ticks target 7.5% of one core; explicitly throttled full-history reads target 25% so a
/// user waiting on a refresh does not inherit the background deadline budget.
final class JSONLAccountingWorkPacer: @unchecked Sendable {
    static let shared = JSONLAccountingWorkPacer()

    // Leave margin below the 10% contract for work between paced slices and sampling variation.
    // Full-scope, explicit manual, and silent recovery for a superseded visible retry get the interactive
    // allowance; 7.5% of wall cannot finish cold corpora inside the provider deadline. Background
    // menu-bar ticks keep the original ceiling.
    static var targetCPUFraction: Double {
        ProviderRefreshContext.isManual
            || ProviderRefreshContext.scope.isFull
            || ProviderRefreshContext.accountingCPUInteractiveBudgetEnabled
            ? 0.25
            : 0.075
    }
    // A pathological work slice must not hold the shared accounting lock past one provider deadline.
    private static let maxPacingDebtNanoseconds: Int64 = 120_000_000_000
    // A longer slice avoids thousands of timer wakeups while streaming large ledgers. Oversleep is
    // carried forward as pacing credit, so the average stays near target without relying on precise
    // timer wakeups. Cancellation is still observed within 100 ms.
    private static let maxSleepSliceNanoseconds: UInt64 = 100_000_000

    private let lock = NSLock()
    /// Signed so scheduler overshoot can reduce the next slice's wait instead of accumulating delay.
    /// Access is serialized by `lock`, and negative credit is bounded to one sleep slice.
    private var pacingDebtNanoseconds: Int64 = 0

    private init() {}

    @discardableResult
    func perform<T>(enabled: Bool? = nil, _ work: () throws -> T) rethrows -> T {
        guard enabled ?? ProviderRefreshContext.accountingCPUThrottleEnabled else {
            return try work()
        }
        guard acquireLockForWork() else {
            // A cancelled refresh must not wait behind another accounting slice. Scanner closures
            // observe cancellation at their next bounded loop boundary.
            return try work()
        }
        defer { lock.unlock() }

        var previousCPU = processCPUNanoseconds()
        var previousWall = DispatchTime.now().uptimeNanoseconds
        defer {
            accountPacingInterval(previousCPU: &previousCPU, previousWall: &previousWall)

            if Task.isCancelled {
                pacingDebtNanoseconds = 0
            } else {
                while pacingDebtNanoseconds > 0 {
                    let requested = min(UInt64(pacingDebtNanoseconds), Self.maxSleepSliceNanoseconds)
                    Thread.sleep(forTimeInterval: Double(requested) / 1_000_000_000)
                    // Include limiter wakeup CPU and real scheduler delay in the same allowance.
                    accountPacingInterval(previousCPU: &previousCPU, previousWall: &previousWall)
                    if Task.isCancelled {
                        pacingDebtNanoseconds = 0
                        break
                    }
                }
            }
        }
        return try work()
    }

    private func acquireLockForWork() -> Bool {
        while !lock.try() {
            if Task.isCancelled { return false }
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard !Task.isCancelled else {
            lock.unlock()
            return false
        }
        return true
    }

    private func accountPacingInterval(previousCPU: inout UInt64, previousWall: inout UInt64) {
        let currentCPU = processCPUNanoseconds()
        let currentWall = DispatchTime.now().uptimeNanoseconds
        let cpuElapsed = currentCPU &- previousCPU
        let wallElapsed = currentWall &- previousWall
        previousCPU = currentCPU
        previousWall = currentWall

        let targetElapsedDouble = Double(cpuElapsed) / Self.targetCPUFraction
        let targetElapsed = targetElapsedDouble >= Double(Int64.max)
            ? Int64.max
            : Int64(targetElapsedDouble)
        let wallElapsedSigned = Int64(clamping: wallElapsed)
        let (adjustment, adjustmentOverflow) = targetElapsed.subtractingReportingOverflow(wallElapsedSigned)
        let safeAdjustment = adjustmentOverflow
            ? (wallElapsedSigned > 0 ? Int64.min : Int64.max)
            : adjustment
        let (debt, debtOverflow) = pacingDebtNanoseconds.addingReportingOverflow(safeAdjustment)
        let saturatedDebt = debtOverflow ? (safeAdjustment > 0 ? Int64.max : Int64.min) : debt
        pacingDebtNanoseconds = min(
            max(saturatedDebt, -Int64(Self.maxSleepSliceNanoseconds)),
            Self.maxPacingDebtNanoseconds
        )
    }

    /// Run collection folds in bounded pieces so non-JSONL aggregation and deduplication share the
    /// same process-wide CPU allowance as file parsing and cache hydration.
    @discardableResult
    func forEach<Element>(
        _ elements: [Element],
        batchSize: Int = 512,
        _ body: (Element) -> Void
    ) -> Bool {
        precondition(batchSize > 0)
        let enabled = ProviderRefreshContext.accountingCPUThrottleEnabled
        var start = 0
        while start < elements.count {
            guard !Task.isCancelled else { return false }
            let end = min(start + batchSize, elements.count)
            var completed = true
            if enabled {
                perform {
                    for index in start..<end {
                        guard !Task.isCancelled else {
                            completed = false
                            break
                        }
                        body(elements[index])
                    }
                }
            } else {
                for index in start..<end {
                    guard !Task.isCancelled else {
                        completed = false
                        break
                    }
                    body(elements[index])
                }
            }
            guard completed, !Task.isCancelled else { return false }
            start = end
        }
        return true
    }

    private func processCPUNanoseconds() -> UInt64 {
        Self.cpuNanoseconds(for: RUSAGE_SELF) + Self.cpuNanoseconds(for: RUSAGE_CHILDREN)
    }

    private static func cpuNanoseconds(for process: Int32) -> UInt64 {
        var usage = rusage()
        precondition(getrusage(process, &usage) == 0, "getrusage(\(process)) failed")
        let user = UInt64(usage.ru_utime.tv_sec) * 1_000_000_000
            + UInt64(usage.ru_utime.tv_usec) * 1_000
        let system = UInt64(usage.ru_stime.tv_sec) * 1_000_000_000
            + UInt64(usage.ru_stime.tv_usec) * 1_000
        return user + system
    }
}

/// One process-wide background parse budget. Provider scanners each keep their own local fanout cap,
/// but every actual JSONL parse also passes through this semaphore so independently bounded scanners
/// cannot multiply into a launch-time CPU/I/O spike.
private actor JSONLProcessParseBudget {
    static let shared = JSONLProcessParseBudget(limit: 2)

    private struct Waiter {
        var id: UUID
        var continuation: CheckedContinuation<Bool, Never>
    }

    private var available: Int
    private var waiters: [Waiter] = []

    init(limit: Int) {
        precondition(limit > 0)
        self.available = limit
    }

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if available > 0 {
            available -= 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(waiterID: waiterID) }
        }
    }

    func release() {
        guard !waiters.isEmpty else {
            available += 1
            return
        }
        waiters.removeFirst().continuation.resume(returning: true)
    }

    private func cancel(waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

/// A scanner-local parse budget layered on top of the process-wide budget. `limit` preserves each
/// scanner's own fanout contract while `JSONLProcessParseBudget` keeps the entire menu-bar process to
/// at most two simultaneous JSONL reads/parsers across Claude, Codex, Grok, pi, homes, and accounts.
actor JSONLParsePermitPool {
    private struct Waiter {
        var id: UUID
        var continuation: CheckedContinuation<Bool, Never>
    }

    private var available: Int
    private var waiters: [Waiter] = []

    init(limit: Int) {
        precondition(limit > 0)
        self.available = limit
    }

    func acquire() async -> Bool {
        guard await acquireLocal() else { return false }
        guard await JSONLProcessParseBudget.shared.acquire() else {
            releaseLocal()
            return false
        }
        return true
    }

    func release() async {
        await JSONLProcessParseBudget.shared.release()
        releaseLocal()
    }

    private func acquireLocal() async -> Bool {
        guard !Task.isCancelled else { return false }
        if available > 0 {
            available -= 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(waiterID: waiterID) }
        }
    }

    private func releaseLocal() {
        guard !waiters.isEmpty else {
            available += 1
            return
        }
        waiters.removeFirst().continuation.resume(returning: true)
    }

    private func cancel(waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

enum PersistentJSONLScanCaches {
    /// A one-shot CLI has no run loop to outlive the debounce, so it explicitly drains every local-log
    /// parser before returning. Scanners without pending work return immediately.
    static func flushPendingWrites() async {
        await ClaudeLogUsageScanner.flushPersistentCacheWrites()
        await CodexLogUsageScanner.flushPersistentCacheWrites()
        await CodexRouterUsageScanner.flushPersistentCacheWrites()
        await DevinTranscriptUsageScanner.flushPersistentCacheWrites()
        await MuseUsageScanner.flushPersistentCacheWrites()
        await PiUsageScanner.flushPersistentCacheWrites()
    }

    /// Flush pending disk upserts after a full provider refresh settles. Keep the small, capped Codex
    /// session tail warm across cycles; repeatedly unloading it makes the next append reparse history.
    /// Keep the larger CodexRouter parsed index warm only while the panel is open, when ledger appends
    /// can trigger immediate refreshes and repeated plist hydration would otherwise cost CPU.
    ///
    /// The Codex session tail retains at most 8,000 events. The larger Router cache is already capped
    /// too, but is only kept warm while the panel is open. Memory-budget and OS-pressure paths still
    /// release both caches.
    static func unloadAfterRefreshCycle(keepRouterItemsResident: Bool = false) async {
        await flushPendingWrites()
        // The parsed Router index and session tails are expensive caches in the same class as the
        // provider databases — a flat soft-limit unload every pass forced each ledger append to
        // re-decode them. They ride the same hysteresis ceiling so a hover near the soft limit
        // keeps them resident instead of thrashing.
        if ProcessMemoryBudget.isOverSoftUnloadCeiling {
            ProcessMemoryBudget.noteSoftLimitUnload()
            CodexLogUsageScanner.unloadSharedTailCacheItems()
            ClaudeSessionAppendCache.shared.unloadRetainedItems()
            CodexRouterUsageScanner.unloadSharedTailCacheItems()
            await CodexRouterUsageScanner.unloadSharedParsedItems()
        } else if keepRouterItemsResident {
            await CodexRouterUsageScanner.resumeSharedParsedItems()
        } else {
            CodexRouterUsageScanner.unloadSharedTailCacheItems()
            await CodexRouterUsageScanner.unloadSharedParsedItems()
        }
        // The cycle's folds grew the malloc zone for their transient parse arrays; callers hand the
        // freed pages back at the end of the chain so one free-list walk covers every unload.
        if let summary = ProcessMemoryBudget.footprintSummary() {
            let checkpoints = ProcessMemoryBudget.checkpointReliefSummary
                .map { ", checkpoints \($0)" } ?? ""
            AppLog.debug(.refresh, "post-unload footprint \(summary)\(checkpoints)")
        }
    }

    /// Call after a heavy local-log provider (Codex / Claude / OpenCode / …) finishes: unload session
    /// caches only when the process crosses its unload ceiling. These append caches are capped,
    /// and keeping them warm avoids reparsing unchanged session history between provider cards.
    static func unloadAfterHeavyProvider(providerID: String) async {
        // A scan worker's heap is reclaimed wholesale when the child exits. Keep its capped parse
        // caches warm between serialized providers instead of unloading and rebuilding them during
        // the same fold; still flush their durable increments so a later child crash loses nothing.
        let isScanWorker = ProcessInfo.processInfo.environment["QUOTABAR_IN_SCAN_WORKER"] != nil
        if isScanWorker {
            await flushPendingWrites()
        } else if ProcessMemoryBudget.isOverSoftUnloadCeiling {
            await flushPendingWrites()
            ProcessMemoryBudget.noteSoftLimitUnload()
            CodexLogUsageScanner.unloadSharedTailCacheItems()
            ClaudeSessionAppendCache.shared.unloadRetainedItems()
            // The ceiling is the one place routine paths may drop the router tail: RSS is already over
            // the re-armed budget. Prefer this over waiting for a kernel memory-pressure event.
            CodexRouterUsageScanner.unloadSharedTailCacheItems()
            await CodexRouterUsageScanner.unloadSharedParsedItems()
            if let summary = ProcessMemoryBudget.footprintSummary() {
                AppLog.info(
                    .refresh,
                    "memory soft-limit hit after \(providerID); unloaded parse caches (\(summary))"
                )
            }
        }
        // Even under budget, the provider's fold left freed scratch space on the allocator's free
        // lists. Return it every time so a quiet machine never carries the last heavy fold's peak.
        ProcessMemoryBudget.releaseAllocatorFreePages()
    }

    /// Memory-pressure / hard-limit path: flush and unload even mid-cycle (including the router tail).
    static func unloadForMemoryPressure() async {
        await flushPendingWrites()
        CodexLogUsageScanner.unloadSharedTailCacheItems()
        ClaudeSessionAppendCache.shared.unloadRetainedItems()
        CodexRouterUsageScanner.unloadSharedTailCacheItems()
        await CodexRouterUsageScanner.unloadSharedParsedItems()
        // Unloading caches only frees blocks; relief is what actually lowers the footprint the
        // kernel sees.
        ProcessMemoryBudget.releaseAllocatorFreePages()
        if let summary = ProcessMemoryBudget.footprintSummary() {
            AppLog.warn(.refresh, "memory-pressure unload complete (\(summary))")
        }
    }
}

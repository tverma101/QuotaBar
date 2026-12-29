import Foundation
import Observation

/// Keeps the latest Token Speed report across visits, so reopening the screen shows the last result
/// at once. The screen's own scans run inside its task, so leaving the screen cancels them. Once
/// Token Speed has been used, opening the popover also reads it ahead in the background, so
/// switching to the screen finds the report ready instead of waiting for a cold scan.
@MainActor
@Observable
final class GenerationSpeedStore {
    static let shared = GenerationSpeedStore()

    /// A report younger than this is shown without a new scan when the screen reopens.
    static let freshness: TimeInterval = 20
    /// Opening the popover reads ahead only past this age. The screen shows that report at once and
    /// rescans it when it opens, so reading all timing history on every popover open buys nothing.
    static let readAheadFreshness: TimeInterval = 10 * 60
    /// Set on the first visit; popover opens read ahead only for people who use Token Speed.
    static let visitedKey = "quotabar.tokenSpeed.visited"

    private(set) var report: GenerationSpeedReport? {
        // Old cards on their way out keep their own cache. Two scans can have
        // identical timestamps but different readings, even for the same source.
        didSet { analyticsCache = GenerationSpeedAnalyticsCache() }
    }
    @ObservationIgnored private(set) var analyticsCache = GenerationSpeedAnalyticsCache()
    private(set) var isLoading = false
    private(set) var didFail = false
    private(set) var refreshRequest = 0
    var focusedSection: GenerationSpeedReport.Section.ID?

    func requestRefresh() { refreshRequest &+= 1 }

    func focus(_ source: GenerationSpeedSource) { focusedSection = .standard(source) }

    private var generation = 0
    // A view is recreated when returning to Speed. Keep the acknowledgement with the
    // request so a single manual refresh cannot force another scan on every visit.
    @ObservationIgnored private var handledRefreshRequest = 0
    private var prefetchTask: Task<Void, Never>?
    private var prefetchID = 0
    /// The loading generation owned by a running read-ahead, never by a foreground load.
    private var activePrefetchGeneration: Int?
    /// Which source keys were included in the cached `report`. `nil` means all sources were scanned.
    private(set) var scannedSources: Set<String>?
    /// When the last scan began. A cancelled or failed scan fills the engine's timing caches too, so
    /// this is kept apart from `report`. Nil once those caches were released.
    private var timingCachesUsedAt: Date?
    // Loading ownership can move to a newer scan while a cancelled one is still unwinding.
    private var activeTimingScans = 0
    private var timingCacheUseID = 0
    private var releasingTimingCaches = false
    private var timingCacheRetryAt: Date?
    private static let timingCacheRetryDelay: TimeInterval = 30
    /// How many trailing days of timing the cached `report` retained.
    private(set) var scannedHistoryDays = 7

    /// Reads Token Speed in the background for people who have used it. Skipped while the kept
    /// report is fresh or a read is already running.
    func readAhead(
        defaults: UserDefaults = .standard,
        now: Date = Date(),
        requiredSources: Set<String>? = nil,
        requiredDays: Int = 7,
        delay: Duration = .milliseconds(450),
        scan: @escaping @MainActor () async throws -> GenerationSpeedReport
    ) {
        guard defaults.bool(forKey: Self.visitedKey),
              !isFresh(now, within: Self.readAheadFreshness, covering: requiredSources, days: requiredDays) else { return }
        // A quick glance at Usage should never start reading local databases. Opening
        // Speed during this delay cancels the queued work and loads immediately.
        prefetch(now: now, requiredSources: requiredSources, requiredDays: requiredDays,
                 delay: delay, scan: scan)
    }

    private func isFresh(
        _ now: Date,
        within age: TimeInterval = freshness,
        covering requiredSources: Set<String>? = nil,
        days requiredDays: Int = 7
    ) -> Bool {
        guard !didFail, let report else { return false }
        guard now.timeIntervalSince(report.scannedAt) < age else { return false }
        // Day buckets move at midnight, so a report from before midnight is stale even when young.
        guard Calendar.current.isDate(report.scannedAt, inSameDayAs: now) else { return false }
        guard requiredDays <= scannedHistoryDays else { return false }
        guard let requiredSources else { return true }
        guard let scannedSources else { return true }
        return requiredSources.isSubset(of: scannedSources)
    }

    /// Starts a background scan when the report is stale and none is already running. The screen's
    /// next `load` replaces it.
    @discardableResult
    func prefetch(
        now: Date = Date(),
        requiredSources: Set<String>? = nil,
        requiredDays: Int = 7,
        delay: Duration = .zero,
        scan: @escaping @MainActor () async throws -> GenerationSpeedReport
    ) -> Task<Void, Never>? {
        guard prefetchTask == nil, !isLoading, !isFresh(now, covering: requiredSources, days: requiredDays) else { return nil }
        prefetchID += 1
        let id = prefetchID
        let task = Task { [weak self] in
            guard let self else { return }
            // A cancelled read must not clear a newer one started after it.
            defer {
                if self.prefetchID == id { self.prefetchTask = nil }
            }
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            // A close (or foreground load) may cancel a task while it is still queued.
            // It must not claim a scan generation or start any local reads in that case.
            guard self.prefetchID == id, !Task.isCancelled else { return }
            await self.run(sources: requiredSources, days: requiredDays, now: now, prefetchOwnerID: id, scan: scan)
        }
        prefetchTask = task
        return task
    }

    /// Stops a background read that is no longer needed: the popover closed, or the screen reads itself.
    func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchID += 1
        // Release only the cancelled read-ahead's loading ownership. The old task may
        // still be finishing a local read, but a quick reopen can start a new read now.
        if let activePrefetchGeneration, generation == activePrefetchGeneration {
            generation += 1
            self.activePrefetchGeneration = nil
            isLoading = false
        }
    }

    /// Panel-close cleanup: stops a Token Speed read-ahead that started when the popover opened and
    /// drops the bulky per-response chart points once the report is old enough that the next popover
    /// open reads it again anyway, so freeing them never causes an extra scan. Totals and model rows
    /// stay, so the screen still shows a summary at once. Call only while the panel is closed.
    /// SwiftUI `.onChange` cannot own the cancellation: `hidePanel` flips `popoverShown` and replaces
    /// the hosting root in the same runloop, so the view may unmount without receiving it.
    func releaseStaleChartPoints(now: Date = Date()) {
        cancelPrefetch()
        analyticsCache.removeAll()
        guard var report, now.timeIntervalSince(report.scannedAt) >= Self.readAheadFreshness,
              report.hasChartPoints else { return }
        report.removeChartPoints()
        self.report = report
    }

    func load(
        force: Bool,
        now: Date = Date(),
        requiredSources: Set<String>? = nil,
        requiredDays: Int = 7,
        scan: @MainActor () async throws -> GenerationSpeedReport
    ) async {
        // A foreground view task can be cancelled before this MainActor call is scheduled.
        // It must not cancel a read-ahead belonging to the newly reopened panel.
        guard !Task.isCancelled else { return }
        // A read-ahead is deliberately slow. Files it finished stay cached, so starting over at full
        // speed is quicker than waiting for it.
        cancelPrefetch()
        let requested = refreshRequest != handledRefreshRequest
        handledRefreshRequest = refreshRequest
        if !force, !requested, isFresh(now, covering: requiredSources, days: requiredDays) { return }
        await run(sources: requiredSources, days: requiredDays, now: now, scan: scan)
    }

    /// Called on the regular refresh loop, not the history-accounting worker. A manual-history
    /// user can read Token Speed too. No extra provider work or timer is needed.
    @discardableResult
    func maintainIdleTimingCaches(
        panelIsClosed: Bool,
        now: Date = Date(),
        unload: @MainActor () async -> Bool
    ) async -> Bool {
        guard panelIsClosed else { return false }
        releaseStaleChartPoints(now: now)
        guard activeTimingScans == 0, !releasingTimingCaches, let usedAt = timingCachesUsedAt,
              now.timeIntervalSince(usedAt) >= Self.readAheadFreshness,
              timingCacheRetryAt.map({ now >= $0 }) ?? true else { return false }
        let use = timingCacheUseID
        releasingTimingCaches = true
        defer { releasingTimingCaches = false }
        let released = await unload()
        // A scan started during the asynchronous engine call belongs to a newer use. Never let
        // an acknowledgement for the old cache consume that scan's eventual cleanup.
        guard timingCacheUseID == use else { return false }
        if released {
            timingCachesUsedAt = nil
            timingCacheRetryAt = nil
        } else {
            // Busy scanners or a failed call can be retried on a later regular refresh. Avoid
            // repeated requests when several wakes coalesce.
            timingCacheRetryAt = now.addingTimeInterval(Self.timingCacheRetryDelay)
        }
        return released
    }

    private func run(
        sources: Set<String>?,
        days: Int,
        now: Date,
        prefetchOwnerID: Int? = nil,
        scan: @MainActor () async throws -> GenerationSpeedReport
    ) async {
        guard !Task.isCancelled,
              prefetchOwnerID == nil || prefetchOwnerID == prefetchID else { return }
        timingCachesUsedAt = now
        timingCacheUseID &+= 1
        timingCacheRetryAt = nil
        activeTimingScans += 1
        defer { activeTimingScans -= 1 }
        generation += 1
        let current = generation
        activePrefetchGeneration = prefetchOwnerID == nil ? nil : current
        isLoading = true
        defer {
            if generation == current {
                activePrefetchGeneration = nil
                isLoading = false
            }
        }
        do {
            let updated = try await scan()
            try Task.checkCancellation()
            // A newer scan (⌘R during a background read) owns the result.
            guard generation == current else { return }
            for source in GenerationSpeedSource.allCases where updated[source].issue == .unavailable {
                AppLog.error(.refresh, "\(source.rawValue) TPS timing could not be read completely")
            }
            report = updated
            scannedSources = sources
            scannedHistoryDays = max(7, days)
            didFail = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == current else { return }
            AppLog.error(.refresh, "Could not read local TPS: \(error)")
            didFail = true
        }
    }
}

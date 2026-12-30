import Foundation
import XCTest
@testable import QuotaBar

@MainActor
final class GenerationSpeedStoreTests: XCTestCase {
    /// A fixed local-noon date keeps the same-day freshness guard deterministic near midnight.
    private static func fixedNoon() -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12))!
    }

    private func report(scannedAt: Date, tokens: Double = 100) -> GenerationSpeedReport {
        var report = GenerationSpeedReport()
        report.opencode.today = GenerationSpeedTotals(tokens: tokens, seconds: 1, samples: 1)
        report.scannedAt = scannedAt
        return report
    }

    func testReopeningReusesAFreshReportAndRefreshForcesANewScan() async {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        var scans = 0
        let scan: @MainActor () async throws -> GenerationSpeedReport = {
            scans += 1
            return self.report(scannedAt: now, tokens: Double(scans) * 100)
        }

        await store.load(force: false, now: now, scan: scan)
        await store.load(force: false, now: now.addingTimeInterval(5), scan: scan)
        XCTAssertEqual(scans, 1, "a fresh kept report is shown without another scan")

        await store.load(force: true, now: now.addingTimeInterval(6), scan: scan)
        XCTAssertEqual(scans, 2)
        XCTAssertEqual(store.report?.opencode.today.tokens, 200)

        await store.load(force: false, now: now.addingTimeInterval(GenerationSpeedStore.freshness + 1), scan: scan)
        XCTAssertEqual(scans, 3, "a stale report is read again")
    }

    func testFailedScanKeepsThePreviousReport() async {
        struct Failure: Error {}
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        await store.load(force: false, now: now) { self.report(scannedAt: now) }
        await store.load(force: true, now: now) { throw Failure() }
        XCTAssertTrue(store.didFail)
        XCTAssertEqual(store.report?.opencode.today.tokens, 100)
    }

    func testReadAheadWaitsForSomeoneWhoHasUsedTokenSpeed() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = GenerationSpeedStore()
        var scans = 0
        let now = Self.fixedNoon()
        store.readAhead(defaults: defaults, now: now) {
            scans += 1
            return self.report(scannedAt: now)
        }
        await store.load(force: false, now: now) { self.report(scannedAt: now) }
        XCTAssertEqual(scans, 0)

        defaults.set(true, forKey: GenerationSpeedStore.visitedKey)
        let stale = GenerationSpeedStore()
        let read = expectation(description: "read ahead")
        stale.readAhead(defaults: defaults, now: now, delay: .zero) {
            read.fulfill()
            return self.report(scannedAt: now)
        }
        await fulfillment(of: [read], timeout: TestLimit.hang)
    }

    /// `StatusItemController.hidePanel` flips `popoverShown` and replaces the hosting root with
    /// `EmptyView` in the same runloop, so SwiftUI never delivers DashboardView's `.onChange(false)`.
    /// The close hook must cancel a read-ahead started when the popover opened.
    func testPanelCloseHookCancelsAnInFlightReadAhead() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(true, forKey: GenerationSpeedStore.visitedKey)
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let started = expectation(description: "read ahead started")
        let stopped = expectation(description: "read ahead cancelled on panel close")
        store.readAhead(defaults: defaults, now: now, delay: .zero) {
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                stopped.fulfill()
                throw error
            }
            return self.report(scannedAt: now)
        }
        await fulfillment(of: [started], timeout: TestLimit.hang)

        // The same generation-speed call the panel-close hook makes.
        store.releaseStaleChartPoints(now: now)

        await fulfillment(of: [stopped], timeout: TestLimit.hang)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.didFail)
    }

    func testClosingQueuedReadAheadCannotStartOrDisplaceForegroundScan() async throws {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        var queuedReads = 0
        let queued = try XCTUnwrap(store.prefetch(now: now) {
            queuedReads += 1
            return self.report(scannedAt: now, tokens: 1)
        })

        // No actor suspension between scheduling and closing: this task is still queued.
        store.releaseStaleChartPoints(now: now)
        await store.load(force: true, now: now) {
            // Wait for the cancelled task to finish while the foreground owns the generation.
            // If it incorrectly claims ownership, this foreground result is discarded.
            await queued.value
            return self.report(scannedAt: now, tokens: 200)
        }
        XCTAssertEqual(queuedReads, 0)
        XCTAssertEqual(store.report?.opencode.today.tokens, 200)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.didFail)
    }

    func testQuickReopenStartsReadAheadWhileCancelledReadFinishes() async throws {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let oldStarted = expectation(description: "old read ahead started")
        let newStarted = expectation(description: "new read ahead started")
        var oldReply: CheckedContinuation<GenerationSpeedReport, Never>?
        var newReply: CheckedContinuation<GenerationSpeedReport, Never>?
        // Release any suspended fixture even if an assertion or unwrap fails.
        defer {
            oldReply?.resume(returning: report(scannedAt: now, tokens: 1))
            newReply?.resume(returning: report(scannedAt: now, tokens: 200))
        }
        let old = try XCTUnwrap(store.prefetch(now: now) {
            await withCheckedContinuation { continuation in
                oldReply = continuation
                oldStarted.fulfill()
            }
        })
        await fulfillment(of: [oldStarted], timeout: TestLimit.hang)

        store.releaseStaleChartPoints(now: now)
        XCTAssertFalse(store.isLoading, "closing releases cancelled read-ahead loading ownership")
        // Simulate reopening before the old blocking read observes cancellation.
        let new = try XCTUnwrap(store.prefetch(now: now) {
            await withCheckedContinuation { continuation in
                newReply = continuation
                newStarted.fulfill()
            }
        })
        await fulfillment(of: [newStarted], timeout: TestLimit.hang)
        XCTAssertTrue(store.isLoading)

        let cancelledReply = try XCTUnwrap(oldReply)
        oldReply = nil
        cancelledReply.resume(returning: report(scannedAt: now, tokens: 1))
        await old.value
        XCTAssertTrue(store.isLoading, "old completion must not clear the new loading owner")
        XCTAssertNil(store.report, "a cancelled report must not be published")
        XCTAssertNil(store.prefetch(now: now) {
            XCTFail("the old completion cleared the new read-ahead task")
            return self.report(scannedAt: now)
        })

        let resumedReply = try XCTUnwrap(newReply)
        newReply = nil
        resumedReply.resume(returning: report(scannedAt: now, tokens: 200))
        await new.value
        XCTAssertEqual(store.report?.opencode.today.tokens, 200)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.didFail)
    }

    func testCancelledQueuedReadAheadDoesNotMarkTimingCachesUsed() async throws {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let queued = try XCTUnwrap(store.prefetch(now: now) {
            XCTFail("cancelled read-ahead must not begin reading")
            return self.report(scannedAt: now)
        })
        store.releaseStaleChartPoints(now: now)
        await queued.value

        let released = await store.maintainIdleTimingCaches(
            panelIsClosed: true, now: now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness)
        ) {
            XCTFail("a cancelled queued read cannot establish a timing-cache use")
            return true
        }
        XCTAssertFalse(released)
        XCTAssertFalse(store.isLoading)
    }

    func testIdleMaintenanceWaitsForCancelledReadAheadAfterQuickReopen() async throws {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let reopened = now.addingTimeInterval(1)
        let idle = reopened.addingTimeInterval(GenerationSpeedStore.readAheadFreshness)
        let started = expectation(description: "old read ahead started")
        var oldReply: CheckedContinuation<GenerationSpeedReport, Never>?
        // Model a blocking underlying read that does not complete upon Task cancellation.
        defer { oldReply?.resume(returning: report(scannedAt: now, tokens: 1)) }
        let old = try XCTUnwrap(store.prefetch(now: now) {
            await withCheckedContinuation { continuation in
                oldReply = continuation
                started.fulfill()
            }
        })
        await fulfillment(of: [started], timeout: TestLimit.hang)
        store.releaseStaleChartPoints(now: now)
        XCTAssertFalse(store.isLoading)

        let fresh = try XCTUnwrap(store.prefetch(now: reopened) {
            self.report(scannedAt: reopened, tokens: 200)
        })
        await fresh.value
        XCTAssertEqual(store.report?.opencode.today.tokens, 200)
        XCTAssertFalse(store.isLoading)

        let busy = await store.maintainIdleTimingCaches(panelIsClosed: true, now: idle) {
            XCTFail("the cancelled read-ahead still has a physical scan in progress")
            return true
        }
        XCTAssertFalse(busy)

        let reply = try XCTUnwrap(oldReply)
        oldReply = nil
        reply.resume(returning: report(scannedAt: now, tokens: 1))
        await old.value
        XCTAssertEqual(store.report?.opencode.today.tokens, 200)
        let released = await store.maintainIdleTimingCaches(panelIsClosed: true, now: idle) { true }
        XCTAssertTrue(released)
    }

    func testReadAheadCloseHookDoesNotClearForegroundLoadingOwner() async throws {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let started = expectation(description: "foreground read started")
        var reply: CheckedContinuation<GenerationSpeedReport, Never>?
        defer { reply?.resume(returning: report(scannedAt: now, tokens: 200)) }
        let foreground = Task { @MainActor in
            await store.load(force: true, now: now) {
                await withCheckedContinuation { continuation in
                    reply = continuation
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: TestLimit.hang)
        store.releaseStaleChartPoints(now: now)
        XCTAssertTrue(store.isLoading, "only the read-ahead has its ownership released")

        let result = try XCTUnwrap(reply)
        reply = nil
        result.resume(returning: report(scannedAt: now, tokens: 200))
        await foreground.value
        XCTAssertEqual(store.report?.opencode.today.tokens, 200)
        XCTAssertFalse(store.isLoading)
    }

    func testCancelledQueuedForegroundCannotCancelNewReadAhead() async throws {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let started = expectation(description: "new read ahead started")
        var reply: CheckedContinuation<GenerationSpeedReport, Never>?
        defer { reply?.resume(returning: report(scannedAt: now, tokens: 200)) }

        // Queue the old foreground and cancel it before yielding the MainActor.
        let oldForeground = Task { @MainActor in
            await store.load(force: true, now: now) {
                XCTFail("cancelled foreground must not begin reading")
                return self.report(scannedAt: now, tokens: 1)
            }
        }
        oldForeground.cancel()
        let new = try XCTUnwrap(store.prefetch(now: now) {
            // Keep the new task alive until the old foreground has finished, regardless of
            // which one the MainActor schedules first.
            await withCheckedContinuation { continuation in
                reply = continuation
                started.fulfill()
            }
        })
        await oldForeground.value
        XCTAssertFalse(new.isCancelled, "old foreground must not cancel a newly reopened read-ahead")
        guard !new.isCancelled else { return }

        await fulfillment(of: [started], timeout: TestLimit.hang)
        XCTAssertTrue(store.isLoading)
        let result = try XCTUnwrap(reply)
        reply = nil
        result.resume(returning: report(scannedAt: now, tokens: 200))
        await new.value
        XCTAssertEqual(store.report?.opencode.today.tokens, 200)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.didFail)
    }

    func testOpeningTheScreenReplacesASlowReadAhead() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(true, forKey: GenerationSpeedStore.visitedKey)
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let started = expectation(description: "read ahead started")
        let stopped = expectation(description: "read ahead cancelled")
        store.readAhead(defaults: defaults, now: now, delay: .zero) {
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                stopped.fulfill()
                throw error
            }
            return self.report(scannedAt: now)
        }
        await fulfillment(of: [started], timeout: TestLimit.hang)
        await store.load(force: false, now: now) { self.report(scannedAt: now) }
        XCTAssertEqual(store.report?.scannedAt, now)
        await fulfillment(of: [stopped], timeout: TestLimit.hang)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.didFail)
    }

    func testReopeningThePopoverKeepsARecentReportWithoutRescanning() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(true, forKey: GenerationSpeedStore.visitedKey)
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        await store.load(force: false, now: now) { self.report(scannedAt: now) }

        store.readAhead(defaults: defaults, now: now.addingTimeInterval(GenerationSpeedStore.freshness + 60)) {
            XCTFail("a popover open rescanned a recent report")
            return self.report(scannedAt: now)
        }
        let read = expectation(description: "an old report is read ahead")
        store.readAhead(defaults: defaults, now: now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness + 1), delay: .zero) {
            read.fulfill()
            return self.report(scannedAt: now)
        }
        await fulfillment(of: [read], timeout: TestLimit.hang)
    }

    func testFreebuffModelDisplayNamesPreserveDistinctKeys() {
        var reading = GenerationSpeedReading()
        reading.models.week = [
            "m-1": GenerationSpeedTotals(tokens: 100, seconds: 1, samples: 1),
            "m-2": GenerationSpeedTotals(tokens: 300, seconds: 2, samples: 2),
            "": GenerationSpeedTotals(tokens: 5, seconds: 1, samples: 1),
            "\tm-1": GenerationSpeedTotals(tokens: 7, seconds: 1, samples: 1),
        ]
        let renamed = reading.withModelDisplayNames { ["m-1": "Fast", "m-2": "Fast"][$0] }
        XCTAssertEqual(renamed.models.week, reading.models.week)
        let rows = renamed.models(for: .week)
        XCTAssertEqual(rows.filter { $0.name == "Fast" }.count, 3)
        XCTAssertEqual(rows.first(where: \.isRequested)?.totals.tokens, 7)
        XCTAssertEqual(rows.first(where: { $0.reportedName == nil })?.totals.tokens, 5)
    }

    func testVisibleSectionsExplainEveryEnabledProviderInDashboardOrder() {
        var report = GenerationSpeedReport()
        report.freebuff.today = GenerationSpeedTotals(tokens: 100, seconds: 1, samples: 1)
        report.codex.week = GenerationSpeedTotals(tokens: 200, seconds: 2, samples: 2)
        report.zcode.issue = .unavailable
        report.pi.today = GenerationSpeedTotals(tokens: 50, seconds: 1, samples: 1)

        let providers: [(String, String)] = [
            ("freebuff", "Freebuff"), ("codex@work", "Work Codex"), ("cursor", "Cursor"),
            ("codex@personal", "Personal Codex"), ("zai", "Z.ai"), ("claude", "Claude"),
            ("grok", "Grok")
        ]
        let sections = GenerationSpeedReport.visibleSections(
            for: report,
            providers: providers.map { Provider(id: $0.0, displayName: $0.1, icon: .providerMark($0.0)) },
            enabledProviderIDs: Set(providers.map(\.0)).subtracting(["grok"])
        )
        XCTAssertEqual(sections.map(\.title), ["Freebuff", "Codex", "Grok Build", "ZCode", "Claude", "Pi"])
        XCTAssertNil(sections[2].reading?.issue)
        XCTAssertEqual(sections[3].reading?.issue, .unavailable)
        XCTAssertNil(sections[4].reading?.issue)
        XCTAssertFalse(sections[4].reading?.hasAnySamples ?? true)
        XCTAssertEqual(sections[1].dashboardProviderID, "codex")

        XCTAssertEqual(
            GenerationSpeedReport.enabledSourceKeys(for: ["codex@work", "zai", "cursor"], includePi: true),
            ["codex", "cursor", "pi", "zcode"]
        )
        XCTAssertEqual(GenerationSpeedReport.enabledSourceKeys(for: ["cursor"], includePi: false), ["cursor"])

        var pointsOnly = GenerationSpeedReading()
        pointsOnly.points = [.init(finishedMs: 0, durationMs: 1_000, outputTokens: 10, model: 0)]
        XCTAssertTrue(pointsOnly.hasAnySamples)
    }

    func testReceiptsRespectProviderEnablementAndDoNotInflateNativeTiming() throws {
        func receipts(_ id: String, name: String, tokens: Double) -> GenerationSpeedReport.CustomProvider {
            var reading = GenerationSpeedReading()
            if tokens > 0 {
                reading.today = GenerationSpeedTotals(tokens: tokens, seconds: 1, samples: 1)
            }
            return GenerationSpeedReport.CustomProvider(
                provider: .init(id: id, name: name, subscriptions: ["proxy"]),
                reading: reading, subscriptionReadings: ["proxy": reading]
            )
        }
        var report = GenerationSpeedReport()
        report.freebuff.today = GenerationSpeedTotals(tokens: 100, seconds: 1, samples: 1)
        report.opencode.issue = .unsupported
        report.customProviders = [
            receipts("freebuff", name: "Hosted Freebuff", tokens: 200),
            receipts("cursor", name: "Cursor Receipts", tokens: 90),
            receipts("opencode", name: "Older OpenCode", tokens: 120),
            receipts("grok", name: "Grok Receipts", tokens: 90),
            receipts("custom-models", name: "Custom Models", tokens: 0)
        ]
        let providers = ["Freebuff", "Cursor", "OpenCode", "Grok", "Devin"].map {
            Provider(id: $0.lowercased(), displayName: $0, icon: .providerMark($0.lowercased()))
        }
        let sections = GenerationSpeedReport.visibleSections(
            for: report, providers: providers, enabledProviderIDs: ["freebuff", "cursor", "opencode"]
        )
        XCTAssertEqual(sections.map(\.title), ["Freebuff", "Freebuff Receipts", "Grok Build", "OpenCode", "Custom Models"])
        XCTAssertEqual(sections.map { $0.reading?.today.tokens }, [100, 200, 90, 120, 0])
        XCTAssertEqual(sections[2].dashboardProviderID, "cursor")

        let data = try GenerationSpeedDiagnostics.encode(report, providers: providers)
        let diagnostic = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let coverage = try XCTUnwrap(diagnostic["providerCoverage"] as? [String: [String: String]])
        XCTAssertEqual(coverage["freebuff"]?["nativeSource"], "Freebuff")
        XCTAssertEqual(coverage["cursor"]?["receiptProviderID"], "cursor")
        XCTAssertEqual(coverage["cursor"]?["receiptTargetID"], "cursor")
        XCTAssertEqual(coverage["cursor"]?["status"], "measured")
        XCTAssertEqual(coverage["devin"]?["nativeSource"], "Devin")
        XCTAssertEqual(coverage["devin"]?["status"], "noTimedResponses")
        XCTAssertNotNil(diagnostic["Freebuff"])
        XCTAssertNotNil(diagnostic["customProviders"])
    }

    func testAMidnightCrossingReportIsNotFresh() async throws {
        let calendar = Calendar.current
        var components = calendar.dateComponents([.year, .month, .day], from: Date())
        components.hour = 23
        components.minute = 59
        components.second = 55
        let late = try XCTUnwrap(calendar.date(from: components))
        let after = late.addingTimeInterval(10)
        XCTAssertFalse(calendar.isDate(late, inSameDayAs: after), "the fixture must cross midnight")

        let store = GenerationSpeedStore()
        var scans = 0
        let scan: @MainActor () async throws -> GenerationSpeedReport = {
            scans += 1
            return self.report(scannedAt: late)
        }
        await store.load(force: false, now: late, scan: scan)
        XCTAssertEqual(scans, 1)
        // Ten seconds later the age check alone would reuse it, but the day buckets moved.
        await store.load(force: false, now: after, scan: scan)
        XCTAssertEqual(scans, 2)
    }

    func testClosedPanelCleanupDropsOnlyChartPointsThatWouldBeReadAgain() async {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        var scans = 0
        let scan: @MainActor () async throws -> GenerationSpeedReport = {
            scans += 1
            var report = self.report(scannedAt: now, tokens: Double(scans) * 100)
            report.opencode.points = [.init(finishedMs: 1, durationMs: 1_000, outputTokens: 10, model: 0)]
            report.opencode.pointModels = ["m"]
            var custom = GenerationSpeedReading()
            custom.points = report.opencode.points
            report.customProviders = [.init(
                provider: .init(id: "custom", name: "Custom", subscriptions: ["sub"]),
                reading: custom,
                subscriptionReadings: ["sub": custom]
            )]
            return report
        }

        await store.load(force: false, now: now, scan: scan)
        XCTAssertEqual(store.report?.opencode.points?.count, 1)

        store.releaseStaleChartPoints(now: now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness - 1))
        XCTAssertEqual(store.report?.opencode.points?.count, 1, "a reusable report keeps its chart")

        let later = now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness)
        store.releaseStaleChartPoints(now: later)
        XCTAssertNil(store.report?.opencode.points)
        XCTAssertNil(store.report?.opencode.pointModels)
        XCTAssertNil(store.report?.customProviders.first?.reading.points)
        XCTAssertNil(store.report?.customProviders.first?.subscriptionReadings["sub"]?.points)
        XCTAssertEqual(store.report?.opencode.today.tokens, 100, "totals stay for the next first paint")

        // The next popover open reads ahead as usual, which brings the chart back.
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(true, forKey: GenerationSpeedStore.visitedKey)
        let read = expectation(description: "read ahead")
        store.readAhead(defaults: defaults, now: later, delay: .zero) {
            read.fulfill()
            return try await scan()
        }
        await fulfillment(of: [read], timeout: TestLimit.hang)
        XCTAssertEqual(scans, 2)
    }

    func testClosedPanelMaintenanceRetriesFailedUnloadWithoutAccounting() async {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let idle = now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness)
        var attempts = 0
        var succeeded = false
        let unload: @MainActor () async -> Bool = {
            attempts += 1
            return succeeded
        }
        // The closed-panel maintenance call is independent of any accounting request.
        await store.maintainIdleTimingCaches(panelIsClosed: true, now: idle, unload: unload)
        XCTAssertEqual(attempts, 0, "nothing was read")

        // A failed read may still have filled part of the engine's caches.
        await store.load(force: false, now: now) { throw CocoaError(.fileReadUnknown) }
        await store.maintainIdleTimingCaches(
            panelIsClosed: true, now: idle.addingTimeInterval(-1), unload: unload
        )
        await store.maintainIdleTimingCaches(panelIsClosed: false, now: idle, unload: unload)
        XCTAssertEqual(attempts, 0, "not idle, or the panel is open")

        await store.maintainIdleTimingCaches(panelIsClosed: true, now: idle, unload: unload)
        XCTAssertEqual(attempts, 1)
        succeeded = true
        await store.maintainIdleTimingCaches(
            panelIsClosed: true, now: idle.addingTimeInterval(1), unload: unload
        )
        XCTAssertEqual(attempts, 1, "busy or failed attempts do not spin on coalesced wakes")
        let retried = await store.maintainIdleTimingCaches(
            panelIsClosed: true, now: idle.addingTimeInterval(30), unload: unload
        )
        XCTAssertTrue(retried)
        XCTAssertEqual(attempts, 2)
        await store.maintainIdleTimingCaches(
            panelIsClosed: true, now: idle.addingTimeInterval(60), unload: unload
        )
        XCTAssertEqual(attempts, 2, "only acknowledged release consumes the use")
    }

    func testIdleAcknowledgementCannotConsumeAScanStartedDuringUnload() async {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let idle = now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness)
        await store.load(force: true, now: now) { self.report(scannedAt: now) }

        var attempts = 0
        let stale = await store.maintainIdleTimingCaches(panelIsClosed: true, now: idle) {
            attempts += 1
            // Represents reopening and scanning while the engine acknowledgement suspends.
            await store.load(force: true, now: idle) { self.report(scannedAt: idle) }
            return true
        }
        XCTAssertFalse(stale, "the acknowledgement belongs to the previous use")
        let fresh = await store.maintainIdleTimingCaches(
            panelIsClosed: true, now: idle.addingTimeInterval(GenerationSpeedStore.readAheadFreshness)
        ) {
            attempts += 1
            return true
        }
        XCTAssertTrue(fresh)
        XCTAssertEqual(attempts, 2)
    }

    func testIdleMaintenanceWaitsForSupersededPhysicalScanToFinish() async {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        let idle = now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness)
        var continuation: CheckedContinuation<Void, Never>?
        let started = expectation(description: "initial scan owns a physical read")
        let old = Task { @MainActor in
            await store.load(force: true, now: now) {
                await withCheckedContinuation {
                    continuation = $0
                    started.fulfill()
                }
                return self.report(scannedAt: now)
            }
        }
        await fulfillment(of: [started], timeout: TestLimit.hang)
        guard let continuation else {
            old.cancel()
            XCTFail("the original scan did not start")
            return
        }
        await store.load(force: true, now: now) { self.report(scannedAt: now) }
        XCTAssertFalse(store.isLoading, "the newest visible scan finished")
        old.cancel()
        let busy = await store.maintainIdleTimingCaches(panelIsClosed: true, now: idle) {
            XCTFail("the older physical scan still has live rows")
            return true
        }
        XCTAssertFalse(busy)
        continuation.resume()
        await old.value
        let released = await store.maintainIdleTimingCaches(panelIsClosed: true, now: idle) { true }
        XCTAssertTrue(released)
    }

    func testStoreRescansWhenNewSourceIsEnabledButNotWhenSourceIsRemoved() async {
        let store = GenerationSpeedStore()
        let now = Self.fixedNoon()
        var scans = 0
        let scan: @MainActor () async throws -> GenerationSpeedReport = {
            scans += 1
            return self.report(scannedAt: now, tokens: Double(scans) * 100)
        }

        await store.load(force: false, now: now, requiredSources: ["claude", "codex"], scan: scan)
        XCTAssertEqual(scans, 1)

        // Removing a source keeps the cached report without rescanning.
        await store.load(force: false, now: now.addingTimeInterval(2), requiredSources: ["claude"], scan: scan)
        XCTAssertEqual(scans, 1)

        // Enabling a previously unscanned source triggers a fresh scan.
        await store.load(force: false, now: now.addingTimeInterval(3), requiredSources: ["claude", "freebuff"], scan: scan)
        XCTAssertEqual(scans, 2)
    }
}

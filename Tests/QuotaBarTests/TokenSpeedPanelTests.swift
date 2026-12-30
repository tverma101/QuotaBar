import Foundation
import XCTest
@testable import QuotaBar

@MainActor
final class TokenSpeedPanelTests: XCTestCase {
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12))!

    func testAnalyticsFollowReportIdentityAndReleaseWhenPanelCloses() async throws {
        let store = GenerationSpeedStore()
        func refresh(tokens: Double) async {
            await store.load(force: true, now: now) {
                var report = GenerationSpeedReport()
                report.scannedAt = self.now
                report.codex.today = .init(tokens: tokens, seconds: 2, samples: 1)
                return report
            }
        }
        func rate() throws -> Double? {
            let report = try XCTUnwrap(store.report)
            return store.analyticsCache.analytics(
                for: .standard(.codex), reading: report.codex, selection: .init(preset: .today), now: report.scannedAt
            ).rate
        }
        await refresh(tokens: 42)
        let first = store.analyticsCache
        XCTAssertEqual(try rate(), 21)
        XCTAssertEqual(try rate(), 21)
        XCTAssertEqual(first.computationCount, 1)
        await refresh(tokens: 100)
        XCTAssertFalse(first === store.analyticsCache, "A scan may replace readings at the same timestamp")
        XCTAssertEqual(try rate(), 50)
        let second = store.analyticsCache
        store.releaseStaleChartPoints(now: now)
        XCTAssertEqual(try rate(), 50)
        XCTAssertEqual(second.computationCount, 2, "Closing releases curves even when the report is fresh")
    }

    func testEditingPresetsBoundsDerivedPeriodsPerSource() {
        let cache = GenerationSpeedAnalyticsCache()
        func show(_ days: Int) {
            _ = cache.analytics(
                for: .standard(.codex), reading: GenerationSpeedReading(),
                selection: .init(preset: .custom, customDays: days), now: now
            )
        }
        [2, 3, 4, 2, 3, 4].forEach(show)
        XCTAssertEqual(cache.computationCount, 3)
        show(5)
        show(2)
        XCTAssertEqual(cache.computationCount, 5)
    }

    func testCustomPeriodRequiresValidTimedPointsWithinItsOwnRange() {
        let period = SpendPeriodSettings.Selection(preset: .custom, customDays: 2)
        var reading = GenerationSpeedReading()
        reading.week = .init(tokens: 32, seconds: 2, samples: 1)
        XCTAssertFalse(period.hasSamples(in: reading, now: now))
        let end = Int64(now.timeIntervalSince1970 * 1_000)
        reading.points = [
            .init(finishedMs: end, durationMs: 0, outputTokens: 32, model: 0),
            .init(finishedMs: end, durationMs: 100, outputTokens: 0, model: 0),
            .init(finishedMs: end - 259_200_000, durationMs: 2000, outputTokens: 32, model: 0)
        ]
        XCTAssertFalse(period.hasSamples(in: reading, now: now))
        reading.points?.append(.init(finishedMs: end, durationMs: 2000, outputTokens: 32, model: 0))
        XCTAssertTrue(period.hasSamples(in: reading, now: now))
        XCTAssertEqual(GenerationSpeedAnalytics(reading: reading, selection: period, now: now).totals.samples, 1)
    }

    func testManualRefreshIsConsumedOnceAcrossScreenVisits() async {
        let store = GenerationSpeedStore()
        var scans = 0
        let scan: @MainActor () async throws -> GenerationSpeedReport = {
            scans += 1
            var report = GenerationSpeedReport()
            report.scannedAt = self.now
            return report
        }
        await store.load(force: false, now: now, scan: scan)
        store.requestRefresh()
        await store.load(force: false, now: now, scan: scan)
        XCTAssertEqual(scans, 2, "A manual request must bypass the freshness window")
        await store.load(force: false, now: now, scan: scan)
        XCTAssertEqual(scans, 2, "Recreating the screen must not replay a handled request")
        store.requestRefresh()
        await store.load(force: false, now: now, scan: scan)
        XCTAssertEqual(scans, 3)
    }

    func testDismissingOrOpeningSpeedDuringReadAheadDelayStartsNoBackgroundReads() async throws {
        let store = GenerationSpeedStore()
        var backgroundReads = 0
        var foregroundReads = 0
        for openSpeed in [false, true] {
            let pending = try XCTUnwrap(store.prefetch(now: now, delay: .seconds(60)) {
                backgroundReads += 1
                return GenerationSpeedReport()
            })
            await Task.yield()
            XCTAssertFalse(store.isLoading)
            if openSpeed {
                await store.load(force: false, now: now) {
                    foregroundReads += 1
                    return GenerationSpeedReport()
                }
            } else {
                store.releaseStaleChartPoints(now: now)
            }
            await pending.value
            XCTAssertFalse(store.isLoading)
            XCTAssertFalse(store.didFail)
            XCTAssertEqual(backgroundReads, 0)
        }
        XCTAssertEqual(foregroundReads, 1)
    }

    func testCapyWindowIncludesRepliesFinishingOnEitherBoundaryAndExcludesOldLedgerRows() {
        let window = GenerationSpeedScanWindow(now: now, calendar: .current, historyDays: 30)
        func call(ending end: Int64) -> GenerationSpeedCall? {
            let receipt = CapyLocalHistory.Receipt(
                id: "test", date: Date(timeIntervalSince1970: Double(end - 2_000) / 1_000),
                model: "test", input: 1, cacheRead: 2, cacheWrite: 3, output: 4, durationMs: 2_000
            )
            return GenerationSpeedCall(receipt, in: window)
        }
        XCTAssertNil(call(ending: window.historyMs - 1_000))
        XCTAssertEqual(call(ending: window.historyMs)?.finishedMs, window.historyMs)
        XCTAssertEqual(call(ending: window.weekMs)?.output, 4)
        XCTAssertEqual(call(ending: window.nowMs)?.finishedMs, window.nowMs)
        XCTAssertNil(call(ending: window.nowMs + 1_000))
    }
}

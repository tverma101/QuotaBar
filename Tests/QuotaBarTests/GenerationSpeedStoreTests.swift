import Foundation
import XCTest
@testable import QuotaBar

@MainActor
final class GenerationSpeedStoreTests: XCTestCase {
    private func report(scannedAt: Date, tokens: Double = 100) -> GenerationSpeedReport {
        var report = GenerationSpeedReport()
        report.opencode.today = GenerationSpeedTotals(tokens: tokens, seconds: 1, samples: 1)
        report.scannedAt = scannedAt
        return report
    }

    func testReopeningReusesAFreshReportAndRefreshForcesANewScan() async {
        let store = GenerationSpeedStore()
        let now = Date()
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
        let now = Date()
        await store.load(force: false, now: now) { self.report(scannedAt: now) }
        await store.load(force: true, now: now) { throw Failure() }
        XCTAssertTrue(store.didFail)
        XCTAssertEqual(store.report?.opencode.today.tokens, 100)
    }

    func testReadAheadWaitsForSomeoneWhoHasUsedTokenSpeed() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = GenerationSpeedStore()
        var scans = 0
        store.readAhead(defaults: defaults) {
            scans += 1
            return self.report(scannedAt: Date())
        }
        await store.load(force: false) { self.report(scannedAt: Date()) }
        XCTAssertEqual(scans, 0)

        defaults.set(true, forKey: GenerationSpeedStore.visitedKey)
        let stale = GenerationSpeedStore()
        stale.readAhead(defaults: defaults) {
            scans += 1
            return self.report(scannedAt: Date())
        }
        // The screen's load waits for the read already running instead of starting a second one.
        await stale.load(force: false) {
            scans += 10
            return self.report(scannedAt: Date())
        }
        XCTAssertEqual(scans, 1)
        XCTAssertNotNil(stale.report)
    }

    func testReopeningThePopoverKeepsARecentReportWithoutRescanning() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(true, forKey: GenerationSpeedStore.visitedKey)
        let store = GenerationSpeedStore()
        let now = Date()
        await store.load(force: false, now: now) { self.report(scannedAt: now) }

        store.readAhead(defaults: defaults, now: now.addingTimeInterval(GenerationSpeedStore.freshness + 60)) {
            XCTFail("a popover open rescanned a recent report")
            return self.report(scannedAt: now)
        }
        let read = expectation(description: "an old report is read ahead")
        store.readAhead(defaults: defaults, now: now.addingTimeInterval(GenerationSpeedStore.readAheadFreshness + 1)) {
            read.fulfill()
            return self.report(scannedAt: Date())
        }
        await fulfillment(of: [read], timeout: 5)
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
}

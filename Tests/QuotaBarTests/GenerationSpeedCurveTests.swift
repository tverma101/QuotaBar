import XCTest
@testable import QuotaBar

/// Covers the Token Speed line: every point is a reading of real replies, quiet spans stay empty, and the
/// drawn curve never leaves the readings it connects.
final class GenerationSpeedCurveTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private var week: Range<Date> { start..<start.addingTimeInterval(7 * 86_400) }

    private func reply(day: Double, rate: Double, seconds: Double = 4) -> GenerationSpeedCurve.Reply {
        .init(finishedAt: start.addingTimeInterval(day * 86_400), rate: rate, seconds: seconds)
    }

    func testSamplesReadNearbyRepliesAndLeaveQuietSpansEmpty() {
        let curve = GenerationSpeedCurve(
            replies: [reply(day: 5, rate: 90, seconds: 2), reply(day: 1, rate: 40), reply(day: 1.01, rate: 60, seconds: 8)],
            range: week
        )
        XCTAssertEqual(curve.samples.count, GenerationSpeedCurve.intervals + 1)
        XCTAssertEqual(curve.samples[8].speed, 50, "day 1 is the median of its two replies")
        XCTAssertEqual(curve.samples[8].responseTime, 6)
        XCTAssertEqual(curve.samples[40].speed, 90)
        XCTAssertNil(curve.samples[24].speed, "day 3 had no replies")
        XCTAssertNil(curve.samples[24].responseTime)
    }

    func testOneOddReplyInABusyPeriodIsNotTheFastestMoment() throws {
        var replies = (0..<40).map { reply(day: 1 + Double($0) / 40, rate: 50) }
        replies.append(reply(day: 5, rate: 900))
        let curve = GenerationSpeedCurve(replies: replies, range: week)
        let extremes = try XCTUnwrap(curve.extremes(.speed))
        XCTAssertEqual(curve.samples[extremes.fastest].speed, 50)
    }

    func testFastestMeansHighestSpeedButShortestReply() throws {
        let curve = GenerationSpeedCurve(
            replies: [reply(day: 1, rate: 40, seconds: 9), reply(day: 5, rate: 90, seconds: 3)], range: week
        )
        for focus in GenerationSpeedFocus.allCases {
            let extremes = try XCTUnwrap(curve.extremes(focus))
            XCTAssertEqual(curve.samples[extremes.fastest].speed, 90)
            XCTAssertEqual(curve.samples[extremes.slowest].speed, 40)
        }
        XCTAssertNil(GenerationSpeedCurve(replies: [], range: week).extremes(.speed))
    }

    func testPlotSplitsRunsAndKeepsASteadyLineFlat() {
        let steady = GenerationSpeedCurve(
            replies: [0.5, 1, 1.5, 5, 5.5].map { reply(day: $0, rate: 50 + $0 / 5) }, range: week
        )
        let plot = GenerationSpeedPlot(curve: steady, focus: .speed, typical: 50.5, width: 250)
        XCTAssertEqual(plot.runs.count, 2)
        XCTAssertEqual(plot.bridges.count, 1)
        XCTAssertLessThan(plot.lineHeight, 6, "a 2% change must not fill the graph")
        XCTAssertEqual(plot.index(atX: -20), 0)
        XCTAssertEqual(plot.index(atX: 400), steady.samples.count - 1)
    }

    func testCurveStaysWithinTheReadingsItConnects() {
        let points = [(0, 40), (10, 10), (20, 12), (30, 50), (40, 50)].map { CGPoint(x: $0.0, y: $0.1) }
        let plot = GenerationSpeedPlot(curve: .init(replies: [], range: week), focus: .speed, typical: 1, width: 100)
        let bounds = plot.path(for: points).boundingRect
        XCTAssertGreaterThanOrEqual(bounds.minY, 10 - 0.001)
        XCTAssertLessThanOrEqual(bounds.maxY, 50 + 0.001)
    }

    func testAxisNamesEachDayOfAWeekAndDimsQuietOnes() {
        let curve = GenerationSpeedCurve(replies: [reply(day: 1.5, rate: 50)], range: week)
        let ticks = GenerationSpeedAxis.ticks(for: curve, calendar: Calendar(identifier: .gregorian))
        XCTAssertEqual(ticks.count, 7)
        XCTAssertEqual(ticks.map(\.hasReplies), [false, true, false, false, false, false, false])
        let month = GenerationSpeedCurve(replies: [], range: start..<start.addingTimeInterval(30 * 86_400))
        XCTAssertLessThanOrEqual(GenerationSpeedAxis.ticks(for: month, calendar: Calendar(identifier: .gregorian)).count, 6)
    }
}

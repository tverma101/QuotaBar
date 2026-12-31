import XCTest
@testable import QuotaBar

final class TotalSpendTrendTests: XCTestCase {
    func testAddsEveryProviderByDayAndMarksUnpricedUsage() {
        let now = TestLocalInstant.date(2026, 11, 25, 12)
        let first = ProviderUsageHistory(series: .init(daily: [
            .init(date: "2026-11-25", totalTokens: 10, costUSD: 1),
            .init(date: "2026-11-24", totalTokens: 20, costUSD: 2),
            .init(date: "2026-10-01", totalTokens: 999, costUSD: 99)
        ]))
        let unpriced = ProviderUsageHistory(series: .init(daily: [
            .init(date: "2026-11-25", totalTokens: 5, costUSD: nil)
        ]))
        let idle = ProviderUsageHistory(series: .init(daily: []))

        let points = TotalSpendTrend.points([idle, first, unpriced], now: now)
        XCTAssertEqual(points.count, 30)
        XCTAssertEqual(points.last?.value, 15)
        XCTAssertEqual(points.last?.costUSD, 1)
        XCTAssertEqual(points.last?.costIsLowerBound, true)
        XCTAssertEqual(points[28].value, 20)
        XCTAssertNil(points[28].costIsLowerBound)
        XCTAssertEqual(points.map(\.value).reduce(0, +), 35, "Days outside the window stay out")
        XCTAssertTrue(TotalSpendTrend.points([idle], now: now).isEmpty)
    }
}

import XCTest
@testable import QuotaBar

/// Rates checked against the vendors' own price pages on 2026-12-13. Mirrors the Rust engine's
/// `official_rates` tests.
final class OfficialPriceRatesTests: XCTestCase {
    // 2026-12-14 was a Monday, 2026-12-12 a Saturday.
    private static let mondayPeak = Date(timeIntervalSince1970: 1_797_213_600)
    private static let mondayOffPeak = mondayPeak.addingTimeInterval(3 * 3600)
    private static let saturday = mondayPeak.addingTimeInterval(-2 * 86_400)

    private func assertRates(
        _ model: String, _ expected: [Double], at date: Date = saturday, line: UInt = #line
    ) throws {
        let rates = try XCTUnwrap(TestPricing.bundled.resolve(model: model), model, line: line)
        let lanes = [
            TokenBreakdown(input: 1_000_000),
            TokenBreakdown(cacheRead: 1_000_000),
            TokenBreakdown(output: 1_000_000)
        ]
        for (lane, want) in zip(lanes, expected) {
            XCTAssertEqual(rates.costDollars(for: lane, at: date, applyLongContextRates: false), want,
                           accuracy: 1e-9, model, line: line)
        }
    }

    func testCurrentModelsMatchTheirVendorPricePages() throws {
        try assertRates("muse-ember-1.1", [0.07, 0.002, 0.35])
        try assertRates("meta/muse-ember-1.1", [0.07, 0.002, 0.35])
        try assertRates("muse-ember-1.0", [0.1, 0.004, 0.5])
        try assertRates("gpt-5.6-sol", [5, 0.5, 30])
        try assertRates("openai/gpt-6.2-sol-high", [2, 0.1, 10])
        try assertRates("gpt-6.2-sol-high-fast", [4, 0.2, 20])
        try assertRates("gpt-6.1-terra", [1, 0.05, 5])
        try assertRates("gpt-6.3-astra-fast", [16, 0.8, 80])
        try assertRates("claude-fable-5-2", [8, 0.2, 40])
        try assertRates("moonshotai/kimi-k3p1-pro-high", [2, 0.2, 10])
        try assertRates("kimi-k3.1-pro-highspeed", [4, 0.2, 20])
        try assertRates("gemini-pro-orchestrator", [4, 0.2, 20])
        try assertRates("gemini-4-hydrogen-tiered-high", [1.5, 0.075, 7.5])
        try assertRates("cursor-subscription/claude-opus-4-8-0123456789ab", [5, 0.5, 25])
    }

    func testLongPromptsUseThePublishedTierForTheWholeRequest() throws {
        for (model, threshold, short, long) in [
            ("muse-ember-1.0", 200_000, 0.1, 0.3), ("gpt-5.6-sol", 272_000, 5, 10),
            ("gpt-6.1-sol", 272_000, 2, 4), ("gpt-6.2-astra", 272_000, 8, 16)
        ] {
            let rates = try XCTUnwrap(TestPricing.bundled.resolve(model: model), model)
            XCTAssertEqual(rates.costDollars(for: TokenBreakdown(input: threshold)),
                           Double(threshold) * short / 1_000_000, accuracy: 1e-9, model)
            XCTAssertEqual(rates.costDollars(for: TokenBreakdown(input: threshold + 1)),
                           Double(threshold + 1) * long / 1_000_000, accuracy: 1e-9, model)
        }
    }

    func testDeepSeekCostsDoubleInWeekdayPeakHours() throws {
        for model in ["deepseek-v4.1-flash-1017", "deepseek-flash", "deepseek/deepseek-v4.1-flash-1214"] {
            try assertRates(model, [0.3, 0.006, 1.2], at: Self.mondayPeak)
            try assertRates(model, [0.15, 0.003, 0.6], at: Self.mondayOffPeak)
            try assertRates(model, [0.15, 0.003, 0.6], at: Self.saturday)
        }
        try assertRates("deepseek-v4-pro", [1.32, 0.044, 3.96], at: Self.mondayPeak)
        try assertRates("deepseek-v4-pro", [0.66, 0.022, 1.98], at: Self.mondayOffPeak)
    }
}

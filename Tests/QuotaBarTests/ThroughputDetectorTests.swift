import XCTest
@testable import QuotaBar

final class ThroughputDetectorTests: XCTestCase {
    private let now = TestLocalInstant.date(2026, 6, 18, 12)

    private func sample(
        _ id: String,
        tokens: Int,
        seconds: TimeInterval,
        endedOffset: TimeInterval = -60,
        sidechain: Bool = false,
        measuredSeconds: TimeInterval? = nil
    ) -> ThroughputSample {
        let end = now.addingTimeInterval(endedOffset)
        return ThroughputSample(
            identity: id,
            model: "test-model",
            outputTokens: tokens,
            startedAt: end.addingTimeInterval(-seconds),
            endedAt: end,
            measuredSeconds: measuredSeconds,
            timingSource: .derived,
            isSidechain: sidechain
        )
    }

    func testMedianIsTheHeadlineAndOutliersDoNotMoveIt() {
        let analysis = ThroughputDetector.analyze([
            sample("a", tokens: 10, seconds: 1),
            sample("b", tokens: 100, seconds: 2),
            sample("c", tokens: 200, seconds: 4),
            sample("d", tokens: 1_000, seconds: 2)
        ], now: now, window: 3_600)

        let summary = analysis.summary
        XCTAssertEqual(summary?.sampleCount, 4)
        XCTAssertEqual(summary?.medianTokensPerSecond ?? 0, 50, accuracy: 0.0001)
        XCTAssertEqual(summary?.weightedTokensPerSecond ?? 0, 1_310 / 9, accuracy: 0.0001)
        XCTAssertEqual(analysis.samples.count, 4)
        XCTAssertNil(summary?.streamingTokensPerSecond, "four samples are not enough for a fit")
    }

    func testDuplicateIdentityKeepsTheCanonicalAndLargerCopy() {
        let analysis = ThroughputDetector.analyze([
            sample("request-1", tokens: 200, seconds: 2, sidechain: true),
            sample("request-1", tokens: 100, seconds: 2)
        ], now: now, window: 3_600)

        XCTAssertEqual(analysis.samples.count, 1)
        XCTAssertEqual(analysis.samples.first?.outputTokens, 100, "a main-chain copy outranks a replayed copy")
        XCTAssertEqual(analysis.samples.first?.isSidechain, false)
        XCTAssertEqual(analysis.rejections[.duplicate], 1)
        XCTAssertEqual(analysis.summary?.sampleCount, 1)
    }

    func testDuplicateWithoutSidechainPrefersMoreMeasuredTokens() {
        let analysis = ThroughputDetector.analyze([
            sample("request-1", tokens: 100, seconds: 2),
            sample("request-1", tokens: 180, seconds: 2)
        ], now: now, window: 3_600)

        XCTAssertEqual(analysis.samples.first?.outputTokens, 180)
        XCTAssertEqual(analysis.rejections[.duplicate], 1)
    }

    func testRejectsEveryImplausibleWindowWithACountedReason() {
        let analysis = ThroughputDetector.analyze([
            sample("zero", tokens: 0, seconds: 2),
            sample("backwards", tokens: 100, seconds: -2),
            sample("short", tokens: 100, seconds: 0.01),
            sample("long", tokens: 100, seconds: 901),
            sample("fast", tokens: 10_000, seconds: 1),
            sample("future", tokens: 100, seconds: 2, endedOffset: 600),
            sample("old", tokens: 100, seconds: 2, endedOffset: -7_200)
        ], now: now, window: 3_600)

        XCTAssertTrue(analysis.samples.isEmpty)
        XCTAssertNil(analysis.summary)
        XCTAssertEqual(analysis.rejections[.noOutputTokens], 1)
        XCTAssertEqual(analysis.rejections[.nonPositiveDuration], 1)
        XCTAssertEqual(analysis.rejections[.tooShort], 1)
        XCTAssertEqual(analysis.rejections[.tooLong], 1)
        XCTAssertEqual(analysis.rejections[.implausibleRate], 1)
        XCTAssertEqual(analysis.rejections[.futureTimestamp], 1)
        XCTAssertEqual(analysis.rejections[.outsideWindow], 1)
    }

    func testFitSeparatesFixedOverheadFromStreamingRate() {
        // duration = 1s + tokens / 100 tok/s, exactly. The median per-turn rate varies with token
        // count; only the regression recovers the 100 tok/s slope and the 1s intercept.
        let rows = [20, 50, 80, 110, 140, 200].map { tokens in
            sample(
                "r\(tokens)",
                tokens: tokens,
                seconds: 1 + Double(tokens) / 100,
                measuredSeconds: 1 + Double(tokens) / 100
            )
        }
        let analysis = ThroughputDetector.analyze(rows, now: now, window: 3_600)

        let summary = try? XCTUnwrap(analysis.summary)
        XCTAssertEqual(summary?.streamingTokensPerSecond ?? 0, 100, accuracy: 0.5)
        XCTAssertEqual(summary?.fixedOverheadSeconds ?? 0, 1, accuracy: 0.05)
        XCTAssertNotEqual(summary?.medianTokensPerSecond ?? 0, 100, accuracy: 0.001)
    }

    func testMeasuredSecondsOverrideWallClockForSpanBasedSamples() {
        let spanSample = ThroughputSample(
            identity: "codex:turn-1",
            outputTokens: 500,
            startedAt: now.addingTimeInterval(-22),
            endedAt: now.addingTimeInterval(-2),
            measuredSeconds: 10,
            timingSource: .native
        )
        let analysis = ThroughputDetector.analyze([spanSample], now: now, window: 3_600)

        XCTAssertEqual(analysis.summary?.medianTokensPerSecond ?? 0, 50, accuracy: 0.0001)
        XCTAssertEqual(analysis.summary?.measuredSeconds ?? 0, 10, accuracy: 0.0001)
    }

    func testWindowUsesTheResponseEndNotItsStart() {
        // The turn starts before a ten-minute window but ends inside it. The window must be applied
        // to the response's end, not its start.
        let crossing = sample("crossing", tokens: 100, seconds: 600, endedOffset: -300)
        let analysis = ThroughputDetector.analyze([crossing], now: now, window: 600)
        XCTAssertEqual(analysis.samples.count, 1)
    }

    func testModelSummariesAreDeterministicAndRanked() {
        var rows: [ThroughputSample] = []
        for index in 0..<4 {
            rows.append(ThroughputSample(
                identity: "a\(index)", model: "model-a", outputTokens: 100,
                startedAt: now.addingTimeInterval(-61), endedAt: now.addingTimeInterval(-60),
                timingSource: .derived
            ))
        }
        rows.append(ThroughputSample(
            identity: "b0", model: "model-b", outputTokens: 50,
            startedAt: now.addingTimeInterval(-2), endedAt: now.addingTimeInterval(-1),
            timingSource: .derived
        ))
        let analysis = ThroughputDetector.analyze(rows, now: now, window: 3_600)

        XCTAssertEqual(analysis.summary?.models.map(\.model), ["model-a", "model-b"])
        XCTAssertEqual(analysis.summary?.models.first?.sampleCount, 4)
        XCTAssertEqual(analysis.summary?.models.last?.medianTokensPerSecond ?? 0, 50, accuracy: 0.0001)
    }

    func testRowCarriesMedianAndSampleCount() throws {
        let analysis = ThroughputDetector.analyze([
            sample("a", tokens: 100, seconds: 2),
            sample("b", tokens: 200, seconds: 4)
        ], now: now, window: 3_600)
        let line = try XCTUnwrap(ThroughputRow.line(for: analysis))

        guard case .values(let label, let values, _, _, _, _) = line else {
            return XCTFail("expected a values row")
        }
        XCTAssertEqual(label, "TPS")
        XCTAssertEqual(values.map(\.number), [50, 2])
        XCTAssertEqual(values.map(\.label), ["tok/s", "turns"])
        XCTAssertNil(ThroughputRow.line(for: .empty), "no samples means no row")
    }
}

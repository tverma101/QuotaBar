import XCTest
@testable import QuotaBar

/// `CodexLogUsageScanner` against fixture rollout files — parsing, totals deltas, model tracking,
/// subagent replay skipping, dedup, aggregation, and the end-to-end scan. Fixture semantics ported
/// from ccusage's Codex adapter tests.
final class CodexLogUsageScannerTests: XCTestCase {
    private let pricing = TestPricing.bundled

    private func fixedRates(_ input: Double = 1000, _ output: Double = 3000) -> ModelPricing {
        ModelPricing(
            supplement: PricingSupplement(),
            primary: PricingCatalog(entries: ["gpt-5.2": ModelRates(
                inputPerMillion: input, outputPerMillion: output,
                cacheWritePerMillion: input, cacheReadPerMillion: 100
            )]),
            secondary: PricingCatalog(entries: [:])
        )
    }

    private func modelPricing(
        model: String,
        rates: ModelRates,
        supplementFastMultipliers: [String: Double] = [:]
    ) -> ModelPricing {
        ModelPricing(
            supplement: PricingSupplement(fastMultipliers: supplementFastMultipliers),
            primary: PricingCatalog(entries: [model: rates]),
            secondary: PricingCatalog(entries: [:])
        )
    }

    // MARK: - Line parsing

    func testLastTokenUsageWinsOverTotalsDelta() {
        let lines = [
            CodexLogFixture.turnContext(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "gpt-5.2"),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 1),
                last: CodexLogFixture.usage(input: 1000, cached: 100, output: 200),
                totals: CodexLogFixture.usage(input: 1000, cached: 100, output: 200)
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 2),
                last: CodexLogFixture.usage(input: 500, cached: 50, output: 100),
                totals: CodexLogFixture.usage(input: 1500, cached: 150, output: 300)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.map { [$0.input, $0.cached, $0.output, $0.total] },
                       [[1000, 100, 200, 1200], [500, 50, 100, 600]])
        XCTAssertEqual(events.map(\.model), ["gpt-5.2", "gpt-5.2"])
    }

    func testTotalsOnlyLinesEmitDeltas() {
        // Older rollouts carry only the cumulative counter; each line's usage is the delta.
        let lines = [
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 1),
                totals: CodexLogFixture.usage(input: 1000, cached: 100, output: 200)
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 2),
                totals: CodexLogFixture.usage(input: 1500, cached: 150, output: 300)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.map { [$0.input, $0.cached, $0.output, $0.total] },
                       [[1000, 100, 200, 1200], [500, 50, 100, 600]])
    }

    func testZeroUsageLinesAreSkipped() {
        let lines = [
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 1),
                last: CodexLogFixture.usage(input: 0, output: 0)
            ),
            // Totals repeat (no growth) -> zero delta -> skipped too.
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 2),
                totals: CodexLogFixture.usage(input: 100, output: 50)
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                totals: CodexLogFixture.usage(input: 100, output: 50)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].input, 100)
    }

    func testModelComesFromTurnContextAndFallsBackToGpt5() {
        let noContext = CodexLogFixture.tokenCount(
            timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 1),
            last: CodexLogFixture.usage(input: 10, output: 5)
        )
        XCTAssertEqual(CodexLogUsageScanner.parseFile(Data(noContext.utf8)).first?.model, "gpt-5")

        let withContext = [
            CodexLogFixture.turnContext(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "gpt-5.3-codex"),
            noContext
        ].joined(separator: "\n")
        XCTAssertEqual(CodexLogUsageScanner.parseFile(Data(withContext.utf8)).first?.model, "gpt-5.3-codex")
    }

    func testInlineModelOnTokenCountOverridesTurnContext() {
        let lines = [
            CodexLogFixture.turnContext(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "gpt-5.2"),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 1),
                last: CodexLogFixture.usage(input: 10, output: 5),
                model: "gpt-5.4"
            ),
            // The inline model becomes the session's current model for later lines.
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 2),
                last: CodexLogFixture.usage(input: 20, output: 10)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.map(\.model), ["gpt-5.4", "gpt-5.4"])
    }

    func testServiceTierTracksThreadSettingsAppliedLines() {
        // The tier comes from the session's own thread_settings_applied lines, per event: turns
        // before a priority switch stay standard, turns after a switch back to default do too.
        let lines = [
            CodexLogFixture.turnContext(timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 0), model: "gpt-5.2"),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 1),
                last: CodexLogFixture.usage(input: 10, output: 5)
            ),
            CodexLogFixture.threadSettingsApplied(timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 2), serviceTier: "priority"),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 3),
                last: CodexLogFixture.usage(input: 20, output: 10)
            ),
            CodexLogFixture.threadSettingsApplied(timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 4), serviceTier: "default"),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 5),
                last: CodexLogFixture.usage(input: 30, output: 15)
            ),
            CodexLogFixture.threadSettingsApplied(timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 6), serviceTier: "fast"),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 7, 12, 8, 7),
                last: CodexLogFixture.usage(input: 40, output: 20)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.map(\.isFast), [false, true, false, true])
        XCTAssertEqual(events.map(\.serviceTier), [nil, "priority", "default", "fast"])
    }

    func testGPT61SolServiceTiersUsePublishedPriceMultipliers() {
        let at = TestLocalInstant.iso(2026, 10, 13, 8, 0)
        let rates = ModelRates(
            inputPerMillion: 1_000, outputPerMillion: 3_000,
            cacheWritePerMillion: 1_000, cacheReadPerMillion: 100
        )
        let gptPricing = modelPricing(model: "gpt-6.1-sol", rates: rates)
        func cost(_ tier: String?) -> Double {
            let event = CodexLogUsageScanner.Event(
                timestamp: OpenUsageISO8601.date(from: at)!, model: "gpt-6.1-sol",
                input: 100, cached: 25, output: 50, reasoning: 0, total: 150,
                isFast: tier == "fast" || tier == "priority", serviceTier: tier
            )
            return CodexLogUsageScanner.aggregate(events: [event], since: .distantPast, pricing: gptPricing)
                .series.daily.first?.costUSD ?? 0
        }

        XCTAssertEqual(cost(nil), 0.2275, accuracy: 0.000_000_1)
        XCTAssertEqual(cost("fast"), 0.455, accuracy: 0.000_000_1)
        XCTAssertEqual(cost("flex"), 0.11375, accuracy: 0.000_000_1)
        XCTAssertEqual(cost("batch"), 0.11375, accuracy: 0.000_000_1)
        XCTAssertEqual(cost("ultrafast"), 1.365, accuracy: 0.000_000_1)

        func ultrafast(_ model: String, _ iso: String) -> Double? {
            CodexLogUsageScanner.codexServiceTierMultiplier(
                for: model, serviceTier: "ultrafast", at: OpenUsageISO8601.date(from: iso)!
            )
        }
        XCTAssertNil(ultrafast("gpt-6.1-terra", "2026-12-13T00:00:00Z"))
        XCTAssertEqual(ultrafast("openai/gpt-6-astra", "2026-12-13T00:00:00Z"), 6)
        // GPT-6.2 Ultrafast is 3x Standard until March 1, 2027 Pacific time, then 6x.
        XCTAssertEqual(ultrafast("gpt-6.2-astra", "2027-03-01T07:59:59Z"), 3)
        XCTAssertEqual(ultrafast("gpt-6.2-sol", "2027-03-01T08:00:00Z"), 6)
    }

    func testCachedTokensCapAtInputTokens() {
        let line = CodexLogFixture.tokenCount(
            timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 1),
            last: CodexLogFixture.usage(input: 100, cached: 250, output: 10)
        )
        XCTAssertEqual(CodexLogUsageScanner.parseFile(Data(line.utf8)).first?.cached, 100)
    }

    // MARK: - Auto-review fallbacks

    func testAutoReviewSlugMapsToDatedCodexModel() {
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2026-09-22T00:00:00Z"), "gpt-6-luna")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2026-08-20T00:00:00Z"), "gpt-5.6-luna")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2026-07-09T00:00:00Z"), "gpt-5.6-luna")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2026-07-08T23:59:59Z"), "gpt-5.5")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2026-05-01T00:00:00Z"), "gpt-5.5")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2026-03-10T00:00:00Z"), "gpt-5.4")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2025-12-25T00:00:00Z"), "gpt-5.2-codex")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "2025-01-01T00:00:00Z"), "gpt-5")
        XCTAssertEqual(CodexLogUsageScanner.autoReviewFallback(at: "garbage"), "gpt-5")
    }

    func testAutoReviewLinesPreserveSlugAndUseDateSpecificPricing() {
        for (date, expectedModel) in [(TestLocalInstant.isoDay(2026, 3, 10), "gpt-5.4"), (TestLocalInstant.isoDay(2026, 8, 20), "gpt-5.6-luna")] {
            let lines = [
                CodexLogFixture.turnContext(timestamp: "\(date)T08:00:00.000Z", model: "codex-auto-review"),
                CodexLogFixture.tokenCount(
                    timestamp: "\(date)T08:01:00.000Z",
                    last: CodexLogFixture.usage(input: 10, output: 5)
                )
            ].joined(separator: "\n")

            let event = CodexLogUsageScanner.parseFile(Data(lines.utf8)).first
            XCTAssertEqual(event?.model, "codex-auto-review", date)
            XCTAssertEqual(event?.pricingModel, expectedModel, date)
        }
    }

    // MARK: - Child-session replay (subagents and forks)

    /// Epoch seconds of the child sessions' creation instant used across the replay tests.
    private var childCreationEpoch: Int {
        Int(TestLocalInstant.date(2026, 5, 12, 8, 3).timeIntervalSince1970)
    }

    func testSubagentReplayLinesAreSkippedButSeedTheDeltaBaseline() {
        // A thread_spawn subagent file replays the parent's token_counts at spawn, then a live
        // task_started opens its own turns. Only the subagent's own turns count.
        let lines = [
            CodexLogFixture.subagentSessionMeta(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3)),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch - 900),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 1000, cached: 100, output: 200),
                totals: CodexLogFixture.usage(input: 1000, cached: 100, output: 200)
            ),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch + 1),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 4),
                last: CodexLogFixture.usage(input: 100, cached: 10, output: 20),
                model: "gpt-5.2"
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 5),
                last: CodexLogFixture.usage(input: 50, cached: 5, output: 10)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.map { [$0.input, $0.output] }, [[100, 20], [50, 10]])
    }

    func testMultiSecondReplayIsFullySkipped() {
        // Regression for the ~20x spend inflation: a large parent history takes several seconds to
        // replay, so replayed lines land in many distinct timestamp seconds. All of them must be
        // skipped — only the turns after the live task_started count.
        let lines = [
            CodexLogFixture.subagentSessionMeta(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3)),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch - 900),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 1000, output: 200),
                totals: CodexLogFixture.usage(input: 1000, output: 200)
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 4000, output: 800),
                totals: CodexLogFixture.usage(input: 7000, output: 1400)
            ),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch + 3),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 100, output: 20)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.map { [$0.input, $0.output] }, [[100, 20]])
    }

    func testForkSessionReplayIsSkippedToo() {
        // A fork (forked_from_id, no subagent source) replays parent history the same way.
        let lines = [
            CodexLogFixture.forkSessionMeta(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3)),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 1000, output: 200)
            ),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch + 5),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 50, output: 10)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.map(\.input), [50])
    }

    func testChildWithoutLiveTurnEmitsNothing() {
        // A child file that never reaches a live task_started is all replay — nothing counts.
        let lines = [
            CodexLogFixture.subagentSessionMeta(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3)),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch - 900),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 1000, output: 200)
            )
        ].joined(separator: "\n")

        XCTAssertTrue(CodexLogUsageScanner.parseFile(Data(lines.utf8)).isEmpty)
    }

    func testSubagentReplayBaselineMakesTotalsDeltasCorrect() {
        // The subagent's own lines carry only totals: the replayed totals must seed the baseline
        // so the first real turn doesn't re-count the parent's cumulative sum.
        let lines = [
            CodexLogFixture.subagentSessionMeta(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3)),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch - 900),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                totals: CodexLogFixture.usage(input: 1000, cached: 100, output: 200)
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                totals: CodexLogFixture.usage(input: 1500, cached: 150, output: 300)
            ),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch + 1),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 4),
                totals: CodexLogFixture.usage(input: 1600, cached: 160, output: 320)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].input, 100)
        XCTAssertEqual(events[0].cached, 10)
        XCTAssertEqual(events[0].output, 20)
    }

    func testRootSessionsKeepUsageWithMissingOrNullParentMetadata() {
        let cases: [(name: String, prefix: [String])] = [
            ("root metadata and unrelated spawn mention", [
                CodexLogFixture.rootSessionMeta(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3)),
                #"{"timestamp":TestLocalInstant.iso(2026, 5, 12, 8, 3),"type":"event_msg","payload":{"type":"agent_message","message":"about thread_spawn"}}"#
            ]),
            ("null parent fields", [
                #"{"timestamp":TestLocalInstant.iso(2026, 5, 12, 8, 3),"type":"session_meta","payload":{"id":"root-abc","forked_from_id":null,"parent_thread_id":null,"source":{"subagent":null}}}"#
            ]),
            ("missing session metadata", [])
        ]

        for entry in cases {
            let lines = (entry.prefix + [
                CodexLogFixture.tokenCount(
                    timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), last: CodexLogFixture.usage(input: 100, output: 20)
                ),
                CodexLogFixture.tokenCount(
                    timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), last: CodexLogFixture.usage(input: 50, output: 10)
                )
            ]).joined(separator: "\n")

            XCTAssertEqual(CodexLogUsageScanner.parseFile(Data(lines.utf8)).map(\.input), [100, 50], entry.name)
        }
    }

    func testChildSessionMetaWithoutTimestampStillSkipsReplay() {
        // A child session_meta with no parseable creation timestamp must still suppress replayed
        // parent history. The gate clears on the first task_started whose started_at is at/after
        // that line's own wall-clock second.
        let sessionMeta = #"{"type":"session_meta","payload":{"id":"subagent-abc","forked_from_id":"parent-xyz"}}"#
        let lines = [
            sessionMeta,
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch - 900),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 1000, output: 200)
            ),
            CodexLogFixture.taskStarted(timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3), startedAt: childCreationEpoch + 5),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 50, output: 10)
            )
        ].joined(separator: "\n")

        XCTAssertEqual(CodexLogUsageScanner.parseFile(Data(lines.utf8)).map(\.input), [50])
    }

    func testUnchangedTotalsSnapshotIsSkippedEvenWithLastUsage() {
        // Codex re-emits stale token_count snapshots: same cumulative totals, repeated
        // last_token_usage, new timestamp. Only the first counts.
        let lines = [
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 1),
                last: CodexLogFixture.usage(input: 1000, cached: 100, output: 200),
                totals: CodexLogFixture.usage(input: 1000, cached: 100, output: 200)
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 2),
                last: CodexLogFixture.usage(input: 1000, cached: 100, output: 200),
                totals: CodexLogFixture.usage(input: 1000, cached: 100, output: 200)
            ),
            CodexLogFixture.tokenCount(
                timestamp: TestLocalInstant.iso(2026, 5, 12, 8, 3),
                last: CodexLogFixture.usage(input: 500, cached: 50, output: 100),
                totals: CodexLogFixture.usage(input: 1500, cached: 150, output: 300)
            )
        ].joined(separator: "\n")

        let events = CodexLogUsageScanner.parseFile(Data(lines.utf8))

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].input, 1000)
        XCTAssertEqual(events[1].input, 500)
    }

    // MARK: - Aggregation

    func testAggregateSkipsOpenCodeHostedGatewayModels() {
        let scan = CodexLogUsageScanner.aggregate(
            events: [
                makeEvent(
                    TestLocalInstant.iso(2026, 5, 12, 8, 0),
                    model: "anthropic/opencode_go/deepseek-v4-flash",
                    input: 1000,
                    output: 500
                ),
                makeEvent(
                    TestLocalInstant.iso(2026, 5, 12, 8, 0),
                    model: "anthropic/opencode/deepseek-v4-flash-free",
                    input: 800,
                    output: 200
                ),
                makeEvent(
                    TestLocalInstant.iso(2026, 5, 12, 8, 0),
                    model: "gpt-5",
                    input: 100,
                    output: 50
                ),
            ],
            since: .distantPast,
            pricing: fixedRates()
        )
        // Gateway models belong on the OpenCode fold, not the Codex card / Total Spend slice.
        XCTAssertFalse(
            (scan.modelUsage?.daily ?? []).contains { day in
                day.models.contains { $0.model.hasPrefix("anthropic/opencode") }
            }
        )
        let unknowns = scan.unknownModelsByDay.values.flatMap { $0 }
        XCTAssertFalse(unknowns.contains(where: { $0.hasPrefix("anthropic/opencode") }))
        // Native gpt-5 still flows through aggregate (priced or unknown); gateway never does.
        let pricedNative = (scan.modelUsage?.daily ?? []).contains { day in
            day.models.contains { $0.model == "gpt-5" }
        }
        XCTAssertTrue(pricedNative || unknowns.contains("gpt-5"))
    }

    private func makeEvent(
        _ timestamp: String, model: String = "gpt-5.2", input: Int = 100, cached: Int = 0,
        output: Int = 50, reasoning: Int = 0, isFast: Bool = false, pricingModel: String? = nil,
        serviceTier: String? = nil
    ) -> CodexLogUsageScanner.Event {
        CodexLogUsageScanner.Event(
            timestamp: OpenUsageISO8601.date(from: timestamp)!,
            model: model, pricingModel: pricingModel, input: input, cached: cached, output: output, reasoning: reasoning,
            total: input + output, isFast: isFast, serviceTier: serviceTier
        )
    }

    func testAggregateBucketsByLocalDayAndPrices() {
        let scan = CodexLogUsageScanner.aggregate(
            events: [
                makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0)),
                makeEvent(TestLocalInstant.iso(2026, 5, 12, 9, 0)),
                makeEvent(TestLocalInstant.iso(2026, 5, 13, 8, 0))
            ],
            since: .distantPast, pricing: fixedRates()
        )

        XCTAssertEqual(scan.series.daily.count, 2)
        // (100 x $1000 + 50 x $3000) / 1M = $0.25 per event.
        let may12 = scan.series.daily.first { $0.date == TestLocalInstant.isoDay(2026, 5, 12) }
        XCTAssertEqual(may12?.totalTokens, 300)
        XCTAssertEqual(may12?.costUSD ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertTrue(scan.unknownModelsByDay.isEmpty)
        let may12Models = scan.modelUsage?.daily.first { $0.date == TestLocalInstant.isoDay(2026, 5, 12) }?.models ?? []
        XCTAssertEqual(may12Models, [ModelUsageEntry(model: "gpt-5.2", totalTokens: 300, costUSD: 0.5)])
    }

    func testAggregateAttributesAutoReviewUsageToSlugWhileUsingFallbackPrice() {
        let scan = CodexLogUsageScanner.aggregate(
            events: [makeEvent(
                TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "codex-auto-review",
                pricingModel: "gpt-5.2"
            )],
            since: .distantPast, pricing: fixedRates()
        )

        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(
            scan.modelUsage?.daily.first?.models,
            [ModelUsageEntry(model: "codex-auto-review", totalTokens: 150, costUSD: 0.25)]
        )
    }

    func testAggregatedModelUsageReachesTodaySpendBreakdown() throws {
        let now = Date()
        let scan = CodexLogUsageScanner.aggregate(
            events: [makeEvent(OpenUsageISO8601.string(from: now))], since: .distantPast, pricing: fixedRates()
        )
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(
            scan.series, to: &lines, now: now, modelUsage: scan.modelUsage, modelSourceNote: "From Codex test logs"
        )

        guard case .values(_, _, _, _, _, let breakdown) = lines.first(where: { $0.label == "Today" }) else {
            return XCTFail("Expected a Today spend row")
        }
        XCTAssertEqual(try XCTUnwrap(breakdown).models,
                       [ModelUsageEntry(model: "gpt-5.2", totalTokens: 150, costUSD: 0.25)])
    }

    func testAggregateDropsIdenticalEventsAcrossFiles() {
        // The same event parsed from a copied session file counts once.
        let event = makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0))
        let scan = CodexLogUsageScanner.aggregate(
            events: [event, event], since: .distantPast, pricing: fixedRates()
        )

        XCTAssertEqual(scan.series.daily.first?.totalTokens, 150)
    }

    func testAggregateCachedTokensPriceAtCacheReadRate() {
        let scan = CodexLogUsageScanner.aggregate(
            events: [makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), input: 1000, cached: 400, output: 0)],
            since: .distantPast, pricing: fixedRates()
        )

        // 600 non-cached x $1000/M + 400 cached x $100/M = 0.6 + 0.04.
        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 0.64, accuracy: 0.0001)
    }

    func testAggregateMissingCacheDiscountChargesCachedTokensAtFullInputRate() {
        let rates = ModelRates(
            inputPerMillion: 5,
            outputPerMillion: 30,
            cacheWritePerMillion: 5,
            cacheReadPerMillion: 0.5,
            cacheReadIsExplicit: false
        )
        let scan = CodexLogUsageScanner.aggregate(
            events: [makeEvent(
                TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "gpt-test",
                input: 1000, cached: 400, output: 0
            )],
            since: .distantPast,
            pricing: modelPricing(model: "gpt-test", rates: rates)
        )

        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 0.005, accuracy: 0.000_001)
    }

    func testProModelWithoutCacheDiscountOverridesLegacySynthesizedRate() {
        let legacyRates = ModelRates(
            inputPerMillion: 30,
            outputPerMillion: 180,
            cacheWritePerMillion: 30,
            cacheReadPerMillion: 3,
            cacheReadIsExplicit: true
        )
        let event = makeEvent(
            TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "gpt-5.5-pro",
            input: 1000, cached: 400, output: 0
        )

        XCTAssertEqual(
            CodexLogUsageScanner.cost(
                rates: legacyRates, event: event, model: event.model,
                fastTier: false, fastMultiplier: 1
            ),
            0.03,
            accuracy: 0.000_001
        )
    }

    func testCodexLongContextRatesCoverSupportedModels() {
        let rates = ModelRates(
            inputPerMillion: 1,
            outputPerMillion: 1,
            cacheWritePerMillion: 1,
            cacheReadPerMillion: 0.1
        )
        let event = makeEvent(
            TestLocalInstant.iso(2026, 5, 12, 8, 0), input: 300_000, cached: 100_000, output: 10_000
        )
        let expectedCosts: [(String, Double)] = [
            ("gpt-5.4", 1.275),
            ("gpt-5.4-pro-2026-03-05", 20.7),
            ("gpt-5.5", 2.55),
            ("gpt-5.5-pro-20260423", 20.7),
            ("gpt-5.6-sol", 2.55),
            ("gpt-5.6-terra", 1.02),
            ("gpt-5.6-luna", 0.102),
            ("gpt-6-luna", 0.0495),
            ("gpt-6-sol", 0.99),
            ("gpt-6-astra", 4.95),
            ("gpt-6-terra", 1.02)
        ]

        for (model, expected) in expectedCosts {
            XCTAssertEqual(
                CodexLogUsageScanner.cost(
                    rates: rates, event: event, model: model,
                    fastTier: false, fastMultiplier: 1
                ),
                expected,
                accuracy: 0.000_001,
                model
            )
        }
    }

    func testCodexExactly272kInputKeepsBaseRates() {
        let rates = ModelRates(
            inputPerMillion: 5,
            outputPerMillion: 30,
            cacheWritePerMillion: 5,
            cacheReadPerMillion: 0.5
        )
        let event = makeEvent(
            TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "gpt-5.5",
            input: 272_000, cached: 72_000, output: 1000
        )

        XCTAssertEqual(
            CodexLogUsageScanner.cost(
                rates: rates, event: event, model: "gpt-5.5",
                fastTier: false, fastMultiplier: 1
            ),
            1.066,
            accuracy: 0.000_001
        )
    }

    func testAggregateFastEventsDoubleWhenNoExplicitMultiplier() {
        let base = CodexLogUsageScanner.aggregate(
            events: [makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0))],
            since: .distantPast, pricing: fixedRates()
        )
        let fast = CodexLogUsageScanner.aggregate(
            events: [makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), isFast: true)],
            since: .distantPast, pricing: fixedRates()
        )

        XCTAssertEqual(
            fast.series.daily.first?.costUSD ?? 0,
            (base.series.daily.first?.costUSD ?? 0) * 2,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            fast.modelUsage?.daily.first?.models.first?.costUSD ?? 0,
            (base.modelUsage?.daily.first?.models.first?.costUSD ?? 0) * 2,
            accuracy: 0.0001
        )
    }

    func testAggregatePriorityTierUsesProviderSpecificModelMultipliers() {
        let rates = ModelRates(
            inputPerMillion: 5,
            outputPerMillion: 30,
            cacheWritePerMillion: 5,
            cacheReadPerMillion: 0.5
        )
        let cases: [(model: String, supplementMultiplier: Double, expected: Double)] = [
            ("gpt-5.5", 2.5, 2.5),
            // Cursor's supplement currently says 2.5 for this model; Codex priority is 2x.
            ("gpt-5.6-sol", 2.5, 2)
        ]

        for entry in cases {
            let pricing = modelPricing(
                model: entry.model,
                rates: rates,
                supplementFastMultipliers: [entry.model: entry.supplementMultiplier]
            )
            let standard = CodexLogUsageScanner.aggregate(
                events: [makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), model: entry.model, input: 100, output: 50)],
                since: .distantPast, pricing: pricing
            )
            let priority = CodexLogUsageScanner.aggregate(
                events: [makeEvent(
                    TestLocalInstant.iso(2026, 5, 12, 8, 0), model: entry.model, input: 100, output: 50, isFast: true
                )],
                since: .distantPast, pricing: pricing
            )

            XCTAssertEqual(
                priority.series.daily.first?.costUSD ?? 0,
                (standard.series.daily.first?.costUSD ?? 0) * entry.expected,
                accuracy: 0.000_001,
                entry.model
            )
        }
    }

    func testAggregateFastAliasUsesUnscaledCodexRatesAndProviderMultiplier() throws {
        let alias = PricingSupplement.AliasRule(
            pattern: try NSRegularExpression(pattern: #"^gpt-5\.6-sol-ultra-fast$"#),
            canonical: "gpt-5.6-sol-fast"
        )
        let rates = ModelRates(
            inputPerMillion: 5,
            outputPerMillion: 30,
            cacheWritePerMillion: 6.25,
            cacheReadPerMillion: 0.5
        )
        let pricing = ModelPricing(
            supplement: PricingSupplement(
                pricing: ["gpt-5.6-sol": rates],
                fastMultipliers: ["gpt-5.6-sol": 2.5],
                aliasRules: [alias]
            ),
            primary: PricingCatalog(entries: [:]),
            secondary: PricingCatalog(entries: [:])
        )

        let short = CodexLogUsageScanner.aggregate(
            events: [makeEvent(
                TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "gpt-5.6-sol-ultra-fast",
                input: 100_000, output: 10_000
            )],
            since: .distantPast,
            pricing: pricing
        )
        let long = CodexLogUsageScanner.aggregate(
            events: [makeEvent(
                TestLocalInstant.iso(2026, 5, 12, 9, 0), model: "gpt-5.6-sol-ultra-fast",
                input: 300_000, cached: 100_000, output: 10_000
            )],
            since: .distantPast,
            pricing: pricing
        )

        // The alias itself selects Codex priority pricing: 2x the unscaled base/long-context
        // rates, not Cursor's 2.5x supplement variant and never both multipliers at once.
        //
        // `short` stays under the 272k long-context threshold, so it prices at the base rates:
        // (100k/1M * 5) + (10k/1M * 30) = 0.8, doubled to 1.6.
        //
        // `long` is 310k total, so it takes gpt-5.6-sol's long-context tier of (10, 45, 1):
        // (200k/1M * 10) + (10k/1M * 45) + (100k/1M * 1) = 2.55, doubled to 5.1. That 2.55 is the
        // same figure `testCodexLongContextRatesCoverSupportedModels` asserts for this model and
        // event, which is what pins the expectation here — the two must not drift apart.
        XCTAssertEqual(short.series.daily.first?.costUSD ?? 0, 1.6, accuracy: 0.000_001)
        XCTAssertEqual(long.series.daily.first?.costUSD ?? 0, 5.1, accuracy: 0.000_001)
    }

    func testAggregateUnknownModelCountsTokensButDashesCost() {
        let scan = CodexLogUsageScanner.aggregate(
            events: [
                makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "mystery-model-9"),
                makeEvent(TestLocalInstant.iso(2026, 5, 12, 9, 0))
            ],
            since: .distantPast, pricing: fixedRates()
        )

        // Count tokens, dash cost (owner policy): unpriceable tokens stay in the token total so it
        // matches the provider's own accounting; only priced rows contribute dollars. The unknown
        // model keeps its warning triangle AND a visible breakdown row (cost nil).
        XCTAssertEqual(scan.series.daily.first?.totalTokens, 300)
        // Only the priced gpt-5.2 event contributes dollars: (100/1M·1000) + (50/1M·3000) = 0.25.
        XCTAssertEqual(scan.series.daily.first?.costUSD, 0.25)
        XCTAssertEqual(scan.unknownModelsByDay[TestLocalInstant.isoDay(2026, 5, 12)], ["mystery-model-9"])
        XCTAssertEqual(scan.modelUsage?.daily.first?.models.map(\.model), ["gpt-5.2", "mystery-model-9"])
    }

    func testAggregateUnknownModelOnlyLeavesDayUnbacked() {
        let scan = CodexLogUsageScanner.aggregate(
            events: [makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "mystery-model-9")],
            since: .distantPast, pricing: fixedRates()
        )

        // A day with nothing priceable still reports its measured tokens with a nil cost (→ "$— ·
        // 150 tokens"), and the breakdown names the unpriced model so the reveal system can backfill it.
        XCTAssertEqual(scan.series.daily.first?.totalTokens, 150)
        XCTAssertNil(scan.series.daily.first?.costUSD)
        XCTAssertEqual(scan.unknownModelsByDay[TestLocalInstant.isoDay(2026, 5, 12)], ["mystery-model-9"])
        XCTAssertEqual(scan.modelUsage?.daily.first?.models.map(\.model), ["mystery-model-9"])
        XCTAssertNil(scan.modelUsage?.daily.first?.models.first?.costUSD)
    }

    /// The per-model rows of a fold must come out in a deterministic total order (cost desc, tokens
    /// desc, name asc). `build()` folds a dictionary whose iteration order is randomized per run, so
    /// without the tiebreakers the same corpus produced differently-ordered rows scan to scan — the
    /// history screen and tests read unstable data. Repeated aggregation of one tied-token corpus
    /// must agree every time.
    func testModelRowOrderIsDeterministicAcrossScans() {
        // Three unpriced models with EQUAL tokens (150 each — the pure tie that dictionary
        // randomization reorders) plus one priced model that outranks them on cost.
        let events = [
            makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "mystery-b"),
            makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "mystery-a"),
            makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0), model: "mystery-c"),
            makeEvent(TestLocalInstant.iso(2026, 5, 12, 9, 0), model: "gpt-5.2")
        ]

        let first = CodexLogUsageScanner.aggregate(events: events, since: .distantPast, pricing: fixedRates())
            .modelUsage?.daily.first?.models.map(\.model)
        XCTAssertNotNil(first)

        // Dictionary iteration order is randomized per process (and per run), so 25 repeats of the
        // same fold must all agree with the first — and with the documented total order.
        for _ in 0..<25 {
            let again = CodexLogUsageScanner.aggregate(events: events, since: .distantPast, pricing: fixedRates())
                .modelUsage?.daily.first?.models.map(\.model)
            XCTAssertEqual(again, first, "identical events must produce identically ordered model rows")
        }

        // The order itself: the priced row first (cost outranks), then the tied unpriced trio by name.
        XCTAssertEqual(first, ["gpt-5.2", "mystery-a", "mystery-b", "mystery-c"])
    }

    func testAggregateFiltersEventsBeforeSince() {
        let scan = CodexLogUsageScanner.aggregate(
            events: [makeEvent(TestLocalInstant.iso(2026, 1, 1, 8, 0)), makeEvent(TestLocalInstant.iso(2026, 5, 12, 8, 0))],
            since: TestLocalInstant.date(2026, 5, 1, 0),
            pricing: fixedRates()
        )

        XCTAssertEqual(scan.series.daily.map(\.date), [TestLocalInstant.isoDay(2026, 5, 12)])
    }

    // MARK: - End-to-end scan

    func testScanReadsSessionsAndArchivedSessions() async throws {
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/2026/05/rollout-a.jsonl": [
                CodexLogFixture.turnContext(timestamp: day, model: "gpt-5.2"),
                CodexLogFixture.tokenCount(timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50))
            ].joined(separator: "\n"),
            "archived_sessions/rollout-b.jsonl": CodexLogFixture.tokenCount(
                timestamp: day, last: CodexLogFixture.usage(input: 30, output: 20), model: "gpt-5.2"
            )
        ])
        let scanner = CodexLogFixture.scanner(home: home)

        let scan = await scanner.scan(pricing: fixedRates())

        XCTAssertEqual(scan?.series.daily.reduce(0) { $0 + $1.totalTokens }, 200)
    }

    func testScanSkipsRateLimitOnlyTokenCountRows() async throws {
        // OpenAI emits `token_count` rows with `"info": null` (a rate-limit-only ping while a turn
        // is in flight, nothing to count). They must not poison the fold — a single such row used
        // to mark the whole source malformed, silently freezing the card's local history forever.
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let ping = #"{"timestamp":"\#(day)","ordinal":6,"type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","primary":{"used_percent":0.0,"window_minutes":300,"resets_at":1794266586}}}}"#
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-a.jsonl": [
                CodexLogFixture.turnContext(timestamp: day, model: "gpt-5.2"),
                CodexLogFixture.tokenCount(timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50)),
                ping,
                CodexLogFixture.tokenCount(timestamp: day, last: CodexLogFixture.usage(input: 200, output: 100))
            ].joined(separator: "\n")
        ])
        let scanner = CodexLogFixture.scanner(home: home)

        let scan = await scanner.scan(pricing: fixedRates())

        XCTAssertEqual(scan?.series.daily.reduce(0) { $0 + $1.totalTokens }, 450)
    }

    func testScanPrefersActiveSessionsCopyOverArchivedDuplicate() async throws {
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let content = CodexLogFixture.tokenCount(
            timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50), model: "gpt-5.2"
        )
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-a.jsonl": content,
            "archived_sessions/rollout-a.jsonl": content
        ])
        let scanner = CodexLogFixture.scanner(home: home)

        let scan = await scanner.scan(pricing: fixedRates())

        // Same relative path in both dirs = the same session archived; identical events dedupe
        // anyway, but the discovery-level rule keeps it to one parse.
        XCTAssertEqual(scan?.series.daily.reduce(0) { $0 + $1.totalTokens }, 150)
    }

    func testScanKeepsDistinctFilesThroughSymlinkedHome() async throws {
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        // The dedup keys are relative paths stripped of the source dir; discovery resolves symlinks,
        // so the strip must resolve too. With a link path longer than its target, an unresolved
        // strip overshoots and keys every file to "" — silently dropping all but the first.
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("openusage-codex-symlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let real = base.appendingPathComponent("r", isDirectory: true)
        for (relativePath, content) in [
            "sessions/a.jsonl": CodexLogFixture.tokenCount(
                timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50), model: "gpt-5.2"
            ),
            "archived_sessions/b.jsonl": CodexLogFixture.tokenCount(
                timestamp: day, last: CodexLogFixture.usage(input: 30, output: 20), model: "gpt-5.2"
            )
        ] {
            let url = real.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        let link = base.appendingPathComponent("a-codex-home-link-much-longer-than-its-resolved-target-path")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let scanner = CodexLogFixture.scanner(home: link)

        let scan = await scanner.scan(pricing: fixedRates())

        XCTAssertEqual(scan?.series.daily.reduce(0) { $0 + $1.totalTokens }, 200)
    }

    func testScanIgnoresConfigTomlServiceTier() async throws {
        // Regression: the tier used to be read from the *current* config.toml and applied to the
        // entire 30-day history, so toggling priority for one task retroactively ~doubled every
        // past day (and the synced iCloud history with it). The current config must not matter;
        // only the tier recorded in each session's log does.
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-a.jsonl": CodexLogFixture.tokenCount(
                timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50), model: "gpt-5.2"
            )
        ])
        try #"service_tier = "priority""#.write(
            to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8
        )
        let scanner = CodexLogFixture.scanner(home: home)

        let scan = await scanner.scan(pricing: fixedRates())

        // Standard rates: (100 x $1000 + 50 x $3000) / 1M = $0.25 — no multiplier.
        XCTAssertEqual(scan?.series.daily.first?.costUSD ?? 0, 0.25, accuracy: 0.0001)
    }

    func testScanReturnsNilWithoutCodexHome() async {
        let scanner = CodexLogFixture.scanner(home: nil)
        let scan = await scanner.scan(pricing: fixedRates())
        XCTAssertNil(scan)
    }

    func testScanCachesUnchangedFilesAndPicksUpNewOnes() async throws {
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-a.jsonl": CodexLogFixture.tokenCount(
                timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50), model: "gpt-5.2"
            )
        ])
        let scanner = CodexLogFixture.scanner(home: home)

        let first = await scanner.scan(pricing: fixedRates())
        XCTAssertEqual(first?.series.daily.reduce(0) { $0 + $1.totalTokens }, 150)

        try CodexLogFixture.tokenCount(
            timestamp: day, last: CodexLogFixture.usage(input: 30, output: 20), model: "gpt-5.2"
        ).write(to: home.appendingPathComponent("sessions/rollout-b.jsonl"), atomically: true, encoding: .utf8)

        let second = await scanner.scan(pricing: fixedRates())
        XCTAssertEqual(second?.series.daily.reduce(0) { $0 + $1.totalTokens }, 200)
    }

    /// A token_count event with an empty model name must not lose its tokens: the resolver falls
    /// back to the session's current model and the row prices and counts end to end.
    func testEmptyModelRowsKeepTheirTokensViaSessionModelFallback() async throws {
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-a.jsonl": [
                CodexLogFixture.turnContext(timestamp: day, model: "gpt-5.2"),
                CodexLogFixture.tokenCount(
                    timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50), model: ""
                )
            ].joined(separator: "\n")
        ])
        let scanner = CodexLogFixture.scanner(home: home)

        let scan = await scanner.scan(pricing: fixedRates())
        XCTAssertEqual(scan?.series.daily.reduce(0) { $0 + $1.totalTokens }, 150,
                       "empty-model rows fall back to the session model and keep their tokens")
        XCTAssertTrue(scan?.unknownModelsByDay.isEmpty == true,
                      "the session fallback model prices, so no warning triangle")
    }

    /// A torn token_count record (a crash mid-write) is damaged data: the scan completes with the
    /// readable rows instead of freezing all Codex history forever, and reports the damage so the
    /// card can caveat its totals.
    func testTornTokenCountLineIsSkippedAndCountedAsDamage() async throws {
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let valid = CodexLogFixture.tokenCount(
            timestamp: day, last: CodexLogFixture.usage(input: 100, output: 50), model: "gpt-5.2"
        )
        // Removing the closing brace preserves the usage marker regardless of JSON key order.
        XCTAssertEqual(valid.last, "}")
        let torn = String(valid.dropLast())
        XCTAssertTrue(torn.contains("token_count"),
                      "the torn line must reach the marker to count as damaged usage data")
        XCTAssertNotEqual(torn, valid, "the torn line must not be a complete record")
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-a.jsonl": torn + "\n" + valid
        ])
        let scanner = CodexLogFixture.scanner(home: home)

        let result = await scanner.scanResult(now: Date(), pricing: fixedRates())
        guard case .complete(let scan, let damagedLines) = result else {
            return XCTFail("a torn record must not turn the scan incomplete")
        }
        XCTAssertEqual(scan?.series.daily.reduce(0) { $0 + $1.totalTokens }, 150,
                       "the readable token_count row still counts")
        XCTAssertEqual(damagedLines, 1)
    }

    /// Manual parity harness against the real logs on this machine: prints per-day totals to compare
    /// with `ccusage codex daily --json --offline`. Gated like the other live tests.
    func testParityAgainstRealLocalLogs() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENUSAGE_CODEX_PARITY"] == "1")
        let scanner = CodexLogUsageScanner()
        let result = await scanner.scan(pricing: TestPricing.bundled)
        let scan = try XCTUnwrap(result)
        for day in scan.series.daily.sorted(by: { $0.date < $1.date }) {
            print("PARITY \(day.date) tokens=\(day.totalTokens) cost=\(day.costUSD.map { String(format: "%.4f", $0) } ?? "nil")")
        }
        if !scan.unknownModelsByDay.isEmpty {
            print("PARITY unknown models: \(scan.unknownModelsByDay)")
        }
    }

    func testScanPricesRealCodexModelsFromBundledSnapshots() async throws {
        let day = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-a.jsonl": [
                CodexLogFixture.turnContext(timestamp: day, model: "gpt-5.3-codex"),
                CodexLogFixture.tokenCount(
                    timestamp: day,
                    last: CodexLogFixture.usage(input: 1_000_000, output: 0)
                )
            ].joined(separator: "\n")
        ])
        let scanner = CodexLogFixture.scanner(home: home)

        let scan = await scanner.scan(pricing: pricing)
        let today = scan?.series.daily.first

        // gpt-5.3-codex must resolve in the bundled LiteLLM snapshot and price > $0.
        XCTAssertTrue(scan?.unknownModelsByDay.isEmpty ?? false)
        XCTAssertGreaterThan(today?.costUSD ?? 0, 0)
    }

    // MARK: - Hardlink / peer-home attribution

    /// Orca backfills FROM system `~/.codex` INTO the managed home as hardlinks. Default keeps
    /// shared inodes; the managed card skips inodes that also appear under peer `~/.codex`.
    func testSessionFilesDefaultKeepsHardlinksSharedWithPeerManagedHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openusage-codex-hardlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userHome = root.appendingPathComponent("Users/dev", isDirectory: true)
        let defaultCodex = userHome.appendingPathComponent(".codex", isDirectory: true)
        let managed = root.appendingPathComponent("orca/managed-home", isDirectory: true)
        let defaultSessions = defaultCodex.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        let managedSessions = managed.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultSessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managedSessions, withIntermediateDirectories: true)

        let defaultFile = defaultSessions.appendingPathComponent("a.jsonl")
        try "{\"type\":\"session_meta\"}\n".write(to: defaultFile, atomically: true, encoding: .utf8)
        let managedHardlink = managedSessions.appendingPathComponent("a.jsonl")
        // Hardlinks work on APFS/HFS; if link creation fails the test cannot exercise attribution.
        try FileManager.default.linkItem(at: defaultFile, to: managedHardlink)

        let defaultOnly = CodexLogUsageScanner.sessionFiles(
            homes: [defaultCodex],
            peerHomes: [managed],
            homeDirectory: { userHome }
        )
        XCTAssertEqual(
            defaultOnly.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path },
            [defaultFile.resolvingSymlinksInPath().standardizedFileURL.path],
            "default ~/.codex must keep hardlinks shared with peer managed home; got \(defaultOnly.map(\.path))"
        )

        let managedOnly = CodexLogUsageScanner.sessionFiles(
            homes: [managed],
            peerHomes: [defaultCodex],
            homeDirectory: { userHome }
        )
        XCTAssertTrue(
            managedOnly.isEmpty,
            "managed home must skip inodes present under peer ~/.codex; got \(managedOnly.map(\.path))"
        )
    }

    /// Managed-only (no peer ~/.codex hardlink) sessions must still be priced on the managed card.
    func testSessionFilesManagedKeepsNativeOnlySessions() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openusage-codex-managed-only-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userHome = root.appendingPathComponent("Users/dev", isDirectory: true)
        let defaultCodex = userHome.appendingPathComponent(".codex", isDirectory: true)
        let managed = root.appendingPathComponent("orca/managed-home", isDirectory: true)
        let defaultSessions = defaultCodex.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        let managedSessions = managed.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultSessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managedSessions, withIntermediateDirectories: true)

        let managedOnlyFile = managedSessions.appendingPathComponent("native-only.jsonl")
        try "{\"type\":\"session_meta\"}\n".write(to: managedOnlyFile, atomically: true, encoding: .utf8)

        let managedOnly = CodexLogUsageScanner.sessionFiles(
            homes: [managed],
            peerHomes: [defaultCodex],
            homeDirectory: { userHome }
        )
        XCTAssertEqual(
            managedOnly.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path },
            [managedOnlyFile.resolvingSymlinksInPath().standardizedFileURL.path]
        )
    }

    func testSessionFilesDedupesInodePreferringDefaultHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openusage-codex-inode-dedupe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userHome = root.appendingPathComponent("Users/dev", isDirectory: true)
        let defaultCodex = userHome.appendingPathComponent(".codex", isDirectory: true)
        let managed = root.appendingPathComponent("orca/managed-home", isDirectory: true)
        let defaultSessions = defaultCodex.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        let managedSessions = managed.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultSessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managedSessions, withIntermediateDirectories: true)

        let defaultFile = defaultSessions.appendingPathComponent("shared.jsonl")
        try "{\"type\":\"session_meta\"}\n".write(to: defaultFile, atomically: true, encoding: .utf8)
        let managedHardlink = managedSessions.appendingPathComponent("shared.jsonl")
        try FileManager.default.linkItem(at: defaultFile, to: managedHardlink)

        // Order listed as [managed, default] on purpose — default must still win inode dedupe.
        let both = CodexLogUsageScanner.sessionFiles(
            homes: [managed, defaultCodex],
            peerHomes: [],
            homeDirectory: { userHome }
        )
        XCTAssertEqual(both.count, 1)
        XCTAssertEqual(
            both.first.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path },
            defaultFile.resolvingSymlinksInPath().standardizedFileURL.path
        )
    }

    func testSessionFilesDedupesCopiedRolloutByFilenamePreferringDefaultHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openusage-codex-rollout-copy-dedupe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userHome = root.appendingPathComponent("Users/dev", isDirectory: true)
        let defaultCodex = userHome.appendingPathComponent(".codex", isDirectory: true)
        let managed = root.appendingPathComponent("orca/managed-home", isDirectory: true)
        let defaultSessions = defaultCodex.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        let managedSessions = managed.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultSessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managedSessions, withIntermediateDirectories: true)

        let rolloutName = "rollout-2026-09-06T12-00-00-test.jsonl"
        let defaultFile = defaultSessions.appendingPathComponent(rolloutName)
        let copiedFile = managedSessions.appendingPathComponent(rolloutName)
        try "{\"type\":\"session_meta\",\"source\":\"default\"}\n"
            .write(to: defaultFile, atomically: true, encoding: .utf8)
        try "{\"type\":\"session_meta\",\"source\":\"copied-backfill\"}\n"
            .write(to: copiedFile, atomically: true, encoding: .utf8)

        let files = CodexLogUsageScanner.sessionFiles(
            homes: [managed, defaultCodex],
            peerHomes: [],
            homeDirectory: { userHome }
        )

        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(
            files.first.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path },
            defaultFile.resolvingSymlinksInPath().standardizedFileURL.path
        )
    }

    func testFailedPeerInodeDiscoveryIsIncompleteAndNotCached() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-peer-discovery-failure-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userHome = root.appendingPathComponent("Users/dev", isDirectory: true)
        let managed = root.appendingPathComponent("orca/managed-home", isDirectory: true)
        let peer = root.appendingPathComponent("orca/peer-home", isDirectory: true)
        let managedSessions = managed.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        let peerSessions = peer.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: managedSessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: peerSessions, withIntermediateDirectories: true)

        let managedFile = managedSessions.appendingPathComponent("shared.jsonl")
        let peerFile = peerSessions.appendingPathComponent("shared.jsonl")
        try "{\"type\":\"session_meta\"}\n".write(to: managedFile, atomically: true, encoding: .utf8)
        try FileManager.default.linkItem(at: managedFile, to: peerFile)
        let identity = try XCTUnwrap(CodexLogUsageScanner.fileIdentity(at: peerFile))
        let attempts = PeerInodeDiscoveryAttempts()
        let discovery: @Sendable (URL) -> Set<CodexLogUsageScanner.FileIdentity>? = { _ in
            attempts.next() == 1 ? nil : [identity]
        }

        let failed = CodexLogUsageScanner.sessionFilesIfComplete(
            homes: [managed],
            peerHomes: [peer],
            homeDirectory: { userHome },
            peerInodeDiscovery: discovery
        )
        XCTAssertNil(failed, "a failed peer walk cannot authorize managed-home attribution")

        let retried = CodexLogUsageScanner.sessionFilesIfComplete(
            homes: [managed],
            peerHomes: [peer],
            homeDirectory: { userHome },
            peerInodeDiscovery: discovery
        )
        XCTAssertEqual(attempts.count, 2, "the incomplete inode set must not be memoized")
        XCTAssertTrue(retried?.isEmpty == true, "the retry must use the complete peer hardlink set")
    }

    func testStrayNonDirectoryArchiveEntryIsSkippedNotFatal() async throws {
        // A stray *file* named archived_sessions (editor artifact, partial move, …) is not usage
        // data and never heals — it must not freeze the whole card's history. Discovery skips the
        // pseudo-source and the scan completes like any other history read.
        let strayHome = try CodexLogFixture.makeHome(files: [
            "sessions/readable.jsonl": "{\"type\":\"session_meta\"}\n"
        ])
        defer { try? FileManager.default.removeItem(at: strayHome) }
        try "unreadable-root".write(
            to: strayHome.appendingPathComponent("archived_sessions"),
            atomically: true,
            encoding: .utf8
        )
        let strayScanner = CodexLogFixture.scanner(home: strayHome)
        let stray = await strayScanner.scanResult(now: Date(), pricing: .empty)
        guard case .complete = stray else {
            return XCTFail("a stray non-directory archive entry must not turn discovery incomplete")
        }

        let emptyHome = try CodexLogFixture.makeHome()
        defer { try? FileManager.default.removeItem(at: emptyHome) }
        let emptyScanner = CodexLogFixture.scanner(home: emptyHome)
        let empty = await emptyScanner.scanResult(now: Date(), pricing: .empty)
        guard case .complete(let scan, _) = empty else {
            return XCTFail("a completed empty Codex scan is valid empty history")
        }
        XCTAssertNil(scan)
    }

    func testSessionFileDiscoverySkipsStrayNonDirectoryArchiveEntry() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-partial-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent("sessions/2026", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try "{\"type\":\"session_meta\"}\n".write(
            to: sessions.appendingPathComponent("readable.jsonl"),
            atomically: true,
            encoding: .utf8
        )
        // Codex normally uses this path as a directory. A stray *file* there is not usage data and
        // never heals; discovery skips the pseudo-source and keeps the readable sessions tree.
        try "unreadable-root".write(
            to: home.appendingPathComponent("archived_sessions"),
            atomically: true,
            encoding: .utf8
        )

        let files = CodexLogUsageScanner.sessionFilesIfComplete(homes: [home])
        XCTAssertEqual(files?.count, 1, "the readable sessions tree must still be discovered")
        XCTAssertTrue(files?.first?.path.hasSuffix("sessions/2026/readable.jsonl") == true,
                      "unexpected discovery result: \(files?.first?.path ?? "nil")")
    }

    func testSessionInodeSetCachePrunesExpiredEntriesAndCapsSize() {
        let now = ProcessInfo.processInfo.systemUptime
        CodexLogUsageScanner.resetSessionInodeSetCacheForTesting()
        CodexLogUsageScanner.seedSessionInodeSetCacheForTesting(key: "expired-a", storedAt: now - 120)
        CodexLogUsageScanner.seedSessionInodeSetCacheForTesting(key: "expired-b", storedAt: now - 90)
        CodexLogUsageScanner.seedSessionInodeSetCacheForTesting(key: "fresh", storedAt: now - 1)
        let afterExpiry = CodexLogUsageScanner.lookupSessionInodeSetCacheForTesting(key: "new")
        XCTAssertEqual(afterExpiry, 2, "expired inode sets must be dropped; fresh and new remain")

        CodexLogUsageScanner.resetSessionInodeSetCacheForTesting()
        for index in 0..<40 {
            CodexLogUsageScanner.seedSessionInodeSetCacheForTesting(key: "home-\(index)", storedAt: now - 10)
        }
        let afterCap = CodexLogUsageScanner.lookupSessionInodeSetCacheForTesting(key: "trigger")
        XCTAssertLessThanOrEqual(afterCap, 32, "inode-set cache must stay bounded")
        CodexLogUsageScanner.resetSessionInodeSetCacheForTesting()
    }

}

private final class PeerInodeDiscoveryAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        attempts += 1
        return attempts
    }
}

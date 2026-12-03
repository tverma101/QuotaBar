import Foundation
import XCTest
@testable import QuotaBar

final class CodexThroughputScannerTests: XCTestCase {
    private let now = TestLocalInstant.date(2026, 6, 18, 12)

    func testModelSpansExcludeToolWaitFromTheRate() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            turnContext(at: turnStart, model: "gpt-5.2"),
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-1"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(19), turnID: "turn-1", output: 500),
            itemCompleted(
                at: turnStart.addingTimeInterval(3), turnID: "turn-1", type: "Reasoning",
                start: turnStart.addingTimeInterval(1), end: turnStart.addingTimeInterval(3)
            ),
            itemCompleted(
                at: turnStart.addingTimeInterval(10), turnID: "turn-1", type: "CommandExecution",
                start: turnStart.addingTimeInterval(3), end: turnStart.addingTimeInterval(10)
            ),
            itemCompleted(
                at: turnStart.addingTimeInterval(18), turnID: "turn-1", type: "AgentMessage",
                start: turnStart.addingTimeInterval(10), end: turnStart.addingTimeInterval(18)
            ),
            taskComplete(
                at: turnStart.addingTimeInterval(20), turnID: "turn-1",
                start: turnStart, end: turnStart.addingTimeInterval(20), ttftMilliseconds: 500
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-a.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertEqual(analysis.samples.count, 1)
        let sample = try XCTUnwrap(analysis.samples.first)
        XCTAssertEqual(sample.outputTokens, 500)
        XCTAssertEqual(sample.measuredSeconds ?? 0, 10, accuracy: 0.0001)
        XCTAssertEqual(sample.duration, 10, accuracy: 0.0001)
        XCTAssertEqual(sample.tokensPerSecond, 50, accuracy: 0.0001)
        XCTAssertEqual(sample.model, "gpt-5.2")
        XCTAssertEqual(sample.timingSource, .native)
        XCTAssertEqual(sample.timeToFirstToken ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertNil(analysis.summary?.streamingTokensPerSecond, "one sample cannot support the fit")
    }

    func testMultiResponseTurnSumsSpansAndTokens() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            turnContext(at: turnStart, model: "gpt-5.2"),
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-2"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(5), turnID: "turn-2", output: 300),
            tokenUsageRecord(at: turnStart.addingTimeInterval(12), turnID: "turn-2", output: 200),
            itemCompleted(
                at: turnStart.addingTimeInterval(2), turnID: "turn-2", type: "AgentMessage",
                start: turnStart, end: turnStart.addingTimeInterval(2)
            ),
            itemCompleted(
                at: turnStart.addingTimeInterval(12), turnID: "turn-2", type: "AgentMessage",
                start: turnStart.addingTimeInterval(9), end: turnStart.addingTimeInterval(12)
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-b.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertEqual(analysis.samples.count, 1)
        XCTAssertEqual(analysis.samples.first?.outputTokens, 500)
        XCTAssertEqual(analysis.samples.first?.measuredSeconds ?? 0, 5, accuracy: 0.0001)
        XCTAssertEqual(analysis.samples.first?.tokensPerSecond ?? 0, 100, accuracy: 0.0001)
    }

    func testResponseWithoutItsOwnSpanIsSkippedRatherThanBorrowingAnotherWindow() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-3"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(5), turnID: "turn-3", output: 300),
            tokenUsageRecord(at: turnStart.addingTimeInterval(12), turnID: "turn-3", output: 200),
            itemCompleted(
                at: turnStart.addingTimeInterval(2), turnID: "turn-3", type: "AgentMessage",
                start: turnStart, end: turnStart.addingTimeInterval(2)
            ),
            taskComplete(
                at: turnStart.addingTimeInterval(12), turnID: "turn-3",
                start: turnStart, end: turnStart.addingTimeInterval(12), ttftMilliseconds: nil
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-c.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertTrue(analysis.samples.isEmpty)
    }

    func testSingleResponseToolFreeTurnFallsBackToNativeTaskDuration() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-4"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(4), turnID: "turn-4", output: 100),
            taskComplete(
                at: turnStart.addingTimeInterval(4), turnID: "turn-4",
                start: turnStart, end: turnStart.addingTimeInterval(4), ttftMilliseconds: 250
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-d.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertEqual(analysis.samples.count, 1)
        XCTAssertEqual(analysis.samples.first?.tokensPerSecond ?? 0, 25, accuracy: 0.0001)
        XCTAssertEqual(analysis.samples.first?.timeToFirstToken ?? 0, 0.25, accuracy: 0.0001)
    }

    func testTaskFallbackIsRefusedWhenTheTurnExecutedTools() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-5"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(30), turnID: "turn-5", output: 100),
            itemCompleted(
                at: turnStart.addingTimeInterval(25), turnID: "turn-5", type: "CommandExecution",
                start: turnStart.addingTimeInterval(2), end: turnStart.addingTimeInterval(25)
            ),
            taskComplete(
                at: turnStart.addingTimeInterval(30), turnID: "turn-5",
                start: turnStart, end: turnStart.addingTimeInterval(30), ttftMilliseconds: 300
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-e.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertTrue(analysis.samples.isEmpty, "whole-turn time includes the tool run, so it cannot measure generation")
    }

    func testOlderRolloutsUseTokenCountDeltasAndIgnoreRepeatedSnapshots() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let first = tokenCount(at: turnStart.addingTimeInterval(3), output: 100, total: 100)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-6"),
            first,
            first,
            taskComplete(
                at: turnStart.addingTimeInterval(4), turnID: "turn-6",
                start: turnStart, end: turnStart.addingTimeInterval(4), ttftMilliseconds: nil
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-f.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertEqual(analysis.samples.count, 1)
        XCTAssertEqual(analysis.samples.first?.outputTokens, 100, "a stale repeated snapshot is not a second response")
        XCTAssertEqual(analysis.samples.first?.tokensPerSecond ?? 0, 25, accuracy: 0.0001)
    }

    func testTurnWithoutTimingEvidenceProducesNoSample() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-7"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(3), turnID: "turn-7", output: 100)
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-g.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertTrue(analysis.samples.isEmpty)
    }

    func testReplayedSubagentCopyLosesToTheCanonicalTurn() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        func turn(_ suffix: String, output: Int) -> String {
            [
                taskStarted(at: turnStart, start: turnStart, turnID: "shared-turn"),
                tokenUsageRecord(at: turnStart.addingTimeInterval(4), turnID: "shared-turn", output: output),
                itemCompleted(
                    at: turnStart.addingTimeInterval(4), turnID: "shared-turn", type: "AgentMessage",
                    start: turnStart, end: turnStart.addingTimeInterval(4)
                ),
                taskComplete(
                    at: turnStart.addingTimeInterval(4), turnID: "shared-turn",
                    start: turnStart, end: turnStart.addingTimeInterval(4), ttftMilliseconds: nil
                )
            ].joined(separator: "\n") + "\n"
        }
        let home = try CodexLogFixture.makeHome(files: [
            "sessions/rollout-main.jsonl": turn("main", output: 100),
            "sessions/rollout-child.jsonl": sessionMeta(at: turnStart, child: true)
                + "\n" + turn("child", output: 100)
        ])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertEqual(analysis.samples.count, 1)
        XCTAssertEqual(analysis.samples.first?.isSidechain, false)
        XCTAssertEqual(analysis.rejections[.duplicate], 1)
    }

    func testReplayedResponseRecordIsCountedOnce() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-9"),
            tokenUsageRecord(
                at: turnStart.addingTimeInterval(5), turnID: "turn-9",
                output: 300, responseID: "resp-1"
            ),
            tokenUsageRecord(
                at: turnStart.addingTimeInterval(6), turnID: "turn-9",
                output: 300, responseID: "resp-1"
            ),
            itemCompleted(
                at: turnStart.addingTimeInterval(5), turnID: "turn-9", type: "AgentMessage",
                start: turnStart, end: turnStart.addingTimeInterval(5)
            ),
            taskComplete(
                at: turnStart.addingTimeInterval(6), turnID: "turn-9",
                start: turnStart, end: turnStart.addingTimeInterval(6), ttftMilliseconds: nil
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-i.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertEqual(analysis.samples.count, 1)
        XCTAssertEqual(analysis.samples.first?.outputTokens, 300, "a replayed response_id is one response")
        XCTAssertEqual(analysis.samples.first?.tokensPerSecond ?? 0, 60, accuracy: 0.0001)
    }

    func testLegacyToolEventBlocksWholeTurnFallback() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-10"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(20), turnID: "turn-10", output: 100),
            legacyToolEnd(at: turnStart.addingTimeInterval(15), turnID: "turn-10", type: "mcp_tool_call_end"),
            taskComplete(
                at: turnStart.addingTimeInterval(20), turnID: "turn-10",
                start: turnStart, end: turnStart.addingTimeInterval(20), ttftMilliseconds: nil
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-j.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let analysis = await analyze(home: home)

        XCTAssertTrue(analysis.samples.isEmpty, "a legacy tool event makes whole-turn time model-inactive")
    }

    func testCacheSurvivesAnotherAccountCardsScan() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        func content(_ suffix: String) -> String {
            [
                taskStarted(at: turnStart, start: turnStart, turnID: "turn-\(suffix)"),
                tokenUsageRecord(
                    at: turnStart.addingTimeInterval(4), turnID: "turn-\(suffix)", output: 100
                ),
                taskComplete(
                    at: turnStart.addingTimeInterval(4), turnID: "turn-\(suffix)",
                    start: turnStart, end: turnStart.addingTimeInterval(4), ttftMilliseconds: nil
                )
            ].joined(separator: "\n") + "\n"
        }
        let homeA = try CodexLogFixture.makeHome(files: ["sessions/rollout-a.jsonl": content("a")])
        let homeB = try CodexLogFixture.makeHome(files: ["sessions/rollout-b.jsonl": content("b")])
        defer {
            try? FileManager.default.removeItem(at: homeA)
            try? FileManager.default.removeItem(at: homeB)
        }

        let scanner = CodexThroughputScanner()
        let filesA = try await sessionFiles(home: homeA)
        let filesB = try await sessionFiles(home: homeB)
        _ = await scanner.scan(files: filesA, now: now)
        _ = await scanner.scan(files: filesB, now: now)

        let again = await scanner.scan(files: filesA, now: now)
        let statistics = await scanner.statistics()
        XCTAssertEqual(again.samples.count, 1)
        XCTAssertEqual(statistics.filesReused, 1, "another card's scan must not evict this card's cache")
        XCTAssertEqual(statistics.bytesRead, 0)
    }

    func testUnchangedPassReusesTheCacheWithoutReadingTheFile() async throws {
        let turnStart = now.addingTimeInterval(-3_600)
        let content = [
            taskStarted(at: turnStart, start: turnStart, turnID: "turn-8"),
            tokenUsageRecord(at: turnStart.addingTimeInterval(4), turnID: "turn-8", output: 100),
            taskComplete(
                at: turnStart.addingTimeInterval(4), turnID: "turn-8",
                start: turnStart, end: turnStart.addingTimeInterval(4), ttftMilliseconds: nil
            )
        ].joined(separator: "\n") + "\n"
        let home = try CodexLogFixture.makeHome(files: ["sessions/rollout-h.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let scanner = CodexThroughputScanner()
        let files = try await sessionFiles(home: home)

        let first = await scanner.scan(files: files, now: now)
        let firstStatistics = await scanner.statistics()
        XCTAssertEqual(first.samples.count, 1)
        XCTAssertEqual(firstStatistics.filesParsed, 1)
        XCTAssertGreaterThan(firstStatistics.bytesRead, 0)

        let second = await scanner.scan(files: files, now: now)
        let secondStatistics = await scanner.statistics()
        XCTAssertEqual(second.samples.count, 1)
        XCTAssertEqual(secondStatistics.filesParsed, 0)
        XCTAssertEqual(secondStatistics.filesReused, 1)
        XCTAssertEqual(secondStatistics.bytesRead, 0)
    }

    // MARK: - Fixtures

    private func analyze(home: URL) async -> ThroughputAnalysis {
        let files = (try? await sessionFiles(home: home)) ?? []
        return await CodexThroughputScanner().scan(files: files, now: now)
    }

    private func sessionFiles(home: URL) async throws -> [JSONLScanning.DiscoveredFile] {
        let scanner = CodexLogFixture.scanner(home: home)
        let files = await scanner.throughputSessionFiles()
        return try XCTUnwrap(files)
    }

    private func sessionMeta(at date: Date, child: Bool) -> String {
        var payload: [String: Any] = ["id": child ? "child-session" : "root-session"]
        if child {
            payload["source"] = ["subagent": ["thread_spawn": ["parent_thread_id": "parent"]]]
        }
        return jsonLine(["timestamp": OpenUsageISO8601.string(from: date), "type": "session_meta", "payload": payload])
    }

    private func turnContext(at date: Date, model: String) -> String {
        jsonLine([
            "timestamp": OpenUsageISO8601.string(from: date),
            "type": "turn_context",
            "payload": ["model": model]
        ])
    }

    private func taskStarted(at date: Date, start: Date, turnID: String) -> String {
        jsonLine([
            "timestamp": OpenUsageISO8601.string(from: date),
            "type": "event_msg",
            "payload": [
                "type": "task_started",
                "turn_id": turnID,
                "started_at": Int(start.timeIntervalSince1970)
            ]
        ])
    }

    private func tokenUsageRecord(
        at date: Date,
        turnID: String,
        output: Int,
        responseID: String? = nil
    ) -> String {
        var payload: [String: Any] = [
            "turn_id": turnID,
            "usage": [
                "input_tokens": 100,
                "cached_input_tokens": 0,
                "output_tokens": output,
                "reasoning_output_tokens": 0,
                "total_tokens": 100 + output
            ]
        ]
        if let responseID { payload["response_id"] = responseID }
        return jsonLine([
            "timestamp": OpenUsageISO8601.string(from: date),
            "type": "token_usage_record",
            "payload": payload
        ])
    }

    private func legacyToolEnd(at date: Date, turnID: String, type: String) -> String {
        jsonLine([
            "timestamp": OpenUsageISO8601.string(from: date),
            "type": "event_msg",
            "payload": ["type": type, "turn_id": turnID]
        ])
    }

    private func itemCompleted(
        at date: Date,
        turnID: String,
        type: String,
        start: Date,
        end: Date
    ) -> String {
        jsonLine([
            "timestamp": OpenUsageISO8601.string(from: date),
            "type": "event_msg",
            "payload": [
                "type": "item_completed",
                "turn_id": turnID,
                "started_at_ms": Int(start.timeIntervalSince1970 * 1_000),
                "completed_at_ms": Int(end.timeIntervalSince1970 * 1_000),
                "item": ["type": type]
            ]
        ])
    }

    private func taskComplete(
        at date: Date,
        turnID: String,
        start: Date,
        end: Date,
        ttftMilliseconds: Int?
    ) -> String {
        var payload: [String: Any] = [
            "type": "task_complete",
            "turn_id": turnID,
            "started_at": Int(start.timeIntervalSince1970),
            "completed_at": Int(end.timeIntervalSince1970)
        ]
        if let ttftMilliseconds { payload["time_to_first_token_ms"] = ttftMilliseconds }
        return jsonLine([
            "timestamp": OpenUsageISO8601.string(from: date),
            "type": "event_msg",
            "payload": payload
        ])
    }

    private func tokenCount(at date: Date, output: Int, total: Int) -> String {
        jsonLine([
            "timestamp": OpenUsageISO8601.string(from: date),
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": [
                        "input_tokens": 100,
                        "cached_input_tokens": 0,
                        "output_tokens": output,
                        "reasoning_output_tokens": 0,
                        "total_tokens": 100 + output
                    ],
                    "total_token_usage": [
                        "input_tokens": 100,
                        "cached_input_tokens": 0,
                        "output_tokens": total,
                        "reasoning_output_tokens": 0,
                        "total_tokens": 100 + total
                    ]
                ]
            ]
        ])
    }

    private func jsonLine(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }
}

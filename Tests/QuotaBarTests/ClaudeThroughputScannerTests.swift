import Foundation
import XCTest
@testable import QuotaBar

final class ClaudeThroughputScannerTests: XCTestCase {
    private let now = TestLocalInstant.date(2026, 6, 18, 12)

    func testMeasuresRequestAcrossBlocksAndPastMidStreamAttachments() async throws {
        let start = now.addingTimeInterval(-3_600)
        let content = [
            user(at: start, uuid: "u1"),
            assistant(at: start.addingTimeInterval(4), uuid: "a1", parent: "u1", requestID: "req-1", output: 100),
            attachment(at: start.addingTimeInterval(5), uuid: "x1", parent: "a1"),
            assistant(at: start.addingTimeInterval(10), uuid: "a2", parent: "x1", requestID: "req-1", output: 100)
        ].joined(separator: "\n") + "\n"
        let home = try ClaudeLogFixture.makeHome(files: ["project/session.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let result = try await analyze(home: home)

        XCTAssertEqual(result.analysis.samples.count, 1)
        let sample = try XCTUnwrap(result.analysis.samples.first)
        XCTAssertEqual(sample.outputTokens, 100, "usage is per request, not per content block")
        XCTAssertEqual(sample.duration, 10, accuracy: 0.0001)
        XCTAssertEqual(sample.model, "claude-opus-5")
        XCTAssertEqual(sample.timingSource, .derived)
        XCTAssertFalse(sample.isSidechain)
        XCTAssertEqual(result.analysis.summary?.medianTokensPerSecond ?? 0, 10, accuracy: 0.0001)
    }

    func testDeduplicatesAReplayedRequestAcrossFilesAndKeepsTheMainChainCopy() async throws {
        let start = now.addingTimeInterval(-3_600)
        let main = [
            user(at: start, uuid: "m-u1"),
            assistant(at: start.addingTimeInterval(2), uuid: "m-a1", parent: "m-u1", requestID: "shared-req", output: 100)
        ].joined(separator: "\n") + "\n"
        let replay = [
            user(at: start, uuid: "s-u1"),
            assistant(
                at: start.addingTimeInterval(1), uuid: "s-a1", parent: "s-u1",
                requestID: "shared-req", output: 200, isSidechain: true
            )
        ].joined(separator: "\n") + "\n"
        let home = try ClaudeLogFixture.makeHome(files: [
            "project/main.jsonl": main,
            "project/sidechain.jsonl": replay
        ])
        defer { try? FileManager.default.removeItem(at: home) }

        let result = try await analyze(home: home)

        XCTAssertEqual(result.analysis.samples.count, 1)
        XCTAssertEqual(result.analysis.samples.first?.outputTokens, 100)
        XCTAssertEqual(result.analysis.samples.first?.isSidechain, false)
        XCTAssertEqual(result.analysis.rejections[.duplicate], 1)
    }

    func testSkipsATurnWhoseTriggerIsOutsideTheTailOrMissing() async throws {
        let start = now.addingTimeInterval(-3_600)
        let content = [
            assistant(at: start.addingTimeInterval(2), uuid: "a1", parent: "not-in-this-file", requestID: "req-1", output: 100)
        ].joined(separator: "\n") + "\n"
        let home = try ClaudeLogFixture.makeHome(files: ["project/session.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let result = try await analyze(home: home)

        XCTAssertTrue(result.analysis.samples.isEmpty)
        XCTAssertNil(result.analysis.summary)
    }

    func testDetectorRejectsATurnLongerThanFifteenMinutes() async throws {
        let start = now.addingTimeInterval(-7_200)
        let content = [
            user(at: start, uuid: "u1"),
            assistant(at: start.addingTimeInterval(1_000), uuid: "a1", parent: "u1", requestID: "req-1", output: 100)
        ].joined(separator: "\n") + "\n"
        let home = try ClaudeLogFixture.makeHome(files: ["project/session.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let result = try await analyze(home: home)

        XCTAssertTrue(result.analysis.samples.isEmpty)
        XCTAssertEqual(result.analysis.rejections[.tooLong], 1)
    }

    func testMalformedAndUnrelatedLinesDoNotStopAHealthyTurn() async throws {
        let start = now.addingTimeInterval(-3_600)
        let content = [
            "{not json",
            #"{"timestamp":"garbage","type":"assistant","message":{"usage":{"output_tokens":50}}}"#,
            user(at: start, uuid: "u1"),
            assistant(at: start.addingTimeInterval(2), uuid: "a1", parent: "u1", requestID: "req-1", output: 100)
        ].joined(separator: "\n") + "\n"
        let home = try ClaudeLogFixture.makeHome(files: ["project/session.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let result = try await analyze(home: home)

        XCTAssertEqual(result.analysis.samples.count, 1)
        XCTAssertEqual(result.analysis.samples.first?.outputTokens, 100)
    }

    func testUnchangedPassReusesTheCacheWithoutReadingTheFile() async throws {
        let start = now.addingTimeInterval(-3_600)
        let content = [
            user(at: start, uuid: "u1"),
            assistant(at: start.addingTimeInterval(2), uuid: "a1", parent: "u1", requestID: "req-1", output: 100)
        ].joined(separator: "\n") + "\n"
        let home = try ClaudeLogFixture.makeHome(files: ["project/session.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }

        let scanner = ClaudeThroughputScanner()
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
        XCTAssertEqual(secondStatistics.bytesRead, 0, "an unchanged transcript must cost no file reads")
    }

    func testCacheSurvivesAnotherAccountCardsScan() async throws {
        let start = now.addingTimeInterval(-3_600)
        func content(_ suffix: String) -> String {
            [
                user(at: start, uuid: "u-\(suffix)"),
                assistant(
                    at: start.addingTimeInterval(2), uuid: "a-\(suffix)", parent: "u-\(suffix)",
                    requestID: "req-\(suffix)", output: 100
                )
            ].joined(separator: "\n") + "\n"
        }
        let homeA = try ClaudeLogFixture.makeHome(files: ["project/a.jsonl": content("a")])
        let homeB = try ClaudeLogFixture.makeHome(files: ["project/b.jsonl": content("b")])
        defer {
            try? FileManager.default.removeItem(at: homeA)
            try? FileManager.default.removeItem(at: homeB)
        }

        let scanner = ClaudeThroughputScanner()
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

    func testAppendedTurnIsPickedUpAndAnUnterminatedLineIsIgnored() async throws {
        let start = now.addingTimeInterval(-3_600)
        let content = [
            user(at: start, uuid: "u1"),
            assistant(at: start.addingTimeInterval(2), uuid: "a1", parent: "u1", requestID: "req-1", output: 100)
        ].joined(separator: "\n") + "\n"
        let home = try ClaudeLogFixture.makeHome(files: ["project/session.jsonl": content])
        defer { try? FileManager.default.removeItem(at: home) }
        let source = home.appendingPathComponent("projects/project/session.jsonl")
        let scanner = ClaudeThroughputScanner()
        let files = try await sessionFiles(home: home)
        _ = await scanner.scan(files: files, now: now)

        let nextStart = start.addingTimeInterval(60)
        let nextLines = [
            user(at: nextStart, uuid: "u2"),
            assistant(at: nextStart.addingTimeInterval(4), uuid: "a2", parent: "u2", requestID: "req-2", output: 200)
        ]
        // A writer can be caught mid-record. Append the complete user line and only the first 20
        // bytes of the assistant record; the incomplete record must not become a sample.
        let handle = try FileHandle(forWritingTo: source)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((nextLines[0] + "\n" + String(nextLines[1].prefix(20))).utf8))
        try handle.close()

        let stillOne = await scanner.scan(files: try await sessionFiles(home: home), now: now.addingTimeInterval(10))
        XCTAssertEqual(stillOne.samples.count, 1, "the half-written assistant line is ignored")

        let handle2 = try FileHandle(forWritingTo: source)
        try handle2.seekToEnd()
        try handle2.write(contentsOf: Data((String(nextLines[1].dropFirst(20)) + "\n").utf8))
        try handle2.close()

        let complete = await scanner.scan(files: try await sessionFiles(home: home), now: now.addingTimeInterval(20))
        XCTAssertEqual(complete.samples.count, 2)
        XCTAssertEqual(complete.summary?.sampleCount, 2)
    }

    func testOnlyTheMostRecentlyWrittenFilesAreConsidered() async throws {
        let start = now.addingTimeInterval(-3_600)
        func content(_ suffix: String) -> String {
            [
                user(at: start, uuid: "u-\(suffix)"),
                assistant(
                    at: start.addingTimeInterval(2), uuid: "a-\(suffix)", parent: "u-\(suffix)",
                    requestID: "req-\(suffix)", output: 100
                )
            ].joined(separator: "\n") + "\n"
        }
        let home = try ClaudeLogFixture.makeHome(files: [
            "project/a.jsonl": content("a"),
            "project/b.jsonl": content("b"),
            "project/c.jsonl": content("c")
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        // Give the files distinct, deterministic mtimes so the bound is observable.
        let base = now.addingTimeInterval(-1_000)
        for (offset, name) in ["a", "b", "c"].enumerated() {
            try FileManager.default.setAttributes(
                [.modificationDate: base.addingTimeInterval(TimeInterval(offset))],
                ofItemAtPath: home.appendingPathComponent("projects/project/\(name).jsonl").path
            )
        }

        let scanner = ClaudeThroughputScanner(maximumFiles: 2)
        let analysis = await scanner.scan(files: try await sessionFiles(home: home), now: now)

        XCTAssertEqual(analysis.samples.count, 2)
        XCTAssertEqual(Set(analysis.samples.map(\.identity)), ["claude:req-b", "claude:req-c"])
    }

    // MARK: - Fixtures

    private func analyze(
        home: URL,
        maximumFiles: Int = 24,
        maximumTailBytes: Int = 1_048_576
    ) async throws -> (analysis: ThroughputAnalysis, statistics: ClaudeThroughputScanner.Statistics) {
        let files = try await sessionFiles(home: home)
        let scanner = ClaudeThroughputScanner(
            maximumFiles: maximumFiles,
            maximumTailBytes: maximumTailBytes
        )
        let analysis = await scanner.scan(files: files, now: now)
        return (analysis, await scanner.statistics())
    }

    private func sessionFiles(home: URL) async throws -> [JSONLScanning.DiscoveredFile] {
        let scanner = ClaudeLogUsageScanner(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": home.path]),
            homeDirectory: { home },
            incrementalScanner: IncrementalJSONLScanner<ClaudeLogUsageScanner.Entry>(),
            cacheIdentityOverride: home.path
        )
        let files = await scanner.throughputFiles()
        return try XCTUnwrap(files)
    }

    private func user(at date: Date, uuid: String) -> String {
        jsonLine([
            "type": "user",
            "uuid": uuid,
            "timestamp": OpenUsageISO8601.string(from: date),
            "message": ["role": "user", "content": "hello"]
        ])
    }

    private func attachment(at date: Date, uuid: String, parent: String?) -> String {
        var object: [String: Any] = [
            "type": "attachment",
            "uuid": uuid,
            "timestamp": OpenUsageISO8601.string(from: date),
            "attachment": ["type": "deferred_tools_record"]
        ]
        if let parent { object["parentUuid"] = parent }
        return jsonLine(object)
    }

    private func assistant(
        at date: Date,
        uuid: String,
        parent: String?,
        requestID: String,
        output: Int,
        model: String = "claude-opus-5",
        isSidechain: Bool = false
    ) -> String {
        var message: [String: Any] = [
            "id": "msg-\(requestID)",
            "model": model,
            "role": "assistant",
            "content": [["type": "text", "text": "response"]],
            "usage": [
                "input_tokens": 10,
                "output_tokens": output,
                "cache_read_input_tokens": 0,
                "cache_creation_input_tokens": 0
            ]
        ]
        message["id"] = "msg-\(requestID)"
        var object: [String: Any] = [
            "type": "assistant",
            "uuid": uuid,
            "timestamp": OpenUsageISO8601.string(from: date),
            "requestId": requestID,
            "message": message
        ]
        if let parent { object["parentUuid"] = parent }
        if isSidechain { object["isSidechain"] = true }
        return jsonLine(object)
    }

    private func jsonLine(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }
}

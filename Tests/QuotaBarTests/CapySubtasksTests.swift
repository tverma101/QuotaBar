import XCTest
@testable import QuotaBar

/// Counting subtasks whose own chats were never opened on this Mac.
final class CapySubtasksTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    func testUnopenedSubtasksCountTheirLastReportedTotal() {
        let subtasks = read([
            list("main", at: "01:00", [row(1, input: 100, cached: 800, output: 100)]),
            list("main", at: "01:10", [row(2, input: 10, cached: 80, output: 10), row(1, input: 200, cached: 1600, output: 200)]),
            finished("main", at: "01:05", index: 1, child: "one"), finished("main", at: "01:05", index: 2, child: "two")
        ])
        let (usage, unfinished) = subtasks.missingUsage(replies: ["main": 5000])
        XCTAssertEqual(usage.map(\.tokens).sorted(), [100, 2000])
        XCTAssertEqual(usage.first { $0.tokens == 2000 }?.usage, TokenBreakdown(input: 200, cacheRead: 1600, output: 200))
        XCTAssertEqual(Set(usage.map(\.model)), ["deepseek/deepseek-v4.1-flash-1214-ads"])
        XCTAssertEqual(unfinished, [])
    }

    func testATotalReadBeforeTheSubtaskFinishedIsALowerBound() {
        let running = [list("main", at: "01:00", [row(1, input: 100, cached: 800, output: 100)])]
        XCTAssertEqual(read(running).missingUsage(replies: [:]).unfinished.count, 1)
        let done = read(running + [finished("main", at: "01:05", index: 1, child: "one")]).missingUsage(replies: [:])
        XCTAssertEqual(done.usage.map(\.tokens), [1000])
        XCTAssertEqual(done.unfinished, [date("01:05")])
    }

    func testAnOpenedSubtaskIsNotCountedTwice() {
        let events = [
            list("main", at: "01:10", [row(1, input: 100, cached: 800, output: 100)]),
            finished("main", at: "01:05", index: 1, child: "one")
        ]
        XCTAssertEqual(read(events).missingUsage(replies: ["one": 1000]).usage, [])
        XCTAssertEqual(read(events).missingUsage(replies: ["one": 400]).usage.map(\.tokens), [600])
    }

    func testAnOpenedSubtaskStillRunningIsMatchedByWhoStartedIt() {
        let events = [
            list("main", at: "01:10", [row(1, input: 100, cached: 800, output: 100)]),
            message("one", at: "01:00", from: "main"), message("main", at: "00:50", from: nil),
            // A later message from the subtask must not make it the parent.
            message("main", at: "01:09", from: "one")
        ]
        XCTAssertEqual(read(events).missingUsage(replies: ["main": 50, "one": 700]).usage.map(\.tokens), [300])
        XCTAssertEqual(read(events).missingUsage(replies: ["main": 50, "one": 1200]).usage, [])
    }

    func testASubtasksTotalAlreadyIncludesItsOwnSubtasks() {
        let events = [
            list("main", at: "03:00", [row(1, input: 1000, cached: 0, output: 0)]),
            finished("main", at: "02:00", index: 1, child: "one"),
            list("one", at: "01:30", [row(1, input: 300, cached: 0, output: 0)]),
            finished("one", at: "01:20", index: 1, child: "nested")
        ]
        // 700 replies saved from "one" plus the 300 its own subtask used make up the whole 1,000.
        XCTAssertEqual(read(events).missingUsage(replies: ["one": 700]).usage.map(\.tokens), [300])
    }

    func testEachDayGetsWhatTheTotalGrewBy() {
        let subtasks = read([
            list("main", at: "23:00", [row(1, input: 600, cached: 0, output: 0)]),
            list("main", on: "2026-12-24", at: "01:00", [row(1, input: 900, cached: 0, output: 100)]),
            finished("main", on: "2026-12-24", at: "00:30", index: 1, child: "one")
        ])
        let usage = subtasks.missingUsage(replies: [:]).usage.sorted { $0.date < $1.date }
        XCTAssertEqual(usage.map(\.tokens), [600, 400])
        XCTAssertEqual(usage.map { $0.usage?.totalTokens }, [600, 400])
    }

    func testRowsTheAgentKeptFillInAShortenedList() {
        var event = list("main", at: "01:00", [row(2, input: 100, cached: 800, output: 100)])
        event = replacing(event, value: [["path": "1", "status": "done", "tokens": 500], ["path": "x", "status": "done", "tokens": 9]])
        let usage = read([event]).missingUsage(replies: [:]).usage
        XCTAssertEqual(usage.map(\.tokens).sorted(), [500, 1000])
        XCTAssertEqual(usage.first { $0.tokens == 500 }?.usage, TokenBreakdown(input: 50, cacheRead: 400, output: 50))
    }

    func testOnlyWholeFieldLinesInAPreviewAreRead() {
        let lines = [
            "[\n  {", "\"path\": \"1\",", "\t\"model\": \"caf\u{E9}/model\",  ", "\"tokens\": 12x,", "\"tokens\": 1234567890123456,",
            "\"tokens\": \"70\",", "\"tokens\": -5,", "\"tokens\":80,", "\"tokens\": 90 ,", "text \"tokens\": 91,", "\"tokens\": ",
            "\"note\": \"a \\\"tokens\\\": 92\",", "   \"tokens\": 1000", "\"tokens\": 2000,", "\"path\": \""
        ]
        let preview = V8Value.object(["tool": .string("subagent_list"), "preview": .object(["text": .string(lines.joined(separator: "\n"))])])
        let subtasks = read([event("main", "2026-12-23", "01:00", "tool_result", ["data": .object(["calls": .array([preview])])])])
        XCTAssertEqual(subtasks.subtasks.values.map(\.total), [1000])
        XCTAssertEqual(subtasks.subtasks.values.first?.model, "caf\u{E9}/model")
    }

    func testNumbersInOtherToolOutputAreIgnored() {
        var event = list("main", at: "01:00", [row(1, input: 100, cached: 0, output: 0)], tool: "read")
        event = replacing(event, value: [["path": "1", "status": "done", "tokens": 500]])
        XCTAssertEqual(read([event]).missingUsage(replies: [:]).usage, [])
        // Chat text that quotes the same fields has escaped quotes.
        let quoted = list("main", at: "01:00", [], text: "{\n  \"text\": \"\\n \\\"path\\\": \\\"1\\\",\\n \\\"tokens\\\": 5\"\n}")
        XCTAssertEqual(read([quoted]).missingUsage(replies: [:]).usage, [])
    }

    func testReadingTheSameChatAgainChangesNothing() {
        let events = [
            list("main", at: "01:00", [row(1, input: 100, cached: 0, output: 0)]),
            list("main", at: "01:10", [row(1, input: 200, cached: 0, output: 0)])
        ]
        var twice = read(events)
        twice.merge(read(events), since: .distantPast, calendar: calendar)
        XCTAssertEqual(twice, read(events))
        XCTAssertEqual(twice.subtasks.values.first?.reports.count, 1, "one report a day is enough")
    }

    func testThreadSummariesFillOnlyTheGapAboveSubtasksAcrossMidnight() {
        func summary(_ time: String, _ input: Double) -> V8Value {
            .object([
                "key": .string(#"ep:jams.usageSummary:{"params":{"jamId":"main"}}"#),
                "updatedAtMs": .number(OpenUsageISO8601.date(from: time)!.timeIntervalSince1970 * 1000),
                "value": .object(["totalTokens": .object(["input": .number(input), "output": .number(100)])])
            ])
        }
        let events = [
            list("main", at: "21:00", [row(1, input: 600, cached: 0, output: 0)]),
            summary("2026-12-23T22:00:00.000Z", 900),
            summary("2026-12-24T01:00:00.000Z", 1250)
        ]
        let result = read(events).missingUsage(replies: ["main": 200])
        XCTAssertEqual(result.usage.map(\.tokens).sorted(), [200, 350, 600])
        XCTAssertEqual(result.usage.filter { calendar.component(.day, from: $0.date) == 24 }.map(\.tokens), [350])
    }

    func testSummaryKeepsSecondaryModelWithoutRepeatingSavedTokens() {
        func row(_ model: String, _ input: Double) -> V8Value {
            .object(["entryId": .string(model), "tokens": .object(["input": .number(input), "output": .number(0)])])
        }
        func summary(at date: Date, primary: Double) -> V8Value {
            .object([
                "key": .string(#"ep:jams.usageSummary:{"params":{"jamId":"main"}}"#),
                "updatedAtMs": .number(date.timeIntervalSince1970 * 1000),
                "value": .object([
                    "totalTokens": .object(["input": .number(primary + 639), "output": .number(0)]),
                    "models": .array([row("deepseek", primary), row("luna", 639)])
                ])
            ])
        }
        let first = summary(at: date("01:00"), primary: 10_000)
        let nextDay = OpenUsageISO8601.date(from: "2026-12-24T01:00:00.000Z")!
        let result = read([first, first, summary(at: nextDay, primary: 11_000)]).missingUsage(
            replies: ["main": 8100], replyModels: ["main": ["deepseek": 8000, "luna": 100]]
        )
        XCTAssertEqual(result.usage.filter { $0.model == "luna" }.map(\.tokens), [539])
        XCTAssertEqual(result.usage.filter { $0.model == "deepseek" }.map(\.tokens), [2000, 1000])
        XCTAssertEqual(result.usage.filter { $0.date == nextDay }.map(\.tokens), [1000])
    }

    // MARK: - Fixtures

    private func read(_ events: [V8Value]) -> CapySubtasks {
        var found = CapySubtasks(), merged = CapySubtasks()
        events.forEach { found.read($0) }
        merged.merge(found, since: .distantPast, calendar: calendar)
        return merged
    }

    private func date(_ time: String) -> Date { OpenUsageISO8601.date(from: "2026-12-23T\(time):00.000Z")! }

    private func event(_ chat: String, _ day: String, _ time: String, _ kind: String, _ payload: [String: V8Value]) -> V8Value {
        .object(["jamId": .string(chat), "kind": .string(kind), "createdAt": .string("\(day)T\(time):00.000Z"), "payload": .object(payload)])
    }

    private func message(_ chat: String, at time: String, from sender: String?) -> V8Value {
        let actor: [String: V8Value] = sender.map { ["type": .string("agent"), "jamId": .string($0)] } ?? ["type": .string("user")]
        return event(chat, "2026-12-23", time, "message", ["actor": .object(actor)])
    }

    private func finished(_ chat: String, on day: String = "2026-12-23", at time: String, index: Int, child: String) -> V8Value {
        event(chat, day, time, "task_completion", ["childJamId": .string(child), "localIndex": .number(Double(index))])
    }

    /// One entry of Capy's `subagent_list` output, laid out the way Capy saves it.
    private func row(_ index: Int, input: Int, cached: Int, output: Int) -> String {
        """
            {
              "path": "\(index)",
              "title": "A \\"quoted\\" title",
              "status": "working",
              "model": "deepseek/deepseek-v4.1-flash-1214-ads",
              "cost": {
                "dollars": "$0.00",
                "tokens": \(input + cached + output),
                "token_kinds": {
                  "uncached_input": \(input),
                  "cache_read": \(cached),
                  "cache_write": 0,
                  "output": \(output),
                  "reasoning": 5
                },
                "routes": [
                  {
                    "model": "another/model",
                    "tokens": 1
                  }
                ]
              }
            },
        """
    }

    private func list(
        _ chat: String, on day: String = "2026-12-23", at time: String, _ rows: [String],
        tool: String = "subagent_list", text: String? = nil
    ) -> V8Value {
        let preview = V8Value.object(["text": .string(text ?? "{\n  \"tasks\": [\n" + rows.joined(separator: "\n") + "\n  ]\n}")])
        return event(chat, day, time, "tool_result", ["data": .object([
            "calls": .array([.object(["tool": .string(tool), "preview": preview])])
        ])])
    }

    private func replacing(_ event: V8Value, value rows: [[String: Any]]) -> V8Value {
        guard case .object(var fields) = event, case .object(var payload)? = fields["payload"],
              case .object(var data)? = payload["data"] else { return event }
        data["value"] = .array(rows.map { row in
            .object(row.mapValues { ($0 as? Int).map { .number(Double($0)) } ?? .string("\($0)") })
        })
        payload["data"] = .object(data)
        fields["payload"] = .object(payload)
        return .object(fields)
    }
}

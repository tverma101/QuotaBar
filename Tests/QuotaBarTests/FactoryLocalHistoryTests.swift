import XCTest
@testable import QuotaBar

@MainActor
final class FactoryLocalHistoryTests: XCTestCase {
    private var directory: URL!
    private var history: FactoryLocalHistory!
    private nonisolated static let now = OpenUsageISO8601.date(from: "2026-12-22T18:00:00Z")!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("factory-\(UUID())")
        history = FactoryLocalHistory(
            sessions: directory.appendingPathComponent("sessions"),
            ledger: directory.appendingPathComponent("saved/factory-usage.json")
        )
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    func testTurnsAreDatedByTheLastMessageAndSplitByModel() throws {
        try write("project/a.jsonl", [
            message("2026-12-21T10:00:00Z"), turn("one", ["glm": (100, 20, 300, 4), "opus": (1, 2, 3, 0)]),
            message("2026-12-22T10:00:00Z"), turn("two", ["glm": (10, 0, 0, 0)])
        ])
        let (receipts, isIncomplete) = history.receipts(now: Self.now)
        XCTAssertFalse(isIncomplete)
        XCTAssertEqual(receipts.map(\.id), ["one|glm", "one|opus", "two|glm"])
        XCTAssertEqual(receipts.map(\.usage.totalTokens), [424, 6, 10])
        XCTAssertEqual([receipts[0].input, receipts[0].output, receipts[0].cacheRead, receipts[0].cacheWrite], [100, 20, 300, 4])
        XCTAssertEqual(receipts[0].date, OpenUsageISO8601.date(from: "2026-12-21T10:00:00Z"))
        XCTAssertEqual(receipts[2].date, OpenUsageISO8601.date(from: "2026-12-22T10:00:00Z"))
    }

    func testASubAgentIsCountedOnceFromItsOwnSession() throws {
        try write("parent.jsonl", [message("2026-12-22T10:00:00Z"), turn("parent", ["glm": (100, 0, 0, 0)], child: ["glm": (40, 0, 0, 0)])])
        try write("child.jsonl", [message("2026-12-22T10:00:00Z"), turn("child", ["glm": (40, 0, 0, 0)])])
        XCTAssertEqual(history.receipts(now: Self.now).0.map(\.usage.totalTokens).reduce(0, +), 140)
    }

    func testCountsSavedByTheOldFormatLoseOnlyTheRepeatedSubAgentTokens() throws {
        func receipt(_ id: String) -> [String: Any] {
            ["id": id, "date": Self.now.timeIntervalSinceReferenceDate - 60, "model": "glm",
             "input": 5, "cacheRead": 0, "cacheWrite": 0, "output": 0]
        }
        try FileManager.default.createDirectory(at: history.ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["version": 1, "source": "", "receipts": [receipt("old|glm"), receipt("old|child|glm")]])
            .write(to: history.ledger)
        XCTAssertEqual(history.receipts(now: Self.now).0.map(\.id), ["old|glm"])
    }

    func testCountsSurviveDroidClearingItsSessions() throws {
        try write("a.jsonl", [message("2026-12-22T10:00:00Z"), turn("one", ["glm": (100, 0, 0, 0)])])
        XCTAssertEqual(history.receipts(now: Self.now).0.count, 1)
        try FileManager.default.removeItem(at: history.sessions)
        XCTAssertTrue(history.hasLocalHistory())
        XCTAssertEqual(history.receipts(now: Self.now).0.map(\.id), ["one|glm"])
    }

    func testAnUnreadableSessionIsReportedAndRetried() throws {
        try write("a.jsonl", [message("2026-12-22T10:00:00Z"), turn("one", ["glm": (100, 0, 0, 0)])])
        let file = history.sessions.appendingPathComponent("a.jsonl").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
        XCTAssertTrue(history.receipts(now: Self.now).isIncomplete)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        let (receipts, isIncomplete) = history.receipts(now: Self.now)
        XCTAssertFalse(isIncomplete)
        XCTAssertEqual(receipts.count, 1)
    }

    func testSignedOutCardKeepsLocalUsageBesideTheWarning() async throws {
        try write("a.jsonl", [message("2026-12-22T10:00:00Z"), turn("one", ["glm": (100, 20, 300, 0)])])
        let snapshot = await provider().refresh()
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(snapshot.warning, FactoryUsageError.signIn.localizedDescription)
        XCTAssertEqual(snapshot.usageHistory?.series.daily.reduce(0) { $0 + $1.totalTokens }, 420)
        XCTAssertNotNil(snapshot.historyRefreshedAt)
        let isSetUp = await provider().hasLocalCredentials()
        XCTAssertTrue(isSetUp)
    }

    func testSignedOutCardWithoutSessionsStillFails() async {
        let snapshot = await provider().refresh()
        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        let isSetUp = await provider().hasLocalCredentials()
        XCTAssertFalse(isSetUp)
    }

    func testSpendRowsStartOnDemandWithTheTrendVisible() {
        let ids = provider().widgetDescriptors.map(\.id)
        XCTAssertEqual(Array(ids.suffix(4)), ["factory.trend", "factory.today", "factory.yesterday", "factory.last30"])
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.allSatisfy(DefaultLayout.metricIDs.contains))
        XCTAssertEqual(ids.filter(DefaultLayout.expandedMetricIDs.contains), ["factory.today", "factory.yesterday", "factory.last30"])
        XCTAssertFalse(ids.contains(where: DefaultLayout.pinnedMetricIDs.contains))
    }

    // MARK: - Fixtures

    private typealias Tokens = (input: Int, output: Int, cacheRead: Int, cacheWrite: Int)

    private func provider() -> FactoryProvider {
        FactoryProvider(
            auth: FactoryAuthStore(files: FakeFiles([:]), keychain: FakeKeychain(nil), environment: FakeEnvironment([:])),
            history: history, pricing: { TestPricing.bundled }, now: { Self.now }
        )
    }

    private func message(_ timestamp: String) -> [String: Any] {
        ["type": "message", "timestamp": timestamp, "message": ["role": "assistant", "content": #"about "agent_turn_figures""#]]
    }

    private func turn(_ id: String, _ models: [String: Tokens], child: [String: Tokens] = [:]) -> [String: Any] {
        func usage(_ models: [String: Tokens]) -> [String: Any] {
            ["byModel": models.mapValues {
                ["inputTokens": $0.input, "outputTokens": $0.output,
                 "cacheReadTokens": $0.cacheRead, "cacheCreationTokens": $0.cacheWrite]
            }]
        }
        return ["type": "agent_turn_figures", "turnId": id,
                "figures": ["tokenUsage": usage(models), "childTokenUsage": usage(child)]]
    }

    private func write(_ path: String, _ lines: [[String: Any]]) throws {
        let file = history.sessions.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n" }
            .joined().write(to: file, atomically: true, encoding: .utf8)
    }
}

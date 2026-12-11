import CryptoKit
import XCTest
@testable import QuotaBar

final class NativeSubscriptionProviderTests: XCTestCase {
    @MainActor
    func testMuseUsageCommandReadsOfficialJSON() throws {
        let stdout = #"{"schemaVersion":1,"allowance":{"tier":"Pro","window":{"usedPercent":42,"resetsAtMs":2000000},"weekly":{"usedPercent":13,"resetsAtMs":3000000}},"reason":null}"#
        let runner = CannedMuseRunner(stdout: stdout)
        let command = MuseUsageCommand(
            runner: runner,
            environment: FakeEnvironment(["PATH": "/fixture", "MUSE_AUTH_PATH": "/fixture/auth.json"]),
            files: FakeFiles(["/fixture/auth.json": "{}"]),
            home: "/fixture-home",
            isExecutable: { $0 == "/fixture/muse" }
        )

        let allowance = try command.usage().quota()
        XCTAssertEqual(allowance.tier, "Pro")
        let lines = try allowance.lines()
        XCTAssertEqual(lines.count, 2)
        assertProgress(lines[0], label: "Session", used: 42, limit: 100)
        assertProgress(lines[1], label: "Weekly", used: 13, limit: 100)
        guard case .progress(_, _, _, _, let reset, _, _, _) = lines[0] else {
            return XCTFail("Missing session reset")
        }
        XCTAssertEqual(reset, Date(timeIntervalSince1970: 2000))
    }

    @MainActor
    func testMuseUsageCommandMapsNoAllowance() throws {
        let runner = CannedMuseRunner(stdout: #"{"schemaVersion":1,"allowance":null,"reason":"no_allowance","hint":null}"#)
        let command = MuseUsageCommand(
            runner: runner,
            environment: FakeEnvironment(["PATH": "/fixture", "MUSE_AUTH_PATH": "/fixture/auth.json"]),
            files: FakeFiles(["/fixture/auth.json": "{}"]),
            home: "/fixture-home",
            isExecutable: { $0 == "/fixture/muse" }
        )

        XCTAssertThrowsError(try command.usage().quota()) { error in
            guard case MuseUsageError.noAllowance = error else {
                return XCTFail("Expected noAllowance, got \(error)")
            }
        }
    }

    @MainActor
    func testMuseFallsBackToT3WithoutDuplicatingCompletionsOrReassigningBridgeUsage() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let t3Muse = home.appendingPathComponent("t3-muse")
        let bridge = home.appendingPathComponent("bridge")
        let native = MusePaths.sessionsDirectory(homeDirectory: home)
        let cache = home.appendingPathComponent(".t3/userdata")
        func write(_ root: URL, subdirectory: String, lines: [String]) throws {
            let dir = root.appendingPathComponent(subdirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(
                to: dir.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8
            )
        }
        func record(_ id: String, original: String, input: Int = 120) -> String {
            """
            {"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"id":"\(id)","recorded_at":1790000000000000,"stream":{"kind":"session"},"payload":{"source_run_record_id":"\(original)","event":{"kind":"model_completed","model":"muse-ember-1.1","usage":{"input_tokens":\(input),"output_tokens":30,"cached_tokens":50,"reasoning_tokens":10}}}}
            """
        }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let cacheData = try JSONEncoder().encode(["first": t3Muse.path, "alias": t3Muse.path, "bridge": bridge.path])
        let entries = String(decoding: cacheData, as: UTF8.self)
        try Data("{\"version\":1,\"entries\":\(entries)}".utf8).write(
            to: cache.appendingPathComponent("usage-muse-home-cache-v1.json")
        )
        try write(t3Muse, subdirectory: "sessions/one", lines: [record("first", original: "same-inference")])
        try write(t3Muse, subdirectory: "sessions/two", lines: [record("copy", original: "same-inference")])
        try write(bridge, subdirectory: "sessions/one", lines: [record("go", original: "unrelated", input: 990)])

        let history = MuseLocalHistory(
            environment: FakeEnvironment(["QUOTABAR_OPENCODE_MUSE_SESSIONS": bridge.appendingPathComponent("sessions").path]),
            home: home
        )
        let fallback = await history.scan(now: now)
        XCTAssertEqual(fallback?.series.daily.first?.totalTokens, 150)
        XCTAssertEqual(fallback?.modelUsage?.daily.first?.models.first?.model, "muse-ember-1.1")
        XCTAssertNil(fallback?.series.daily.first?.costUSD)

        try write(native, subdirectory: "one", lines: [record("native", original: "native", input: 80)])
        let primary = await history.scan(now: now)
        XCTAssertEqual(primary?.series.daily.first?.totalTokens, 110, "the T3 fallback does not supplement native history")

        let session = native.appendingPathComponent("one/session.jsonl")
        let handle = try FileHandle(forWritingTo: session)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let next = record("next", original: "next", input: 20)
        try handle.write(contentsOf: Data(next.dropLast().utf8))
        let partial = await history.scan(now: now)
        XCTAssertEqual(partial?.series.daily.first?.totalTokens, 110)
        try handle.write(contentsOf: Data("}\n".utf8))
        let updated = await history.scan(now: now)
        XCTAssertEqual(updated?.series.daily.first?.totalTokens, 160)
    }

    @MainActor
    func testMusePublishesTodayTokensWhenNoQuotaIsReported() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let session = MusePaths.sessionsDirectory(homeDirectory: home).appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        let event = #"{"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"id":"turn-1","recorded_at":1790000000000000,"stream":{"kind":"session"},"payload":{"event":{"kind":"model_completed","model":"example","usage":{"input_tokens":120,"output_tokens":30}}}}"#
        try (event + "\n").write(to: session.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        let command = MuseUsageCommand(
            runner: CannedMuseRunner(stdout: #"{"schemaVersion":1,"allowance":null,"reason":"no_allowance"}"#),
            environment: FakeEnvironment(["PATH": "/fixture", "MUSE_AUTH_PATH": "/fixture/auth.json"]),
            home: "/fixture-home",
            isExecutable: { $0 == "/fixture/muse" }
        )
        let provider = MuseProvider(command: command, history: MuseLocalHistory(environment: FakeEnvironment(), home: home),
                                    now: { Date(timeIntervalSince1970: 1_790_000_000) })
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.usageHistory?.series.daily.first?.totalTokens, 150)
        XCTAssertTrue(snapshot.lines.contains { $0.label == "Today" })
        XCTAssertFalse(snapshot.lines.contains { $0.label == "Session" || $0.label == "Weekly" })
        XCTAssertEqual(snapshot.warning, MuseUsageError.noAllowance.localizedDescription)
    }

    @MainActor
    func testMuseWatcherMatchesNestedSessionsAndIgnoresTheOpenCodeBridge() {
        let root = URL(fileURLWithPath: "/fixture/muse/sessions")
        let sources = MuseHistoryWatcher.Sources(roots: [root], configuration: root.appendingPathComponent("config.json"),
                                                 excludedRoot: root.appendingPathComponent("bridge"))
        XCTAssertTrue(sources.containsSession(at: root.path + "/project/turn/session.jsonl", directoryChanged: false))
        XCTAssertTrue(sources.containsSession(at: root.path + "/project/turn", directoryChanged: true))
        XCTAssertFalse(sources.containsSession(at: root.path + "/bridge/turn/session.jsonl", directoryChanged: false))
        XCTAssertFalse(sources.containsSession(at: root.path + "/project/review.jsonl", directoryChanged: false))
    }

    @MainActor
    func testFactoryUsesCurrentEncryptedLoginAndStandardRateLimits() async throws {
        let bytes = Data(repeating: 9, count: 32)
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 7, count: 16))
        let sealed = try AES.GCM.seal(
            Data(#"{"access_token":"fixture-droid","active_organization_id":"org-fixture"}"#.utf8),
            using: SymmetricKey(data: bytes), nonce: nonce
        )
        let envelope = [Data(nonce), sealed.tag, sealed.ciphertext].map { $0.base64EncodedString() }.joined(separator: ":")
        let files = FakeFiles(["~/.factory/auth.v2.loginkeychain": envelope])
        let auth = FactoryAuthStore(files: files, keychain: FakeKeychain(bytes.base64EncodedString()),
                                    environment: FakeEnvironment())
        let http = RoutingHTTPClient { request in
            XCTAssertEqual(request.url.path, "/api/billing/limits")
            XCTAssertFalse(request.logsErrorBody)
            XCTAssertEqual(request.headers["Authorization"], "Bearer fixture-droid")
            XCTAssertEqual(request.headers["X-Factory-Org-Id"], "org-fixture")
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(
                #"{"usesTokenRateLimitsBilling":true,"hasActiveSubscription":true,"limits":{"standard":{"fiveHour":{"usedPercent":28,"windowEnd":"2026-12-20T14:00:00Z"},"weekly":{"usedPercent":0,"windowEnd":null,"unlimited":true}}}}"#.utf8
            ))
        }
        let lines = try await FactoryUsageClient(http: http).usage(auth.login(allowInteraction: false))
        XCTAssertEqual(lines.count, 1)
        let row = try XCTUnwrap(lines.first)
        assertProgress(row, label: "Session", used: 28, limit: 100)
        guard case .progress(_, _, _, _, let reset, let period, _, _) = row else { return XCTFail("Missing rate window") }
        XCTAssertNotNil(reset)
        XCTAssertEqual(period, MetricPeriod.sessionMs)
    }

    @MainActor
    func testFactoryLegacyFallbackKeepsBothTokenAllowances() async throws {
        let http = RoutingHTTPClient { request in
            switch (request.method, request.url.path) {
            case ("GET", "/api/billing/limits"):
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(
                    #"{"usesTokenRateLimitsBilling":false,"hasActiveSubscription":true}"#.utf8
                ))
            case ("POST", "/api/organization/subscription/usage"):
                return HTTPResponse(statusCode: 405, headers: [:], body: Data())
            case ("GET", "/api/organization/subscription/usage"):
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(
                    #"{"usage":{"standard":{"orgTotalTokensUsed":1000,"totalAllowance":2000},"premium":{"orgTotalTokensUsed":200,"totalAllowance":500}}}"#.utf8
                ))
            default:
                XCTFail("Unexpected request")
                return HTTPResponse(statusCode: 500, headers: [:], body: Data())
            }
        }
        let lines = try await FactoryUsageClient(http: http).usage(.init(accessToken: "fixture", organizationID: nil))
        XCTAssertEqual(lines.map(\.label), ["Standard", "Premium"])
        assertProgress(lines[0], label: "Standard", used: 1000, limit: 2000)
        assertProgress(lines[1], label: "Premium", used: 200, limit: 500)
    }

    private func assertProgress(_ line: MetricLine, label: String, used: Double, limit: Double,
                                file: StaticString = #filePath, lineNumber: UInt = #line) {
        guard case .progress(let name, let actual, let max, _, _, _, _, _) = line else {
            return XCTFail("Missing meter", file: file, line: lineNumber)
        }
        XCTAssertEqual(name, label, file: file, line: lineNumber)
        XCTAssertEqual(actual, used, file: file, line: lineNumber)
        XCTAssertEqual(max, limit, file: file, line: lineNumber)
    }
}

private final class CannedMuseRunner: ProcessRunning, @unchecked Sendable {
    let stdout: String

    init(stdout: String) {
        self.stdout = stdout
    }

    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        XCTAssertEqual(executable, "/fixture/muse")
        XCTAssertEqual(arguments, ["usage", "--json"])
        XCTAssertEqual(environment["MUSE_NO_AUTO_UPDATE"], "1")
        XCTAssertEqual(environment["MUSE_LAUNCHER_INSTALL"], "0")
        XCTAssertEqual(environment["MUSE_AUTH_PATH"], "/fixture/auth.json")
        return ProcessResult(exitCode: 0, stdout: stdout, stderr: "")
    }
}

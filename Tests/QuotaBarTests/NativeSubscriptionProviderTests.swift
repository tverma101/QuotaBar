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
    func testMuseUsageCommandClampsOver100Percent() throws {
        // An exhausted window can report >100% used; that must clamp to a capped meter, not fail
        // the whole card with an unreadable-response error.
        let stdout = #"{"schemaVersion":1,"allowance":{"tier":"Pro","window":{"usedPercent":120,"resetsAtMs":2000000},"weekly":{"usedPercent":-5,"resetsAtMs":3000000}},"reason":null}"#
        let runner = CannedMuseRunner(stdout: stdout)
        let command = MuseUsageCommand(
            runner: runner,
            environment: FakeEnvironment(["PATH": "/fixture", "MUSE_AUTH_PATH": "/fixture/auth.json"]),
            files: FakeFiles(["/fixture/auth.json": "{}"]),
            home: "/fixture-home",
            isExecutable: { $0 == "/fixture/muse" }
        )

        let lines = try command.usage().quota().lines()
        XCTAssertEqual(lines.count, 2)
        assertProgress(lines[0], label: "Session", used: 100, limit: 100)
        assertProgress(lines[1], label: "Weekly", used: 0, limit: 100)
    }

    func testMuseLocalHistoryProbeSeesSessionLogs() throws {
        // refresh() folds local history even without a CLI sign-in, so the Customize probe must
        // report setup present for a history-only install (hasLocalCredentials mirrors refresh()).
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let history = MuseLocalHistory(environment: FakeEnvironment([:]), home: home)
        XCTAssertFalse(history.hasLocalHistory())

        let sessionDir = MusePaths.sessionsDirectory(homeDirectory: home)
            .appendingPathComponent("2026/01/01/session-1")
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: sessionDir.appendingPathComponent("session.jsonl"))
        XCTAssertTrue(history.hasLocalHistory())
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
        let fallback = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(fallback?.series.daily.first?.totalTokens, 150)
        XCTAssertEqual(fallback?.modelUsage?.daily.first?.models.first?.model, "muse-ember-1.1")
        // 70 uncached + 50 cached input and 30 output tokens at Muse Ember 1.1's list price.
        XCTAssertEqual(try XCTUnwrap(fallback?.series.daily.first?.costUSD),
                       (70 * 0.07 + 50 * 0.002 + 30 * 0.35) / 1_000_000, accuracy: 1e-12)

        try write(native, subdirectory: "one", lines: [record("native", original: "native", input: 80)])
        let primary = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(primary?.series.daily.first?.totalTokens, 110, "the T3 fallback does not supplement native history")

        let session = native.appendingPathComponent("one/session.jsonl")
        let handle = try FileHandle(forWritingTo: session)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let next = record("next", original: "next", input: 20)
        try handle.write(contentsOf: Data(next.dropLast().utf8))
        let partial = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(partial?.series.daily.first?.totalTokens, 110)
        try handle.write(contentsOf: Data("}\n".utf8))
        let updated = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(updated?.series.daily.first?.totalTokens, 160)

        let extra = home.appendingPathComponent("archive with spaces/sessions")
        try write(extra, subdirectory: "additional", lines: [
            record("native-backup", original: "native", input: 80),
            record("explicit-only", original: "explicit", input: 50),
        ])
        let sources = MuseHistorySources(home: home)
        XCTAssertEqual(try sources.directories(), [])
        try sources.setDirectories([extra.path, extra.path, bridge.appendingPathComponent("sessions").path])
        let permissions = try FileManager.default.attributesOfItem(atPath: sources.file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        XCTAssertEqual(try sources.directories().count, 2)
        XCTAssertThrowsError(try sources.setDirectories([extra.path, "relative/path"]))
        XCTAssertEqual(try sources.directories().count, 2)
        XCTAssertTrue(history.watchSources.containsSession(at: extra.resolvingSymlinksInPath().path
            + "/additional/session.jsonl", directoryChanged: false))
        let withExtra = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(withExtra?.series.daily.first?.totalTokens, 240)

        // Extra folders supplement the normal source even when that source is the T3 fallback.
        try FileManager.default.moveItem(at: native, to: home.appendingPathComponent("moved-native"))
        let fallbackWithExtra = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(fallbackWithExtra?.series.daily.first?.totalTokens, 340)
        try sources.setDirectories([])
        let cleared = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(cleared?.series.daily.first?.totalTokens, 150)
    }

    @MainActor
    func testMuseWorkerInheritsOnlyHistoryPathsAndKnowsWhenAnOverrideIsUnset() throws {
        let supplied = MuseHistoryEnvironment.workerOverrides(from: FakeEnvironment([
            "XDG_DATA_HOME": "/fixture/data",
            "MUSE_AUTH_PATH": "/fixture/auth.json"
        ]))
        let worker = try XCTUnwrap(MuseHistoryEnvironment(workerEnvironment: supplied))
        XCTAssertEqual(worker.value(for: "XDG_DATA_HOME"), "/fixture/data")
        XCTAssertNil(worker.value(for: "QUOTABAR_OPENCODE_MUSE_SESSIONS"))
        XCTAssertNil(worker.value(for: "MUSE_AUTH_PATH"))
        XCTAssertNil(MuseHistoryEnvironment(workerEnvironment: [:]))
    }

    @MainActor
    func testMuseLargeSessionResumesPartialLineAndInvalidatesRewrites() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = MusePaths.sessionsDirectory(homeDirectory: home).appendingPathComponent("turn")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let session = directory.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func record(_ id: String, tokens: Int) -> String {
            """
            {"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"id":"\(id)","recorded_at":1790000000000000,"stream":{"kind":"session"},"payload":{"event":{"kind":"model_completed","model":"example","usage":{"input_tokens":\(tokens),"output_tokens":0}}}}
            """
        }
        // Use a sparse range with no markers to cross the production checkpoint threshold.
        let first = record("first", tokens: 10)
        let second = record("second", tokens: 20)
        try Data((first + "\n").utf8).write(to: session)
        let handle = try FileHandle(forWritingTo: session)
        defer { try? handle.close() }
        try handle.seek(toOffset: 8 * 1_024 * 1_024)
        try handle.write(contentsOf: Data(("\n" + second.dropLast()).utf8))

        let history = MuseLocalHistory(environment: FakeEnvironment(), home: home, tailCacheDirectory: home)
        let partial = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(partial?.series.daily.first?.totalTokens, 10)
        let caches = try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("completed-usage").path)
        XCTAssertEqual(caches.filter { $0.hasPrefix("muse-native-tails-") }.count, 1)
        XCTAssertEqual(caches.filter { $0.hasPrefix(MuseLocalHistoryFoldCache.namespace + "-") }.count, 1)

        try handle.write(contentsOf: Data("}\n".utf8))
        let appended = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(appended?.series.daily.first?.totalTokens, 30)

        // Keep the inode and change the cached prefix, then append past the old EOF.
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data((record("first", tokens: 40) + "\n").utf8))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((record("third", tokens: 10) + "\n").utf8))
        let rewritten = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(rewritten?.series.daily.first?.totalTokens, 70)

        try Data((record("replacement", tokens: 50) + "\n").utf8).write(to: session, options: .atomic)
        let replaced = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(replaced?.series.daily.first?.totalTokens, 50)

        let malformed = record("malformed", tokens: 50)
            .replacingOccurrences(of: "\"input_tokens\":50", with: "\"input_tokens\":\"unknown\"")
        try Data((malformed + "\n").utf8).write(to: session, options: .atomic)
        let incomplete = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertNil(incomplete)
    }

    @MainActor
    func testMuseHotSubThresholdSessionResumesAppendsAndInvalidatesRewrites() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = MusePaths.sessionsDirectory(homeDirectory: home).appendingPathComponent("turn")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let session = directory.appendingPathComponent("session.jsonl")
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func record(_ id: String, tokens: Int) -> String {
            """
            {"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"id":"\(id)","recorded_at":1790000000000000,"stream":{"kind":"session"},"payload":{"event":{"kind":"model_completed","model":"example","usage":{"input_tokens":\(tokens),"output_tokens":0}}}}
            """
        }
        // A realistic active session: one receipt, many ordinary events, then a receipt still
        // being written. At ~1.4 MiB it sits below the 8 MiB durable threshold, so only hot
        // promotion can checkpoint it.
        let fillerLine = "{\"event\":\"tick\",\"pad\":\"" + String(repeating: "x", count: 180) + "\"}\n"
        var content = record("first", tokens: 10) + "\n"
        while content.utf8.count < 1_400_000 { content += fillerLine }
        content += String(record("second", tokens: 20).dropLast())
        try Data(content.utf8).write(to: session)
        let initialSize = try XCTUnwrap(AppendOnlyFileProbe.revision(at: session)).size
        XCTAssertGreaterThanOrEqual(initialSize, 1_024 * 1_024)
        XCTAssertLessThan(initialSize, 8 * 1_024 * 1_024)
        let handle = try FileHandle(forWritingTo: session)
        defer { try? handle.close() }
        try handle.seekToEnd()

        let tailDirectory = home.appendingPathComponent("tails")
        let history = MuseLocalHistory(environment: FakeEnvironment(), home: home, tailCacheDirectory: tailDirectory)
        let partial = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(partial?.series.daily.first?.totalTokens, 10)
        let caches = try FileManager.default.contentsOfDirectory(
            atPath: tailDirectory.appendingPathComponent("completed-usage").path)
        XCTAssertEqual(caches.filter { $0.hasPrefix("muse-native-tails-") }.count, 1,
                       "the hot sub-threshold session earns a tail checkpoint")
        XCTAssertEqual(caches.filter { $0.hasPrefix(MuseLocalHistoryFoldCache.namespace + "-") }.count, 1,
                       "the completed fold is persisted across workers")

        // Completing the partial line resumes from the checkpoint instead of re-reading the
        // whole 1.4 MiB prefix, and the row is counted once.
        try handle.write(contentsOf: Data("}\n".utf8))
        let completed = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(completed?.series.daily.first?.totalTokens, 30)

        try handle.write(contentsOf: Data((record("third", tokens: 30) + "\n").utf8))
        let appended = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(appended?.series.daily.first?.totalTokens, 60)

        // Keep the inode, rewrite the first receipt in place (same byte length), then append.
        // The checkpoint anchor no longer matches, so the file is re-parsed in full.
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data((record("first", tokens: 40) + "\n").utf8))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((record("fourth", tokens: 5) + "\n").utf8))
        let rewritten = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(rewritten?.series.daily.first?.totalTokens, 95)

        // Truncate the same inode down to two receipts: no checkpointed row may survive.
        let only = record("only", tokens: 7) + "\n"
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(only.utf8))
        try handle.truncate(atOffset: UInt64(only.utf8.count))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((record("plus", tokens: 3) + "\n").utf8))
        let truncated = await history.scan(now: now, pricing: TestPricing.bundled)
        XCTAssertEqual(truncated?.series.daily.first?.totalTokens, 10)
    }

    @MainActor
    func testMuseCountsSeparateReminderAndCompactionReceiptsOnce() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = MusePaths.sessionsDirectory(homeDirectory: home)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: now))
        let todayStamp = Int64(now.timeIntervalSince1970 * 1_000_000)
        let yesterdayStamp = Int64(yesterday.timeIntervalSince1970 * 1_000_000)
        let completion = """
        {"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"id":"completion","recorded_at":\(todayStamp),"stream":{"kind":"session"},"payload":{"source_run_record_id":"receipt","event":{"kind":"model_completed","model":"example","usage":{"input_tokens":120,"output_tokens":30}}}}
        """
        func attribution(_ id: String, usageID: String, family: String = "provider", owner: String,
                         input: Int, output: Int, at stamp: Int64) -> String {
            """
            {"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"id":"\(id)","recorded_at":\(stamp),"stream":{"kind":"session"},"payload":{"event":{"kind":"goal_usage_attribution","record":{"schema_version":1,"usage_id":"\(usageID)","usage_family":"\(family)","owner":{"owner_type":"\(owner)"},"quantity":{"reported":true,"unit":"tokens","input_tokens":\(input),"output_tokens":\(output),"cached_tokens":10,"reasoning_tokens":3}}}}}
            """
        }
        func writeSession(_ name: String, rows: [String]) throws {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data((rows.joined(separator: "\n") + "\n").utf8)
                .write(to: directory.appendingPathComponent("session.jsonl"))
        }
        try writeSession("one", rows: [
            completion,
            attribution("native-child", usageID: "call-duplicate", owner: "native_child",
                        input: 120, output: 30, at: todayStamp),
            attribution("reminder", usageID: "receipt", owner: "reminder_child",
                        input: 20, output: 15, at: todayStamp),
            attribution("compaction", usageID: "context", family: "compaction", owner: "main_root",
                        input: 90, output: 10, at: yesterdayStamp)
        ])
        try writeSession("two", rows: [
            completion,
            attribution("reminder-mirror", usageID: "receipt", owner: "reminder_child",
                        input: 20, output: 15, at: todayStamp)
        ])

        let history = MuseLocalHistory(environment: FakeEnvironment(), home: home)
        let scanned = await history.scan(now: now, pricing: TestPricing.bundled)
        let result = try XCTUnwrap(scanned)
        let todayKey = DailyUsageAccumulator.dayKey(from: now)
        let yesterdayKey = DailyUsageAccumulator.dayKey(from: yesterday)
        XCTAssertEqual(result.series.daily.first { $0.date == todayKey }?.totalTokens, 185)
        XCTAssertEqual(result.series.daily.first { $0.date == yesterdayKey }?.totalTokens, 100)
        let models = try XCTUnwrap(result.modelUsage?.daily.first { $0.date == todayKey }?.models)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: models.map { ($0.model, $0.totalTokens) }),
                       ["example": 150, ModelUsageEntry.unattributedModelName: 35])
    }

    @MainActor
    func testMusePricesEachRequestOnItsOwnPromptSize() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let session = MusePaths.sessionsDirectory(homeDirectory: home).appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        func completion(_ id: String, model: String, usage: String) -> String {
            """
            {"schema_version":1,"record_type":"event","payload_type":"runtime.session","payload_schema_version":1,"id":"\(id)","recorded_at":1790000000000000,"stream":{"kind":"session"},"payload":{"event":{"kind":"model_completed","model":"\(model)","usage":{\(usage)}}}}
            """
        }
        // Two 150K prompts stay on the base rate even though their sum passes Ember 1.0's 200K tier.
        // Cached tokens above the input count are clamped to it.
        let rows = [
            completion("a", model: "muse-ember-1.0", usage: #""input_tokens":150000,"output_tokens":0"#),
            completion("b", model: "muse-ember-1.0", usage: #""input_tokens":150000,"output_tokens":0"#),
            completion("c", model: "muse-ember-1.0",
                       usage: #""input_tokens":250000,"output_tokens":1000,"cache_read_tokens":200000"#),
            completion("d", model: "muse-ember-1.1", usage: #""input_tokens":100,"output_tokens":0,"cached_tokens":900"#),
            completion("e", model: "muse-private-codename", usage: #""input_tokens":10,"output_tokens":0"#)
        ]
        try (rows.joined(separator: "\n") + "\n").write(
            to: session.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8
        )
        let scanned = await MuseLocalHistory(environment: FakeEnvironment(), home: home)
            .scan(now: Date(timeIntervalSince1970: 1_790_000_000), pricing: TestPricing.bundled)
        let scan = try XCTUnwrap(scanned)
        let models = Dictionary(uniqueKeysWithValues: try XCTUnwrap(scan.modelUsage?.daily.first?.models)
            .map { ($0.model, $0) })
        let base = 300_000 * 0.1
        let long = 50_000 * 0.3 + 200_000 * 0.012 + 1000 * 1.5
        XCTAssertEqual(try XCTUnwrap(models["muse-ember-1.0"]?.costUSD), (base + long) / 1_000_000, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(models["muse-ember-1.1"]?.costUSD), 100 * 0.002 / 1_000_000, accuracy: 1e-12)
        XCTAssertNil(models["muse-private-codename"]?.costUSD)
        XCTAssertEqual(scan.unknownModelsByDay.values.first, ["muse-private-codename"])
        XCTAssertEqual(scan.estimatedCostDays?.count, 1)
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
                                    pricing: { TestPricing.bundled },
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
        let settings = URL(fileURLWithPath: "/fixture/.quotabar/muse-history.json")
        let t3Cache = URL(fileURLWithPath: "/fixture/.t3/userdata/usage-muse-home-cache-v1.json")
        let sources = LocalHistoryWatcher.Sources(roots: [root], configurationFiles: [settings, t3Cache],
                                                 excludedRoot: root.appendingPathComponent("bridge"))
        XCTAssertTrue(sources.containsSession(at: root.path + "/project/turn/session.jsonl", directoryChanged: false))
        XCTAssertTrue(sources.containsSession(at: root.path + "/project/turn", directoryChanged: true))
        XCTAssertFalse(sources.containsSession(at: root.path + "/bridge/turn/session.jsonl", directoryChanged: false))
        XCTAssertFalse(sources.containsSession(at: root.path + "/project/tool-outputs/new", directoryChanged: true))
        XCTAssertFalse(sources.containsSession(at: root.path + "/project/.msp-view-index", directoryChanged: true))
        XCTAssertFalse(sources.containsSession(at: root.path + "/project/approval-review/session.jsonl", directoryChanged: false))
        XCTAssertFalse(sources.containsSession(at: root.path + "/project/review.jsonl", directoryChanged: false))
        XCTAssertTrue(sources.containsConfiguration(at: settings.path, directoryChanged: false))
        XCTAssertTrue(sources.containsConfiguration(at: t3Cache.path, directoryChanged: false))
        XCTAssertTrue(sources.containsConfiguration(at: settings.deletingLastPathComponent().path, directoryChanged: true))
        XCTAssertFalse(sources.containsConfiguration(at: settings.deletingLastPathComponent().path, directoryChanged: false))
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
                #"{"usesTokenRateLimitsBilling":true,"hasActiveSubscription":true,"limits":{"standard":{"fiveHour":{"usedPercent":28,"windowEnd":"2026-12-20T14:00:00Z"},"weekly":{"usedPercent":0,"windowEnd":null,"unlimited":true},"monthly":{"usedPercent":45,"windowEnd":"2026-12-31T00:00:00Z"}}}}"#.utf8
            ))
        }
        let lines = try await FactoryUsageClient(http: http).usage(auth.login(allowInteraction: false))
        XCTAssertEqual(lines.map(\.label), ["Session", "Monthly"])
        let row = try XCTUnwrap(lines.first)
        assertProgress(row, label: "Session", used: 28, limit: 100)
        guard case .progress(_, _, _, _, let reset, let period, _, _) = row else { return XCTFail("Missing rate window") }
        XCTAssertNotNil(reset)
        XCTAssertEqual(period, MetricPeriod.sessionMs)
        let monthly = try XCTUnwrap(lines.first { $0.label == "Monthly" })
        assertProgress(monthly, label: "Monthly", used: 45, limit: 100)
        guard case .progress(_, _, _, _, let monthlyReset, let monthlyPeriod, _, _) = monthly else {
            return XCTFail("Missing monthly rate window")
        }
        XCTAssertEqual(monthlyReset, ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z"))
        XCTAssertEqual(monthlyPeriod, MetricPeriod.monthMs)
    }

    @MainActor
    func testFactoryCachesKeychainKeyAndRecoversOnRotation() throws {
        func seal(token: String, key: Data) throws -> String {
            let nonce = try AES.GCM.Nonce(data: Data(repeating: 3, count: 16))
            let sealed = try AES.GCM.seal(
                Data(#"{"access_token":"\#(token)"}"#.utf8),
                using: SymmetricKey(data: key), nonce: nonce
            )
            return [Data(nonce), sealed.tag, sealed.ciphertext].map { $0.base64EncodedString() }.joined(separator: ":")
        }
        final class CountingKeychain: KeychainAccessing, @unchecked Sendable {
            var value: String
            var reads = 0
            init(_ value: String) { self.value = value }
            func readGenericPassword(service: String) throws -> String? {
                reads += 1
                return value
            }
            func writeGenericPassword(service: String, value: String) throws {}
        }
        let firstKey = Data(repeating: 1, count: 32)
        let secondKey = Data(repeating: 2, count: 32)
        let keychain = CountingKeychain(firstKey.base64EncodedString())
        let cache = FactoryKeyCache()
        let auth1 = FactoryAuthStore(
            files: FakeFiles(["~/.factory/auth.v2.loginkeychain": try seal(token: "t1", key: firstKey)]),
            keychain: keychain,
            environment: FakeEnvironment(),
            keyCache: cache
        )
        XCTAssertEqual(try auth1.login(allowInteraction: false).accessToken, "t1")
        XCTAssertEqual(try auth1.login(allowInteraction: false).accessToken, "t1")
        XCTAssertEqual(keychain.reads, 1)

        // Rotated key invalidates the stale cached key and re-reads once.
        keychain.value = secondKey.base64EncodedString()
        let auth2 = FactoryAuthStore(
            files: FakeFiles(["~/.factory/auth.v2.loginkeychain": try seal(token: "t2", key: secondKey)]),
            keychain: keychain,
            environment: FakeEnvironment(),
            keyCache: cache
        )
        XCTAssertEqual(try auth2.login(allowInteraction: false).accessToken, "t2")
        XCTAssertEqual(keychain.reads, 2)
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

    @MainActor
    func testFactoryClampsOver100Percent() async throws {
        // Same rule as Muse: an over-100% reading clamps to a capped meter instead of failing the
        // whole card as an unreadable response.
        let http = RoutingHTTPClient { request in
            switch (request.method, request.url.path) {
            case ("GET", "/api/billing/limits"):
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"""
                {"usesTokenRateLimitsBilling":true,"hasActiveSubscription":true,
                 "limits":{"standard":{"fiveHour":{"usedPercent":132.5},"weekly":{"usedPercent":40,"unlimited":false}}}}
                """#.utf8))
            default:
                XCTFail("Unexpected request")
                return HTTPResponse(statusCode: 500, headers: [:], body: Data())
            }
        }
        let lines = try await FactoryUsageClient(http: http).usage(.init(accessToken: "fixture", organizationID: nil))
        XCTAssertEqual(lines.map(\.label), ["Session", "Weekly"])
        assertProgress(lines[0], label: "Session", used: 100, limit: 100)
        assertProgress(lines[1], label: "Weekly", used: 40, limit: 100)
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

    /// Muse appends to its session log every second, so a closed panel must not fold on each write;
    /// opening the panel lets the waiting fold run without another write.
    @MainActor
    func testMuseWatcherHoldsFoldsWhileHiddenAndCatchesUpOnceVisible() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("muse-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // FSEvents reports real paths, and Foundation's own resolution drops the `/private` prefix.
        let real = try XCTUnwrap(realpath(root.path, nil))
        defer { free(real) }
        let session = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("session.jsonl")
        let center = NotificationCenter()
        var visible = false
        var folds = 0
        let token = center.addObserver(forName: LocalHistoryWatcher.museDidChange, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { folds += 1 }
        }
        defer { center.removeObserver(token) }
        let watcher = LocalHistoryWatcher(
            sources: { .init(roots: [session.deletingLastPathComponent()], configurationFiles: [], excludedRoot: nil) },
            center: center, isVisible: { visible }, minimumInterval: .milliseconds(100),
            hiddenInterval: .seconds(600), eventLatency: 0.02
        )
        watcher.setEnabled(true)
        func waitUntil(_ condition: @escaping () -> Bool, timeout: Duration = .seconds(TestLimit.hang)) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await waitUntil { folds == 1 }
        XCTAssertEqual(folds, 1, "enabling catches up once")

        for line in 0..<8 {
            let handledBefore = watcher.observedChangeBatchCountForTesting
            try Data("\(line)\n".utf8).write(to: session)
            try await waitUntil { watcher.observedChangeBatchCountForTesting > handledBefore }
        }
        XCTAssertEqual(folds, 1, "writes behind a closed panel wait")

        visible = true
        try await waitUntil { folds == 2 }
        XCTAssertEqual(folds, 2)
        watcher.setEnabled(false)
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

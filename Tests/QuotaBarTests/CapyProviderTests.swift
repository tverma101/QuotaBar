import XCTest
@testable import QuotaBar

@MainActor
final class CapyProviderTests: XCTestCase {
    private var directory: URL!
    private var history: CapyLocalHistory!

    /// 2026-12-22 21:30 in New York, which is already December 23 in UTC.
    private nonisolated static let evening = Date(timeIntervalSince1970: 1_797_993_000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("capy-\(UUID())")
        history = CapyLocalHistory(
            storage: directory.appendingPathComponent("IndexedDB"),
            ledger: directory.appendingPathComponent("ledger/capy-usage.json")
        )
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    func testCachedThreadSummaryOnlyAddsUncoveredTokens() async throws {
        var own = reply("mine")
        own["jamId"] = "main"
        try write([own], to: "leveldb/000004.log", as: .log)
        func summary(_ input: Int) -> [UInt8] {
            let record: [String: Any] = [
                "key": #"ep:jams.usageSummary:{"params":{"jamId":"main"},"query":{"topCrew":20}}"#,
                "updatedAtMs": Int(Self.evening.timeIntervalSince1970 * 1000),
                "value": ["totalTokens": ["input": input, "output": 100, "cacheRead": 900, "reasoning": 20]]
            ]
            return [1, 0xFF, 16] + Self.v8(record)
        }
        let file = storage("leveldb/000005.log")
        try Data(Self.log([summary(2000), summary(1800), summary(2000)])).write(to: file)
        let first = await provider(http: billingHTTP()).refresh()
        XCTAssertEqual(tokens("Today", in: first), 2100)
        var later = reply("later")
        later["jamId"] = "main"
        try write([later], to: "leveldb/000006.log", as: .log)
        let second = await provider(http: billingHTTP()).refresh()
        XCTAssertEqual(tokens("Today", in: second), 2100)
    }

    // MARK: - Storage

    func testReadsRepliesFromTheLogTablesAndLargeValueFiles() throws {
        try write([reply("log")], to: "leveldb/000004.log", as: .log)
        try write([reply("raw")], to: "leveldb/000005.ldb", as: .table(compressed: false))
        try write([reply("snappy")], to: "leveldb/000006.ldb", as: .table(compressed: true))
        try write([reply("blob")], to: "blob/3/00/1f", as: .blob)
        let (receipts, isIncomplete) = history.receipts(now: Self.evening)
        XCTAssertFalse(isIncomplete)
        XCTAssertEqual(Set(receipts.map(\.id)), ["log", "raw", "snappy", "blob"])
        let first = try XCTUnwrap(receipts.first)
        // Capy's input already includes the cache, so the parts must add back up to 1,000 + 50.
        XCTAssertEqual([first.input, first.cacheRead, first.cacheWrite, first.output], [80, 900, 20, 50])
        XCTAssertEqual(first.usage.totalTokens, 1050)
    }

    func testARecordSplitAcrossLogBlocksIsReadWhole() throws {
        let long = (0..<400).map { reply("event-\($0)") }
        try write(long, to: "leveldb/000004.log", as: .log)
        XCTAssertEqual(history.receipts(now: Self.evening).0.count, 400)
    }

    func testOnlyFinishedCapyRepliesCount() throws {
        try write([
            reply("mine"), reply("mine"),
            reply("key", route: ["source": "byok", "providerId": "openai"]),
            reply("imported", route: ["source": "oauth"]),
            reply("running", state: "streaming"), reply("question", kind: "user")
        ], to: "leveldb/000004.log", as: .log)
        XCTAssertEqual(Set(history.receipts(now: Self.evening).0.map(\.id)), ["mine", "key"])
    }

    func testCountsSurviveCapyClearingItsChatsAndHoldNoChatText() throws {
        try write([reply("old")], to: "leveldb/000004.log", as: .log)
        XCTAssertEqual(history.receipts(now: Self.evening).0.count, 1)
        try FileManager.default.removeItem(at: history.storage)
        try write([reply("new")], to: "leveldb/000009.log", as: .log)
        XCTAssertEqual(Set(history.receipts(now: Self.evening).0.map(\.id)), ["old", "new"])
        XCTAssertFalse(try String(contentsOf: history.ledger, encoding: .utf8).contains("private words"))
    }

    func testAnOlderLedgerIsReadAgainToAddReplyTimes() throws {
        try write([reply("cached")], to: "leveldb/000004.log", as: .log)
        XCTAssertEqual(history.receipts(now: Self.evening).0.map(\.durationMs), [2500])
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: history.ledger)) as? [String: Any])
        saved["version"] = 1
        var receipts = try XCTUnwrap(saved["receipts"] as? [[String: Any]])
        receipts[0]["durationMs"] = nil
        var cleared = receipts[0]
        cleared["id"] = "cleared"
        saved["receipts"] = receipts + [cleared]
        try JSONSerialization.data(withJSONObject: saved).write(to: history.ledger)
        let times = Dictionary(uniqueKeysWithValues: history.receipts(now: Self.evening).0.map { ($0.id, $0.durationMs) })
        XCTAssertEqual(times, ["cached": 2500, "cleared": nil])
    }

    func testOnlyChangedFilesAreReadAgain() throws {
        try write([reply("first")], to: "leveldb/000004.log", as: .log)
        XCTAssertEqual(history.receipts(now: Self.evening).0.count, 1)
        // Same size and date, so QuotaBar must rely on what it already read.
        let first = storage("leveldb/000004.log")
        let dates = try FileManager.default.attributesOfItem(atPath: first.path)
        try Data(count: Data(contentsOf: first).count).write(to: first)
        try FileManager.default.setAttributes([.modificationDate: dates[.modificationDate]!], ofItemAtPath: first.path)
        try write([reply("second")], to: "blob/3/00/1f", as: .blob)
        let (receipts, isIncomplete) = history.receipts(now: Self.evening)
        XCTAssertFalse(isIncomplete)
        XCTAssertEqual(Set(receipts.map(\.id)), ["first", "second"])
    }

    func testABackgroundScanStaysWithinTheSharedCPULimit() throws {
        func threadCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
        try write((0..<150).map { reply("\($0)") }, to: "blob/3/00/0", as: .blob)
        // Calibrate the corpus size from one unthrottled read so both debug and -O builds spend
        // enough CPU (>0.07s) to consume the pacer's initial allowance without burning multiple seconds.
        let sampleStart = threadCPU()
        _ = try CapyLocalHistory.events(in: storage("blob/3/00/0"))
        let singleBlobCPU = max(threadCPU() - sampleStart, 0.001)
        let blobCount = min(120, max(12, Int(ceil(0.16 / singleBlobCPU))))
        for copy in 1..<blobCount {
            try FileManager.default.copyItem(at: storage("blob/3/00/0"), to: storage("blob/3/00/\(copy)"))
        }
        let cpu = threadCPU(), start = ContinuousClock.now
        let receipts = ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) { history.receipts(now: Self.evening).0 }
        }
        let used = threadCPU() - cpu
        XCTAssertEqual(receipts.count, 150)
        // The limit is a quarter of a core. A busy Mac only makes the scan slower, never faster. The limiter
        // may spend up to a tenth of a second of saved allowance first.
        XCTAssertGreaterThan((ContinuousClock.now - start) / .seconds(1), used * 2.5 - 0.1)
        XCTAssertGreaterThan(used, 0.07, "too little work to show the limit")
    }

    func testAccentedTextIsReadAsLatin1() throws {
        let value = try V8Value.decode([0x22, 5] + [0x63, 0x61, 0x66, 0xE9, 0x21])
        XCTAssertEqual(value.string, "caf\u{E9}!")
    }

    func testUnopenedSubtasksAddToTodayAndShowALowerBound() async throws {
        let text = "{\n \"path\": \"1\",\n \"model\": \"deepseek/deepseek-v4.1-flash-1214-ads\",\n \"tokens\": 2000,\n"
            + " \"uncached_input\": 1000,\n \"cache_read\": 900,\n \"cache_write\": 0,\n \"output\": 100\n}"
        let call: [String: Any] = ["tool": "subagent_get", "preview": ["text": text]]
        let result: [String: Any] = [
            "id": "tool", "jamId": "main", "kind": "tool_result", "createdAt": "2026-12-23T01:00:00.000Z",
            "payload": ["data": ["calls": [call]] as [String: Any]] as [String: Any]
        ]
        try write([reply("mine"), result], to: "leveldb/000004.log", as: .log)
        let snapshot = await provider(http: billingHTTP()).refresh()
        XCTAssertEqual(tokens("Today", in: snapshot), 3050)
        XCTAssertEqual(snapshot.usageHistory?.partialDays?.count, 1)
        XCTAssertTrue(values("Today", in: snapshot).contains { $0.isLowerBound == true })
        XCTAssertFalse(try String(contentsOf: history.ledger, encoding: .utf8).contains("private words"))
    }

    func testTheWatcherFollowsOnlyCapysDatabase() {
        let folder = history.storage.resolvingSymlinksInPath().appendingPathComponent(CapyLocalHistory.databaseFolder).path
        XCTAssertTrue(history.watchSources.containsSession(at: folder + "/000004.log", directoryChanged: false))
        XCTAssertFalse(history.watchSources.containsSession(at: folder + "/MANIFEST-000001", directoryChanged: false))
        XCTAssertFalse(history.watchSources.containsSession(at: "/elsewhere/000004.log", directoryChanged: false))
    }

    func testADamagedFileIsReportedAndRetried() throws {
        try write([reply("good")], to: "leveldb/000004.log", as: .log)
        try write([reply("bad")], to: "blob/3/00/1f", as: .blob)
        let blob = storage("blob/3/00/1f")
        let whole = try Data(contentsOf: blob)
        try whole.prefix(whole.count / 2).write(to: blob)
        for _ in 0..<2 {
            let (receipts, isIncomplete) = history.receipts(now: Self.evening)
            XCTAssertTrue(isIncomplete)
            XCTAssertEqual(receipts.map(\.id), ["good"])
        }
        try whole.write(to: blob)
        XCTAssertFalse(history.receipts(now: Self.evening).isIncomplete)
    }

    func testImagesSavedBesideChatsAreNotReportedAsUnreadable() throws {
        try write([reply("chat")], to: "blob/3/00/1f", as: .blob)
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]
        // Read as a chat, this JPEG header would claim to hold compressed data.
        let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE1, 0x01, 0x02, 0x45, 0x78, 0x69, 0x66]
        try FileManager.default.createDirectory(at: storage("blob/1/00"), withIntermediateDirectories: true)
        try Data(png).write(to: storage("blob/1/00/4"))
        try Data(jpeg).write(to: storage("blob/1/00/5"))
        let (receipts, isIncomplete) = history.receipts(now: Self.evening)
        XCTAssertFalse(isIncomplete)
        XCTAssertEqual(receipts.map(\.id), ["chat"])

        // With every file accounted for, an unchanged scan leaves the saved counts alone.
        let old = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: history.ledger.path)
        XCTAssertFalse(history.receipts(now: Self.evening).isIncomplete)
        let saved = try FileManager.default.attributesOfItem(atPath: history.ledger.path)
        XCTAssertEqual(saved[.modificationDate] as? Date, old)
    }

    func testChromiumsUndoCopiesAreNotReadAsChats() throws {
        // An undo copy starts with 0x0A and its length. This length's first byte is 0xFF, as in a saved chat.
        let text = Array("inputTokens".utf8)
        let undo = [0x0A] + Self.varint(255) + [0x0A] + text + [UInt8](repeating: 0, count: 254 - text.count)
        XCTAssertEqual(undo[1], 0xFF)
        try write([reply("chat")], to: "leveldb/000004.log", as: .log)
        try Data(Self.log([undo], key: Self.undoKey)).write(to: storage("leveldb/000005.log"))
        try Data(Self.table([undo, undo], compressed: true, key: Self.undoKey)).write(to: storage("leveldb/000006.ldb"))
        let (receipts, isIncomplete) = history.receipts(now: Self.evening)
        XCTAssertFalse(isIncomplete)
        XCTAssertEqual(receipts.map(\.id), ["chat"])

        // The same bytes saved as a record are damage, and still reported.
        try Data(Self.log([undo])).write(to: storage("leveldb/000007.log"))
        XCTAssertTrue(history.receipts(now: Self.evening).isIncomplete)
    }

    func testUnfinishedFilesAreReportedByNameAndReason() throws {
        let logs = LogFile(directory: directory.appendingPathComponent("logs"), fileName: "capy.log")
        let originalSink = AppLog.sink
        AppLog.sink = logs
        AppLog.reloadLevel(.info)
        logs.open()
        defer {
            AppLog.sink = originalSink
            AppLog.reloadLevel()
        }
        try FileManager.default.createDirectory(at: storage("blob/3/00"), withIntermediateDirectories: true)
        try Data().write(to: storage("blob/3/00/1e"))
        try Data(count: 64).write(to: storage("blob/3/00/1f"))
        XCTAssertTrue(history.receipts(now: Self.evening).isIncomplete)
        let text = try String(contentsOf: directory.appendingPathComponent("logs/capy.log"), encoding: .utf8)
        XCTAssertTrue(text.contains("could not read 2 of 2 saved chat files"), text)
        XCTAssertTrue(text.contains("/3/00/1e: truncated"), text)
        XCTAssertTrue(text.contains("/3/00/1f: damaged"), text)
    }

    func testDamagedInputThrowsInsteadOfCrashing() throws {
        let valid = Self.blob([reply("x")])
        for length in 0..<valid.count { _ = try? V8Value.payload(of: valid.prefix(length)[...]).map(V8Value.decode) }
        for index in valid.indices {
            var bytes = valid
            bytes[index] ^= 0xFF
            _ = try? V8Value.payload(of: bytes[...]).map(V8Value.decode)
        }
        let table = Self.table([[1] + valid], compressed: true)
        let file = directory.appendingPathComponent("damaged.ldb")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in table.indices {
            var bytes = table
            bytes[index] ^= 0xFF
            try Data(bytes).write(to: file)
            _ = try? CapyLocalHistory.events(in: file)
        }
    }

    // MARK: - Provider

    func testUsageShowsWithoutAKeyAndMakesNoRequest() async throws {
        try write([
            reply("today"), reply("earlier", at: "2026-12-02T12:00:00.000Z"),
            reply("november", at: "2026-11-30T12:00:00.000Z")
        ], to: "leveldb/000004.log", as: .log)
        let http = billingHTTP()
        let provider = provider(http: http)
        let hasSetup = await provider.hasLocalCredentials()
        XCTAssertTrue(hasSetup)
        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertNil(snapshot.warning)
        XCTAssertNil(snapshot.historyWarning)
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertEqual(tokens("Today", in: snapshot), 1050)
        XCTAssertEqual(tokens("This Month", in: snapshot), 2100)
        XCTAssertEqual(tokens("Last 30 Days", in: snapshot), 3150)
        // "-1214" is a release and "-ads" marks a free model; its tokens are still priced at the normal public rate.
        XCTAssertGreaterThan(try XCTUnwrap(dollars("Today", in: snapshot)), 0)
        XCTAssertFalse(snapshot.lines.contains { ["Billed This Month", "Balance"].contains($0.label) })
        XCTAssertEqual(snapshot.usageHistory?.series.daily.count, 3)
    }

    func testModelNamesDropOnlyWhatThePriceListDoesNotKnow() {
        func name(_ model: String) -> String { CapyLocalHistory.publicName(model, pricing: TestPricing.bundled) }
        XCTAssertEqual(name("deepseek/deepseek-v4.1-flash-1214-ads"), "deepseek/deepseek-v4.1-flash-1214")
        XCTAssertEqual(CapyLocalHistory.displayName("deepseek/deepseek-v4.1-flash-1214-ads"), "deepseek-v4.1-flash-1214")
        XCTAssertEqual(name("made-up-model-1214-ads"), "made-up-model-1214")
        XCTAssertEqual(name("made-up-model-9999"), "made-up-model-9999")
    }

    /// OpenRouter once listed this model with cached input at six times DeepSeek's price.
    func testFreeDeepSeekRepliesUseDeepSeeksOwnPriceUnderAShortName() throws {
        try write([reply("today")], to: "leveldb/000004.log", as: .log)
        let bundled = TestPricing.bundled
        let reseller = ModelRates(inputPerMillion: 100, outputPerMillion: 100, cacheWritePerMillion: 100, cacheReadPerMillion: 100)
        let pricing = ModelPricing(
            supplement: bundled.supplement, primary: bundled.primary, secondary: bundled.secondary,
            openRouter: PricingCatalog(entries: ["deepseek/deepseek-v4.1-flash-1214": reseller])
        )
        let receipt = try XCTUnwrap(history.receipts(now: Self.evening).0.first)
        let official = try XCTUnwrap(bundled.supplement.pricing["deepseek-v4.1-flash-1214"])
        let models = try XCTUnwrap(history.scan(now: Self.evening, pricing: pricing).usage.modelUsage).daily.flatMap(\.models)
        XCTAssertEqual(models.map(\.model), ["deepseek-v4.1-flash-1214"])
        XCTAssertEqual(try XCTUnwrap(models.first?.costUSD), official.costDollars(for: receipt.usage, at: receipt.date), accuracy: 1e-12)
    }

    func testAKeyAddsBillingAndItsFailureKeepsLocalUsage() async throws {
        try write([reply("today")], to: "leveldb/000004.log", as: .log)
        let http = billingHTTP()
        let provider = provider(http: http)
        try provider.saveAPIKey("secret")
        let snapshot = await provider.refresh()
        XCTAssertEqual(dollars("Billed This Month", in: snapshot), 1.25)
        XCTAssertEqual(dollars("Balance", in: snapshot), 18.5)
        XCTAssertEqual(tokens("Today", in: snapshot), 1050)
        XCTAssertTrue(http.requests.allSatisfy { $0.url.host == "api.capy.ai" && $0.method == "GET" })

        let rejected = self.provider(http: billingHTTP(status: 401))
        let local = await rejected.refresh()
        XCTAssertNil(local.errorCategory)
        XCTAssertNotNil(local.warning)
        XCTAssertEqual(tokens("Today", in: local), 1050)
    }

    func testLocalAccountingRefreshSkipsBilling() async throws {
        try write([reply("today")], to: "leveldb/000004.log", as: .log)
        let http = billingHTTP()
        let provider = provider(http: http)
        try provider.saveAPIKey("secret")
        let snapshot = await ProviderRefreshContext.$scope.withValue(.localAccounting) { await provider.refresh() }
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertEqual(tokens("Today", in: snapshot), 1050)
    }

    func testMeterRefreshLoadsBillingButLeavesChatsAlone() async throws {
        try write([reply("today")], to: "leveldb/000004.log", as: .log)
        let provider = provider(http: billingHTTP())
        let quiet = await ProviderRefreshContext.$scope.withValue(.panelMeters) { await provider.refresh() }
        XCTAssertNil(quiet.errorCategory)
        XCTAssertTrue(quiet.lines.isEmpty)
        try provider.saveAPIKey("secret")
        let snapshot = await ProviderRefreshContext.$scope.withValue(.panelMeters) { await provider.refresh() }
        XCTAssertEqual(dollars("Balance", in: snapshot), 18.5)
        XCTAssertNil(tokens("Today", in: snapshot))
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.ledger.path))
    }

    func testAHistoryPassReplacesASavedMonthTotal() async throws {
        try write([reply("today")], to: "leveldb/000004.log", as: .log)
        let provider = provider(http: billingHTTP())
        let descriptor = try XCTUnwrap(provider.widgetDescriptors.compactMap(\.historyResource).first)
        var saved = await provider.refresh()
        saved.lines.append(.values(label: "Balance", values: [MetricValue(number: 3, kind: .dollars)]))
        try write([reply("today"), reply("later")], to: "leveldb/000004.log", as: .log)
        let next = await ProviderRefreshContext.$scope.withValue(.panelAccounting) { await provider.refresh() }
        let merged = UsageHistorySnapshotRenderer.render(
            local: saved, history: try XCTUnwrap(next.usageHistory), descriptor: descriptor, now: Self.evening, combined: false
        )
        XCTAssertEqual(tokens("Today", in: merged), 2100)
        XCTAssertEqual(tokens("This Month", in: merged), 2100)
        XCTAssertEqual(merged.lines.filter { $0.label == "This Month" }.count, 1)
        XCTAssertEqual(dollars("Balance", in: merged), 3)
    }

    func testNoChatsAndNoKeyAsksForTheAppNotAKey() async {
        let provider = provider(http: billingHTTP())
        let hasSetup = await provider.hasLocalCredentials()
        XCTAssertFalse(hasSetup)
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        XCTAssertFalse(CapyError.notFound.localizedDescription.localizedCaseInsensitiveContains("key"))
    }

    func testDefaultRows() {
        let ids = provider(http: billingHTTP()).widgetDescriptors.map(\.id)
        let enabled = DefaultLayout.metricIDs.filter { $0.hasPrefix("capy.") }
        XCTAssertEqual(enabled, ["capy.trend", "capy.today", "capy.yesterday", "capy.last30", "capy.billed", "capy.balance"])
        // Card order comes from the descriptors; the three periods must stay together to share one strip.
        XCTAssertEqual(ids.filter { enabled.contains($0) }, enabled)
        // Billing rows hide without a key, so nothing may sit behind an empty More toggle.
        XCTAssertFalse(DefaultLayout.expandedMetricIDs.contains { $0.hasPrefix("capy.") })
        XCTAssertFalse(DefaultLayout.pinnedMetricIDs.contains { $0.hasPrefix("capy.") })
    }

    // MARK: - Helpers

    private func provider(http: any HTTPClient) -> CapyProvider {
        CapyProvider(
            history: history, keys: ProviderCardStore(directory: directory.appendingPathComponent("cards")), http: http,
            pricing: { TestPricing.bundled }, now: { Self.evening }
        )
    }

    private func billingHTTP(status: Int = 200) -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            HTTPResponse(statusCode: status, headers: [:], body: Data(
                (request.url.path.hasSuffix("/balance") ? #"{"remainingDollars":18.5}"# : #"{"totals":{"billedDollars":1.25}}"#).utf8
            ))
        }
    }

    private func values(_ label: String, in snapshot: ProviderSnapshot) -> [MetricValue] {
        for line in snapshot.lines where line.label == label {
            if case .values(_, let values, _, _, _, _) = line { return values }
        }
        return []
    }

    private func tokens(_ label: String, in snapshot: ProviderSnapshot) -> Double? {
        values(label, in: snapshot).first { $0.kind == .count }?.number
    }

    private func dollars(_ label: String, in snapshot: ProviderSnapshot) -> Double? {
        values(label, in: snapshot).first { $0.kind == .dollars }?.number
    }

    private func reply(
        _ id: String, at date: String = "2026-12-23T01:00:00.000Z", kind: String = "assistant",
        state: String = "committed", route: [String: String] = ["source": "capy"]
    ) -> [String: Any] {
        ["id": id, "kind": kind, "state": state, "createdAt": date.replacingOccurrences(of: ":00.000Z", with: ":02.500Z"), "payload": [
            "text": "private words", "startedAt": date, "route": route,
            "model": ["modelId": "deepseek/deepseek-v4.1-flash-1214-ads"],
            "usage": ["inputTokens": 1000, "outputTokens": 50, "cacheReadTokens": 900, "cacheWriteTokens": 20]
        ] as [String: Any]]
    }

    // MARK: - Fixtures

    private enum Container { case log, table(compressed: Bool), blob }

    private func storage(_ path: String) -> URL {
        history.storage.appendingPathComponent("capy_app_0.indexeddb." + path)
    }

    private func write(_ events: [[String: Any]], to path: String, as container: Container) throws {
        let value = Self.blob(events)
        let bytes: [UInt8] = switch container {
        case .blob: value
        case .log: Self.log([[1] + value, [7, 7]])
        case .table(let compressed): Self.table([[1] + value, [7, 7]], compressed: compressed)
        }
        let file = storage(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: file)
    }

    private static func varint(_ value: Int) -> [UInt8] {
        value < 128 ? [UInt8(value)] : [UInt8(value & 127 | 128)] + varint(value >> 7)
    }

    private static func little(_ value: Int, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    private static func v8(_ value: Any) -> [UInt8] {
        switch value {
        case let text as String: return Array("\"".utf8) + varint(text.utf8.count) + Array(text.utf8)
        case let number as Int: return Array("I".utf8) + varint(number * 2)
        case let items as [[String: Any]]:
            return Array("A".utf8) + varint(items.count) + items.flatMap(v8) + Array("$".utf8) + [0] + varint(items.count)
        case let fields as [String: Any]:
            return Array("o".utf8) + fields.sorted { $0.key < $1.key }.flatMap { v8($0.key) + v8($0.value) }
                + Array("{".utf8) + varint(fields.count)
        default: fatalError("unsupported fixture value")
        }
    }

    /// Literals, then a copy, so both kinds of Snappy element are exercised.
    private static func snappy(_ bytes: [UInt8]) -> [UInt8] {
        let padded = bytes
        var output = varint(padded.count), index = 0
        while index < padded.count {
            if index >= 4, index + 4 <= padded.count, padded[index..<(index + 4)] == padded[(index - 4)..<index] {
                output += [UInt8(3 << 2 | 2), 4, 0]
                index += 4
                continue
            }
            let count = min(60, padded.count - index)
            output += [UInt8((count - 1) << 2)] + padded[index..<(index + count)]
            index += count
        }
        return output
    }

    private static func blob(_ events: [[String: Any]]) -> [UInt8] {
        [0xFF, 17, 2] + snappy([0xFF, 21, 0xFE] + [UInt8](repeating: 0, count: 12) + [0xFF, 16] + v8(events))
    }

    /// Database 1, object store 1, index 1: a saved record.
    private static let recordKey: [UInt8] = [0, 1, 1, 1]
    /// Chromium's undo copies belong to no database.
    private static let undoKey: [UInt8] = [0, 0, 0, 0, 0x32]

    private static func log(_ values: [[UInt8]], key: [UInt8] = recordKey) -> [UInt8] {
        var batch = little(1, 8) + little(values.count, 4)
        for (index, value) in values.enumerated() {
            batch += [1, UInt8(key.count + 1)] + key + [UInt8(truncatingIfNeeded: index)] + varint(value.count) + value
        }
        var output: [UInt8] = [], offset = 0
        while offset < batch.count {
            let count = min(batch.count - offset, 32_768 - 7)
            let isFirst = offset == 0, isLast = offset + count == batch.count
            let type: UInt8 = isFirst ? (isLast ? 1 : 2) : (isLast ? 4 : 3)
            output += [0, 0, 0, 0] + little(count, 2) + [type] + batch[offset..<(offset + count)]
            offset += count
        }
        return output
    }

    private static func table(_ values: [[UInt8]], compressed: Bool, key: [UInt8] = recordKey) -> [UInt8] {
        func block(_ values: [[UInt8]]) -> [UInt8] {
            var content: [UInt8] = []
            for (index, value) in values.enumerated() {
                // Later keys share the first one's start.
                let shared = index == 0 ? 0 : key.count
                content += [UInt8(shared), UInt8(key.count - shared + 1)] + varint(value.count)
                content += key.dropFirst(shared) + [UInt8(index)] + value
            }
            return content + little(0, 4) + little(1, 4)
        }
        var output: [UInt8] = []
        func append(_ content: [UInt8]) -> [UInt8] {
            let stored = compressed ? snappy(content) : content
            let handle = varint(output.count) + varint(stored.count)
            output += stored + [compressed ? 1 : 0, 0, 0, 0, 0]
            return handle
        }
        let index = append(block([append(block(values))]))
        let footer = [0, 0] + index
        return output + footer + [UInt8](repeating: 0, count: 48 - footer.count)
    }
}

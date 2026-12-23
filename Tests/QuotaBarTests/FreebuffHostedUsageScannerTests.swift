import CryptoKit
import Foundation
import XCTest
@testable import QuotaBar

final class FreebuffHostedUsageScannerTests: XCTestCase {
    private let now = TestLocalInstant.date(2026, 10, 31, 18)

    /// Hosted history/catalog is an opt-in gate (default off); provider-level tests that exercise
    /// the hosted path inject an isolated suite with the flag set.
    @MainActor
    private func hostedDefaults(_ enabled: Bool = true) -> UserDefaults {
        let suite = "QuotaBarTests.HostedDetail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(enabled, forKey: FreebuffProvider.hostedDetailDefaultsKey)
        return defaults
    }
    private let auth = FreebuffAuth(token: "fixture-token")
    private let prefix = "/history/"

    private func run(status: String = "completed", model: String = "vendor/model", agent: String = "codebuff") -> [String: Any] {
        ["id": "run-1", "chatId": "chat-1", "status": status, "model": model, "agent": agent,
         "createdAt": "2026-10-31T10:00:00Z", "finishedAt": status == "completed" ? "2026-10-31T10:10:00Z" : NSNull()]
    }
    private func chats(_ run: [String: Any], revision: String = "a") throws -> HTTPResponse {
        try page([["id": "chat-1", "updatedAt": revision, "latestRun": run]])
    }
    private func metric(_ input: Int, output: Int = 50) -> [String: Any] {
        ["kind": "metrics", "payload": ["usage": ["inputTokens": input, "outputTokens": output,
          "cachedInputTokens": input / 2, "totalTokens": input + output]]]
    }
    private func page(_ items: [[String: Any]], next: String? = nil, end: String? = nil) throws -> HTTPResponse {
        var value: [String: Any] = ["items": items, "nextCursor": next as Any? ?? NSNull()]
        if let end { value["endCursor"] = end }
        return HTTPResponse(statusCode: 200, headers: [:], body: try JSONSerialization.data(withJSONObject: value))
    }

    func testOnlyLatestCumulativeReceiptCountsAndNonMetricContentIsIgnored() async throws {
        let http = HostedHTTP([
            prefix + "chats": [try chats(run())],
            prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([
                ["kind": "user", "payload": "PRIVATE CONVERSATION"], metric(100), metric(550)
            ], end: "3")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let receipts = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(receipts.first?.runStatus, "completed")
        XCTAssertFalse(receipts[0].metricsJSON.contains("PRIVATE"))
        let local = FreebuffDesktopUsageScanner(databasePaths: { [] })
        let totals = try await local.scan(now: now, hostedReceipts: receipts)
        XCTAssertEqual(totals?.usage.series.daily.first?.totalTokens, 600, "150 then 600 are snapshots, not 750 tokens")
        XCTAssertEqual(totals?.usage.modelUsage?.daily.first?.models.first?.model, "vendor/model")
        _ = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        let requests = await http.requests
        XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
        XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/runs") }.count, 1,
                       "unchanged completed chats require only the lightweight chat list")
    }

    func testLongRunFinishingInsideWindowIsNotDroppedBecauseItStartedEarlier() async throws {
        var long = run(model: "vendor/model")
        long["createdAt"] = "2026-09-01T10:00:00Z"
        let http = HostedHTTP([
            prefix + "chats": [try chats(long)],
            prefix + "chats/chat-1/runs": [try page([long])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let client = FreebuffUsageClient(http: http)
        for _ in 0..<2 {
            let receipts = try await scanner.scan(auth: auth, client: client, now: now)
            XCTAssertEqual(receipts.count, 1, "pruning and discovery must both use the receipt's period")
            XCTAssertEqual(receipts.first?.timestampMs, OpenUsageISO8601.date(from: "2026-10-31T10:10:00Z")!.timeIntervalSince1970 * 1000)
        }
    }

    func testRunModelCorrectionReattributesReceiptWithoutAnotherMetricsEvent() async throws {
        let old = run(model: "vendor/old")
        let corrected = run(model: "vendor/new")
        let http = HostedHTTP([
            prefix + "chats": [try chats(old), try chats(corrected, revision: "b")],
            prefix + "chats/chat-1/runs": [try page([old]), try page([corrected])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")],
            prefix + "runs/run-1/events?cursor=1": [try page([], end: "1")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let client = FreebuffUsageClient(http: http)
        _ = try await scanner.scan(auth: auth, client: client, now: now)
        let receipts = try await scanner.scan(auth: auth, client: client, now: now)
        XCTAssertEqual(receipts.first?.model, "vendor/new")
        XCTAssertTrue(receipts.first?.metricsJSON.contains("100") == true)
    }

    func testSparseMetricsPreserveEarlierUsageAndIncompleteFlagAcrossPagesAndRefreshes() async throws {
        let active = run(status: "running")
        var incomplete = metric(100)
        incomplete["payload"] = ["usage": ["inputTokens": 100, "outputTokens": 50], "usageIncomplete": true]
        let context: [String: Any] = ["kind": "metrics", "payload": ["context": ["usedTokens": 20]]]
        let http = HostedHTTP([
            prefix + "chats": [try chats(active)],
            prefix + "chats/chat-1/runs": [try page([active])],
            prefix + "runs/run-1/events": [try page([incomplete], next: "1", end: "1")],
            prefix + "runs/run-1/events?cursor=1": [try page([context], end: "2")],
            prefix + "runs/run-1/events?cursor=2": [try page([context], end: "3")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let client = FreebuffUsageClient(http: http)
        for _ in 0..<2 {
            let receipts = try await scanner.scan(auth: auth, client: client, now: now)
            let totals = try await FreebuffDesktopUsageScanner(databasePaths: { [] }).scan(now: now, hostedReceipts: receipts)
            XCTAssertEqual(totals?.usage.series.daily.first?.totalTokens, 150,
                           "context-only updates must not erase previously measured tokens")
            XCTAssertEqual(totals?.partialDays, [DailyUsageAccumulator.dayKey(from: now)])
        }
    }

    func testMissingAndContextOnlyReceiptsAreUnknownRatherThanCompleteZero() async throws {
        for events: [[String: Any]] in [[], [["kind": "metrics", "payload": ["context": ["usedTokens": 20]]]]] {
            let http = HostedHTTP([
                prefix + "chats": [try chats(run())],
                prefix + "chats/chat-1/runs": [try page([run()])],
                prefix + "runs/run-1/events": [try page(events, end: "1")]
            ])
            let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
            let receipts = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
            XCTAssertEqual(receipts.count, 1, "a run without measurements must still report its coverage gap")
            let totals = try await FreebuffDesktopUsageScanner(databasePaths: { [] }).scan(now: now, hostedReceipts: receipts)
            XCTAssertTrue(totals?.usage.series.daily.isEmpty == true, "unknown usage must never become measured zero")
            XCTAssertEqual(totals?.partialDays, [DailyUsageAccumulator.dayKey(from: now)])
            let cached = try await scanner.cachedReceipts(auth: auth)
            XCTAssertEqual(cached, receipts)
        }
    }

    func testMissingCompletedReceiptIsRetriedWithoutChatOrRunMetadataChanging() async throws {
        var justFinished = run(status: "completed")
        justFinished["finishedAt"] = OpenUsageISO8601.string(from: now.addingTimeInterval(-60))
        try await assertMissingReceiptRetries(for: justFinished, beforeRetry: 60, retryAt: 5 * 60)
    }

    func testDayOldMissingReceiptRetriesDaily() async throws {
        var dayOld = run(status: "failed")
        dayOld["finishedAt"] = OpenUsageISO8601.string(from: now.addingTimeInterval(-24 * 60 * 60))
        try await assertMissingReceiptRetries(for: dayOld, beforeRetry: 23 * 60 * 60, retryAt: 24 * 60 * 60)
    }

    func testHistoricalMissingReceiptBacksOffToWeekly() async throws {
        var historicalRun = run(status: "completed")
        historicalRun["createdAt"] = "2026-09-01T10:00:00Z"
        historicalRun["finishedAt"] = "2026-09-01T10:10:00Z"
        try await assertMissingReceiptRetries(for: historicalRun, beforeRetry: 6 * 24 * 60 * 60, retryAt: 7 * 24 * 60 * 60)
    }

    private func assertMissingReceiptRetries(
        for run: [String: Any], beforeRetry: TimeInterval, retryAt: TimeInterval
    ) async throws {
        let http = HostedHTTP([
            prefix + "chats": [try chats(run)],
            prefix + "chats/chat-1/runs": [try page([run])],
            prefix + "runs/run-1/events": [try page([], end: "1")],
            prefix + "runs/run-1/events?cursor=1": [try page([metric(100)], end: "2")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let client = FreebuffUsageClient(http: http)
        _ = try await scanner.scan(auth: auth, client: client, now: now)
        _ = try await scanner.scan(auth: auth, client: client, now: now.addingTimeInterval(beforeRetry))
        let eventsBeforeRetry = await http.requests.filter { $0.url.path.hasSuffix("/events") }.count
        XCTAssertEqual(eventsBeforeRetry, 1, "missing receipts should wait for the scheduled retry")
        let receipts = try await scanner.scan(auth: auth, client: client, now: now.addingTimeInterval(retryAt))
        let eventsAfterRetry = await http.requests.filter { $0.url.path.hasSuffix("/events") }.count
        XCTAssertEqual(eventsAfterRetry, 2, "the scheduled retry should fetch the missing receipt")
        let runLists = await http.requests.filter { $0.url.path.hasSuffix("/runs") }.count
        XCTAssertEqual(runLists, 1, "a finished run's retry resumes its events without listing the chat again")
        let totals = try await FreebuffDesktopUsageScanner(databasePaths: { [] }).scan(now: now, hostedReceipts: receipts)
        XCTAssertEqual(totals?.usage.series.daily.first?.totalTokens, 150)
        XCTAssertTrue(totals?.partialDays.isEmpty == true, "an actually measured receipt resolves the unknown coverage")
    }

    func testOldCacheReplaysCompletedEventsToRecoverDiscardedUsage() async throws {
        try await assertOldCacheReplay(hasSavedUsage: false)
    }

    func testOldCacheReplayKeepsMeasuredUsageWhenEventHistoryIsSparse() async throws {
        try await assertOldCacheReplay(hasSavedUsage: true)
    }

    private func assertOldCacheReplay(hasSavedUsage: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("receipts.json")
        defer {
            let trash = Process()
            trash.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
            trash.arguments = ["-v", directory.path]
            try? trash.run()
            trash.waitUntilExit()
        }
        let sparse: [String: Any] = ["kind": "metrics", "payload": ["usageIncomplete": true]]
        let http = HostedHTTP([
            prefix + "chats": [try chats(run())],
            prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [
                try page([metric(100)], end: "last-event"),
                try page(hasSavedUsage ? [sparse] : [metric(100)], end: "last-event")
            ]
        ])
        let client = FreebuffUsageClient(http: http)
        _ = try await FreebuffHostedUsageScanner(cacheURL: url).scan(auth: auth, client: client, now: now)
        // The receipt now lives in the SQLite store beside the legacy path. Downgrade its row to
        // the pre-replay shape (no metrics version, optionally no saved usage) directly in SQL.
        let storePath = url.deletingPathExtension().appendingPathExtension("sqlite").path
        try NativeSQLiteAccessor().execute(path: storePath, sql: """
            UPDATE fb_runs SET metrics_version = NULL\(hasSavedUsage ? "" : ", receipt_metrics = '{}'")
            WHERE run_id = 'run-1';
            """)
        let restored = FreebuffHostedUsageScanner(cacheURL: url)
        let receipts = try await restored.scan(auth: auth, client: client, now: now)
        let totals = try await FreebuffDesktopUsageScanner(databasePaths: { [] }).scan(now: now, hostedReceipts: receipts)
        XCTAssertEqual(totals?.usage.series.daily.first?.totalTokens, 150)
        if hasSavedUsage {
            XCTAssertEqual(totals?.partialDays, [DailyUsageAccumulator.dayKey(from: now)])
        }
        let events = await http.requests.filter { $0.url.path.hasSuffix("/events") }
        XCTAssertEqual(events.count, 2, "old caches must replay once, even with unchanged completed metadata")
        XCTAssertTrue(events.allSatisfy { !($0.url.query?.contains("cursor=") ?? false) })
    }

    func testRemovingChatFromHistoryDoesNotEraseItsMeasuredUsage() async throws {
        let http = HostedHTTP([
            prefix + "chats": [try chats(run()), try page([])],
            prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let client = FreebuffUsageClient(http: http)
        let before = try await scanner.scan(auth: auth, client: client, now: now)
        let after = try await scanner.scan(auth: auth, client: client, now: now)
        XCTAssertEqual(after, before, "removing a chat cannot undo tokens already consumed")
    }

    func testActiveRunResumesCursorAndFinalReceiptSurvivesCompletionWithoutNewEvents() async throws {
        let active = run(status: "running")
        let http = HostedHTTP([
            prefix + "chats": [try chats(active), try chats(active), try chats(run(), revision: "b")],
            prefix + "chats/chat-1/runs": [try page([active]), try page([active]), try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "event-1")],
            prefix + "runs/run-1/events?cursor=event-1": [try page([metric(200)], end: "event-2")],
            prefix + "runs/run-1/events?cursor=event-2": [try page([], end: "event-2")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let client = FreebuffUsageClient(http: http)
        _ = try await scanner.scan(auth: auth, client: client, now: now)
        let updated = try await scanner.scan(auth: auth, client: client, now: now)
        let finished = try await scanner.scan(auth: auth, client: client, now: now)
        XCTAssertEqual(updated.first?.metricsJSON, finished.first?.metricsJSON)
        let local = FreebuffDesktopUsageScanner(databasePaths: { [] })
        let totals = try await local.scan(now: now, hostedReceipts: finished)
        XCTAssertEqual(totals?.usage.series.daily.first?.totalTokens, 250)
        XCTAssertEqual(finished.first?.timestampMs, OpenUsageISO8601.date(from: "2026-10-31T10:10:00Z")!.timeIntervalSince1970 * 1000)
    }

    func testCachePersistsOnlyReceiptsAndCannotCrossAccounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("receipts.json")
        defer {
            let trash = Process()
            trash.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
            trash.arguments = ["-v", directory.path]
            try? trash.run()
            trash.waitUntilExit()
        }
        let http = HostedHTTP([
            prefix + "chats": [try chats(run())],
            prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(100), ["kind": "user", "payload": "PRIVATE"]], end: "2")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: url)
        let first = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        // Receipts persist in the SQLite store beside the legacy path; neither the token nor
        // conversation content may appear in it (only the token's SHA-256 account key is stored).
        let storeURL = url.deletingPathExtension().appendingPathExtension("sqlite")
        var storeBytes = try Data(contentsOf: storeURL)
        if let wal = try? Data(contentsOf: URL(fileURLWithPath: storeURL.path + "-wal")) {
            storeBytes += wal
        }
        let file = String(decoding: storeBytes, as: UTF8.self)
        XCTAssertFalse(file.contains(auth.token))
        XCTAssertFalse(file.contains("PRIVATE"))
        await scanner.unloadCachesForMemoryPressure()
        let reloaded = try await scanner.cachedReceipts(auth: auth)
        XCTAssertEqual(reloaded, first, "memory pressure must not remove hosted tokens from offline accounting")
        let restored = FreebuffHostedUsageScanner(cacheURL: url)
        let cached = try await restored.cachedReceipts(auth: auth)
        XCTAssertEqual(cached, first)
        let wrongAccount = try await restored.cachedReceipts(auth: FreebuffAuth(token: "other-token"))
        XCTAssertTrue(wrongAccount.isEmpty)
        _ = try await restored.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        let requests = await http.requests
        XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/events") }.count, 1, "relaunch does not download completed runs again")
    }

    func testFailureOnLaterPageDoesNotAdvanceCachedCursorOrReplaceGoodReceipt() async throws {
        let active = run(status: "running")
        let http = HostedHTTP([
            prefix + "chats": [try chats(active)],
            prefix + "chats/chat-1/runs": [try page([active])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")],
            prefix + "runs/run-1/events?cursor=1": [try page([metric(200)], next: "2", end: "2")],
            prefix + "runs/run-1/events?cursor=2": [HTTPResponse(statusCode: 503, headers: [:], body: Data())]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let initial = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        do {
            _ = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
            XCTFail("later-page failures must not publish partial history as complete")
        } catch { XCTAssertEqual(error as? FreebuffUsageError, .requestFailed(503)) }
        let cached = try await scanner.cachedReceipts(auth: auth)
        XCTAssertEqual(cached, initial)
    }

    private func manyChats(_ count: Int) throws -> [String: [HTTPResponse]] {
        var responses: [String: [HTTPResponse]] = [:]
        var list: [[String: Any]] = []
        for index in 0..<count {
            var item: [String: Any] = run()
            item["id"] = "run-\(index)"
            item["chatId"] = "chat-\(index)"
            list.append(["id": "chat-\(index)", "updatedAt": "a", "latestRun": item])
            responses[prefix + "chats/chat-\(index)/runs"] = [try page([item])]
            responses[prefix + "runs/run-\(index)/events"] = [try page([metric(100)], end: "1")]
        }
        responses[prefix + "chats"] = [try page(list)]
        return responses
    }

    func testUnreadableChatKeepsOtherReceiptsAndOnlyThatChatIsReadAgain() async throws {
        var responses = try manyChats(10)
        responses[prefix + "runs/run-0/events"] = [
            HTTPResponse(statusCode: 404, headers: [:], body: Data()), try page([metric(100)], end: "1")
        ]
        let http = HostedHTTP(responses)
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let client = FreebuffUsageClient(http: http)
        do {
            _ = try await scanner.scan(auth: auth, client: client, now: now)
            XCTFail("an incomplete pass must still report its failure")
        } catch { XCTAssertEqual(error as? FreebuffUsageError, .requestFailed(404)) }
        let saved = try await scanner.cachedReceipts(auth: auth)
        XCTAssertEqual(saved.count, 9)
        let before = await http.requests.count
        let receipts = try await scanner.scan(auth: auth, client: client, now: now)
        XCTAssertEqual(receipts.count, 10)
        let after = await http.requests.count
        XCTAssertEqual(after - before, 3, "the chat list plus the one unread chat's runs and events")
    }

    func testOverloadedServiceStopsThePassAndReadsStayWithinTheConcurrencyLimit() async throws {
        var responses = try manyChats(40)
        for index in 0..<40 {
            responses[prefix + "chats/chat-\(index)/runs"] = [HTTPResponse(statusCode: 503, headers: [:], body: Data())]
        }
        let overloaded = HostedHTTP(responses)
        do {
            _ = try await FreebuffHostedUsageScanner(cacheURL: nil)
                .scan(auth: auth, client: FreebuffUsageClient(http: overloaded), now: now)
            XCTFail("an overloaded service must fail the pass")
        } catch { XCTAssertEqual(error as? FreebuffUsageError, .requestFailed(503)) }
        let sent = await overloaded.requests.count
        XCTAssertLessThanOrEqual(sent, 1 + FreebuffHostedUsageScanner.maximumConcurrentReads)

        let healthy = HostedHTTP(try manyChats(40), delay: .milliseconds(5))
        let receipts = try await FreebuffHostedUsageScanner(cacheURL: nil)
            .scan(auth: auth, client: FreebuffUsageClient(http: healthy), now: now)
        XCTAssertEqual(receipts.count, 40)
        let peak = await healthy.peak
        XCTAssertEqual(peak, FreebuffHostedUsageScanner.maximumConcurrentReads)
    }

    func testNativeAndBYOKRunsAreExcludedAndBadCountsFailLoudly() async throws {
        for excluded in [run(agent: "codex"), run(model: "byok:connection:1")] {
            let http = HostedHTTP([prefix + "chats": [try chats(excluded)], prefix + "chats/chat-1/runs": [try page([excluded])]])
            let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
            let receipts = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
            XCTAssertTrue(receipts.isEmpty)
            let requests = await http.requests
            XCTAssertFalse(requests.contains { $0.url.path.hasSuffix("/events") })
        }
        let http = HostedHTTP([
            prefix + "chats": [try chats(run())], prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(-1)])]
        ])
        do {
            _ = try await FreebuffHostedUsageScanner(cacheURL: nil).scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
            XCTFail("negative counts must not enter the cache")
        } catch { XCTAssertEqual(error as? FreebuffUsageError, .invalidResponse) }
    }

    func testHostedReceiptWinsOverOlderLocalCopyOfSameRun() async throws {
        let local = FreebuffDesktopUsageScanner(sqlite: ReceiptSQLite(), databasePaths: { ["/fixture/legacy.db"] })
        let metrics = #"{"usage":{"inputTokens":200,"outputTokens":50}}"#
        let receipt = FreebuffUsageReceipt(id: "cloud:run-1", timestampMs: now.addingTimeInterval(-60).timeIntervalSince1970 * 1000,
                                          metricsJSON: metrics, model: "vendor/model")
        let scan = try await local.scan(now: now, hostedReceipts: [receipt])
        XCTAssertEqual(scan?.usage.series.daily.reduce(0) { $0 + $1.totalTokens }, 250)
    }

    @MainActor
    func testProviderPublishesHostedTodayAndMetersNeverFetchHistoryOrCatalog() async throws {
        let http = HostedHTTP([
            "/session": [HTTPResponse(statusCode: 404, headers: [:], body: Data())],
            prefix + "chats": [try chats(run())], prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")],
            "/catalog": [HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"protocol":1,"rows":[{"key":"vendor/model","displayName":"Model"}]}"#.utf8))]
        ])
        let date = now
        let provider = FreebuffProvider(
            historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
            hostedScanner: FreebuffHostedUsageScanner(cacheURL: nil),
            authStore: FreebuffAuthStore(
                files: FakeFiles(["/fixture/.config/manicode/credentials.json": #"{"default":{"authToken":"fixture-token"}}"#]),
                keychain: FakeKeychain(), environment: FakeEnvironment(), homeDirectory: { URL(fileURLWithPath: "/fixture") }),
            usageClient: FreebuffUsageClient(http: http), now: { date }, modelCatalog: FreebuffModelCatalog(cacheURL: nil),
            defaults: hostedDefaults(),
            pricing: { .empty }
        )
        _ = await ProviderRefreshContext.$scope.withValue(.menuBar) { await provider.refresh() }
        let meterRequests = await http.requests
        XCTAssertEqual(meterRequests.map(\.url.path), ["/session"])
        let snapshot = await provider.refresh()
        guard case .values(_, let values, _, _, _, _) = snapshot.line(label: "Today") else {
            return XCTFail("hosted-only usage must publish Today without a legacy SQLite database")
        }
        XCTAssertEqual(values.first { $0.kind == .count }?.number, 150)
        guard case .chart(let label, let points, let note) = snapshot.line(label: "Usage Trend") else {
            return XCTFail("hosted-only usage must publish Usage Trend chart")
        }
        XCTAssertEqual(label, "Usage Trend")
        XCTAssertFalse(points.isEmpty)
        XCTAssertTrue(try XCTUnwrap(note).contains("Freebuff"))
        XCTAssertTrue(
            try XCTUnwrap(note).hasPrefix("Freebuff Desktop and saved receipts"),
            "the trend source note stays short and names the Desktop/receipt sources"
        )
        XCTAssertFalse(try XCTUnwrap(note).contains(". ·"))
        XCTAssertFalse(try XCTUnwrap(note).contains("Hermes"))
        XCTAssertNil(snapshot.warning)
        XCTAssertNil(snapshot.historyWarning)
        XCTAssertEqual(provider.widgetDescriptors.first { $0.historyResource != nil }?.historyResource?.scope, .accountWide)
    }

    /// A running run's hosted receipt trails the steps a local TPS feeder measured. The provider
    /// must extend that same run from the ledger, keep the larger count, and never import ledger
    /// runs the hosted store does not know.
    @MainActor
    func testProviderExtendsHostedReceiptWithLocallyMeasuredStepsOfTheSameRun() async throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ledgerPath = directory.appendingPathComponent("provider-usage.sqlite3").path
        let sqlite = NativeSQLiteAccessor()
        try sqlite.execute(path: ledgerPath, sql: """
            CREATE TABLE receipts(
                provider_id TEXT NOT NULL, subscription_id TEXT NOT NULL, response_id TEXT NOT NULL,
                model TEXT, first_output_ms INTEGER NOT NULL, finished_ms INTEGER NOT NULL,
                output_tokens INTEGER NOT NULL,
                PRIMARY KEY(provider_id, subscription_id, response_id)
            ) WITHOUT ROWID;
            INSERT INTO receipts VALUES('freebuff-box3', 'hosted', 'run-1:1', NULL, 0, 0, 120);
            INSERT INTO receipts VALUES('freebuff-box3', 'hosted', 'run-1:2', NULL, 0, 0, 80);
            INSERT INTO receipts VALUES('freebuff-box3', 'hosted', 'run-9:1', NULL, 0, 0, 999);
            """)
        let active = run(status: "running")
        let http = HostedHTTP([
            "/session": [HTTPResponse(statusCode: 404, headers: [:], body: Data())],
            prefix + "chats": [try chats(active)], prefix + "chats/chat-1/runs": [try page([active])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")],
            "/catalog": [HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"protocol":1,"rows":[{"key":"vendor/model","displayName":"Model"}]}"#.utf8))]
        ])
        let date = now
        let provider = FreebuffProvider(
            historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
            hostedScanner: FreebuffHostedUsageScanner(cacheURL: nil),
            authStore: FreebuffAuthStore(
                files: FakeFiles(["/fixture/.config/manicode/credentials.json": #"{"default":{"authToken":"fixture-token"}}"#]),
                keychain: FakeKeychain(), environment: FakeEnvironment(), homeDirectory: { URL(fileURLWithPath: "/fixture") }),
            usageClient: FreebuffUsageClient(http: http), now: { date }, modelCatalog: FreebuffModelCatalog(cacheURL: nil),
            receiptLedger: FreebuffReceiptLedger(sqlite: sqlite, path: ledgerPath),
            defaults: hostedDefaults(), pricing: { .empty }
        )
        let snapshot = await provider.refresh()
        guard case .values(_, let values, _, _, _, _) = snapshot.line(label: "Today") else {
            return XCTFail("the extended hosted receipt must publish Today")
        }
        XCTAssertEqual(values.first { $0.kind == .count }?.number, 300,
                       "100 hosted input tokens + the ledger's 200 measured output tokens")
    }

    @MainActor
    func testMissingTokenReceiptPublishesCoverageWarningAndSurvivesMeterRefresh() async throws {
        let http = HostedHTTP([
            "/session": [HTTPResponse(statusCode: 404, headers: [:], body: Data())],
            prefix + "chats": [try chats(run())], prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([])],
            "/catalog": [HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"protocol":1,"rows":[{"key":"vendor/model","displayName":"Model"}]}"#.utf8))]
        ])
        let date = now
        let provider = FreebuffProvider(
            historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
            hostedScanner: FreebuffHostedUsageScanner(cacheURL: nil),
            authStore: FreebuffAuthStore(
                files: FakeFiles(["/fixture/.config/manicode/credentials.json": #"{"default":{"authToken":"fixture-token"}}"#]),
                keychain: FakeKeychain(), environment: FakeEnvironment(), homeDirectory: { URL(fileURLWithPath: "/fixture") }),
            usageClient: FreebuffUsageClient(http: http), now: { date }, modelCatalog: FreebuffModelCatalog(cacheURL: nil),
            defaults: hostedDefaults()
        )
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.historyWarning, "Some Freebuff runs have no complete token receipt. Totals include only measured usage.")
        XCTAssertEqual(snapshot.usageHistory?.partialDays, [DailyUsageAccumulator.dayKey(from: now)])
        XCTAssertNil(snapshot.line(label: "Today"), "missing measurements do not fabricate a zero-token tile")
        let meters = await ProviderRefreshContext.$scope.withValue(.menuBar) { await provider.refresh() }
        XCTAssertEqual(meters.mergingMenuBarUpdate(over: snapshot).historyWarning, snapshot.historyWarning)
    }

    func testUnmeasuredHostedReceiptKeepsMeasuredDesktopCopyAndMarksCoverageGap() async throws {
        let local = FreebuffDesktopUsageScanner(sqlite: ReceiptSQLite(), databasePaths: { ["/fixture/legacy.db"] })
        let receipt = FreebuffUsageReceipt(id: "cloud:run-1", timestampMs: 1793440800000,
                                          metricsJSON: "{}", model: "vendor/model")
        let scan = try await local.scan(now: now, hostedReceipts: [receipt])
        XCTAssertEqual(scan?.usage.series.daily.reduce(0) { $0 + $1.totalTokens }, 150)
        XCTAssertEqual(scan?.partialDays, [DailyUsageAccumulator.dayKey(from: now)])
    }

    func testHostedMetricsRecordedRouteWinsOverRunSelection() async throws {
        let selected = run(model: "m-fast")
        let event: [String: Any] = ["kind": "metrics", "payload": ["usage": [
            "inputTokens": 100, "outputTokens": 50, "model": "deepseek-v4.1-flash-fast"
        ]]]
        let http = HostedHTTP([
            prefix + "chats": [try chats(selected)], prefix + "chats/chat-1/runs": [try page([selected])],
            prefix + "runs/run-1/events": [try page([event], end: "1")]
        ])
        let receipts = try await FreebuffHostedUsageScanner(cacheURL: nil)
            .scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        let rates = ModelRates(inputPerMillion: 1, outputPerMillion: 2,
                               cacheWritePerMillion: 1, cacheReadPerMillion: 1)
        let pricing = ModelPricing(supplement: PricingSupplement(pricing: ["deepseek-v4.1-flash-fast": rates]),
                                   primary: PricingCatalog(), secondary: PricingCatalog())
        let result = try await FreebuffDesktopUsageScanner(databasePaths: { [] })
            .scan(now: now, pricing: pricing, hostedReceipts: receipts)
        XCTAssertEqual(receipts.first?.model, "m-fast")
        let model = try XCTUnwrap(result?.usage.modelUsage?.daily.first?.models.first)
        XCTAssertEqual(model.model, "deepseek-v4.1-flash-fast")
        XCTAssertEqual(model.totalTokens, 150)
        XCTAssertEqual(try XCTUnwrap(model.costUSD), 0.0002, accuracy: 1e-12)
    }

    func testExplainedHostedGapsKeepLowerBoundsWithoutAnUnexplainedWarning() async throws {
        let day = DailyUsageAccumulator.dayKey(from: now)
        let stamp = now.addingTimeInterval(-60).timeIntervalSince1970 * 1000
        let scanner = FreebuffDesktopUsageScanner(databasePaths: { [] })
        let explained = [
            FreebuffUsageReceipt(id: "cloud:failed", timestampMs: stamp, metricsJSON: "{}", model: nil, runStatus: "failed"),
            FreebuffUsageReceipt(id: "cloud:cancelled", timestampMs: stamp, metricsJSON: "{}", model: nil, runStatus: "cancelled"),
            FreebuffUsageReceipt(id: "cloud:import-legacy", timestampMs: stamp, metricsJSON: "{}", model: nil, runStatus: "completed")
        ]
        let scan = try await scanner.scan(now: now, hostedReceipts: explained)
        XCTAssertEqual(scan?.partialDays, [day])
        XCTAssertEqual(scan?.unexplainedPartialDays, [])
        XCTAssertEqual(scan?.usage.series.daily, [])

        let measuredZero = FreebuffUsageReceipt(id: "cloud:completed", timestampMs: stamp,
                                                metricsJSON: #"{"usage":{"inputTokens":0,"outputTokens":0},"usageIncomplete":true}"#,
                                                model: nil, runStatus: "completed")
        let incomplete = try await scanner.scan(now: now, hostedReceipts: explained + [measuredZero])
        XCTAssertEqual(incomplete?.unexplainedPartialDays, [day])
        XCTAssertEqual(incomplete?.usage.series.daily, [])
    }

    @MainActor
    func testHostedDetailGateOffIssuesOnlyTheSessionCall() async throws {
        let http = HostedHTTP([
            "/session": [HTTPResponse(statusCode: 404, headers: [:], body: Data())]
        ])
        let provider = FreebuffProvider(
            historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
            hostedScanner: FreebuffHostedUsageScanner(cacheURL: nil),
            authStore: FreebuffAuthStore(
                files: FakeFiles(["/fixture/.config/manicode/credentials.json": #"{"default":{"authToken":"fixture-token"}}"#]),
                keychain: FakeKeychain(), environment: FakeEnvironment(), homeDirectory: { URL(fileURLWithPath: "/fixture") }),
            usageClient: FreebuffUsageClient(http: http), modelCatalog: FreebuffModelCatalog(cacheURL: nil),
            defaults: hostedDefaults(false)
        )
        _ = await provider.refresh()
        let requests = await http.requests
        XCTAssertEqual(requests.map(\.url.path), ["/session"],
                       "gated off, no hosted history or catalogue calls may leave the process")
    }

    @MainActor
    func testFailedHostedHistoryWarningSurvivesSuccessfulQuotaRefresh() async throws {
        let http = HostedHTTP([
            "/session": [HTTPResponse(statusCode: 404, headers: [:], body: Data())],
            prefix + "chats": [HTTPResponse(statusCode: 503, headers: [:], body: Data())]
        ])
        let provider = FreebuffProvider(
            historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
            hostedScanner: FreebuffHostedUsageScanner(cacheURL: nil),
            authStore: FreebuffAuthStore(
                files: FakeFiles(["/fixture/.config/manicode/credentials.json": #"{"default":{"authToken":"fixture-token"}}"#]),
                keychain: FakeKeychain(), environment: FakeEnvironment(), homeDirectory: { URL(fileURLWithPath: "/fixture") }),
            usageClient: FreebuffUsageClient(http: http), modelCatalog: FreebuffModelCatalog(cacheURL: nil),
            defaults: hostedDefaults()
        )
        let failed = await provider.refresh()
        XCTAssertNotNil(failed.historyWarning)
        let meters = await ProviderRefreshContext.$scope.withValue(.menuBar) { await provider.refresh() }
        let merged = meters.mergingMenuBarUpdate(over: failed)
        XCTAssertEqual(merged.historyWarning, failed.historyWarning,
                       "a successful session poll says nothing about missing token receipts")
    }

    @MainActor
    func testBusyHostedReceiptStorePreservesPublishedHistory() async throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("store.sqlite").path
        let account = accountKey(auth.token)
        let seeder = FreebuffHostedReceiptStore(path: path)
        _ = try seeder.receipts(account: account)
        try seedPagedRuns(storePath: path, account: account, count: 600)
        let writer = FreebuffHostedReceiptStore(path: path)
        let hook = ReceiptPageHookSQLite()
        hook.onReceiptPage = {
            let generation = try! writer.allocateGeneration(account: account)
            try! writer.apply(account: account, generation: generation, excludedRunIDs: [],
                              runs: [self.makeCachedRun("run-0001", input: 500 + hook.commitCount)],
                              advanceChat: nil)
        }
        let store = FreebuffHostedReceiptStore(path: path, sqlite: hook)
        hook.reset(fireOnEveryAttempt: true)
        let http = HostedHTTP([
            "/session": [HTTPResponse(statusCode: 404, headers: [:], body: Data())]
        ])
        let provider = FreebuffProvider(
            historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
            hostedScanner: FreebuffHostedUsageScanner(cacheURL: nil, store: store),
            authStore: FreebuffAuthStore(
                files: FakeFiles(["/fixture/.config/manicode/credentials.json": #"{"default":{"authToken":"fixture-token"}}"#]),
                keychain: FakeKeychain(), environment: FakeEnvironment(), homeDirectory: { URL(fileURLWithPath: "/fixture") }),
            usageClient: FreebuffUsageClient(http: http), modelCatalog: FreebuffModelCatalog(cacheURL: nil),
            defaults: hostedDefaults(false)
        )
        let snapshot = await provider.refresh()
        XCTAssertNil(snapshot.usageHistory,
                     "a torn hosted receipt read must not be folded as if hosted history were absent")
        XCTAssertEqual(snapshot.historyWarning,
                       "Freebuff's saved token history is busy updating. Totals may be incomplete.")

        let previousHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-10-31", totalTokens: 150, costUSD: 0.25)
        ]))
        let previous = ProviderSnapshot(providerID: "freebuff", displayName: "Freebuff", lines: [],
                                        usageHistory: previousHistory)
        let merged = snapshot.mergingMenuBarUpdate(over: previous)
        XCTAssertEqual(merged.usageHistory, previousHistory,
                       "the snapshot merge carries the last complete history while the store settles")
    }

    func testLegacyAssistantRowsWithoutMetricsKeepTheirCoverageGap() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            let trash = Process()
            trash.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
            trash.arguments = ["-v", directory.path]
            try? trash.run()
            trash.waitUntilExit()
        }
        let db = directory.appendingPathComponent("history.db").path
        let sqlite = NativeSQLiteAccessor()
        try sqlite.execute(path: db, sql: """
        CREATE TABLE threads(id TEXT, model TEXT, harness_id TEXT);
        CREATE TABLE messages(thread_id TEXT, seq INTEGER, request_id TEXT, ts INTEGER, metrics_json TEXT, role TEXT);
        INSERT INTO threads VALUES ('t', 'vendor/model', 'codebuff');
        INSERT INTO messages VALUES ('t', 1, 'r1', 1793440800000, NULL, 'assistant');
        INSERT INTO messages VALUES ('t', 2, 'r2', 1793440800000, '{}', 'assistant');
        INSERT INTO messages VALUES ('t', 3, 'r3', 1793440800000, '', 'assistant');
        """)
        let scan = try await FreebuffDesktopUsageScanner(databasePaths: { [db] }).scan(now: now)
        XCTAssertTrue(scan?.usage.series.daily.isEmpty == true)
        XCTAssertEqual(scan?.partialDays, [DailyUsageAccumulator.dayKey(from: now)],
                       "filtering empty metrics out of SQLite makes missing history look complete")
    }

    func testRealSQLiteCloudRequestIDIsDeduplicatedWithHostedReceipt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            let trash = Process()
            trash.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
            trash.arguments = ["-v", directory.path]
            try? trash.run()
            trash.waitUntilExit()
        }
        let db = directory.appendingPathComponent("history.db").path
        let sqlite = NativeSQLiteAccessor()
        try sqlite.execute(path: db, sql: """
        CREATE TABLE threads(id TEXT, model TEXT, harness_id TEXT);
        CREATE TABLE messages(thread_id TEXT, seq INTEGER, request_id TEXT, ts INTEGER, metrics_json TEXT, role TEXT);
        INSERT INTO threads VALUES ('t', 'vendor/model', 'codebuff');
        INSERT INTO messages VALUES ('t', 1, 'cloud:run-1', 1793440800000,
          '{"usage":{"inputTokens":100,"outputTokens":50}}', 'assistant');
        """)
        let scanner = FreebuffDesktopUsageScanner(databasePaths: { [db] })
        let receipt = FreebuffUsageReceipt(id: "cloud:run-1", timestampMs: 1793440800000,
                                          metricsJSON: #"{"usage":{"inputTokens":200,"outputTokens":50}}"#, model: "vendor/model")
        let scan = try await scanner.scan(now: now, hostedReceipts: [receipt])
        XCTAssertEqual(scan?.usage.series.daily.reduce(0) { $0 + $1.totalTokens }, 250)
    }

    // MARK: - SQLite store acceptance fixtures (synthetic only)

    private func accountKey(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func trash(_ directory: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
        process.arguments = ["-v", directory.path]
        try? process.run()
        process.waitUntilExit()
    }

    /// Beyond both legacy ceilings (10,000 runs and the 8 MiB encoded JSON cache, which 10,500
    /// padded receipts would have exceeded): the next hosted run must still appear, an incomplete
    /// older run must still be retried from its cursor, and exact totals must survive.
    func testExceedingLegacyCeilingsKeepsAcceptingNewRunsAndRetriesIncompleteOlderRun() async throws {
        let directory = temporaryDirectory()
        let url = directory.appendingPathComponent("receipts.json")
        defer { trash(directory) }
        let scanner = FreebuffHostedUsageScanner(cacheURL: url)
        _ = try await scanner.cachedReceipts(auth: auth)  // create the store schema before seeding
        let storePath = url.deletingPathExtension().appendingPathExtension("sqlite").path
        let account = accountKey(auth.token)
        let sqlite = NativeSQLiteAccessor()
        func lit(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
        }
        let finished = "2026-10-31T10:10:00Z"
        let finishedMs = Int64((OpenUsageISO8601.date(from: finished)!.timeIntervalSince1970 * 1_000).rounded())
        let seededMetrics = "{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"pad\":\"\(String(repeating: "x", count: 400))\"}}"
        try sqlite.execute(path: storePath, sql: """
            INSERT OR IGNORE INTO fb_accounts(account_key, window_version, generation)
            VALUES(\(lit(account)), 2, 0);
            """)
        let seededCount = 10_500
        let columns = """
            account_key, run_id, chat_id, status, model, agent, created_at, finished_at, event_ms,
            cursor, metrics_version, retry_after_ms, receipt_metrics, receipt_ts_ms, generation
            """
        for start in stride(from: 0, to: seededCount, by: 500) {
            let values = (start..<min(start + 500, seededCount)).map { index in
                let suffix = String(format: "%05d", index)
                return "(\(lit(account)), 'seed-\(suffix)', 'seed-chat-\(suffix)', 'completed', 'vendor/model', 'codebuff', '2026-10-31T10:00:00Z', \(lit(finished)), \(finishedMs), NULL, 3, NULL, \(lit(seededMetrics)), \(Double(finishedMs)), 0)"
            }.joined(separator: ",\n")
            try sqlite.execute(path: storePath, sql: "INSERT OR IGNORE INTO fb_runs(\(columns)) VALUES \(values);")
        }
        // One incomplete older run, due for retry, in a chat whose revision is unchanged — the
        // pass must find it through the due query and resume from its saved cursor.
        let oldFinished = "2026-09-01T10:10:00Z"
        let oldMs = Int64((OpenUsageISO8601.date(from: oldFinished)!.timeIntervalSince1970 * 1_000).rounded())
        let retryAfterMs = Int64((now.timeIntervalSince1970 * 1_000).rounded()) - 1_000
        try sqlite.execute(path: storePath, sql: """
            INSERT OR IGNORE INTO fb_chats(account_key, chat_id, updated_at, generation)
            VALUES(\(lit(account)), 'chat-old', 'rev-a', 0);
            INSERT OR IGNORE INTO fb_runs(\(columns)) VALUES(
              \(lit(account)), 'run-old-incomplete', 'chat-old', 'completed', 'vendor/model', 'codebuff',
              '2026-09-01T10:00:00Z', \(lit(oldFinished)), \(oldMs), '1', 3, \(Double(retryAfterMs)), '{}', \(Double(oldMs)), 0);
            """)
        let oldRun: [String: Any] = ["id": "run-old-incomplete", "chatId": "chat-old", "status": "completed",
            "model": "vendor/model", "agent": "codebuff", "createdAt": "2026-09-01T10:00:00Z", "finishedAt": oldFinished]
        let newRun: [String: Any] = ["id": "run-new-1", "chatId": "chat-new", "status": "completed",
            "model": "vendor/model", "agent": "codebuff", "createdAt": "2026-10-31T11:00:00Z", "finishedAt": "2026-10-31T11:10:00Z"]
        let http = HostedHTTP([
            prefix + "chats": [try page([
                ["id": "chat-old", "updatedAt": "rev-a", "latestRun": oldRun],
                ["id": "chat-new", "updatedAt": "a", "latestRun": newRun]
            ])],
            prefix + "chats/chat-new/runs": [try page([newRun])],
            prefix + "runs/run-new-1/events": [try page([metric(100)], end: "1")],
            prefix + "runs/run-old-incomplete/events?cursor=1": [try page([metric(100)], end: "2")]
        ])
        let client = FreebuffUsageClient(http: http)
        let receipts = try await scanner.scan(auth: auth, client: client, now: now)
        XCTAssertEqual(receipts.count, seededCount + 2)
        XCTAssertTrue(receipts.first { $0.id == "cloud:run-new-1" }?.metricsJSON.contains("\"inputTokens\":100") == true,
                      "the next hosted run appears beyond the old ceilings")
        XCTAssertTrue(receipts.first { $0.id == "cloud:run-old-incomplete" }?.metricsJSON.contains("\"inputTokens\":100") == true,
                      "the incomplete older run is retried from its cursor")
        let totals = try await FreebuffDesktopUsageScanner(databasePaths: { [] })
            .scan(now: now, hostedReceipts: receipts)
        XCTAssertEqual(totals?.usage.series.daily.reduce(0) { $0 + $1.totalTokens },
                       seededCount * 15 + 150 + 150, "exact timestamps and pricing survive past the old ceilings")
        let eventsBefore = await http.requests.filter { $0.url.path.hasSuffix("/events") }.count
        let again = try await scanner.scan(auth: auth, client: client, now: now)
        XCTAssertEqual(again.count, seededCount + 2)
        let eventsAfter = await http.requests.filter { $0.url.path.hasSuffix("/events") }.count
        XCTAssertEqual(eventsAfter, eventsBefore, "recovered runs are no longer due on the next pass")
    }

    func testSameRunIDUnderDifferentAccountsStaysIndependent() async throws {
        let http = HostedHTTP([
            prefix + "chats": [try chats(run()), try chats(run(), revision: "b")],
            prefix + "chats/chat-1/runs": [try page([run()]), try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1"), try page([metric(200)], end: "1")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: nil)
        let otherAuth = FreebuffAuth(token: "other-token")
        let first = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        let second = try await scanner.scan(auth: otherAuth, client: FreebuffUsageClient(http: http), now: now)
        XCTAssertTrue(first.first?.metricsJSON.contains("\"inputTokens\":100") == true)
        XCTAssertTrue(second.first?.metricsJSON.contains("\"inputTokens\":200") == true)
        let cachedFirst = try await scanner.cachedReceipts(auth: auth)
        let cachedSecond = try await scanner.cachedReceipts(auth: otherAuth)
        XCTAssertTrue(cachedFirst.first?.metricsJSON.contains("\"inputTokens\":100") == true,
                      "account B's scan must not overwrite account A's copy of the same run id")
        XCTAssertTrue(cachedSecond.first?.metricsJSON.contains("\"inputTokens\":200") == true)
    }

    func testStaleGenerationWritesAreFencedButDisjointRunsCommute() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = FreebuffHostedReceiptStore(path: directory.appendingPathComponent("store.sqlite").path)
        let account = accountKey(auth.token)
        let stale = try store.allocateGeneration(account: account)
        let fresh = try store.allocateGeneration(account: account)
        XCTAssertLessThan(stale, fresh)
        let finishedMs = OpenUsageISO8601.date(from: "2026-10-31T10:10:00Z")!.timeIntervalSince1970 * 1_000
        func cachedRun(_ id: String, input: Int) -> FreebuffHostedCachedRun {
            FreebuffHostedCachedRun(
                run: FreebuffHostedRun(id: id, chatId: "chat-\(id)", status: "completed", model: "vendor/model",
                                       agent: "codebuff", createdAt: "2026-10-31T10:00:00Z",
                                       finishedAt: "2026-10-31T10:10:00Z"),
                cursor: "1",
                receipt: FreebuffUsageReceipt(id: "cloud:" + id, timestampMs: finishedMs,
                                              metricsJSON: "{\"usage\":{\"inputTokens\":\(input),\"outputTokens\":50}}",
                                              model: "vendor/model"),
                metricsVersion: 3, retryAfter: nil)
        }
        try store.apply(account: account, generation: fresh, excludedRunIDs: [],
                        runs: [cachedRun("run-x", input: 200)], advanceChat: nil)
        try store.apply(account: account, generation: stale, excludedRunIDs: [],
                        runs: [cachedRun("run-x", input: 100), cachedRun("run-y", input: 100)], advanceChat: nil)
        var receipts = try store.receipts(account: account)
        XCTAssertEqual(receipts.map(\.id), ["cloud:run-x", "cloud:run-y"])
        XCTAssertTrue(receipts[0].metricsJSON.contains("\"inputTokens\":200") == true,
                      "a stale pass cannot overwrite the newer pass's receipt")
        XCTAssertTrue(receipts[1].metricsJSON.contains("\"inputTokens\":100") == true,
                      "a disjoint run from the stale pass still lands")
        try store.apply(account: account, generation: stale, excludedRunIDs: ["run-x"],
                        runs: [], advanceChat: nil)
        receipts = try store.receipts(account: account)
        XCTAssertEqual(receipts.map(\.id), ["cloud:run-x", "cloud:run-y"],
                       "a stale pass cannot delete the newer pass's run either")
    }

    func testLegacyJSONMigratesOnceAndCorruptStoreFallsBackToLastGoodJSON() async throws {
        let directory = temporaryDirectory()
        let url = directory.appendingPathComponent("receipts.json")
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let account = accountKey(auth.token)
        let finishedMs = OpenUsageISO8601.date(from: "2026-10-31T10:10:00Z")!.timeIntervalSince1970 * 1_000
        func legacyJSON(inputTokens: Int) -> [String: Any] {
            ["accountKey": account, "windowVersion": 2, "chats": ["chat-1": "a"],
             "runs": ["run-1": [
                "run": ["id": "run-1", "chatId": "chat-1", "status": "completed", "model": "vendor/model",
                        "agent": "codebuff", "createdAt": "2026-10-31T10:00:00Z", "finishedAt": "2026-10-31T10:10:00Z"],
                "cursor": "1",
                "receipt": ["id": "cloud:run-1", "timestampMs": finishedMs,
                            "metricsJSON": "{\"usage\":{\"inputTokens\":\(inputTokens),\"outputTokens\":50}}",
                            "model": "vendor/model"],
                "metricsVersion": 3
             ] as [String: Any]]]
        }
        try JSONSerialization.data(withJSONObject: legacyJSON(inputTokens: 100)).write(to: url)
        let migrated = try await FreebuffHostedUsageScanner(cacheURL: url).cachedReceipts(auth: auth)
        XCTAssertEqual(migrated.count, 1)
        XCTAssertTrue(migrated.first?.metricsJSON.contains("\"inputTokens\":100") == true,
                      "legacy JSON receipts are migrated into the store")

        // A model correction changes the run metadata, so the pass re-reads its events from the
        // saved cursor — an unchanged listing would (correctly) be skipped as already measured.
        let corrected = run(model: "vendor/new-model")
        let http = HostedHTTP([
            prefix + "chats": [try chats(corrected, revision: "b")],
            prefix + "chats/chat-1/runs": [try page([corrected])],
            prefix + "runs/run-1/events?cursor=1": [try page([metric(200)], end: "2")]
        ])
        let updated = try await FreebuffHostedUsageScanner(cacheURL: url)
            .scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        XCTAssertTrue(updated.first?.metricsJSON.contains("\"inputTokens\":200") == true)
        try JSONSerialization.data(withJSONObject: legacyJSON(inputTokens: 999)).write(to: url)
        let stillStored = try await FreebuffHostedUsageScanner(cacheURL: url).cachedReceipts(auth: auth)
        XCTAssertTrue(stillStored.first?.metricsJSON.contains("\"inputTokens\":200") == true,
                      "migration runs once; later legacy edits never overwrite the store")

        // Corrupt the store file: scans fail before any network fetch, and offline reads serve
        // the last-good legacy JSON instead of reporting no history.
        let storeURL = url.deletingPathExtension().appendingPathExtension("sqlite")
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: storeURL.path + suffix)
        }
        try Data("not a database".utf8).write(to: storeURL)
        let corrupt = FreebuffHostedUsageScanner(cacheURL: url)
        let fallback = try await corrupt.cachedReceipts(auth: auth)
        XCTAssertTrue(fallback.first?.metricsJSON.contains("\"inputTokens\":999") == true,
                      "a corrupt store falls back to the last-good legacy receipts")
        do {
            _ = try await corrupt.scan(auth: auth, client: FreebuffUsageClient(http: HostedHTTP([:])), now: now)
            XCTFail("a corrupt store must fail the scan before fetching")
        } catch { XCTAssertEqual(error as? FreebuffUsageError, .invalidResponse) }
        let afterFailedScan = try await corrupt.cachedReceipts(auth: auth)
        XCTAssertTrue(afterFailedScan.first?.metricsJSON.contains("\"inputTokens\":999") == true)
    }

    // MARK: - Tombstone fence and consistent receipt paging regressions

    private func makeCachedRun(_ id: String, input: Int, finishedAt: String = "2026-10-31T10:10:00Z") -> FreebuffHostedCachedRun {
        let finishedMs = OpenUsageISO8601.date(from: finishedAt)!.timeIntervalSince1970 * 1_000
        return FreebuffHostedCachedRun(
            run: FreebuffHostedRun(id: id, chatId: "chat-\(id)", status: "completed", model: "vendor/model",
                                   agent: "codebuff", createdAt: "2026-10-31T10:00:00Z", finishedAt: finishedAt),
            cursor: "1",
            receipt: FreebuffUsageReceipt(id: "cloud:" + id, timestampMs: finishedMs,
                                          metricsJSON: "{\"usage\":{\"inputTokens\":\(input),\"outputTokens\":50}}",
                                          model: "vendor/model"),
            metricsVersion: 3, retryAfter: nil)
    }

    /// Proven case 1: a fresh explicit exclusion physically deletes the row, so a late older
    /// generation writing the same run finds no conflicting row and would resurrect excluded
    /// usage. A durable tombstone must fence the stale write while letting disjoint runs and
    /// a later fresh re-inclusion through, scoped to its own account.
    func testFreshExclusionTombstoneBlocksLateStaleWrite() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = FreebuffHostedReceiptStore(path: directory.appendingPathComponent("store.sqlite").path)
        let account = accountKey(auth.token)
        let otherAccount = accountKey("other-token")
        let seedGen = try store.allocateGeneration(account: account)
        let staleGen = try store.allocateGeneration(account: account)
        let freshGen = try store.allocateGeneration(account: account)
        XCTAssertLessThan(seedGen, staleGen)
        XCTAssertLessThan(staleGen, freshGen)

        // An earlier pass stored run-x; the fresh pass then excludes it (e.g. it became BYOK).
        try store.apply(account: account, generation: seedGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-x", input: 100)], advanceChat: nil)
        try store.apply(account: account, generation: freshGen, excludedRunIDs: ["run-x"],
                        runs: [], advanceChat: nil)
        XCTAssertTrue(try store.receipts(account: account).isEmpty,
                      "fresh exclusion deletes the stored receipt")

        // The late stale pass wrote the same run from its older listing: no row conflicts, so
        // only a tombstone can stop the resurrection.
        try store.apply(account: account, generation: staleGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-x", input: 100), makeCachedRun("run-y", input: 100)],
                        advanceChat: nil)
        var receipts = try store.receipts(account: account)
        XCTAssertEqual(receipts.map(\.id), ["cloud:run-y"],
                       "stale write must not resurrect an explicitly excluded run, disjoint runs still land")

        // Excluding a run that was never stored must fence it too.
        try store.apply(account: account, generation: freshGen, excludedRunIDs: ["run-z"],
                        runs: [], advanceChat: nil)
        try store.apply(account: account, generation: staleGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-z", input: 100)], advanceChat: nil)
        receipts = try store.receipts(account: account)
        XCTAssertFalse(receipts.contains { $0.id == "cloud:run-z" },
                       "exclusion of a never-stored run still fences late stale writes")

        // A later fresh pass that legitimately re-includes the run wins over the tombstone.
        let reincludingGen = try store.allocateGeneration(account: account)
        try store.apply(account: account, generation: reincludingGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-x", input: 300)], advanceChat: nil)
        receipts = try store.receipts(account: account)
        XCTAssertTrue(receipts.first { $0.id == "cloud:run-x" }?.metricsJSON.contains("\"inputTokens\":300") == true,
                      "a fresh re-inclusion after exclusion lands with its exact receipt")

        // Tombstones are account-scoped: the other account's exclusion of its own run-x must
        // not disturb this account's receipt, and vice versa.
        let otherStaleGen = try store.allocateGeneration(account: otherAccount)
        let otherFreshGen = try store.allocateGeneration(account: otherAccount)
        try store.apply(account: otherAccount, generation: otherFreshGen, excludedRunIDs: ["run-x"],
                        runs: [], advanceChat: nil)
        try store.apply(account: otherAccount, generation: otherStaleGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-x", input: 100)], advanceChat: nil)
        XCTAssertTrue(try store.receipts(account: otherAccount).isEmpty,
                      "other account's stale write is fenced by its own tombstone")
        receipts = try store.receipts(account: account)
        XCTAssertTrue(receipts.first { $0.id == "cloud:run-x" }?.metricsJSON.contains("\"inputTokens\":300") == true,
                      "this account's receipt is untouched by the other account's tombstone")
    }

    /// Same fence for expiry pruning: a fresh prune deletes the row, and a late stale pass
    /// holding that run as due must not resurrect it.
    func testPruneTombstoneBlocksLateStaleWrite() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = FreebuffHostedReceiptStore(path: directory.appendingPathComponent("store.sqlite").path)
        let account = accountKey(auth.token)
        let seedGen = try store.allocateGeneration(account: account)
        let staleGen = try store.allocateGeneration(account: account)
        let freshGen = try store.allocateGeneration(account: account)
        try store.apply(account: account, generation: seedGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-old", input: 100, finishedAt: "2026-09-01T10:10:00Z")],
                        advanceChat: nil)
        let cutoffMs = Int64((OpenUsageISO8601.date(from: "2026-09-01T10:10:00Z")!.timeIntervalSince1970 * 1_000).rounded()) + 1
        try store.pruneExpiredRuns(account: account, cutoffMs: cutoffMs, generation: freshGen)
        XCTAssertTrue(try store.receipts(account: account).isEmpty, "fresh prune deletes the expired run")
        try store.apply(account: account, generation: staleGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-old", input: 100, finishedAt: "2026-09-01T10:10:00Z")],
                        advanceChat: nil)
        XCTAssertTrue(try store.receipts(account: account).isEmpty,
                      "late stale write must not resurrect a pruned run")
        let reincludeGen = try store.allocateGeneration(account: account)
        try store.apply(account: account, generation: reincludeGen, excludedRunIDs: [],
                        runs: [makeCachedRun("run-old", input: 100, finishedAt: "2026-09-01T10:10:00Z")],
                        advanceChat: nil)
        XCTAssertEqual(try store.receipts(account: account).map(\.id), ["cloud:run-old"],
                       "a fresh write newer than the prune tombstone lands")
    }

    private func seedPagedRuns(storePath: String, account: String, count: Int) throws {
        let sqlite = NativeSQLiteAccessor()
        func lit(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }
        let finished = "2026-10-31T10:10:00Z"
        let finishedMs = Int64((OpenUsageISO8601.date(from: finished)!.timeIntervalSince1970 * 1_000).rounded())
        let metrics = "{\"usage\":{\"inputTokens\":10,\"outputTokens\":5}}"
        try sqlite.execute(path: storePath, sql: """
            INSERT OR IGNORE INTO fb_accounts(account_key, window_version, generation)
            VALUES(\(lit(account)), 2, 0);
            """)
        let columns = """
            account_key, run_id, chat_id, status, model, agent, created_at, finished_at, event_ms,
            cursor, metrics_version, retry_after_ms, receipt_metrics, receipt_ts_ms, generation
            """
        for start in stride(from: 0, to: count, by: 250) {
            let values = (start..<min(start + 250, count)).map { index in
                let suffix = String(format: "%04d", index)
                return "(\(lit(account)), 'run-\(suffix)', 'chat-\(suffix)', 'completed', 'vendor/model', 'codebuff', '2026-10-31T10:00:00Z', \(lit(finished)), \(finishedMs), NULL, 3, NULL, \(lit(metrics)), \(Double(finishedMs)), 0)"
            }.joined(separator: ",\n")
            try sqlite.execute(path: storePath, sql: "INSERT OR IGNORE INTO fb_runs(\(columns)) VALUES \(values);")
        }
    }

    /// Proven case 2: receipt pages run on separate connections, so a concurrent commit
    /// between pages can mix pre- and post-commit versions. The read must detect the revision
    /// change and retry to one consistent snapshot.
    func testReceiptsPagingRetriesToConsistentSnapshotAfterConcurrentCommit() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("store.sqlite").path
        let account = accountKey(auth.token)
        let seeder = FreebuffHostedReceiptStore(path: path)
        _ = try seeder.receipts(account: account)  // create schema
        try seedPagedRuns(storePath: path, account: account, count: 600)

        let writer = FreebuffHostedReceiptStore(path: path)
        let hook = ReceiptPageHookSQLite()
        let store = FreebuffHostedReceiptStore(path: path, sqlite: hook)
        _ = try store.receipts(account: account)  // warm schema/open state; hook not yet armed
        hook.onReceiptPage = {
            let generation = try! writer.allocateGeneration(account: account)
            try! writer.apply(account: account, generation: generation, excludedRunIDs: [],
                              runs: [self.makeCachedRun("run-0001", input: 111),
                                     self.makeCachedRun("run-0599", input: 222)], advanceChat: nil)
        }
        hook.reset(fireOnEveryAttempt: false)
        let receipts = try store.receipts(account: account)
        XCTAssertEqual(receipts.count, 600)
        let pageOneNew = receipts.first { $0.id == "cloud:run-0001" }?.metricsJSON.contains("\"inputTokens\":111") == true
        let pageTwoNew = receipts.first { $0.id == "cloud:run-0599" }?.metricsJSON.contains("\"inputTokens\":222") == true
        XCTAssertEqual(pageOneNew, pageTwoNew,
                       "receipt pages must come from one consistent revision, never mixed pre/post commit")
        XCTAssertTrue(pageOneNew, "the bounded retry converges on the post-commit snapshot")
    }

    /// Under a writer that commits during every attempt, paging still terminates within the
    /// attempt bound instead of looping forever.
    func testReceiptsPagingTerminatesUnderContinuousConcurrentWrites() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("store.sqlite").path
        let account = accountKey(auth.token)
        let seeder = FreebuffHostedReceiptStore(path: path)
        _ = try seeder.receipts(account: account)
        try seedPagedRuns(storePath: path, account: account, count: 600)
        let writer = FreebuffHostedReceiptStore(path: path)
        let hook = ReceiptPageHookSQLite()
        hook.onReceiptPage = {
            let generation = try! writer.allocateGeneration(account: account)
            try! writer.apply(account: account, generation: generation, excludedRunIDs: [],
                              runs: [self.makeCachedRun("run-0001", input: 500 + hook.commitCount)],
                              advanceChat: nil)
        }
        let store = FreebuffHostedReceiptStore(path: path, sqlite: hook)
        hook.reset(fireOnEveryAttempt: true)
        XCTAssertThrowsError(try store.receipts(account: account)) { error in
            XCTAssertEqual(error as? FreebuffHostedReceiptStore.ReadError, .changingReceipts)
        }
        XCTAssertEqual(hook.commitCount, FreebuffHostedReceiptStore.receiptConsistencyAttempts)
    }

    func testExpiredGenerationCannotRestoreRunAfterTombstoneCollection() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        let path = directory.appendingPathComponent("store.sqlite").path
        let store = FreebuffHostedReceiptStore(path: path)
        let account = accountKey(auth.token)
        let old = try store.allocateGeneration(account: account)
        let exclusion = try store.allocateGeneration(account: account)
        try store.apply(account: account, generation: exclusion, excludedRunIDs: ["excluded"],
                        runs: [], advanceChat: nil)
        // Advance the allocation sequence without opening a thousand individual connections.
        try NativeSQLiteAccessor().execute(path: path, sql: """
            INSERT INTO fb_generations(generation, scan_id, account_key)
            VALUES (\(exclusion + 1_001), 'synthetic-allocation', '\(account)');
            """)
        _ = try store.allocateGeneration(account: account)
        let tombstones = try NativeSQLiteAccessor().queryValue(path: path, sql: "SELECT count(*) FROM fb_tombstones;")
        XCTAssertEqual(tombstones, "0")

        XCTAssertThrowsError(try store.apply(account: account, generation: old, excludedRunIDs: [],
                                             runs: [makeCachedRun("excluded", input: 100)], advanceChat: nil))
        XCTAssertTrue(try store.receipts(account: account).isEmpty)
    }

    /// Previous-run lookups for one changed chat are one indexed query per 500-id chunk,
    /// not one store open per run.
    func testBatchedPreviousRunReadsUseOneQueryPerChunk() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let counting = CountingSQLite()
        let store = FreebuffHostedReceiptStore(path: directory.appendingPathComponent("store.sqlite").path,
                                               sqlite: counting)
        let account = accountKey(auth.token)
        let generation = try store.allocateGeneration(account: account)
        try store.apply(account: account, generation: generation, excludedRunIDs: [],
                        runs: [makeCachedRun("run-a", input: 100), makeCachedRun("run-b", input: 100)],
                        advanceChat: nil)
        counting.reset()
        let fetched = try store.runs(account: account, runIDs: ["run-a", "run-b", "run-missing"])
        XCTAssertEqual(Set(fetched.keys), ["run-a", "run-b"])
        XCTAssertEqual(counting.queryCount, 1, "three previous-run lookups batch into a single query")

        let manyIDs = (0..<501).map { "run-\($0)" }
        counting.reset()
        _ = try store.runs(account: account, runIDs: manyIDs)
        XCTAssertEqual(counting.queryCount, 2, "501 ids take two bounded 500-id queries, not 501 opens")
        counting.reset()
        let none = try store.runs(account: account, runIDs: [])
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(counting.queryCount, 0, "no ids means no query at all")
    }

    func testChatRevisionOnlyApplyDoesNotInvalidateReceiptReaders() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("store.sqlite").path
        let store = FreebuffHostedReceiptStore(path: path)
        let account = accountKey(auth.token)
        let sqlite = NativeSQLiteAccessor()
        func revision() throws -> Int64? {
            guard let text = try sqlite.queryValue(path: path, sql: """
                SELECT value FROM fb_meta WHERE key = 'run_revision:\(account)';
                """) else { return nil }
            return Int64(text)
        }
        let generation = try store.allocateGeneration(account: account)
        try store.apply(account: account, generation: generation, excludedRunIDs: [],
                        runs: [makeCachedRun("run-x", input: 100)], advanceChat: nil)
        let before = try revision()
        XCTAssertNotNil(before)

        try store.apply(account: account, generation: generation, excludedRunIDs: [],
                        runs: [], advanceChat: (chatID: "chat-run-x", updatedAt: "rev-a"))
        XCTAssertEqual(try revision(), before,
                       "advancing only the chat revision must not force receipt readers to retry")

        try store.apply(account: account, generation: generation, excludedRunIDs: ["run-x"],
                        runs: [], advanceChat: nil)
        XCTAssertGreaterThan(try revision() ?? 0, before ?? 0,
                             "an actual fb_runs mutation still bumps the receipt revision")
    }

    func testPruneWithoutExpiredRowsDoesNotBumpReceiptRevision() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("store.sqlite").path
        let store = FreebuffHostedReceiptStore(path: path)
        let account = accountKey(auth.token)
        let sqlite = NativeSQLiteAccessor()
        func revision() throws -> String? {
            try sqlite.queryValue(path: path, sql: """
                SELECT value FROM fb_meta WHERE key = 'run_revision:\(account)';
                """)
        }
        let seedGeneration = try store.allocateGeneration(account: account)
        try store.apply(account: account, generation: seedGeneration, excludedRunIDs: [],
                        runs: [makeCachedRun("run-current", input: 100)], advanceChat: nil)
        let before = try revision()
        XCTAssertNotNil(before)
        let pruneGeneration = try store.allocateGeneration(account: account)
        try store.pruneExpiredRuns(account: account, cutoffMs: 1, generation: pruneGeneration)
        XCTAssertEqual(try revision(), before,
                       "the common no-op prune must not take a write transaction that churns readers")
        XCTAssertEqual(try sqlite.queryValue(path: path, sql: "SELECT count(*) FROM fb_tombstones;"), "0")
        XCTAssertEqual(try store.receipts(account: account).map(\.id), ["cloud:run-current"])
    }

    func testSQLiteBusyWriteIsRetried() throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sqlite = BusyThenNativeSQLite()
        let store = FreebuffHostedReceiptStore(path: directory.appendingPathComponent("store.sqlite").path,
                                               sqlite: sqlite)
        _ = try store.receipts(account: accountKey(auth.token))  // open schema before arming the failure
        sqlite.arm(failures: 2)
        let generation = try store.allocateGeneration(account: accountKey(auth.token))
        XCTAssertGreaterThan(generation, 0)
        XCTAssertEqual(sqlite.executeAttempts, 3,
                       "DatabaseBusy does not contain the word lock; the write retry must recognize both transient spellings")
    }

    func testInterruptedMigrationRetriesAndImportsLegacyCopy() async throws {
        let directory = temporaryDirectory()
        let url = directory.appendingPathComponent("receipts.json")
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let account = accountKey(auth.token)
        let finishedMs = OpenUsageISO8601.date(from: "2026-10-31T10:10:00Z")!.timeIntervalSince1970 * 1_000
        func writeLegacy(inputTokens: Int) throws {
            let json: [String: Any] = ["accountKey": account, "windowVersion": 2, "chats": ["chat-1": "a"],
             "runs": ["run-1": [
                "run": ["id": "run-1", "chatId": "chat-1", "status": "completed", "model": "vendor/model",
                        "agent": "codebuff", "createdAt": "2026-10-31T10:00:00Z", "finishedAt": "2026-10-31T10:10:00Z"],
                "cursor": "1",
                "receipt": ["id": "cloud:run-1", "timestampMs": finishedMs,
                            "metricsJSON": "{\"usage\":{\"inputTokens\":\(inputTokens),\"outputTokens\":50}}",
                            "model": "vendor/model"],
                "metricsVersion": 3
             ] as [String: Any]]]
            try JSONSerialization.data(withJSONObject: json).write(to: url)
        }
        try writeLegacy(inputTokens: 100)
        let sqlite = MigrationBusySQLite()
        let storeURL = url.deletingPathExtension().appendingPathExtension("sqlite")
        let store = FreebuffHostedReceiptStore(path: storeURL.path, sqlite: sqlite)
        sqlite.arm(failures: 5)  // exhaust the store's bounded busy retry once, then clear
        let scanner = FreebuffHostedUsageScanner(cacheURL: url, store: store)
        let fallback = try await scanner.cachedReceipts(auth: auth)
        XCTAssertTrue(fallback.first?.metricsJSON.contains("\"inputTokens\":100") == true)

        let migrated = try await scanner.cachedReceipts(auth: auth)
        XCTAssertEqual(sqlite.migrationAttempts, 6)
        XCTAssertTrue(migrated.first?.metricsJSON.contains("\"inputTokens\":100") == true,
                      "a transient migration failure must be retried instead of falling back to legacy JSON forever")
        let storedRows = try NativeSQLiteAccessor().queryValue(path: storeURL.path, sql: "SELECT count(*) FROM fb_runs;")
        XCTAssertEqual(storedRows, "1", "the retried migration must import the legacy rows into the store")
    }

    /// Fail-safe: when the store location cannot be created, scans fail before any network
    /// fetch and offline reads fall back instead of crashing or inventing history.
    func testUnavailableStoreFailsScanBeforeNetworkAndFallsBack() async throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A regular file where the store's parent directory must be created.
        let blocker = directory.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let url = blocker.appendingPathComponent("receipts.json")
        let http = HostedHTTP([:])
        let scanner = FreebuffHostedUsageScanner(cacheURL: url)
        let cached = try await scanner.cachedReceipts(auth: auth)
        XCTAssertTrue(cached.isEmpty, "unavailable store with no readable legacy file serves no invented history")
        do {
            _ = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
            XCTFail("an unavailable store must fail the scan")
        } catch { XCTAssertEqual(error as? FreebuffUsageError, .invalidResponse) }
        let requests = await http.requests
        XCTAssertTrue(requests.isEmpty, "no network fetch may happen when the store cannot be opened")
    }

    /// Fail-safe: a corrupt legacy JSON file fails migration only — the empty store stays
    /// usable and the next scan refetches from the network.
    func testCorruptLegacyJSONDoesNotBlockStoreOrScan() async throws {
        let directory = temporaryDirectory()
        defer { trash(directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("receipts.json")
        try Data("{\"accountKey\":".utf8).write(to: url)
        let http = HostedHTTP([
            prefix + "chats": [try chats(run())],
            prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")]
        ])
        let scanner = FreebuffHostedUsageScanner(cacheURL: url)
        let cached = try await scanner.cachedReceipts(auth: auth)
        XCTAssertTrue(cached.isEmpty, "corrupt legacy JSON yields no fallback receipts and no crash")
        let receipts = try await scanner.scan(auth: auth, client: FreebuffUsageClient(http: http), now: now)
        XCTAssertEqual(receipts.count, 1, "the healthy store refetches after a failed migration")
        let again = try await scanner.cachedReceipts(auth: auth)
        XCTAssertEqual(again, receipts)
    }
}

private actor HostedHTTP: HTTPClient {
    var responses: [String: [HTTPResponse]]
    var requests: [HTTPRequest] = []
    private(set) var peak = 0
    private var inFlight = 0
    private let delay: Duration?
    init(_ responses: [String: [HTTPResponse]], delay: Duration? = nil) {
        self.responses = responses
        self.delay = delay
    }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        inFlight += 1
        peak = max(peak, inFlight)
        defer { inFlight -= 1 }
        if let delay { try await Task.sleep(for: delay) }
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.host, "freebuff.invalid")
        XCTAssertNil(request.body)
        let cursor = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "cursor" }?.value
        let key = request.url.path + (cursor.map { "?cursor=" + $0 } ?? "")
        guard let response = responses[key]?.first else {
            XCTFail("unexpected history request: \(key)")
            throw FreebuffUsageError.invalidResponse
        }
        if responses[key]!.count > 1 { responses[key]?.removeFirst() }
        return response
    }
}

/// Native SQLite delegate whose next writes fail with the engine's exact busy spelling.
private final class BusyThenNativeSQLite: SQLiteAccessing, @unchecked Sendable {
    private let real = NativeSQLiteAccessor(queryTimeout: 15)
    private let lock = NSLock()
    private var failuresRemaining = 0
    private(set) var executeAttempts = 0

    func arm(failures: Int) {
        lock.lock()
        defer { lock.unlock() }
        failuresRemaining = failures
        executeAttempts = 0
    }

    func queryValue(path: String, sql: String) throws -> String? {
        try real.queryValue(path: path, sql: sql)
    }

    func execute(path: String, sql: String) throws {
        lock.lock()
        executeAttempts += 1
        let shouldFail = failuresRemaining > 0
        if shouldFail { failuresRemaining -= 1 }
        lock.unlock()
        if shouldFail {
            throw SQLiteError.queryFailed("SQLite write failed (DatabaseBusy).")
        }
        try real.execute(path: path, sql: sql)
    }
}

/// Fails only migration write batches, leaving schema creation and ordinary store writes intact.
private final class MigrationBusySQLite: SQLiteAccessing, @unchecked Sendable {
    private let real = NativeSQLiteAccessor(queryTimeout: 15)
    private let lock = NSLock()
    private var failuresRemaining = 0
    private(set) var migrationAttempts = 0

    func arm(failures: Int) {
        lock.lock()
        defer { lock.unlock() }
        failuresRemaining = failures
        migrationAttempts = 0
    }

    func queryValue(path: String, sql: String) throws -> String? {
        try real.queryValue(path: path, sql: sql)
    }

    func execute(path: String, sql: String) throws {
        guard sql.contains("legacy_migrated_v1") else {
            try real.execute(path: path, sql: sql)
            return
        }
        lock.lock()
        migrationAttempts += 1
        let shouldFail = failuresRemaining > 0
        if shouldFail { failuresRemaining -= 1 }
        lock.unlock()
        if shouldFail {
            throw SQLiteError.queryFailed("SQLite write failed (DatabaseBusy).")
        }
        try real.execute(path: path, sql: sql)
    }
}

/// Fires a hook after a receipt page query returns, simulating a concurrent commit landing
/// between keyset pages (each page is its own native connection/query).
private final class ReceiptPageHookSQLite: SQLiteAccessing, @unchecked Sendable {
    private let real = NativeSQLiteAccessor(queryTimeout: 15)
    private let lock = NSLock()
    var onReceiptPage: (() -> Void)?
    private var fireOnEveryAttempt = false
    private var fired = false
    private(set) var commitCount = 0

    func reset(fireOnEveryAttempt: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.fireOnEveryAttempt = fireOnEveryAttempt
        fired = false
        commitCount = 0
    }

    func queryValue(path: String, sql: String) throws -> String? {
        let result = try real.queryValue(path: path, sql: sql)
        // First page of an attempt only (`run_id > ''`): one simulated commit per attempt.
        guard sql.contains("receipt_metrics IS NOT NULL"), sql.contains("run_id > ''") else { return result }
        var hook: (() -> Void)?
        lock.lock()
        if !fired || fireOnEveryAttempt {
            fired = true
            commitCount += 1
            hook = onReceiptPage
        }
        lock.unlock()
        hook?()
        return result
    }

    func execute(path: String, sql: String) throws {
        try real.execute(path: path, sql: sql)
    }
}

/// Counts read queries so batching can be asserted by store-open (query) count.
private final class CountingSQLite: SQLiteAccessing, @unchecked Sendable {
    private let real = NativeSQLiteAccessor(queryTimeout: 15)
    private let lock = NSLock()
    private(set) var queryCount = 0

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        queryCount = 0
    }

    func queryValue(path: String, sql: String) throws -> String? {
        lock.lock()
        queryCount += 1
        lock.unlock()
        return try real.queryValue(path: path, sql: sql)
    }

    func execute(path: String, sql: String) throws {
        try real.execute(path: path, sql: sql)
    }
}

private struct ReceiptSQLite: SQLiteAccessing {
    func queryValue(path: String, sql: String) throws -> String? {
        #"[{"id":"cloud:run-1","timestamp":"1793440800000","metrics":"{\"usage\":{\"inputTokens\":100,\"outputTokens\":50}}"}]"#
    }
    func execute(path: String, sql: String) throws { XCTFail("read-only history") }
}

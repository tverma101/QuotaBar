import Foundation
import XCTest
@testable import QuotaBar

final class FreebuffHostedUsageScannerTests: XCTestCase {
    private let now = TestLocalInstant.date(2026, 10, 31, 18)

    /// Hosted history/catalog is an opt-in gate (default off); provider-level tests that exercise
    /// the hosted path inject an isolated suite with the flag set.
    @MainActor
    private func hostedDefaults(_ enabled: Bool = true) -> UserDefaults {
        let defaults = TestUserDefaults()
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
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var runs = try XCTUnwrap(old["runs"] as? [String: [String: Any]])
        var run = try XCTUnwrap(runs["run-1"])
        run.removeValue(forKey: "metricsVersion")
        var receipt = try XCTUnwrap(run["receipt"] as? [String: Any])
        if !hasSavedUsage { receipt["metricsJSON"] = "{}" }
        run["receipt"] = receipt
        runs["run-1"] = run
        old["runs"] = runs
        try JSONSerialization.data(withJSONObject: old).write(to: url)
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
        let file = try String(contentsOf: url, encoding: .utf8)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? NSNumber, 0o600)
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

    func testOverlappingScansKeepBothWritersReceipts() async throws {
        try await checkOverlappingScans(secondAccount: auth)
    }

    func testLateScanFromOldAccountDoesNotReplaceNewAccountsReceipts() async throws {
        try await checkOverlappingScans(secondAccount: FreebuffAuth(token: "other-fixture-token"))
    }

    private func checkOverlappingScans(secondAccount: FreebuffAuth) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("receipts.json")
        defer {
            let trash = Process()
            trash.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
            trash.arguments = ["-v", directory.path]
            try? trash.run()
            trash.waitUntilExit()
        }

        let entered = XCTestExpectation(description: "first scanner read the cache and requested the chats")
        let (release, resumeFirst) = AsyncStream<Void>.makeStream()
        let firstHTTP = HostedHTTP([
            prefix + "chats": [try chats(run())],
            prefix + "chats/chat-1/runs": [try page([run()])],
            prefix + "runs/run-1/events": [try page([metric(100)], end: "1")]
        ], beforeResponse: { path in
            guard path.hasSuffix("/chats") else { return }
            entered.fulfill()
            for await _ in release { break }
        })
        var otherRun = run(status: "completed")
        otherRun["id"] = "run-2"
        otherRun["chatId"] = "chat-2"
        let secondHTTP = HostedHTTP([
            prefix + "chats": [try page([["id": "chat-2", "updatedAt": "a", "latestRun": otherRun]])],
            prefix + "chats/chat-2/runs": [try page([otherRun])],
            prefix + "runs/run-2/events": [try page([metric(200)], end: "1")]
        ])
        let first = FreebuffHostedUsageScanner(cacheURL: url)
        let second = FreebuffHostedUsageScanner(cacheURL: url)
        let lateFetch = Task { [auth, now] in
            try await first.scan(auth: auth, client: FreebuffUsageClient(http: firstHTTP), now: now)
        }
        defer { resumeFirst.finish() }
        let started = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(started, .completed)
        _ = try await second.scan(auth: secondAccount, client: FreebuffUsageClient(http: secondHTTP), now: now)
        resumeFirst.finish()
        if auth.token == secondAccount.token {
            let published = try await lateFetch.value
            XCTAssertEqual(published.map(\.id), ["cloud:run-1", "cloud:run-2"])
        } else {
            do {
                _ = try await lateFetch.value
                XCTFail("a superseded scan returned a successful refresh for the old account")
            } catch is CancellationError {
                let stale = try await first.cachedReceipts(auth: auth)
                XCTAssertTrue(stale.isEmpty)
            }
        }
        let restored = FreebuffHostedUsageScanner(cacheURL: url)
        let saved = try await restored.cachedReceipts(auth: secondAccount)
        XCTAssertEqual(saved.map(\.id), auth.token == secondAccount.token ? ["cloud:run-1", "cloud:run-2"] : ["cloud:run-2"])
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
        XCTAssertNil(snapshot.warning)
        XCTAssertNil(snapshot.historyWarning)
        XCTAssertEqual(provider.widgetDescriptors.first { $0.historyResource != nil }?.historyResource?.scope, .accountWide)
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
}

private actor HostedHTTP: HTTPClient {
    var responses: [String: [HTTPResponse]]
    var requests: [HTTPRequest] = []
    private(set) var peak = 0
    private var inFlight = 0
    private let delay: Duration?
    private let beforeResponse: @Sendable (String) async -> Void
    init(
        _ responses: [String: [HTTPResponse]], delay: Duration? = nil,
        beforeResponse: @escaping @Sendable (String) async -> Void = { _ in }
    ) {
        self.responses = responses
        self.delay = delay
        self.beforeResponse = beforeResponse
    }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        inFlight += 1
        peak = max(peak, inFlight)
        defer { inFlight -= 1 }
        if let delay { try await Task.sleep(for: delay) }
        await beforeResponse(request.url.path)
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

private struct ReceiptSQLite: SQLiteAccessing {
    func queryValue(path: String, sql: String) throws -> String? {
        #"[{"id":"cloud:run-1","timestamp":"1793440800000","metrics":"{\"usage\":{\"inputTokens\":100,\"outputTokens\":50}}"}]"#
    }
    func execute(path: String, sql: String) throws { XCTFail("read-only history") }
}

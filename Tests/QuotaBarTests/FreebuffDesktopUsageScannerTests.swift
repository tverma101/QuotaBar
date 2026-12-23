import Foundation
import XCTest
@testable import QuotaBar

final class FreebuffDesktopUsageScannerTests: XCTestCase {
    private final class SQLite: SQLiteAccessing, @unchecked Sendable {
        var rows: [[String: Any]] = []
        var rowsByPath: [String: [[String: Any]]] = [:]
        var calls = 0
        func queryValue(path: String, sql: String) throws -> String? {
            calls += 1
            XCTAssertTrue(sql.contains("m.role = 'assistant'"))
            XCTAssertFalse(sql.contains("parts_json"), "never read transcript content for accounting")
            let projected = try JSONSerialization.data(withJSONObject: rowsByPath[path] ?? rows, options: .sortedKeys)
            if sql.contains("sha3_agg(") {
                // Stand in for the in-SQLite fingerprint: a deterministic digest of the rows this
                // mock would project, so the probe matches exactly when they are unchanged.
                let digest = projected.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
                return "mockfp:\(digest):\(projected.count)"
            }
            return String(decoding: projected, as: UTF8.self)
        }
        func execute(path: String, sql: String) throws { XCTFail("history reads must never write") }
    }

    private let now = TestLocalInstant.date(2026, 10, 18, 12)

    private func row(_ id: String, total: Int = 150, model: String? = nil, incomplete: Bool = false) throws -> [String: Any] {
        var usage: [String: Any] = ["inputTokens": 100, "cachedInputTokens": 80,
                                    "outputTokens": 50, "reasoningOutputTokens": 20, "totalTokens": total]
        if let model { usage["model"] = model }
        let metrics: [String: Any] = ["usage": usage, "usageIncomplete": incomplete, "costUsd": 0]
        return ["id": id, "timestamp": String(now.addingTimeInterval(-60).timeIntervalSince1970 * 1000),
                "metrics": String(decoding: try JSONSerialization.data(withJSONObject: metrics), as: UTF8.self)]
    }

    func testMeasuredTotalsExcludeCacheAndReasoningSubsetsAndDeduplicateCopies() async throws {
        let sqlite = SQLite()
        sqlite.rows = [try row("turn:1"), try row("turn:1"), try row("turn:2", model: "serving-model", incomplete: true)]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/not-a-real.db"] })
        let result = try await scanner.scan(now: now)
        XCTAssertEqual(result?.usage.series.daily.first?.totalTokens, 300)
        let models = result?.usage.modelUsage?.daily.first?.models ?? []
        XCTAssertEqual(Set(models.map(\.model)), ["Older Freebuff Usage", "serving-model"])
        XCTAssertTrue(models.allSatisfy { $0.costUSD == nil }, "zero CLI charge is not an API-price estimate")
        XCTAssertEqual(result?.partialDays, [DailyUsageAccumulator.dayKey(from: now)])
        let again = try await scanner.scan(now: now)
        XCTAssertEqual(again?.usage.series.daily.first?.totalTokens, 300)
        XCTAssertEqual(sqlite.calls, 1, "unchanged DB/WAL revisions avoid another sqlite subprocess")
    }

    func testInconsistentReceiptFailsInsteadOfPublishingPlausibleTotals() async throws {
        let sqlite = SQLite()
        sqlite.rows = [try row("turn:1", total: 230)]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/not-a-real.db"] })
        do {
            _ = try await scanner.scan(now: now)
            XCTFail("cache-inclusive input must not be counted twice")
        } catch {
            XCTAssertEqual(error as? FreebuffUsageError, .localHistoryUnreadable)
        }
    }

    func testSavedSelectionEstimatePricesCacheSubsetAtExactOpenRouterRates() async throws {
        let sqlite = SQLite()
        var selected = try row("turn:1")
        selected["selectedModel"] = "m-known"
        var recorded = try row("turn:2", model: "vendor/recorded-model")
        recorded["selectedModel"] = "m-known"
        sqlite.rows = [selected, recorded]
        let rates = ModelRates(inputPerMillion: 2, outputPerMillion: 10,
                               cacheWritePerMillion: 2, cacheReadPerMillion: 0.2,
                               inputAbove200kPerMillion: 20, outputAbove200kPerMillion: 100,
                               cacheReadIsExplicit: true, longContextThresholdTokens: 1)
        let pricing = ModelPricing(supplement: PricingSupplement(), primary: PricingCatalog(),
                                   secondary: PricingCatalog(), openRouter: PricingCatalog(entries: [
                                    "vendor/model-1": rates, "vendor/recorded-model": rates
                                   ]))
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/no.db"] })
        let scan = try await scanner.scan(now: now, pricing: pricing, modelCatalog: [
            "m-known": FreebuffModelCatalog.Entry(key: "m-known", displayName: "Model 1")
        ])
        let day = try XCTUnwrap(scan?.usage.series.daily.first)
        XCTAssertEqual(day.totalTokens, 300)
        XCTAssertEqual(try XCTUnwrap(day.costUSD), 0.001112, accuracy: 0.000000001)
        XCTAssertEqual(Set(scan?.usage.modelUsage?.daily.first?.models.map(\.model) ?? []),
                       ["Model 1", "vendor/recorded-model"],
                       "catalog-named turns title rows with the display name; a receipt model wins over saved selection")
        XCTAssertTrue(day.costIsComplete)
    }

    func testFreshInstallationWithoutDesktopHistoryReturnsNoData() async throws {
        let sqlite = SQLite()
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { [] })
        let scan = try await scanner.scan(now: now)
        XCTAssertNil(scan)
        XCTAssertEqual(sqlite.calls, 0)
    }

    func testOneUnreadableRowDoesNotFailTheWholeHistory() async throws {
        // A NULL column used to fail the JSON cast for the entire array, so a single odd row took
        // the whole measured history with it.
        let sqlite = SQLite()
        var broken = try row("turn:2")
        broken["timestamp"] = NSNull()
        sqlite.rows = [try row("turn:1"), broken, try row("turn:3")]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/not-a-real.db"] })

        let result = try await scanner.scan(now: now)

        XCTAssertEqual(result?.usage.series.daily.first?.totalTokens, 300,
                       "the readable rows still aggregate")
    }

    func testMalformedMetricsJSONIsSkippedInsteadOfFailingTheFold() async throws {
        // One receipt whose stored metrics JSON cannot be parsed (truncated or written by a
        // different Desktop build) must not fail the whole history, like the unreadable rows
        // above: the readable turns still aggregate and the bad row is counted and logged.
        let sqlite = SQLite()
        var corrupt = try row("turn:corrupt")
        corrupt["metrics"] = #"{"usage":{"inputTokens":100,"#
        sqlite.rows = [try row("turn:1"), corrupt, try row("turn:2")]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/not-a-real.db"] })

        let result = try await scanner.scan(now: now)

        XCTAssertEqual(result?.usage.series.daily.first?.totalTokens, 300,
                       "the readable rows still aggregate past one malformed receipt")
    }

    func testRowWithoutAnIdentifierIsSkippedInsteadOfFailingTheFold() async throws {
        let sqlite = SQLite()
        var broken = try row("turn:2")
        broken["id"] = NSNull()
        sqlite.rows = [try row("turn:1"), broken]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/not-a-real.db"] })

        let result = try await scanner.scan(now: now)

        XCTAssertEqual(result?.usage.series.daily.first?.totalTokens, 150)
    }

    func testPricingChangeRecomputesTheModelRoutes() async throws {
        // The scanner keys its route table on the pricing snapshot's identity, so a new snapshot
        // must still be picked up.
        let sqlite = SQLite()
        var turn = try row("turn:1")
        turn["selectedModel"] = "m-known"
        sqlite.rows = [turn]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/not-a-real.db"] })
        let catalog: [String: FreebuffModelCatalog.Entry] = [
            "m-known": FreebuffModelCatalog.Entry(key: "m-known", displayName: "Model 1")
        ]

        let withoutRoute = try await scanner.scan(now: now, pricing: .empty, modelCatalog: catalog)
        XCTAssertEqual(withoutRoute?.usage.modelUsage?.daily.first?.models.map(\.model), ["Model 1"])

        let rates = ModelRates(inputPerMillion: 2, outputPerMillion: 10,
                               cacheWritePerMillion: 2, cacheReadPerMillion: 0.2)
        let pricing = ModelPricing(supplement: PricingSupplement(), primary: PricingCatalog(),
                                   secondary: PricingCatalog(), openRouter: PricingCatalog(entries: [
                                    "vendor/model-1": rates
                                   ]))
        let withRoute = try await scanner.scan(now: now, pricing: pricing, modelCatalog: catalog)
        XCTAssertEqual(withRoute?.usage.modelUsage?.daily.first?.models.map(\.model), ["Model 1"],
                       "the route prices the row but the catalog name still titles it")
    }

    func testDeepSeekPeakWindowPricesBaseAndRemovedFastCollapse() async throws {
        let formatter = ISO8601DateFormatter()
        let peakTimestamp = try XCTUnwrap(formatter.date(from: "2026-10-26T02:00:00Z"))
        let scanNow = peakTimestamp.addingTimeInterval(3_600)
        let sqlite = SQLite()
        var base = try row("turn:base")
        base["selectedModel"] = "deepseek-base"
        base["timestamp"] = String(peakTimestamp.timeIntervalSince1970 * 1_000)
        var fast = try row("turn:fast")
        fast["selectedModel"] = "deepseek-fast"
        fast["timestamp"] = String(peakTimestamp.timeIntervalSince1970 * 1_000)
        sqlite.rows = [base, fast]

        let rates = ModelRates(
            inputPerMillion: 0.15,
            outputPerMillion: 0.6,
            cacheWritePerMillion: 0.15,
            cacheReadPerMillion: 0.003,
            utcPriceOverrides: [
                UTCPriceRateOverride(
                    utcDays: ["saturday", "sunday"], utcStartMinute: nil, utcEndMinute: nil,
                    inputPerMillion: 0.15, outputPerMillion: 0.6, cacheWritePerMillion: nil,
                    cacheReadPerMillion: 0.003, cacheWrite1hPerMillion: nil
                ),
                UTCPriceRateOverride(
                    utcDays: ["monday", "tuesday", "wednesday", "thursday", "friday"],
                    utcStartMinute: 60, utcEndMinute: 240,
                    inputPerMillion: 0.3, outputPerMillion: 1.2, cacheWritePerMillion: nil,
                    cacheReadPerMillion: 0.006, cacheWrite1hPerMillion: nil
                )
            ],
            cacheReadIsExplicit: true
        )
        let fastRates = ModelRates(
            inputPerMillion: 0.6, outputPerMillion: 2.4,
            cacheWritePerMillion: 0.6, cacheReadPerMillion: 0.01,
            cacheReadIsExplicit: true
        )
        let fastAlias = try NSRegularExpression(
            pattern: "(?i)^(?:deepseek/)?(?:deepseek[- ]?)?v4(?:\\.1)?[- ]flash[- ]fast(?:[- ]?(?:10/17|1017))?$"
        )
        let supplement = PricingSupplement(
            pricing: ["deepseek-v4.1-flash-fast": fastRates],
            aliasRules: [.init(pattern: fastAlias, canonical: "deepseek-v4.1-flash-fast")]
        )
        let pricing = ModelPricing(
            supplement: supplement, primary: PricingCatalog(), secondary: PricingCatalog(),
            openRouter: PricingCatalog(entries: [
                "deepseek/deepseek-v4.1-flash-1017": rates,
                "deepseek/deepseek-v4.1-flash": rates
            ])
        )
        let modelCatalog = [
            "deepseek-base": FreebuffModelCatalog.Entry(
                key: "deepseek-base", displayName: "DeepSeek V4.1 Flash 10/17"
            ),
            "deepseek-fast": FreebuffModelCatalog.Entry(
                key: "deepseek-fast", displayName: "DeepSeek V4.1 Flash Fast 10/17"
            )
        ]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { ["/fixture/no.db"] })

        let scan = try await scanner.scan(now: scanNow, pricing: pricing, modelCatalog: modelCatalog)
        let day = DailyUsageAccumulator.dayKey(from: peakTimestamp)
        let models = try XCTUnwrap(scan?.usage.modelUsage?.daily.first?.models)
        let model = try XCTUnwrap(models.first { $0.model == "DeepSeek V4.1 Flash" })
        let fastModel = try XCTUnwrap(model.variants?.first { $0.model == "DeepSeek V4.1 Flash" })

        XCTAssertEqual(models.count, 1, "the removed Fast mode shares the base model's row")
        XCTAssertEqual(scan?.usage.series.daily.first?.totalTokens, 300)
        // The retired Fast-tier alias must stay shadowed: both turns price at their route's
        // peak-window rates — 2 × (20*0.3 + 80*0.006 + 50*1.2)/1M — never at 0.6/2.4.
        XCTAssertEqual(try XCTUnwrap(scan?.usage.apiEstimateByDay?[day]), 0.000_132_96, accuracy: 0.000_000_001)
        XCTAssertEqual(try XCTUnwrap(fastModel.costUSD), 0.000_066_48, accuracy: 0.000_000_001)
    }

    func testUnchangedHistoryIsNotDecodedAgain() async throws {
        // The receipt JSON is decoded once, when the database changes. Re-decoding every retained
        // row on every fold was the whole cost of a history fold.
        let sqlite = SQLite()
        sqlite.rows = [try row("turn:1"), try row("turn:2")]
        let decodes = Counter()
        let scanner = FreebuffDesktopUsageScanner(
            sqlite: sqlite,
            databasePaths: { ["/fixture/not-a-real.db"] },
            parseMetrics: { text in
                decodes.value += 1
                return ProviderParse.jsonObject(Data(text.utf8))
            }
        )

        let first = try await scanner.scan(now: now)
        XCTAssertEqual(first?.usage.series.daily.first?.totalTokens, 300)
        XCTAssertEqual(decodes.value, 2, "each receipt is decoded once")

        let second = try await scanner.scan(now: now)
        XCTAssertEqual(second?.usage.series.daily.first?.totalTokens, 300)
        XCTAssertEqual(decodes.value, 2, "an unchanged history must not be decoded again")
    }

    func testAggregateCacheSurvivesTurnEvictionAndAvoidsSQLiteReads() async throws {
        // Every project's history used to stay resident for the life of the process. Raw turns are
        // now evicted at the cap while the bounded daily aggregate serves unchanged refreshes.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.db")
        let second = directory.appendingPathComponent("second.db")
        let third = directory.appendingPathComponent("third.db")
        try Data().write(to: first)
        try Data().write(to: second)
        try Data().write(to: third)
        let sqlite = SQLite()
        sqlite.rowsByPath = [
            first.path: [try row("turn:1")],
            second.path: [try row("turn:2")],
            third.path: [try row("turn:3")]
        ]
        let scanner = FreebuffDesktopUsageScanner(
            sqlite: sqlite,
            databasePaths: { [first.path, second.path, third.path] },
            maximumRetainedTurns: 2
        )

        _ = try await scanner.scan(now: now)
        XCTAssertEqual(sqlite.calls, 3)

        _ = try await scanner.scan(now: now)
        XCTAssertEqual(sqlite.calls, 3, "the completed daily fold survives eviction of raw turn rows")

        _ = try await scanner.scan(now: now)
        XCTAssertEqual(sqlite.calls, 3, "unchanged project revisions reuse the aggregate without SQLite")
    }

    func testProjectDatabaseListIsResolvedOncePerInterval() async throws {
        // The live-quota refresh and the history fold both need the project list, and resolving it
        // reads the projects directory and stats every project.
        let enumerations = Counter()
        let scanner = FreebuffDesktopUsageScanner(sqlite: SQLite(), databasePaths: {
            enumerations.value += 1
            return ["/fixture/not-a-real.db"]
        })

        _ = try await scanner.scan(now: now)
        _ = try await scanner.hasHistory(now: now.addingTimeInterval(60))

        XCTAssertEqual(enumerations.value, 1, "the projects directory must not be enumerated twice per tick")
    }

    private final class Counter: @unchecked Sendable {
        var value = 0
    }

    func testWALChangeInvalidatesOnlyChangedProjectAndReplacesLatestTurnTotal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.db")
        let second = directory.appendingPathComponent("second.db")
        try Data().write(to: first)
        try Data().write(to: second)
        let sqlite = SQLite()
        sqlite.rowsByPath = [first.path: [try row("turn:1")], second.path: [try row("turn:2")]]
        let scanner = FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { [first.path, second.path] })
        _ = try await scanner.scan(now: now)
        XCTAssertEqual(sqlite.calls, 2)
        _ = try await scanner.scan(now: now)
        XCTAssertEqual(sqlite.calls, 2)
        sqlite.rowsByPath[first.path] = [["id": "turn:1",
                                        "timestamp": String(now.addingTimeInterval(-60).timeIntervalSince1970 * 1000),
                                        "metrics": #"{"usage":{"inputTokens":200,"outputTokens":50,"totalTokens":250}}"#]]
        try Data("newly committed rows".utf8).write(to: URL(fileURLWithPath: first.path + "-wal"))
        let result = try await scanner.scan(now: now)
        XCTAssertEqual(sqlite.calls, 4, "a fingerprint probe plus one reread of the single active project; no other database is touched")
        XCTAssertEqual(result?.usage.series.daily.first?.totalTokens, 400,
                       "an updated cumulative turn replaces its earlier value instead of adding it again")
    }

    func testUnrelatedWALWriteDoesNotReloadUnchangedProjectsInFreshWorker() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: directory, resultingItemURL: nil) }
        let active = directory.appendingPathComponent("active.db")
        let inactive = directory.appendingPathComponent("inactive.db")
        try Data().write(to: active)
        try Data().write(to: inactive)
        let sqlite = SQLite()
        sqlite.rowsByPath = [active.path: [try row("turn:1")], inactive.path: [try row("turn:2")]]
        func makeScanner() -> FreebuffDesktopUsageScanner {
            FreebuffDesktopUsageScanner(sqlite: sqlite, databasePaths: { [active.path, inactive.path] },
                                       accountingCacheDirectory: directory)
        }

        let initial = try await makeScanner().scan(now: now)
        XCTAssertEqual(initial?.usage.series.daily.first?.totalTokens, 300)
        let unusedTurnFile = FreebuffDesktopTurnPersistence.fileURL(path: inactive.path, directory: directory)
        try Data("invalid cache".utf8).write(to: unusedTurnFile, options: .atomic)
        let wal = URL(fileURLWithPath: active.path + "-wal")
        try Data("title edit".utf8).write(to: wal)
        let moved = try await makeScanner().scan(now: now.addingTimeInterval(1))
        XCTAssertEqual(moved, initial)
        XCTAssertEqual(sqlite.calls, 4, "the changed database is probed and reread once; the unchanged one is not queried")
        XCTAssertEqual(try Data(contentsOf: unusedTurnFile), Data("invalid cache".utf8))

        sqlite.rowsByPath[active.path] = [try row("turn:1"), try row("turn:3")]
        try Data("usage added".utf8).write(to: wal)
        let changed = try await makeScanner().scan(now: now.addingTimeInterval(2))
        XCTAssertEqual(changed?.usage.series.daily.first?.totalTokens, 450)
        XCTAssertEqual(sqlite.calls, 7, "a changed projection must rebuild totals using both projects (the inactive project's corrupted turn cache forces its one reread)")
    }

    private final class SessionChatsSQLite: SQLiteAccessing, @unchecked Sendable {
        var queryResults: [String: String] = [:]
        var calls = 0
        func queryValue(path: String, sql: String) throws -> String? {
            calls += 1
            return queryResults[path] ?? "[]"
        }
        func execute(path: String, sql: String) throws { XCTFail("must not write") }
    }

    func testResolveLocalSessionsLinksChatTitleAndProject() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let dbPath = directory.appendingPathComponent("desktop-v2.db").path
        try Data().write(to: URL(fileURLWithPath: dbPath))

        let sessionEndsPath = directory.appendingPathComponent("state.json.session-ends.json").path
        let endsJSON = """
        [{"instanceId":"sess-1","threadId":"th-1","active":true}]
        """
        try Data(endsJSON.utf8).write(to: URL(fileURLWithPath: sessionEndsPath))

        let sqlite = SessionChatsSQLite()
        sqlite.queryResults[dbPath] = """
        [{"instanceId":"sess-1","threadId":"th-1","title":"Refactor Widget","projectPath":"/Users/test/Project"}]
        """

        let scanner = FreebuffDesktopUsageScanner(
            sqlite: sqlite,
            databasePaths: { [dbPath] },
            sessionEndsPath: { sessionEndsPath }
        )

        let sessions = [
            FreebuffActiveSession(instanceID: "sess-1", expiresAt: now.addingTimeInterval(1800), model: "fast"),
            FreebuffActiveSession(instanceID: "cli", expiresAt: now.addingTimeInterval(3600))
        ]

        let resolved = await scanner.resolveLocalSessions(sessions)
        XCTAssertEqual(resolved.count, 2)
        XCTAssertEqual(resolved[0].chatTitle, "Refactor Widget")
        XCTAssertEqual(resolved[0].projectPath, "/Users/test/Project")
        XCTAssertEqual(resolved[0].threadID, "th-1")
        XCTAssertEqual(resolved[0].model, "fast")

        // CLI session stays unlinked
        XCTAssertNil(resolved[1].chatTitle)
        XCTAssertNil(resolved[1].projectPath)

        // Second call reuses memory cache without calling SQLite again
        let initialCalls = sqlite.calls
        let cached = await scanner.resolveLocalSessions(sessions)
        XCTAssertEqual(cached[0].chatTitle, "Refactor Widget")
        XCTAssertEqual(sqlite.calls, initialCalls)
    }

    func testResolveLocalSessionsKeepsATitleUntilTheDatabaseChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let dbPath = directory.appendingPathComponent("desktop-v2.db").path
        try Data("original".utf8).write(to: URL(fileURLWithPath: dbPath))
        let sessionEndsPath = directory.appendingPathComponent("state.json.session-ends.json").path
        try Data(#"[{"instanceId":"sess-1","threadId":"th-1","active":true}]"#.utf8)
            .write(to: URL(fileURLWithPath: sessionEndsPath))

        let sqlite = SessionChatsSQLite()
        sqlite.queryResults[dbPath] = """
        [{"instanceId":"sess-1","threadId":"th-1","title":"Complete NonML Backlog","projectPath":"/Users/test/MathNotes"}]
        """
        let scanner = FreebuffDesktopUsageScanner(
            sqlite: sqlite,
            databasePaths: { [dbPath] },
            sessionEndsPath: { sessionEndsPath }
        )
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let sessions = [FreebuffActiveSession(instanceID: "sess-1", expiresAt: started.addingTimeInterval(1800))]

        let first = await scanner.resolveLocalSessions(sessions, now: started)
        XCTAssertEqual(first[0].chatTitle, "Complete NonML Backlog")
        let callsAfterFirst = sqlite.calls

        sqlite.queryResults[dbPath] = """
        [{"instanceId":"sess-1","threadId":"th-1","title":"Non2","projectPath":"/Users/test/MathNotes"}]
        """
        let unchangedFile = await scanner.resolveLocalSessions(sessions, now: started.addingTimeInterval(10))
        XCTAssertEqual(unchangedFile[0].chatTitle, "Complete NonML Backlog")
        XCTAssertEqual(sqlite.calls, callsAfterFirst, "an unchanged database must not spawn sqlite3")

        try Data("renamed".utf8).write(to: URL(fileURLWithPath: dbPath))
        let tooSoon = await scanner.resolveLocalSessions(sessions, now: started.addingTimeInterval(20))
        XCTAssertEqual(tooSoon[0].chatTitle, "Complete NonML Backlog")
        XCTAssertEqual(sqlite.calls, callsAfterFirst, "chat traffic inside the refresh interval must not re-read titles")

        let renamed = await scanner.resolveLocalSessions(
            sessions, now: started.addingTimeInterval(FreebuffDesktopUsageScanner.titleRefreshInterval + 5)
        )
        XCTAssertEqual(renamed[0].chatTitle, "Non2")
        XCTAssertEqual(sqlite.calls, callsAfterFirst + 1, "a rename re-reads only the known project database")
    }

    func testResolveLocalSessionsSearchesADatabaseAgainOnlyWhenItChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ["a.db", "b.db"].map { directory.appendingPathComponent($0).path }
        for path in paths { try Data("original".utf8).write(to: URL(fileURLWithPath: path)) }
        let sqlite = SessionChatsSQLite()
        let scanner = FreebuffDesktopUsageScanner(
            sqlite: sqlite, databasePaths: { paths },
            sessionEndsPath: { directory.appendingPathComponent("missing.json").path }
        )
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let interval = FreebuffDesktopUsageScanner.titleRefreshInterval + 5
        func session(_ id: String) -> FreebuffActiveSession {
            FreebuffActiveSession(instanceID: id, expiresAt: started.addingTimeInterval(3600))
        }

        _ = await scanner.resolveLocalSessions([session("elsewhere")], now: started)
        XCTAssertEqual(sqlite.calls, 2)
        _ = await scanner.resolveLocalSessions([session("elsewhere")], now: started.addingTimeInterval(interval))
        XCTAssertEqual(sqlite.calls, 2, "unchanged databases without a match are not read again")

        _ = await scanner.resolveLocalSessions([session("elsewhere"), session("new")],
                                               now: started.addingTimeInterval(interval * 2))
        XCTAssertEqual(sqlite.calls, 4, "a new session is searched for everywhere")

        sqlite.queryResults[paths[1]] = """
        [{"instanceId":"elsewhere","threadId":"th-1","title":"Found","projectPath":"/Users/test/Project"}]
        """
        try Data("a longer, changed database".utf8).write(to: URL(fileURLWithPath: paths[1]))
        let found = await scanner.resolveLocalSessions([session("elsewhere"), session("new")],
                                                       now: started.addingTimeInterval(interval * 3))
        XCTAssertEqual(found[0].chatTitle, "Found")
        XCTAssertEqual(sqlite.calls, 5, "only the changed database is read")
    }

    func testResolveLocalSessionsPrefersTheSessionEndThreadOverAStaleInstanceRow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("desktop-v2.db").path
        try Data().write(to: URL(fileURLWithPath: dbPath))
        let sessionEndsPath = directory.appendingPathComponent("state.json.session-ends.json").path
        try Data(#"[{"instanceId":"sess-1","threadId":"th-new","active":true}]"#.utf8)
            .write(to: URL(fileURLWithPath: sessionEndsPath))
        let sqlite = SessionChatsSQLite()
        sqlite.queryResults[dbPath] = """
        [{"instanceId":"sess-1","threadId":"th-old","title":"Complete NonML Backlog","projectPath":"/Users/test/MathNotes"},
         {"instanceId":"","threadId":"th-new","title":"Non2","projectPath":"/Users/test/MathNotes"}]
        """
        let scanner = FreebuffDesktopUsageScanner(
            sqlite: sqlite,
            databasePaths: { [dbPath] },
            sessionEndsPath: { sessionEndsPath }
        )
        let resolved = await scanner.resolveLocalSessions([
            FreebuffActiveSession(instanceID: "sess-1", expiresAt: now.addingTimeInterval(1800), model: "deepseek/deepseek-v4-flash")
        ])
        XCTAssertEqual(resolved[0].chatTitle, "Non2")
        XCTAssertEqual(resolved[0].threadID, "th-new")
        XCTAssertNil(resolved[0].subtitleModel)
    }
}

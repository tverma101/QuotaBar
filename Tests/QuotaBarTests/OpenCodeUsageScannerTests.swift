import XCTest
@testable import QuotaBar

/// The SQLite scanner: unions `opencode*.db` files and sums combined hosted spend for the tiles/trend.
/// Fed a stub `SQLiteAccessing` that returns crafted `json_group_array` payloads keyed by path.
final class OpenCodeUsageScannerTests: XCTestCase {
    private func d(_ iso: String) -> Date { OpenUsageISO8601.date(from: iso)! }
    private func epochMs(_ iso: String) -> Int { Int(d(iso).timeIntervalSince1970 * 1000) }
    private let now = OpenUsageISO8601.date(from: "2026-07-12T12:00:00.000Z")!

    private var db1: String {
        "[" + [
            openCodeRow("2026-07-12T11:00:00.000Z", "2.0", 1000, "glm-5.2", "opencode-go"),
            openCodeRow("2026-07-12T10:00:00.000Z", "1.0", 500, "gpt-5.5", "opencode"),
            openCodeRow("2026-07-11T10:00:00.000Z", "3.0", 2000, "kimi-k2.6", "opencode-go"),
            openCodeRow("2026-07-12T11:00:00.000Z", "null", 100, "future-model", "opencode-go")
        ].joined(separator: ",") + "]"
    }
    private var db2: String {
        "[" + openCodeRow("2026-07-12T09:00:00.000Z", "4.0", 800, "deepseek-v4-pro", "opencode-go") + "]"
    }

    private func standardScanner() -> OpenCodeUsageScanner {
        let sqlite = OpenCodeFakeSQLite(data: [
            "/oc/opencode.db": db1,
            "/oc/opencode-next.db": db2
        ])
        return OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { ["/oc/opencode.db", "/oc/opencode-next.db"] })
    }

    func testCombinedHostedSeriesKeepsTokensWhenReportedCostIsMissing() async throws {
        guard let scan = try await standardScanner().scan(now: now) else { return XCTFail("expected a scan") }
        let totalCost = scan.logScan.series.daily.compactMap(\.costUSD).reduce(0, +)
        let totalTokens = scan.logScan.series.daily.reduce(0) { $0 + $1.totalTokens }
        // The missing-cost row still contributes its measured tokens; all other source costs remain.
        XCTAssertEqual(totalCost, 10.0, accuracy: 0.0001)
        XCTAssertEqual(totalTokens, 4400) // 1000 + 500 + 2000 + 800 + 100
        let today = try XCTUnwrap(scan.logScan.series.daily.first { $0.date == "2026-07-12" })
        XCTAssertFalse(today.costIsComplete)
        XCTAssertTrue(today.hasUnexplainedIncompleteCost == true)
    }

    func testMalformedNativeRowFailsClosedInsteadOfPublishingASmallerTotal() async {
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": "[\"malformed-row\"]"]),
            databasePaths: { ["/oc/opencode.db"] }
        )
        do {
            _ = try await scanner.scan(now: now)
            XCTFail("a row with no timestamp or token count must keep last-good history")
        } catch {
            XCTAssertEqual(error as? OpenCodeUsageError, .databaseUnreadable)
        }
    }

    /// A WAL-churn stamp change that left usage rows alone must skip the chunked re-read: the
    /// stored fingerprint proves the chunks still describe the live store, and only a real
    /// content change pays the full read again.
    func testUnchangedContentFingerprintSkipsTheChunkedRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        OpenCodeDatabaseRowsCache.directoryOverride = directory
        defer { OpenCodeDatabaseRowsCache.directoryOverride = nil }

        let dbPath = directory.appendingPathComponent("opencode.db").path
        try Data().write(to: URL(fileURLWithPath: dbPath))
        let sqlite = OpenCodeFakeSQLite(data: [dbPath: db1])
        sqlite.fingerprintResponses[dbPath] = "m:3:42:900"
        let scanner = OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { [dbPath] })

        _ = try await scanner.scan(now: now)
        let chunkReads = sqlite.dataSQLs.count
        XCTAssertGreaterThan(chunkReads, 0, "first scan reads the chunked projection")

        // Churn the file so its stamp moves without changing the stored fingerprint.
        try Data("wal churn".utf8).write(to: URL(fileURLWithPath: dbPath))
        _ = try await scanner.scan(now: now)
        XCTAssertEqual(sqlite.dataSQLs.count, chunkReads,
                       "a proven fingerprint serves the persisted chunks, no re-read")

        sqlite.fingerprintResponses[dbPath] = "m:4:55:1200"
        try Data("real change".utf8).write(to: URL(fileURLWithPath: dbPath))
        _ = try await scanner.scan(now: now)
        XCTAssertGreaterThan(sqlite.dataSQLs.count, chunkReads,
                             "a changed fingerprint falls back to the chunked read")
    }

    func testChangingExtraProvidersMissesCachedRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        OpenCodeDatabaseRowsCache.directoryOverride = directory
        defer { OpenCodeDatabaseRowsCache.directoryOverride = nil }

        let dbPath = directory.appendingPathComponent("opencode.db").path
        try Data().write(to: URL(fileURLWithPath: dbPath))
        let sqlite = OpenCodeFakeSQLite(data: [dbPath: db1])
        sqlite.fingerprintResponses[dbPath] = "m:3:42:900"

        let first = OpenCodeUsageScanner(
            sqlite: sqlite, databasePaths: { [dbPath] }, extraProviderIDs: { ["subq"] }
        )
        _ = try await first.scan(now: now)
        let chunkReads = sqlite.dataSQLs.count
        XCTAssertGreaterThan(chunkReads, 0, "first scan reads the chunked projection")

        let same = OpenCodeUsageScanner(
            sqlite: sqlite, databasePaths: { [dbPath] }, extraProviderIDs: { ["subq"] }
        )
        _ = try await same.scan(now: now)
        XCTAssertEqual(sqlite.dataSQLs.count, chunkReads,
                       "an unchanged provider list reuses the cached rows")

        let changed = OpenCodeUsageScanner(
            sqlite: sqlite, databasePaths: { [dbPath] }, extraProviderIDs: { ["subq", "acme"] }
        )
        _ = try await changed.scan(now: now)
        XCTAssertGreaterThan(sqlite.dataSQLs.count, chunkReads,
                             "a changed provider list must re-read the cached rows")

        let cleared = OpenCodeUsageScanner(
            sqlite: sqlite, databasePaths: { [dbPath] }, extraProviderIDs: { [] }
        )
        _ = try await cleared.scan(now: now)
        XCTAssertGreaterThan(sqlite.dataSQLs.count, chunkReads * 2,
                             "a cleared provider list must re-read the cached rows")
    }

    func testMissingDatabaseReturnsNil() async throws {
        let scanner = OpenCodeUsageScanner(sqlite: OpenCodeFakeSQLite(), databasePaths: { [] })
        let scan = try await scanner.scan(now: now)
        XCTAssertNil(scan)
    }

    func testEmptyDatabaseYieldsEmptyScanNotNil() async throws {
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": "[]"]),
            databasePaths: { ["/oc/opencode.db"] }
        )
        guard let scan = try await scanner.scan(now: now) else { return XCTFail("expected a scan") }
        XCTAssertTrue(scan.logScan.series.daily.isEmpty)
    }

    func testOneFailingDatabaseRejectsPartialHistory() async {
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode-next.db": db2], failing: ["/oc/opencode.db"]),
            databasePaths: { ["/oc/opencode.db", "/oc/opencode-next.db"] }
        )
        do {
            _ = try await scanner.scan(now: now)
            XCTFail("a partial multi-database scan must not replace last-good history")
        } catch {
            XCTAssertEqual(error as? OpenCodeUsageError, .databaseUnreadable)
        }
    }

    func testAllDatabasesFailingThrowsInsteadOfEmptyScan() async {
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(failing: ["/oc/opencode.db", "/oc/opencode-next.db"]),
            databasePaths: { ["/oc/opencode.db", "/oc/opencode-next.db"] }
        )
        do {
            _ = try await scanner.scan(now: now)
            XCTFail("expected databaseUnreadable")
        } catch {
            XCTAssertEqual(error as? OpenCodeUsageError, .databaseUnreadable)
        }
    }

    func testUnreadableDataDirectoryThrowsInsteadOfNil() async {
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(),
            databasePaths: { throw CocoaError(.fileReadNoPermission) }
        )
        do {
            _ = try await scanner.scan(now: now)
            XCTFail("expected databaseUnreadable")
        } catch {
            XCTAssertEqual(error as? OpenCodeUsageError, .databaseUnreadable)
        }
    }

    func testMissingConfiguredRouterLedgerRejectsCombinedHistory() async {
        let missingLedger = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-router-ledger-\(UUID().uuidString).jsonl").path
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": db1]),
            databasePaths: { ["/oc/opencode.db"] },
            routerLedgerPaths: { [missingLedger] }
        )
        do {
            _ = try await scanner.scan(now: now, gatewaySources: [.codex])
            XCTFail("a missing configured router source must not publish the readable subset")
        } catch {
            XCTAssertEqual(error as? OpenCodeUsageError, .usageSourcesIncomplete)
        }
    }

    func testMissingConfiguredHermesDatabaseRejectsCombinedHistory() async {
        let missingDatabase = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-hermes-db-\(UUID().uuidString).db").path
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": db1]),
            databasePaths: { ["/oc/opencode.db"] },
            hermesStateDBPath: { missingDatabase }
        )
        do {
            _ = try await scanner.scan(now: now, gatewaySources: [.hermes])
            XCTFail("a missing configured Hermes source must not publish the readable subset")
        } catch {
            XCTAssertEqual(error as? OpenCodeUsageError, .usageSourcesIncomplete)
        }
    }

    func testDefaultScannerWidensTheSQLiteStatementBudget() {
        // OpenCode databases carry hundreds of MB of message JSON; the whole-history data chunks
        // and the anchor MIN() scan legitimately outrun the accessor's five-second credential-
        // probe cap, so the production default must construct a wider-budget accessor.
        let scanner = OpenCodeUsageScanner()
        XCTAssertEqual(
            (scanner.sqlite as? NativeSQLiteAccessor)?.queryTimeout,
            OpenCodeUsageScanner.sqliteQueryTimeout
        )
    }

    func testHasHostedUsageProbe() {
        let db = "[" + openCodeRow("2026-07-12T10:00:00.000Z", "1.0", 500, "gpt-5.5", "opencode") + "]"
        let withUsage = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": db]),
            databasePaths: { ["/oc/opencode.db"] }
        )
        XCTAssertTrue(withUsage.hasHostedUsage())

        let empty = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": "[]"]),
            databasePaths: { ["/oc/opencode.db"] }
        )
        XCTAssertFalse(empty.hasHostedUsage())
    }

    func testHasHostedUsageProbeTreatsUnreadableDatabaseAsFootprint() {
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode-next.db": "[]"], failing: ["/oc/opencode.db"]),
            databasePaths: { ["/oc/opencode.db", "/oc/opencode-next.db"] }
        )

        XCTAssertTrue(scanner.hasHostedUsage())
    }

    func testSQLCutoffMatchesCalendarTileWindow() async throws {
        let now = d("2026-07-12T18:00:00.000Z")
        let sqlite = OpenCodeFakeSQLite(data: ["/oc/opencode.db": "[]"])
        let scanner = OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { ["/oc/opencode.db"] })
        _ = try await scanner.scan(now: now)

        let tileSinceMs = Int(JSONLScanning.sinceDate(daysBack: UsageHistoryWindow.previousDays, now: now).timeIntervalSince1970 * 1000)
        guard let sql = sqlite.lastDataSQL else { return XCTFail("expected a data query") }
        XCTAssertTrue(sql.contains("time_created >= \(tileSinceMs)"), sql)
    }

    func testSQLCanLoadTheLifetimeHistoryWindow() async throws {
        let sqlite = OpenCodeFakeSQLite(data: ["/oc/opencode.db": "[]"])
        let scanner = OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { ["/oc/opencode.db"] })
        let daysBack = UsageHistoryWindow.lifetimeDays(through: now)
        _ = try await scanner.scan(now: now, daysBack: daysBack)

        // The whole-history read is sliced into bounded time chunks so one marshaled
        // `json_group_array` cannot outrun the sqlite3 subprocess's per-statement cap.
        let lifetimeSinceMs = Int(JSONLScanning.sinceDate(daysBack: daysBack, now: now).timeIntervalSince1970 * 1000)
        XCTAssertGreaterThan(sqlite.dataSQLs.count, 1, "a ~10y window must not be one giant query")
        guard let first = sqlite.dataSQLs.first else { return XCTFail("expected data queries") }
        XCTAssertTrue(first.contains("time_created >= \(lifetimeSinceMs)"), first)
        XCTAssertTrue(first.contains("time_created <"), "non-final chunks carry an upper bound")
        XCTAssertFalse(sqlite.dataSQLs.last!.contains("time_created <"),
                       "the final chunk stays open-ended so future rows still reach the parser")
    }

    func testChunkedLifetimeQueryFoldsEachRowOnce() async throws {
        // Rows on both sides of a chunk boundary land exactly once — the stub answers each
        // chunk with only its in-range rows, so a duplicated or dropped boundary row shows here.
        let recent = openCodeRow("2026-07-12T10:00:00.000Z", "1.0", 500, "glm-5.2", "opencode-go")
        let old = openCodeRow("2023-01-15T10:00:00.000Z", "2.0", 700, "glm-5.2", "opencode-go")
        let sqlite = OpenCodeFakeSQLite(data: ["/oc/opencode.db": "[" + [recent, old].joined(separator: ",") + "]"])
        let scanner = OpenCodeUsageScanner(sqlite: sqlite, databasePaths: { ["/oc/opencode.db"] })
        let daysBack = UsageHistoryWindow.lifetimeDays(through: now)

        guard let scan = try await scanner.scan(now: now, daysBack: daysBack) else {
            return XCTFail("expected a scan")
        }
        XCTAssertGreaterThan(sqlite.dataSQLs.count, 1)
        let tokens = scan.logScan.series.daily.reduce(0) { $0 + $1.totalTokens }
        XCTAssertEqual(tokens, 1200, "each row folds exactly once across chunk boundaries")
        XCTAssertEqual(
            Set(scan.logScan.series.daily.map(\.date)),
            Set(["2026-07-12", "2023-01-15"])
        )
    }

    func testNegativeCostSentinelRejectsWholeQuery() async {
        // `dataSQL` emits `-1` for a malformed cost — the same fail-closed contract as a bad
        // token count, so a corrupt row must not silently degrade to unpriced.
        let db = "[[\(epochMs("2026-07-12T10:00:00.000Z")),-1,100,\"glm-5.2\",\"opencode-go\"]]"
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": db]),
            databasePaths: { ["/oc/opencode.db"] }
        )
        do {
            _ = try await scanner.scan(now: now)
            XCTFail("a -1 cost sentinel must reject the query instead of dropping to unpriced")
        } catch {
            XCTAssertEqual(error as? OpenCodeUsageError, .databaseUnreadable)
        }
    }

    func testAbsurdTokenCountIsClampedNotCrashing() async throws {
        let db = "[[\(epochMs("2026-07-12T10:00:00.000Z")),1.0,1e19,\"glm-5.2\",\"opencode-go\"]]"
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": db]),
            databasePaths: { ["/oc/opencode.db"] }
        )
        guard let scan = try await scanner.scan(now: now) else { return XCTFail("expected a scan") }
        let tokens = scan.logScan.series.daily.reduce(0) { $0 + $1.totalTokens }
        XCTAssertEqual(tokens, 1_000_000_000_000_000)
        XCTAssertTrue(scan.logScan.series.daily.first?.tokenCountSaturated == true)
    }

    func testFiniteCostsThatOverflowDailySumKeepSubtotalAndRemainEncodable() async throws {
        let db = "[" + [
            openCodeRow("2026-07-12T10:00:00.000Z", "1e308", 1, "model-a", "opencode-go"),
            openCodeRow("2026-07-12T11:00:00.000Z", "1e308", 1, "model-b", "opencode-go")
        ].joined(separator: ",") + "]"
        let scanner = OpenCodeUsageScanner(
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": db]),
            databasePaths: { ["/oc/opencode.db"] }
        )

        let maybeScan = try await scanner.scan(now: now)
        let scan = try XCTUnwrap(maybeScan)
        let day = try XCTUnwrap(scan.logScan.series.daily.first)
        XCTAssertEqual(day.totalTokens, 2, "overflowing dollars do not discard measured tokens")
        XCTAssertEqual(day.costUSD, 1e308, "retain the finite known subtotal as a lower bound")
        XCTAssertFalse(day.costIsComplete)
        XCTAssertFalse(day.hasUnexplainedIncompleteCost == true)
        XCTAssertTrue(day.hasUnexplainedIncompleteCost == false)
        XCTAssertNoThrow(try JSONEncoder().encode(scan.logScan),
                         "finite source rows must not create an unencodable infinite aggregate")
    }

    func testPartitionCodexHomesSplitsDefaultAndManaged() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openusage-opencode-partition-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userHome = root.appendingPathComponent("Users/dev", isDirectory: true)
        let defaultCodex = userHome.appendingPathComponent(".codex", isDirectory: true)
        let managed = root.appendingPathComponent("orca/managed-home", isDirectory: true)
        let aliasDefault = defaultCodex  // same path; uniqueCodexHomes must dedupe

        let partitioned = OpenCodeUsageScanner.partitionCodexHomes(
            [defaultCodex, managed, aliasDefault],
            homeDirectory: { userHome }
        )
        XCTAssertEqual(
            partitioned.managed.map { $0.resolvingSymlinksInPath().standardizedFileURL.path },
            [managed.resolvingSymlinksInPath().standardizedFileURL.path]
        )
        XCTAssertEqual(
            partitioned.defaultHomes.map { $0.resolvingSymlinksInPath().standardizedFileURL.path },
            [defaultCodex.resolvingSymlinksInPath().standardizedFileURL.path]
        )
    }

    /// OpenCode's Codex fold must scan default without stripping hardlinks, and pass default as
    /// peerHomes when scanning managed so shared hardlinks are not double-folded.
    func testPartitionPlusPeerHomesManagedSkipsDefaultHardlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openusage-opencode-peer-wire-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let userHome = root.appendingPathComponent("Users/dev", isDirectory: true)
        let defaultCodex = userHome.appendingPathComponent(".codex", isDirectory: true)
        let managed = root.appendingPathComponent("orca/managed-home", isDirectory: true)
        let defaultSessions = defaultCodex.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        let managedSessions = managed.appendingPathComponent("sessions/2026/09/06", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultSessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: managedSessions, withIntermediateDirectories: true)

        let defaultFile = defaultSessions.appendingPathComponent("a.jsonl")
        try "{\"type\":\"session_meta\"}\n".write(to: defaultFile, atomically: true, encoding: .utf8)
        let managedHardlink = managedSessions.appendingPathComponent("a.jsonl")
        try FileManager.default.linkItem(at: defaultFile, to: managedHardlink)

        let partitioned = OpenCodeUsageScanner.partitionCodexHomes(
            [defaultCodex, managed],
            homeDirectory: { userHome }
        )
        // Mirror OpenCodeUsageScanner.scan wiring: default with no peers, managed with peerHomes=default.
        let defaultFiles = CodexLogUsageScanner.sessionFiles(
            homes: partitioned.defaultHomes,
            peerHomes: [],
            homeDirectory: { userHome }
        )
        let managedFiles = CodexLogUsageScanner.sessionFiles(
            homes: partitioned.managed,
            peerHomes: partitioned.defaultHomes,
            homeDirectory: { userHome }
        )
        XCTAssertEqual(defaultFiles.count, 1)
        XCTAssertTrue(
            managedFiles.isEmpty,
            "managed must skip hardlinks present under peer ~/.codex when OpenCode passes default peerHomes; got \(managedFiles.map(\.path))"
        )
    }

    func testGoAnchorMemoKeepsLatestRevisionPerPathAndBoundsPaths() {
        OpenCodeUsageScanner.resetGoAnchorMemoForTesting()
        defer { OpenCodeUsageScanner.resetGoAnchorMemoForTesting() }
        OpenCodeUsageScanner.storeGoAnchorForTesting(path: "/tmp/oc-a.db", key: "v1", anchorMs: 1)
        OpenCodeUsageScanner.storeGoAnchorForTesting(path: "/tmp/oc-a.db", key: "v2", anchorMs: 2)
        XCTAssertEqual(OpenCodeUsageScanner.goAnchorMemoEntryCountForTesting(), 1)
        XCTAssertNil(OpenCodeUsageScanner.cachedGoAnchorForTesting(path: "/tmp/oc-a.db", key: "v1"))
        XCTAssertEqual(OpenCodeUsageScanner.cachedGoAnchorForTesting(path: "/tmp/oc-a.db", key: "v2"), 2)

        for index in 0..<(OpenCodeUsageScanner.anchorMemoMaxPaths + 1) {
            let path = "/tmp/oc-\(index).db"
            OpenCodeUsageScanner.storeGoAnchorForTesting(path: path, key: "v1", anchorMs: Double(index))
        }
        XCTAssertLessThanOrEqual(
            OpenCodeUsageScanner.goAnchorMemoEntryCountForTesting(),
            OpenCodeUsageScanner.anchorMemoMaxPaths,
            "anchor memo must stay bounded"
        )
        let last = OpenCodeUsageScanner.anchorMemoMaxPaths
        XCTAssertEqual(
            OpenCodeUsageScanner.cachedGoAnchorForTesting(path: "/tmp/oc-\(last).db", key: "v1"),
            Double(last)
        )
    }
}

/// One `[time_created, cost, tokens, model, provider]` row in the `json_group_array` shape both
/// OpenCode test suites feed the stub.
func openCodeRow(_ iso: String, _ cost: String, _ tokens: Int, _ model: String, _ provider: String) -> String {
    let epochMs = Int(OpenUsageISO8601.date(from: iso)!.timeIntervalSince1970 * 1000)
    return "[\(epochMs),\(cost),\(tokens),\"\(model)\",\"\(provider)\"]"
}

/// Answer one bounded `dataSQL` chunk with only the in-range rows of a full-history payload, so
/// multi-chunk windows can't double-count across the stubs below.
enum OpenCodeDBRowsForChunk {
    static func apply(payload: String, sql: String) -> String {
        let lower = integerBound("time_created >=", in: sql)
        let upper = integerBound("time_created <", in: sql)
        guard lower != nil || upper != nil,
              let decoded = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [Any]
        else { return payload }
        let filtered = decoded.filter { element in
            guard let entry = element as? [Any],
                  let ms = entry.first as? NSNumber
            else { return true }
            let value = ms.intValue
            if let lower, value < lower { return false }
            if let upper, value >= upper { return false }
            return true
        }
        guard let reencoded = try? JSONSerialization.data(withJSONObject: filtered) else { return payload }
        return String(decoding: reencoded, as: UTF8.self)
    }

    private static func integerBound(_ marker: String, in sql: String) -> Int? {
        guard let range = sql.range(of: "\(marker) [0-9]+", options: .regularExpression) else {
            return nil
        }
        return Int(sql[range].dropFirst(marker.count + 1))
    }
}

/// Stub that returns crafted payloads per database path and classifies the query by SQL shape.
/// Shared by the OpenCode scanner and provider tests.
final class OpenCodeFakeSQLite: SQLiteAccessing, @unchecked Sendable {
    var data: [String: String]
    var failing: Set<String>
    var fingerprintResponses: [String: String] = [:]
    var lastDataSQL: String?
    var dataSQLs: [String] = []

    init(data: [String: String] = [:], failing: Set<String> = []) {
        self.data = data
        self.failing = failing
    }

    func queryValue(path: String, sql: String) throws -> String? {
        if failing.contains(path) { throw SQLiteError.queryFailed("boom") }
        if sql.contains("SUM(rowid)") { return fingerprintResponses[path] }
        if sql.contains("json_group_array") {
            lastDataSQL = sql
            dataSQLs.append(sql)
            guard let payload = data[path] else { return "[]" }
            return OpenCodeDBRowsForChunk.apply(payload: payload, sql: sql)
        }
        if sql.contains("SELECT 1") {
            let payload = data[path]
            return (payload != nil && payload != "[]" && !(payload ?? "").isEmpty) ? "1" : nil
        }
        return nil
    }

    func execute(path: String, sql: String) throws {}
}

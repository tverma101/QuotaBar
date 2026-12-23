import XCTest
@testable import QuotaBar

@MainActor
final class ProviderCardTests: XCTestCase {
    private var directory: URL!
    private var store: ProviderCardStore!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("provider-cards-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = ProviderCardStore(directory: directory.appendingPathComponent("cards"))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private static let exampleFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/provider-cards/example.json")

    /// 2026-12-22 21:30 in New York, which is already December 23 in UTC.
    private static let evening = Date(timeIntervalSince1970: 1_797_993_000)
    private static var newYork: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    private func recipe(_ edit: (inout [String: Any]) -> Void = { _ in }) throws -> ProviderCardRecipe {
        var object: [String: Any] = [
            "version": 1, "id": "acme", "name": "Acme", "host": "api.acme.test",
            "metrics": [["id": "used", "title": "Used", "request": ["path": "/v1/usage"],
                         "values": [["fields": ["cost"], "unit": "dollars"]]] as [String: Any]]
        ]
        edit(&object)
        return try ProviderCardRecipe.decode(JSONSerialization.data(withJSONObject: object))
    }

    private func runtime(
        _ recipe: ProviderCardRecipe, key: String? = "secret", http: any HTTPClient, now: Date = evening
    ) throws -> ProviderCardRuntime {
        let keys = store.keyStore(for: recipe)
        if let key { try keys.saveKey(key) }
        return ProviderCardRuntime(recipe: recipe, keys: keys, http: http, now: { now }, calendar: Self.newYork)
    }

    private func exampleHTTP(balance: String = #"{"remainingDollars":18.5}"#, balanceStatus: Int = 200) -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            if request.url.path.hasSuffix("/balance") {
                return HTTPResponse(statusCode: balanceStatus, headers: [:], body: Data(balance.utf8))
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data("""
            {"totals":{"billedDollars":1.25},"tokens":{"inputTokens":1000,"outputTokens":50,"cacheReadTokens":900}}
            """.utf8))
        }
    }

    // MARK: - Example card

    func testExampleCardReadsTokensDollarsAndBalance() async throws {
        let recipe = try ProviderCardRecipe.decode(Data(contentsOf: Self.exampleFile))
        let http = exampleHTTP()
        let snapshot = try await runtime(recipe, http: http).refresh()

        XCTAssertNil(snapshot.warning)
        XCTAssertEqual(snapshot.lines.map(\.label), ["Today", "This Month", "Last 30 Days", "Balance"])
        // Cache reads are already part of inputTokens, so they must not be added again.
        XCTAssertEqual(snapshot.lines.first, .values(label: "Today", values: [
            MetricValue(number: 1.25, kind: .dollars), MetricValue(number: 1050, kind: .count, label: "tokens")
        ]))
        XCTAssertEqual(snapshot.lines.last, .values(label: "Balance", values: [MetricValue(number: 18.5, kind: .dollars)]))
        XCTAssertTrue(http.requests.allSatisfy {
            $0.method == "GET" && $0.url.scheme == "https" && $0.url.host == "api.example.com"
                && $0.headers["Authorization"] == "Bearer secret"
        })
    }

    func testPeriodsFollowTheLocalDayNotUTC() async throws {
        let recipe = try ProviderCardRecipe.decode(Data(contentsOf: Self.exampleFile))
        let http = exampleHTTP()
        _ = try await runtime(recipe, http: http).refresh()
        let starts = Set(http.requests.compactMap {
            URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "from" }?.value
        })
        let day = Self.newYork.startOfDay(for: Self.evening)
        let expected = [
            day, Self.newYork.dateInterval(of: .month, for: Self.evening)!.start,
            Self.newYork.date(byAdding: .day, value: -29, to: day)!
        ]
        XCTAssertEqual(starts, Set(expected.map { $0.ISO8601Format() }))
        XCTAssertTrue(starts.allSatisfy { $0.hasSuffix("T05:00:00Z") || $0.hasSuffix("T04:00:00Z") }, "\(starts)")
    }

    func testOptionalBalanceStaysQuietWhenTheKeyOrPlanHasNone() async throws {
        let recipe = try ProviderCardRecipe.decode(Data(contentsOf: Self.exampleFile))
        for http in [exampleHTTP(balance: "{}", balanceStatus: 403), exampleHTTP(balance: #"{"remainingDollars":null}"#)] {
            let snapshot = try await runtime(recipe, http: http).refresh()
            XCTAssertEqual(snapshot.lines.count, 3)
            XCTAssertNil(snapshot.warning)
        }
        let outage = try await runtime(recipe, http: exampleHTTP(balance: "{}", balanceStatus: 503)).refresh()
        XCTAssertEqual(outage.lines.count, 3)
        XCTAssertEqual(outage.warning, "Could not load Balance.")
    }

    func testCardDeclaresItsDefaultRows() throws {
        let card = try runtime(ProviderCardRecipe.decode(Data(contentsOf: Self.exampleFile)), http: exampleHTTP())
        XCTAssertEqual(card.defaultMetricIDs, ["acme.today", "acme.month", "acme.last30", "acme.balance"])
        XCTAssertEqual(card.defaultOnDemandMetricIDs, ["acme.last30", "acme.balance"])
    }

    // MARK: - Runtime

    func testMeterReadsLimitUnitAndReset() async throws {
        let recipe = try recipe {
            $0["metrics"] = [
                ["id": "quota", "title": "Quota", "request": ["path": "/v1/quota"],
                 "meter": ["used": "q.used", "limit": "q.max", "unit": "requests", "resetsAt": "q.reset"]],
                ["id": "week", "title": "Week", "request": ["path": "/v1/quota"], "meter": ["used": "q.percent"]]
            ] as [[String: Any]]
        }
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data(
            #"{"q":{"used":"20","max":50,"reset":1800000000000,"percent":12.5}}"#.utf8)))
        let snapshot = try await runtime(recipe, http: http).refresh()
        XCTAssertEqual(snapshot.lines, [
            .progress(label: "Quota", used: 20, limit: 50, format: .count(suffix: "requests"),
                      resetsAt: Date(timeIntervalSince1970: 1_800_000_000)),
            .progress(label: "Week", used: 12.5, limit: 100, format: .percent)
        ])
        XCTAssertEqual(http.requests.count, 1, "metrics that share a URL share one request")
    }

    func testFailuresAreReportedAndNeverShownAsZero() async throws {
        let recipe = try recipe()
        func category(_ status: Int, _ body: String = "{}") async throws -> ErrorCategory? {
            let http = FakeHTTPClient(response: HTTPResponse(statusCode: status, headers: [:], body: Data(body.utf8)))
            return try await runtime(recipe, http: http).refresh().errorCategory
        }
        let unauthorized = try await category(401), redirect = try await category(302), limited = try await category(429)
        let missing = try await category(200), notANumber = try await category(200, #"{"cost":"NaN"}"#)
        XCTAssertEqual(unauthorized, .authInvalid)
        XCTAssertEqual(redirect, .other)
        XCTAssertEqual(limited, .rateLimited)
        XCTAssertEqual(missing, .decoding)
        XCTAssertEqual(notANumber, .decoding)
    }

    func testMissingKeyMakesNoRequest() async throws {
        let http = exampleHTTP()
        let card = try runtime(recipe(), key: nil, http: http)
        let snapshot = await card.refresh()
        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testCustomKeyHeaderIsSentRaw() async throws {
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"cost":1}"#.utf8)))
        _ = try await runtime(recipe { $0["apiKeyHeader"] = "X-API-Key" }, http: http).refresh()
        XCTAssertEqual(http.requests.first?.headers["X-API-Key"], "secret")
        XCTAssertNil(http.requests.first?.headers["Authorization"])
    }

    // MARK: - Recipe and store

    func testUnsafeOrBrokenRecipesAreRejected() {
        func metric(_ edit: @escaping (inout [String: Any]) -> Void) -> (inout [String: Any]) -> Void {
            { object in
                var metrics = object["metrics"] as! [[String: Any]]
                edit(&metrics[0])
                object["metrics"] = metrics
            }
        }
        let edits: [(String, (inout [String: Any]) -> Void)] = [
            ("version", { $0["version"] = 2 }), ("built-in", { $0["id"] = "claude" }), ("capy", { $0["id"] = "capy" }), ("command", { $0["id"] = "scan" }),
            ("traversal", { $0["id"] = "../x" }), ("localhost", { $0["host"] = "localhost" }),
            ("address", { $0["host"] = "127.0.0.1" }), ("port", { $0["host"] = "acme.test:80" }),
            ("userinfo", { $0["host"] = "a@acme.test" }), ("path in host", { $0["host"] = "acme.test/x" }),
            ("cookie", { $0["apiKeyHeader"] = "Cookie" }), ("no metrics", { $0["metrics"] = [Any]() }),
            ("link", { $0["links"] = [["label": "Go", "url": "file:///etc"]] }),
            ("dots", metric { $0["request"] = ["path": "/v1/../admin"] }),
            ("query in path", metric { $0["request"] = ["path": "/v1?x=1"] }),
            ("no period", metric { $0["request"] = ["path": "/v1", "query": ["from": "{start}"]] }),
            ("both shapes", metric { $0["meter"] = ["used": "cost"] }),
            ("error title", metric { $0["title"] = "Error" }),
            ("limit only", metric { $0["values"] = nil; $0["meter"] = ["used": "a", "limit": "b"] })
        ]
        for (name, edit) in edits { XCTAssertThrowsError(try recipe(edit), name) }
    }

    func testReservedIDsCoverEveryBuiltInProvider() {
        let ids = ProviderCatalog.make(providerCards: store).map { ProviderAccountID.family(of: $0.provider.id) }
        XCTAssertEqual(Set(ids).subtracting(ProviderCardRecipe.reservedIDs), [])
    }

    func testAddedCardJoinsTheCatalogAlphabeticallyAndRemovalClearsItsKey() throws {
        XCTAssertEqual(try store.add(Self.exampleFile), "acme")
        try Data("{".utf8).write(to: store.directory.appendingPathComponent("broken.json"))
        let providers = ProviderCatalog.make(providerCards: store)
        let names = providers.map(\.provider.displayName)
        let index = try XCTUnwrap(names.firstIndex(of: "Acme"))
        XCTAssertEqual(names[index + 1], "Antigravity")

        let card = try XCTUnwrap(providers[index] as? ProviderCardRuntime)
        try card.saveAPIKey("secret")
        XCTAssertEqual(card.apiKeyStatus, .saved)
        try store.remove("acme")
        XCTAssertEqual(card.apiKeyStatus, .notSet)
        XCTAssertThrowsError(try store.remove("acme"))
        XCTAssertFalse(ProviderCatalog.make(providerCards: store).contains { $0.provider.id == "acme" })
    }

    func testChangingTheHostNeverReusesTheSavedKey() throws {
        try store.keyStore(for: recipe()).saveKey("secret")
        XCTAssertNil(try store.keyStore(for: recipe { $0["host"] = "evil.test" }).loadKey())
    }
}

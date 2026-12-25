import XCTest
@testable import QuotaBar

@MainActor
final class ProviderCardCLITests: XCTestCase {
    private var directory: URL!
    private var store: ProviderCardStore!
    private var http: RoutingHTTPClient!
    private var notifications = 0
    private var prompts = 0

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("provider-card-cli-\(UUID())")
        store = ProviderCardStore(directory: directory)
        http = respond("""
        {"credits":{"used":25,"limit":100,"resetsAt":1800000000},"totals":{"cost_usd":1.5,"cents":250,"output_tokens":900},
         "week":{"percent":40},"items":[{"n":7},{"n":8}],"plan":{"price_usd":20},"ok":true}
        """)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func respond(_ body: String, status: Int = 200) -> RoutingHTTPClient {
        RoutingHTTPClient { _ in HTTPResponse(statusCode: status, headers: [:], body: Data(body.utf8)) }
    }

    @discardableResult
    private func run(_ arguments: String...) async throws -> String {
        try await ProviderCardCLI.run(arguments, in: .init(
            store: store, http: http, readKey: { _, _ in self.prompts += 1; return "secret" }, notify: { self.notifications += 1 }
        ))
    }

    private func failure(_ arguments: String...) async -> String {
        do {
            _ = try await ProviderCardCLI.run(arguments, in: .init(
                store: store, http: http, readKey: { _, _ in "secret" }, notify: { self.notifications += 1 }
            ))
            XCTFail("\(arguments) should fail")
            return ""
        } catch { return error.localizedDescription }
    }

    func testOneURLAddsACheckedCardWithItsKey() async throws {
        let output = try await run("new", "https://api.my-lab.com/v1/usage")
        let recipe = try store.recipe("my-lab")
        XCTAssertEqual(recipe.name, "My Lab")
        XCTAssertEqual(recipe.host, "api.my-lab.com")
        XCTAssertEqual(recipe.metrics.map(\.title), ["Credits", "Cents", "Cost USD", "Output Tokens", "Percent"])
        XCTAssertEqual(recipe.metrics[0].meter, .init(used: "credits.used", limit: "credits.limit", unit: "credits", resetsAt: "credits.resetsAt"))
        XCTAssertEqual(recipe.metrics[1].values, [.init(fields: ["totals.cents"], unit: "cents")])
        XCTAssertEqual(store.keyStore(for: recipe).loadKey(), "secret")
        XCTAssertTrue(output.contains("25 of 100 credits used"), output)
        XCTAssertTrue(output.contains("$2.5"), output)
        XCTAssertFalse(output.contains("secret"))
        XCTAssertFalse(try ProviderCardStore.json(recipe).contains("secret"))
        XCTAssertEqual(notifications, 1)
        XCTAssertTrue(http.requests.allSatisfy { $0.headers["Authorization"] == "Bearer secret" })
    }

    func testRowsPeriodsAndCardOptions() async throws {
        try await run("new", "api.my-lab.com/v1/usage?from={start}&team=a", "--id", "lab", "--name", "The Lab", "--icon", "bolt.fill",
                      "--link", "Console=https://my-lab.com/?a=b", "--header", "X-API-Key", "--period", "today,30-days",
                      "--value", "Spend=totals.cents:cents,totals.output_tokens+items.1.n:tokens", "--on-demand")
        let recipe = try store.recipe("lab")
        XCTAssertEqual(recipe.metrics.map(\.title), ["Today", "Last 30 Days"])
        XCTAssertEqual(recipe.metrics.map(\.period), [.today, .last30Days])
        XCTAssertEqual(recipe.metrics.map(\.onDemand), [true, true])
        XCTAssertEqual(recipe.metrics[0].request, .init(path: "/v1/usage", query: ["from": "{start}", "team": "a"]))
        XCTAssertEqual(recipe.links, [.init(label: "Console", url: "https://my-lab.com/?a=b")])
        XCTAssertEqual(http.requests.first?.headers["X-API-Key"], "secret")
        let runtime = ProviderCardRuntime(recipe: recipe, keys: store.keyStore(for: recipe), http: http)
        XCTAssertEqual(runtime.provider.icon, .symbol("bolt.fill"))
        XCTAssertEqual(ProviderMarks.symbolFallback(for: runtime.provider.icon.providerID), "bolt.fill")
        let snapshot = await runtime.refresh()
        XCTAssertEqual(snapshot.lines.first, .values(label: "Today", values: [
            MetricValue(number: 2.5, kind: .dollars), MetricValue(number: 908, kind: .count, label: "tokens")
        ]))
    }

    func testRemainingAmountsBecomeUsedMeters() async throws {
        http = respond(#"{"left":30,"limit":120,"cents_left":250,"cents_limit":1000}"#)
        let output = try await run("new", "https://api.my-lab.com/v1/me", "--left", "Calls=left/limit:calls",
                                   "--left", "Money=cents_left/cents_limit:cents")
        XCTAssertTrue(output.contains("90 of 120 calls used"), output)
        XCTAssertTrue(output.contains("$7.5 of $10 used"), output)
    }

    func testRowsCanBeAddedReplacedAndRemoved() async throws {
        try await run("new", "https://api.my-lab.com/v1/usage", "--value", "Cost=totals.cost_usd:dollars", "--meter", "Week=week.percent")
        try await run("row", "my-lab", "/v1/other", "--value", "Cost=totals.cents:cents", "--value", "Items=items.0.n:items")
        var recipe = try store.recipe("my-lab")
        XCTAssertEqual(recipe.metrics.map(\.title), ["Cost", "Week", "Items"])
        XCTAssertEqual(recipe.metrics.map(\.request.path), ["/v1/other", "/v1/usage", "/v1/other"])
        try await run("row", "my-lab", "remove", "week")
        try await run("edit", "my-lab", "--name", "Lab 2")
        recipe = try store.recipe("my-lab")
        XCTAssertEqual(recipe.metrics.map(\.title), ["Cost", "Items"])
        XCTAssertEqual(recipe.name, "Lab 2")
        XCTAssertEqual(prompts, 1, "later commands use the saved key")
        let test = try await run("test", "my-lab"), fields = try await run("fields", "my-lab")
        XCTAssertTrue(test.contains("$2.5"), test)
        XCTAssertTrue(fields.contains("items.1.n"), fields)
        let otherHost = await failure("row", "my-lab", "https://evil.test/v1", "--value", "A=items.0.n")
        XCTAssertTrue(otherHost.contains("only talks to api.my-lab.com"), otherHost)
    }

    func testNothingIsSavedWhenTheCheckFails() async throws {
        http = respond("{}", status: 401)
        let rejected = await failure("new", "https://api.my-lab.com/v1/usage", "--value", "Cost=cost:dollars")
        XCTAssertTrue(rejected.contains("did not accept the API key"), rejected)
        http = respond(#"{"cost":1,"thing":4}"#)
        let missing = await failure("new", "https://api.my-lab.com/v1/usage", "--value", "Cost=cost:dollars", "--value", "Tokens=nope:tokens")
        XCTAssertTrue(missing.contains("Could not load Tokens"), missing)
        http = respond(#"{"thing":4}"#)
        let unclear = await failure("new", "https://api.my-lab.com/v1/usage")
        XCTAssertTrue(unclear.contains("thing  4"), unclear)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(notifications, 0)
    }

    func testDryRunAndNoCheck() async throws {
        let json = try await run("new", "https://api.my-lab.com/v1/usage", "--dry-run")
        XCTAssertEqual(try ProviderCardRecipe.decode(Data(json.utf8)).id, "my-lab")
        XCTAssertEqual(store.ids(), [])
        http = respond("{}", status: 500)
        let output = try await run("new", "https://api.my-lab.com/v1/usage", "--value", "Cost=cost:dollars", "--no-check")
        XCTAssertTrue(output.contains("card key my-lab"), output)
        XCTAssertEqual(store.ids(), ["my-lab"])
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testMistakesAreExplainedBeforeAnyRequest() async throws {
        try await run("new", "https://api.my-lab.com/v1/usage", "--value", "Cost=totals.cost_usd")
        let sent = http.requests.count
        let cases: [([String], String)] = [
            (["new", "https://api.my-lab.com/v1/usage"], "already exists"),
            (["new", "https://api.openrouter.ai/v1/usage"], "built-in name"),
            (["new", "http://api.a.com/v1"], "https"), (["new", "https://api.a.com:8443/v1"], "port"),
            (["new", "https://api.a.com/v1?api_key=abc"], "leave the API key out"),
            (["new", "https://api.a.com/v1", "--key", "abc"], "other apps can see"),
            (["new", "https://api.a.com/v1", "--value", "Cost"], "needs a title"),
            (["new", "https://api.a.com/v1", "--value", "Cost=a b"], "no readable field"),
            (["new", "https://api.a.com/v1?from={start}"], "period"),
            (["new", "https://api.a.com/v1", "--icon", "not.a.symbol"], "SF Symbol"),
            (["new", "https://api.a.com/v1", "--nope"], "Unknown option"),
            (["test", "my-lab", "--name", "x"], "doesn't work with this command"),
            (["row", "my-lab", "remove", "cost"], "last row"), (["show", "nope"], "No provider card")
        ]
        for (arguments, expected) in cases {
            do {
                _ = try await ProviderCardCLI.run(arguments, in: .init(store: store, http: http, readKey: { _, _ in "secret" }, notify: {}))
                XCTFail("\(arguments) should fail")
            } catch { XCTAssertTrue(error.localizedDescription.contains(expected), "\(arguments): \(error.localizedDescription)") }
        }
        XCTAssertEqual(http.requests.count, sent)
        XCTAssertEqual(store.ids(), ["my-lab"])
    }

    func testSuggestedIDs() {
        for (host, id) in [("api.acme.com", "acme"), ("acme.ai", "acme"), ("api.acme.co.uk", "acme"), ("usage.api.my-lab.io", "my-lab")] {
            XCTAssertEqual(ProviderCardDraft.suggestedID(host: host), id)
        }
    }
}

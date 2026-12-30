import XCTest
@testable import QuotaBar

final class FreebuffModelCatalogTests: XCTestCase {
    func testOpaqueIdentityUsesExactVersionAndDoesNotConfuseFastOrFreeRoutes() {
        let rates = ModelRates(inputPerMillion: 2, outputPerMillion: 10,
                               cacheWritePerMillion: 2, cacheReadPerMillion: 0.2)
        let pricing = ModelPricing(supplement: PricingSupplement(), primary: PricingCatalog(),
                                   secondary: PricingCatalog(), openRouter: PricingCatalog(entries: [
                                    "deepseek/deepseek-v4.1-flash": rates,
                                    "deepseek-v4.1-flash": rates,
                                    "deepseek/deepseek-v4-flash": rates,
                                    "deepseek/deepseek-v4.1-flash:free": rates
                                   ]))
        let entries = ["m-known": FreebuffModelCatalog.Entry(key: "m-known", displayName: "DeepSeek V4.1 Flash")]
        XCTAssertEqual(FreebuffModelCatalog.pricingRoute(for: "m-known", entries: entries, pricing: pricing),
                       "deepseek/deepseek-v4.1-flash")
        XCTAssertNil(FreebuffModelCatalog.pricingRoute(for: "m-other", entries: entries, pricing: pricing))
    }

    func testFailingCatalogueBacksOffInsteadOfRetryingEveryTick() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("identities.json")
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
        let catalog = FreebuffModelCatalog(cacheURL: url)
        let client = FreebuffUsageClient(http: http)
        let start = Date()

        for minute in 0..<5 {
            do {
                try await catalog.refresh(auth: FreebuffAuth(token: "test-token"), client: client, now: start.addingTimeInterval(Double(minute) * 60))
                XCTFail("the failing endpoint must keep reporting its failure")
            } catch {
                XCTAssertEqual(error as? FreebuffUsageError, .requestFailed(503))
            }
        }

        XCTAssertEqual(http.requests.count, 1, "a broken endpoint must not be re-requested on every tick")

        // The backoff expires with the retry interval.
        do {
            try await catalog.refresh(auth: FreebuffAuth(token: "test-token"), client: client, now: start.addingTimeInterval(FreebuffModelCatalog.retryInterval + 60))
            XCTFail("the endpoint is still failing")
        } catch {
            XCTAssertEqual(error as? FreebuffUsageError, .requestFailed(503))
        }
        XCTAssertEqual(http.requests.count, 2)
    }

    func testCatalogueReadCachesWithoutHandles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("identities.json")
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"protocol":1,"rows":[{"key":"m-known","displayName":"Model 1","handle":"must-not-persist"}]}"#.utf8)))
        let catalog = FreebuffModelCatalog(cacheURL: url)
        let client = FreebuffUsageClient(http: http)
        let now = Date()
        try await catalog.refresh(auth: FreebuffAuth(token: "test-token"), client: client, now: now)
        try await catalog.refresh(auth: FreebuffAuth(token: "test-token"), client: client, now: now.addingTimeInterval(100))
        XCTAssertEqual(http.requests.count, 1)
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.method, "GET")
        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(saved.contains("must-not-persist"))
        XCTAssertFalse(saved.contains("test-token"))
        let restored = FreebuffModelCatalog(cacheURL: url)
        let entries = await restored.current()
        XCTAssertEqual(entries["m-known"]?.displayName, "Model 1")
        let preferred = await restored.currentOrBundled()
        XCTAssertEqual(preferred, entries)
    }

    func testFreshInstallsUseTheBundledCatalog() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let catalog = FreebuffModelCatalog(cacheURL: url)
        var identities = FreebuffModelIdentity(entries: await catalog.currentOrBundled(), pricing: .empty)
        XCTAssertEqual(identities.resolve("deepseek/deepseek-v4-flash", pricing: .empty).displayName,
                       "DeepSeek V4.1 Flash")
        XCTAssertEqual(identities.resolve("m-8db1ccbba6", pricing: .empty).displayName, "DeepSeek V4.1 Flash")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let disabled = await FreebuffModelCatalog(cacheURL: nil).currentOrBundled()
        XCTAssertTrue(disabled.isEmpty)
    }
}

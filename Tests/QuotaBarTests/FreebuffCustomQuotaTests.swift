import Foundation
import XCTest
@testable import QuotaBar

@MainActor
final class FreebuffCustomQuotaTests: XCTestCase {
    func testRegisteredRecipeDrivesTheExistingCardAndIsReadOnEachRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
            command.arguments = [root.path]
            try? command.run()
            if command.isRunning { command.waitUntilExit() }
        }
        let source = root.appendingPathComponent("quota.json")
        try """
        {
          "version": 1,
          "session": {"path": "/fixture/session", "headers": {"X-Quota-Format": "v2"}},
          "history": {"path": "/fixture/history", "timeZoneHeader": "X-Quota-Timezone"}
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let directory = root.appendingPathComponent("installed")
        let writer = CustomProviderQuotas(directory: directory)
        let reader = CustomProviderQuotas(directory: directory)
        let body = Data(#"{"status":"active","expiresAt":"2030-10-14T08:00:00Z","freebucks":{"daily":{"spent":25,"limit":100},"wallet":{"balance":50}}}"#.utf8)
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: body))
        let transport = FreebuffCustomQuotaTransport(store: reader, http: http, timeZone: { "UTC" })
        let provider = FreebuffProvider(
            historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
            authStore: FreebuffAuthStore(
                files: FakeFiles(), keychain: FakeKeychain(),
                environment: FakeEnvironment(["CODEBUFF_API_KEY": "fixture-auth"])
            ),
            customQuotaTransport: transport
        )

        XCTAssertFalse(provider.permitsCachedQuota)
        let unconfigured = await provider.refresh()
        XCTAssertEqual(unconfigured.activeSessions, [])
        XCTAssertTrue(http.requests.isEmpty)

        try writer.set(provider: "freebuff", source: source)
        XCTAssertEqual(try reader.list(), ["freebuff"])
        XCTAssertTrue(provider.permitsCachedQuota)
        let refresh = await provider.refresh()
        XCTAssertEqual(refresh.providerID, "freebuff")
        XCTAssertEqual(refresh.activeSessions?.count, 1)
        let limitsData = LocalLimitsAPI.encode(providerIDs: ["freebuff"], state: LocalUsageAPI.State(
            enabledOrderedIDs: ["freebuff"], knownIDs: ["freebuff"], snapshots: ["freebuff": refresh],
            limitDescriptors: ["freebuff": provider.widgetDescriptors], generatedAt: Date()
        ))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: limitsData) as? [String: Any])
        let providers = try XCTUnwrap(result["providers"] as? [String: [String: Any]])
        let resources = try XCTUnwrap(providers["freebuff"]?["resources"] as? [String: [String: Any]])
        XCTAssertEqual(resources["dailyHours"]?["used"] as? Double, 5)
        XCTAssertEqual(resources["dailyHours"]?["limit"] as? Double, 20)
        XCTAssertEqual(resources["hoursBalance"]?["available"] as? Double, 10)
        XCTAssertEqual(http.requests.first?.url.absoluteString, "https://www.codebuff.com/fixture/session")
        XCTAssertEqual(http.requests.first?.headers["Authorization"], "Bearer fixture-auth")
        XCTAssertEqual(http.requests.first?.headers["X-Quota-Format"], "v2")
        XCTAssertEqual(http.requests.count, 1)

        let client = try transport.client()
        _ = try await client.fetchHistory(path: "runs/fixture/events", cursor: "a+b/=", auth: FreebuffAuth(token: "fixture-auth"))
        let history = try XCTUnwrap(http.requests.last)
        XCTAssertEqual(history.url.path, "/fixture/history/runs/fixture/events")
        XCTAssertEqual(URLComponents(url: history.url, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "limit", value: "500"), URLQueryItem(name: "cursor", value: "a+b/=")])
        XCTAssertEqual(history.headers["X-Quota-Timezone"], "UTC")

        try writer.remove(provider: "freebuff")
        try writer.remove(provider: "freebuff")
        XCTAssertTrue(try reader.list().isEmpty)
        XCTAssertFalse(provider.permitsCachedQuota)
        let removed = await provider.refresh()
        XCTAssertEqual(removed.activeSessions, [])
        XCTAssertEqual(http.requests.count, 2)
    }

    func testRecipesRejectURLsTraversalAndAuthHeaderOverrides() {
        for session in [
            #"{"path":"https://example.invalid/session"}"#, #"{"path":"//example.invalid/session"}"#,
            #"{"path":"/quota/../session"}"#, #"{"path":"/quota/%2f"}"#, #"{"path":"/quota?query=1"}"#,
            #"{"path":"/quota","headers":{"authorization":"forged"}}"#,
            #"{"path":"/quota","headers":{"X-Format":"one\rtwo"}}"#,
            #"{"path":"/quota","timeZoneHeader":"Cookie"}"#,
        ] {
            XCTAssertThrowsError(try CustomProviderQuotas.Recipe.decode(Data(
                #"{"version":1,"session":\#(session)}"#.utf8
            )), session)
        }
    }
}

import XCTest
@testable import QuotaBar

/// The Swift side of the Rust engine bridge. Provider behavior itself is tested in Rust
/// (`Rust/quotabar-engine`, `cargo test`); these tests pin the JSON contract and the C ABI round trip.
final class RustEngineBridgeTests: XCTestCase {
    func testEngineHostUsesTheQuotaBarEnvironmentBoundary() {
        XCTAssertTrue(
            RustEngineHost.environment is QuotaBarEnvironmentReader,
            "the engine host must keep Orca-managed CODEX_HOME values out of the default account path"
        )
    }

    func testEngineHostEnvironmentRequestHonorsTheQuotaBarBoundary() throws {
        func decoded(_ response: String?) throws -> Any {
            let data = Data(try XCTUnwrap(response).utf8)
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }

        let request = Data(#"{"method":"env","params":{"name":"CODEX_HOME"}}"#.utf8)
        let orcaHome = "/Users/dev/Library/Application Support/orca/codex-runtime-home/home"
        let filtered = QuotaBarEnvironmentReader(base: FakeEnvironment(["CODEX_HOME": orcaHome]))
        let custom = QuotaBarEnvironmentReader(base: FakeEnvironment(["CODEX_HOME": "/tmp/custom-codex"]))

        XCTAssertTrue(try decoded(RustEngineHost.handle(request, environment: filtered)) is NSNull)
        XCTAssertEqual(
            try decoded(RustEngineHost.handle(request, environment: custom)) as? String,
            "/tmp/custom-codex"
        )
    }

    /// Exactly what the engine emits for a successful Devin refresh (see the Rust test
    /// `snapshot_serializes_like_swift`).
    private let devinSnapshotJSON = """
    {"ok":{"providerID":"devin","displayName":"Devin","plan":"Max","lines":[\
    {"type":"progress","label":"Daily quota","used":0.0,"limit":100.0,"format":{"kind":"percent"},"resetsAt":1774080000.0,"periodDurationMs":86400000},\
    {"type":"progress","label":"Weekly quota","used":60.0,"limit":100.0,"format":{"kind":"percent"},"resetsAt":1774166400.0,"periodDurationMs":604800000},\
    {"type":"values","label":"Extra usage balance","values":[{"number":964.22,"kind":"dollars","estimated":false}]}],\
    "refreshedAt":1773000000.0,"quotaRefreshedAt":1773000000.0}}
    """

    private struct Reply: Decodable { let ok: ProviderSnapshot }

    func testEngineSnapshotDecodesIntoTheSwiftModel() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(Reply.self, from: Data(devinSnapshotJSON.utf8)).ok

        XCTAssertEqual(snapshot.providerID, "devin")
        XCTAssertEqual(snapshot.plan, "Max")
        XCTAssertEqual(snapshot.refreshedAt, Date(timeIntervalSince1970: 1_773_000_000))
        XCTAssertEqual(snapshot.quotaRefreshedAt, Date(timeIntervalSince1970: 1_773_000_000))
        XCTAssertNil(snapshot.errorCategory)
        guard case .progress(let label, let used, let limit, let format, let resetsAt, let period, _, _) = snapshot.lines[1] else {
            return XCTFail("weekly line is not a progress line: \(snapshot.lines[1])")
        }
        XCTAssertEqual(label, "Weekly quota")
        XCTAssertEqual(used, 60)
        XCTAssertEqual(limit, 100)
        XCTAssertEqual(format, .percent)
        XCTAssertEqual(resetsAt, Date(timeIntervalSince1970: 1_774_166_400))
        XCTAssertEqual(period, MetricPeriod.weekMs)
        guard case .values(let valuesLabel, let values, _, _, _, _) = snapshot.lines[2] else {
            return XCTFail("balance line is not a values line: \(snapshot.lines[2])")
        }
        XCTAssertEqual(valuesLabel, "Extra usage balance")
        XCTAssertEqual(values.first?.kind, .dollars)
        XCTAssertEqual(values.first?.number ?? 0, 964.22, accuracy: 0.0001)
    }

    @MainActor
    func testBatch3AProvidersRoundTripThroughTheEngine() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests.RustEngine.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        RustEngine.prepare()
        _ = await RustEngine.call(["method": "configure", "params": ["home": home.path, "appData": home.path]])
        defer {
            try? FileManager.default.removeItem(at: home)
        }

        let devin = DevinProvider()
        let hermes = HermesProvider()
        let grok = GrokProvider()
        let copilot = CopilotProvider()
        let openRouter = OpenRouterProvider()

        let devinDetected = await devin.hasLocalCredentials()
        let devinSnapshot = await devin.refresh()
        let hermesDetected = await hermes.hasLocalCredentials()
        let hermesSnapshot = await hermes.refresh()
        let grokDetected = await grok.hasLocalCredentials()
        let grokSnapshot = await grok.refresh()
        let copilotDetected = await copilot.hasLocalCredentials()
        let openRouterInitialStatus = openRouter.apiKeyStatus
        var savedStatus: APIKeyStatus?
        var revealedKey: String?
        var emptySaveThrew = false
        var clearedStatus: APIKeyStatus?
        var keyActionError: Error?
        do {
            try openRouter.saveAPIKey("sk-or-bridge-test")
            savedStatus = openRouter.apiKeyStatus
            revealedKey = openRouter.currentAPIKey()
            do {
                try openRouter.saveAPIKey("   ")
            } catch {
                emptySaveThrew = true
            }
            try openRouter.deleteAPIKey()
            clearedStatus = openRouter.apiKeyStatus
        } catch {
            keyActionError = error
        }
        let openRouterDetected = await openRouter.hasLocalCredentials()
        let openRouterSnapshot = await openRouter.refresh()

        // Restore the real home for anything else in this process that uses the engine.
        _ = await RustEngine.call(["method": "configure", "params": [
            "home": FileManager.default.homeDirectoryForCurrentUser.path,
            "appData": FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("QuotaBar").path
        ]])

        if let keyActionError {
            XCTFail("unexpected OpenRouter API key error: \(keyActionError)")
        }
        XCTAssertFalse(devinDetected, "an empty home has no Devin credentials")
        XCTAssertEqual(devinSnapshot.providerID, "devin")
        XCTAssertEqual(devinSnapshot.errorCategory, .notLoggedIn)
        guard case .badge(let label, let text, _, _) = devinSnapshot.lines.first else {
            return XCTFail("expected an error badge, got \(devinSnapshot.lines)")
        }
        XCTAssertEqual(label, MetricLine.errorBadgeLabel)
        XCTAssertEqual(text, "Run devin auth login or sign in to Devin and try again.")

        XCTAssertFalse(hermesDetected, "an empty home has no Hermes database")
        XCTAssertEqual(hermesSnapshot.providerID, "hermes")
        XCTAssertEqual(hermesSnapshot.errorCategory, .notLoggedIn)

        XCTAssertFalse(grokDetected, "an empty home has no Grok auth")
        XCTAssertEqual(grokSnapshot.providerID, "grok")
        XCTAssertEqual(grokSnapshot.errorCategory, .notLoggedIn)

        _ = copilotDetected
        _ = copilot

        XCTAssertTrue(openRouterInitialStatus == .notSet || openRouterInitialStatus == .fromEnvironment)
        XCTAssertEqual(savedStatus, openRouterInitialStatus == .fromEnvironment ? .overrideActive : .saved)
        XCTAssertEqual(revealedKey, "sk-or-bridge-test")
        XCTAssertTrue(emptySaveThrew)
        XCTAssertEqual(clearedStatus, openRouterInitialStatus)
        if openRouterInitialStatus == .notSet {
            XCTAssertFalse(openRouterDetected)
            XCTAssertEqual(openRouterSnapshot.errorCategory, .notLoggedIn)
        }
    }

    @MainActor
    func testRefreshBatchRoundTripsThroughTheEngine() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests.RustBatch.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        RustEngine.prepare()
        _ = await RustEngine.call(["method": "configure", "params": ["home": home.path, "appData": home.path]])
        func restore() async {
            try? FileManager.default.removeItem(at: home)
            _ = await RustEngine.call(["method": "configure", "params": [
                "home": FileManager.default.homeDirectoryForCurrentUser.path,
                "appData": FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("QuotaBar").path
            ]])
        }

        let response: RustEngine.BatchResponse
        do {
            response = try await RustEngine.refreshBatch(
                items: [RustEngine.BatchItem(providerID: "devin")],
                scope: .panelAccounting,
                perProviderTimeoutSeconds: 30,
                batchBudgetSeconds: 60
            )
        } catch {
            await restore()
            throw error
        }
        await restore()
        let snapshot = try XCTUnwrap(response.snapshots["devin"])
        XCTAssertEqual(snapshot.providerID, "devin")
        // A fold-only batch deliberately does not read live credentials or call the provider API;
        // an empty home yields a usable, empty local snapshot rather than a login error.
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertTrue(response.errors.isEmpty)
    }

    @MainActor
    func testCodexResetClaimServiceUsesTheEngineForItsCredentiallessPath() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests.ResetClaim.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        RustEngine.prepare()
        _ = await RustEngine.call(["method": "configure", "params": ["home": home.path, "appData": home.path]])
        func restore() async {
            try? FileManager.default.removeItem(at: home)
            _ = await RustEngine.call(["method": "configure", "params": [
                "home": FileManager.default.homeDirectoryForCurrentUser.path,
                "appData": FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("QuotaBar").path
            ]])
        }

        var refreshes = 0
        let service = CodexResetClaimService(
            providerID: "codex",
            engineConfig: [
                "candidateAuthHomes": [home.path],
                "allowsKeychainFallback": false
            ],
            refreshAfterClaim: { refreshes += 1 }
        )
        let credits = await service.availableCredits()
        let outcome = await service.claim(
            creditExpiringAt: Date(timeIntervalSince1970: 1_800_000_000),
            redeemRequestID: "bridge-test"
        )
        await restore()

        XCTAssertNil(credits, "a credentialless account has no live credit list")
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(refreshes, 0, "a failed claim must not refresh the dashboard")
    }

    func testNativeSQLiteAccessorUsesTheInProcessEngine() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests.NativeSQLite.\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        let sqlite = NativeSQLiteAccessor()
        try sqlite.execute(
            path: path,
            sql: "CREATE TABLE sample (value TEXT); INSERT INTO sample VALUES ('hello');"
        )
        XCTAssertEqual(try sqlite.queryValue(path: path, sql: "SELECT value FROM sample;"), "hello")
        XCTAssertNil(
            try sqlite.queryValue(path: path + ".missing", sql: "SELECT 1;"),
            "a missing database is an absent source, and the native path must not create it"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".missing"))
    }

    func testUnknownMethodsFailLoudly() async {
        RustEngine.prepare()
        let reply = await RustEngine.call(["method": "definitely-not-a-method"])
        guard case .failure(let error) = reply else { return XCTFail("expected a failure") }
        XCTAssertEqual(error.localizedDescription, "unknown method: definitely-not-a-method")
    }
}

import XCTest
import os
@testable import QuotaBar

final class AntigravityProviderTests: XCTestCase {

    // MARK: - Helpers

    func testCacheIdentityUsesStableRefreshCredentialFingerprint() {
        let first = AntigravityAuthStore.cacheIdentityKey(for: AntigravityKeychainToken(
            accessToken: "access-old",
            refreshToken: "refresh-account-a",
            expiry: nil
        ))
        let rotated = AntigravityAuthStore.cacheIdentityKey(for: AntigravityKeychainToken(
            accessToken: "access-new",
            refreshToken: "refresh-account-a",
            expiry: nil
        ))
        let switched = AntigravityAuthStore.cacheIdentityKey(for: AntigravityKeychainToken(
            accessToken: "access-new",
            refreshToken: "refresh-account-b",
            expiry: nil
        ))

        XCTAssertEqual(first, rotated, "access-token refresh must not look like an account switch")
        XCTAssertNotEqual(first, switched)
        XCTAssertFalse(first?.contains("refresh-account-a") ?? true, "the stamp must not expose the credential")
    }

    private func used(_ line: MetricLine?) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _, _)? = line else { return nil }
        return used
    }

    private func resetsAt(_ line: MetricLine?) -> Date? {
        guard case .progress(_, _, _, _, let resetsAt, _, _, _)? = line else { return nil }
        return resetsAt
    }

    func testGoogleRefreshFormEncodesReservedCharactersInRequestBody() async throws {
        let http = FakeHTTPClient(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"access_token":"new-token","expires_in":3600}"#.utf8)
        ))
        let client = AntigravityUsageClient(lsHTTP: http, http: http)

        _ = try await client.refreshGoogleToken("refresh token&=+/?%")

        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers["Content-Type"], "application/x-www-form-urlencoded")
        XCTAssertEqual(
            String(data: try XCTUnwrap(request.body), encoding: .utf8),
            "client_id=\(AntigravityUsageClient.googleClientID)" +
                "&client_secret=\(AntigravityUsageClient.googleClientSecret)" +
                "&refresh_token=refresh%20token%26%3D%2B%2F%3F%25" +
                "&grant_type=refresh_token"
        )
    }

    // MARK: - Mapper: pooling

    func testBuildLinesPoolsAndOrders() {
        let configs = [
            AntigravityModelConfig(label: "Gemini 3 Pro (High)", modelID: "a", remainingFraction: 0.8, resetTime: nil),
            AntigravityModelConfig(label: "Gemini 3 Pro (Low)", modelID: "b", remainingFraction: 0.5, resetTime: nil),
            AntigravityModelConfig(label: "Gemini 3.5 Flash (Medium)", modelID: "c", remainingFraction: 1.0, resetTime: nil),
            AntigravityModelConfig(label: "Claude Sonnet 4.6 (Thinking)", modelID: "d", remainingFraction: 0.3, resetTime: nil),
            AntigravityModelConfig(label: "GPT-OSS 120B (Medium)", modelID: "e", remainingFraction: 0.9, resetTime: nil)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)

        // Pro and Flash share one pool since Antigravity's 2026-05-19 quota merge, so all Gemini
        // models collapse into a single "Session" meter (worst fraction wins across the whole pool).
        XCTAssertEqual(lines.map(\.label), ["Session", "Claude"])
        XCTAssertEqual(used(lines[0]) ?? -1, 50, accuracy: 0.0001)  // worst Gemini fraction (Pro Low 0.5) -> 50% used
        XCTAssertEqual(used(lines[1]) ?? -1, 70, accuracy: 0.0001)  // worst non-Gemini (Claude 0.3) -> 70% used
    }

    func testBuildLinesDedupKeepsWorstFractionAndItsReset() {
        let earlier = Date(timeIntervalSince1970: 1_000)
        let later = Date(timeIntervalSince1970: 2_000)
        let configs = [
            AntigravityModelConfig(label: "Gemini 3 Pro (High)", modelID: "a", remainingFraction: 0.9, resetTime: later),
            AntigravityModelConfig(label: "Gemini 3 Pro (Low)", modelID: "b", remainingFraction: 0.2, resetTime: earlier)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(used(lines[0]) ?? -1, 80, accuracy: 0.0001) // worst fraction 0.2
        XCTAssertEqual(resetsAt(lines[0]), earlier)     // reset of the kept (worst) entry
    }

    func testBuildLinesDropsBlacklistedAndEmptyLabels() {
        let configs = [
            AntigravityModelConfig(label: "Gemini 2.5 Pro", modelID: "MODEL_GOOGLE_GEMINI_2_5_PRO", remainingFraction: 1, resetTime: nil),
            AntigravityModelConfig(label: "   ", modelID: "x", remainingFraction: 1, resetTime: nil),
            AntigravityModelConfig(label: "Gemini 3.1 Pro (High)", modelID: "ok", remainingFraction: 0.6, resetTime: nil)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)
        XCTAssertEqual(lines.map(\.label), ["Session"])
        XCTAssertEqual(used(lines[0]) ?? -1, 40, accuracy: 0.0001)
    }

    func testBuildLinesClampsOutOfRangeFractions() {
        let configs = [
            AntigravityModelConfig(label: "Gemini 3 Pro", modelID: "a", remainingFraction: 1.5, resetTime: nil),
            AntigravityModelConfig(label: "Claude Opus", modelID: "b", remainingFraction: -0.2, resetTime: nil)
        ]
        let lines = AntigravityUsageMapper.buildLines(configs)
        XCTAssertEqual(used(lines.first { $0.label == "Session" }), 0)   // clamped to full
        XCTAssertEqual(used(lines.first { $0.label == "Claude" }), 100)  // clamped to empty
    }

    func testPoolLabelClassification() {
        // Pro and Flash merged into one shared Gemini pool (2026-05-19 quota restructure), shown as
        // the "Session" meter.
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini 3.1 Pro"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini 3.5 Flash"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini 3.1 Flash Lite"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Claude Opus 4.6"), "Claude")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("GPT-OSS 120B"), "Claude")
        // Any Gemini model must stay in the Gemini pool, never Claude.
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("Gemini Ultra"), "Session")
        XCTAssertEqual(AntigravityUsageMapper.poolLabel("gemini-3"), "Session")
    }

    func testNormalizeLabelStripsTrailingParenthetical() {
        XCTAssertEqual(AntigravityUsageMapper.normalizeLabel("Gemini 3 Pro (High)"), "Gemini 3 Pro")
        XCTAssertEqual(AntigravityUsageMapper.normalizeLabel("Claude Sonnet 4.6"), "Claude Sonnet 4.6")
    }

    // MARK: - Mapper: plan normalization

    func testFormatPlan() {
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Google AI Pro"), "Pro")
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Google AI Ultra"), "Ultra")
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Gemini Code Assist in Google One AI Pro"), "Pro")
        XCTAssertEqual(AntigravityUsageMapper.formatPlan("Gemini Code Assist"), "Gemini Code Assist")
        XCTAssertNil(AntigravityUsageMapper.formatPlan("   "))
        XCTAssertNil(AntigravityUsageMapper.formatPlan(nil))
    }

    // MARK: - Mapper: response parsing

    func testParseUserStatusPrefersUserTier() {
        let json = """
        {"userStatus":{"userTier":{"name":"Google AI Pro"},
        "planStatus":{"planInfo":{"planName":"Pro"}},
        "cascadeModelConfigData":{"clientModelConfigs":[
          {"label":"Gemini 3.1 Pro (High)","modelOrAlias":{"model":"MODEL_PLACEHOLDER_M16"},
           "quotaInfo":{"remainingFraction":0.5,"resetTime":"2026-06-26T09:37:05Z"}},
          {"label":"Claude Sonnet 4.6 (Thinking)","modelOrAlias":{"model":"MODEL_PLACEHOLDER_M35"},
           "quotaInfo":{"remainingFraction":1,"resetTime":"2026-06-26T09:47:54Z"}}
        ]}}}
        """
        let parsed = AntigravityUsageMapper.parseUserStatus(Data(json.utf8))
        XCTAssertEqual(parsed?.plan, "Pro")
        let lines = AntigravityUsageMapper.buildLines(parsed?.configs ?? [])
        XCTAssertEqual(lines.map(\.label), ["Session", "Claude"])
        XCTAssertEqual(used(lines[0]) ?? -1, 50, accuracy: 0.0001)
        XCTAssertEqual(used(lines[1]) ?? -1, 0, accuracy: 0.0001)
        XCTAssertNotNil(resetsAt(lines[0]))
    }

    func testParseUserStatusReturnsNilWithoutUserStatus() {
        XCTAssertNil(AntigravityUsageMapper.parseUserStatus(Data("{}".utf8)))
    }

    func testParseCloudCodeModelsDropsInternalAndEmptyLabel() {
        let json = """
        {"models":{
          "a":{"model":"MODEL_OK","displayName":"Gemini 3.1 Pro (High)","quotaInfo":{"remainingFraction":1}},
          "b":{"model":"MODEL_CHAT_23310","displayName":"chat_23310","isInternal":true,"quotaInfo":{"remainingFraction":1}},
          "c":{"model":"MODEL_GOOGLE_GEMINI_2_5_PRO","displayName":"Gemini 2.5 Pro","quotaInfo":{"remainingFraction":1}},
          "d":{"model":"MODEL_EMPTY","displayName":"","quotaInfo":{"remainingFraction":1}}
        }}
        """
        let configs = AntigravityUsageMapper.parseCloudCodeModels(Data(json.utf8))
        // isInternal (b) and empty-displayName (d) dropped at parse; blacklist (c) survives to buildLines.
        XCTAssertEqual(configs.count, 2)
        let lines = AntigravityUsageMapper.buildLines(configs)
        XCTAssertEqual(lines.map(\.label), ["Session"])  // c filtered by blacklist
    }

    func testParseCloudCodeModelsTreatsMissingQuotaAsDepleted() {
        let json = """
        {"models":{"a":{"model":"MODEL_OK","displayName":"Gemini 3.1 Pro (High)"}}}
        """
        let lines = AntigravityUsageMapper.buildLines(AntigravityUsageMapper.parseCloudCodeModels(Data(json.utf8)))
        XCTAssertEqual(used(lines.first), 100)  // no quotaInfo -> fully used
    }

    func testParseLoadCodeAssistPlan() {
        let json = """
        {"currentTier":{"name":"Gemini Code Assist"},"paidTier":{"name":"Gemini Code Assist in Google One AI Pro"}}
        """
        XCTAssertEqual(AntigravityUsageMapper.parseLoadCodeAssistPlan(Data(json.utf8)), "Pro")
    }

    func testParseQuotaBuckets() {
        let json = """
        {"buckets":[{"modelId":"gemini-3-pro-preview","remainingFraction":0.5,"resetTime":"2026-06-27T04:44:01Z"},
                    {"modelId":"gemini-3-flash-preview","remainingFraction":1}]}
        """
        let lines = AntigravityUsageMapper.buildLines(AntigravityUsageMapper.parseQuotaBuckets(Data(json.utf8)))
        // Pro and Flash buckets pool into the one "Session" meter; the worst fraction (0.5) wins.
        XCTAssertEqual(lines.map(\.label), ["Session"])
        XCTAssertEqual(used(lines[0]) ?? -1, 50, accuracy: 0.0001)
    }

    // MARK: - Language server discovery (pure parsing)

    func testExtractFlagBothForms() {
        let command = "/bin/language_server --csrf_token ABC-123 --extension_server_port=42 --foo"
        XCTAssertEqual(LanguageServerDiscovery.extractFlag(command: command, flag: "--csrf_token"), "ABC-123")
        XCTAssertEqual(LanguageServerDiscovery.extractFlag(command: command, flag: "--extension_server_port"), "42")
        XCTAssertNil(LanguageServerDiscovery.extractFlag(command: command, flag: "--missing"))
    }

    func testParseListeningPorts() {
        let lsof = """
        COMMAND    PID   USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        language_ 4276 rebers    6u  IPv4 0xb01a07fcc634a8e1      0t0  TCP 127.0.0.1:52168 (LISTEN)
        language_ 4276 rebers    7u  IPv4 0x7eb2d525b7317601      0t0  TCP 127.0.0.1:52169 (LISTEN)
        """
        XCTAssertEqual(LanguageServerDiscovery.parseListeningPorts(lsof), [52168, 52169])
    }

    func testMarkerRankExactFlagBeatsPathSubstring() {
        let withFlag = "/x/language_server --app_data_dir antigravity --csrf_token z"
        XCTAssertEqual(LanguageServerDiscovery.markerRank(command: withFlag, markersLower: ["antigravity"]), 0)

        let pathOnly = "/opt/antigravity/bin/language_server --standalone"
        XCTAssertEqual(LanguageServerDiscovery.markerRank(command: pathOnly, markersLower: ["antigravity"]), 1)

        let mismatch = "/x/language_server --app_data_dir windsurf"
        XCTAssertNil(LanguageServerDiscovery.markerRank(command: mismatch, markersLower: ["antigravity"]))

        XCTAssertEqual(LanguageServerDiscovery.markerRank(command: "anything", markersLower: []), 0)
    }

    func testCommandMatchesProcess() {
        let ls = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone"
        XCTAssertTrue(LanguageServerDiscovery.commandMatchesProcess(command: ls, processNameLower: "language_server"))
        let agy = "/Users/x/.local/bin/agy"
        XCTAssertTrue(LanguageServerDiscovery.commandMatchesProcess(command: agy, processNameLower: "agy"))
        XCTAssertFalse(LanguageServerDiscovery.commandMatchesProcess(command: ls, processNameLower: "agy"))
    }

    func testRankedCandidatesFindsLanguageServer() {
        let ps = """
        4221 /Applications/Antigravity.app/Contents/MacOS/Antigravity
        4276 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --csrf_token tok --app_data_dir antigravity
        4278 /Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer) --type=renderer
        """
        let options = LanguageServerDiscovery.Options(
            processName: "language_server",
            markers: ["antigravity", "antigravity-ide"],
            csrfFlag: "--csrf_token",
            portFlag: "--extension_server_port"
        )
        let candidates = LanguageServerDiscovery.rankedCandidates(psOutput: ps, options: options)
        XCTAssertEqual(candidates.map(\.pid), [4276])
    }

    // MARK: - Keychain token extraction

    func testExtractTokenFromGoKeyringWrappedJSON() {
        let inner = """
        {"token":{"access_token":"ya29.test","refresh_token":"1//refresh","expiry":"2099-01-01T00:00:00Z","token_type":"Bearer"},"auth_method":"consumer"}
        """
        let wrapped = "go-keyring-base64:" + Data(inner.utf8).base64EncodedString()
        let token = AntigravityAuthStore.extractToken(fromKeychainRaw: wrapped)
        XCTAssertEqual(token?.accessToken, "ya29.test")
        XCTAssertEqual(token?.refreshToken, "1//refresh")
        XCTAssertEqual(token?.expiry, OpenUsageISO8601.date(from: "2099-01-01T00:00:00Z"))
    }

    func testExtractTokenFromRawJSONAndBearerAndPlain() {
        let plainJSON = #"{"access_token":"abc","refresh_token":"r"}"#
        XCTAssertEqual(AntigravityAuthStore.extractToken(fromKeychainRaw: plainJSON)?.accessToken, "abc")
        XCTAssertEqual(AntigravityAuthStore.extractToken(fromKeychainRaw: "Bearer xyz")?.accessToken, "xyz")
        XCTAssertEqual(AntigravityAuthStore.extractToken(fromKeychainRaw: "rawtoken")?.accessToken, "rawtoken")
    }

    func testLoadCachedTokenAppliesRefreshBuffer() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let raw = "go-keyring-base64:" + Data(#"{"token":{"refresh_token":"refresh"}}"#.utf8).base64EncodedString()
        let source = AntigravityKeychainToken(accessToken: nil, refreshToken: "refresh", expiry: nil)
        func store() -> AntigravityAuthStore {
            AntigravityAuthStore(keychain: FakeKeychain(raw), files: FakeFiles(), now: { now })
        }
        func write(_ store: AntigravityAuthStore, expiresInSeconds: Double) throws {
            XCTAssertTrue(try store.cacheToken(
                "ya29.cached",
                expiresIn: expiresInSeconds,
                matching: source
            ))
        }
        let nearExpiry = store()
        try write(nearExpiry, expiresInSeconds: 30)
        // Within the 60s refresh buffer -> treated as expired (avoids a near-certain 401 + extra refresh).
        XCTAssertNil(nearExpiry.loadCachedToken(matching: source))
        let fresh = store()
        try write(fresh, expiresInSeconds: 7200)
        XCTAssertEqual(fresh.loadCachedToken(matching: source), "ya29.cached")
    }

    func testSuccessfulTokenCacheSurvivesNewManualActionWhenKeychainSourceMatches() async throws {
        let permissionKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(permissionKey)
        defer { KeychainPermissionGate.shared.reset(permissionKey) }
        let raw = "go-keyring-base64:" + Data(#"{"token":{"access_token":"old-access","refresh_token":"old-refresh"}}"#.utf8).base64EncodedString()
        let source = AntigravityKeychainToken(accessToken: "old-access", refreshToken: "old-refresh", expiry: nil)
        let files = FakeFiles()
        let store = AntigravityAuthStore(keychain: FakeKeychain(raw), files: files)
        let olderActionID = KeychainPermissionGate.shared.beginManualAction()
        let saveStarted = DispatchSemaphore(value: 0)
        let releaseSave = DispatchSemaphore(value: 0)
        defer { releaseSave.signal() }
        let save = Task.detached {
            try await ProviderRefreshContext.$isManual.withValue(true) {
                try await ProviderRefreshContext.$manualActionID.withValue(olderActionID) {
                    saveStarted.signal()
                    _ = releaseSave.wait(timeout: .now() + 5)
                    return try store.cacheToken("ya29.rotated", expiresIn: 3_600, matching: source)
                }
            }
        }

        XCTAssertEqual(saveStarted.wait(timeout: .now() + 2), .success)
        _ = KeychainPermissionGate.shared.beginManualAction()
        releaseSave.signal()

        let didSave = try await save.value
        XCTAssertTrue(didSave)
        XCTAssertEqual(store.loadCachedToken(matching: source), "ya29.rotated")
    }

    func testLoadKeychainTokenThroughStore() throws {
        let inner = #"{"token":{"access_token":"ya29.kc","refresh_token":"1//r"}}"#
        let wrapped = "go-keyring-base64:" + Data(inner.utf8).base64EncodedString()
        let store = AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: FakeFiles())
        let token = try store.loadKeychainToken()
        XCTAssertEqual(token?.accessToken, "ya29.kc")
        XCTAssertEqual(token?.refreshToken, "1//r")
    }

    func testKeychainCancellationStaysCancellationAndDoesNotLogCredentialFailure() throws {
        let key = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(key)
        defer { KeychainPermissionGate.shared.reset(key) }
        let store = AntigravityAuthStore(keychain: CancellationKeychain(), files: FakeFiles())

        let (error, logs) = try captureAntigravityAuthStoreLogs {
            _ = try store.loadKeychainToken()
        }

        XCTAssertTrue(error is CancellationError)
        XCTAssertFalse(logs.contains("keychain credential read failed"), logs)
        XCTAssertFalse(logs.contains("[ERROR] [auth:antigravity]"), logs)
    }

    func testRememberedKeychainPermissionDoesNotRepeatAuthInfoLog() throws {
        let key = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(key)
        defer { KeychainPermissionGate.shared.reset(key) }
        let keychain = InteractionRequiredKeychain()
        let store = AntigravityAuthStore(keychain: keychain, files: FakeFiles())

        let (_, logs) = try captureAntigravityAuthStoreLogs {
            for _ in 0..<3 { _ = try? store.loadKeychainToken() }
        }

        XCTAssertEqual(keychain.readCount, 1, "the blocked item must be answered from the shared gate")
        XCTAssertFalse(logs.contains("keychain read needs user interaction"), logs)
        XCTAssertFalse(logs.contains("use Refresh Now to grant it"), logs)
    }

    @MainActor
    func testHasLocalCredentialsDetectsRunningLanguageServerOrAgyWithoutCloudCalls() async {
        let commands = [
            "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --csrf_token tok --app_data_dir antigravity",
            "/Users/tester/.local/bin/agy --serve"
        ]

        for command in commands {
            let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
            let provider = AntigravityProvider(
                quotaSource: .legacyTestFixture,
                authStore: AntigravityAuthStore(keychain: FakeKeychain(nil), files: FakeFiles()),
                usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
                discovery: LanguageServerDiscovery(processRunner: LocalCredentialProcessRunner(command: command)),
                dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
                quotaAccess: .ownerBuild
            )

            let detected = await provider.hasLocalCredentials()

            XCTAssertTrue(detected, "a discovered local server should count: \(command)")
            XCTAssertTrue(http.requests.isEmpty, "local detection must not call loopback or Google endpoints")
        }
    }

    /// Production quota comes only from the native app: a `language_server` binary outside the app
    /// bundle (a T3/agy copy) is never the app, and a closed app with no saved sign-in yields no
    /// quota, no endpoint calls, no credential-file lookup — only the sign-in message.
    @MainActor
    func testNativeSourceIgnoresNonNativeProcessesAndAppClosed() async {
        for command in [
            "/Users/tester/.local/bin/language_server --csrf_token tok --extension_server_port 45000",
            "/usr/local/bin/agy --serve"
        ] {
            let fileLookups = OSAllocatedUnfairLock(initialState: 0)
            let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
            let provider = AntigravityProvider(
                authStore: AntigravityAuthStore(
                    keychain: FakeKeychain(nil),
                    files: FakeFiles(),
                    fileCredentialPaths: {
                        fileLookups.withLock { $0 += 1 }
                        return []
                    }
                ),
                usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
                discovery: LanguageServerDiscovery(processRunner: LocalCredentialProcessRunner(command: command)),
                dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
                quotaAccess: .ownerBuild
            )
            let detected = await provider.hasLocalCredentials()
            XCTAssertFalse(detected, "a non-native process is not the app: \(command)")
            let snapshot = await provider.refresh()
            XCTAssertTrue(http.requests.isEmpty, "native mode must not call loopback or Google endpoints")
            XCTAssertEqual(fileLookups.withLock { $0 }, 0, "native mode never reads T3 credential files")
            let text = snapshot.lines.compactMap { line -> String? in
                guard case .badge(_, let text, _, _) = line else { return nil }
                return text
            }.first
            XCTAssertTrue(text?.contains("Sign in to Antigravity once") == true,
                          "closed app asks for a one-time sign-in: \(String(describing: text))")
        }
    }

    /// A closed app still reads quota through the app's saved macOS sign-in: loadCodeAssist resolves
    /// the project (with the Antigravity client metadata), the summary is asked for that project,
    /// and no loopback server or credential file is ever consulted.
    @MainActor
    func testNativeSavedSignInSuppliesQuotaWhileAppClosed() async {
        let fileLookups = OSAllocatedUnfairLock(initialState: 0)
        let routing = RoutingHTTPClient { request in
            switch request.url.path {
            case AntigravityUsageClient.loadCodeAssistPath:
                let requestBody = String(decoding: request.body ?? Data(), as: UTF8.self)
                XCTAssertTrue(requestBody.contains(#""ideType":"ANTIGRAVITY""#), "loadCodeAssist carries the Antigravity client metadata")
                XCTAssertTrue(requestBody.contains(#""pluginType":"GEMINI""#))
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"paidTier":{"name":"Pro"},"cloudaicompanionProject":"proj-1"}"#.utf8)
                )
            case AntigravityUsageClient.quotaSummaryPath:
                let requestBody = String(decoding: request.body ?? Data(), as: UTF8.self)
                XCTAssertTrue(requestBody.contains(#""project":"proj-1""#), "the summary is asked for the app's project")
                let body = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8},{"bucketId":"gemini-weekly","remainingFraction":0.6}]}]}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let provider = AntigravityProvider(
            authStore: AntigravityAuthStore(
                keychain: FakeKeychain(#"{"token":{"access_token":"ya29.kc","expiry":"2099-01-01T00:00:00Z","refresh_token":"1//r"}}"#),
                files: FakeFiles(),
                fileCredentialPaths: {
                    fileLookups.withLock { $0 += 1 }
                    return []
                }
            ),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )
        let detected = await provider.hasLocalCredentials()
        XCTAssertTrue(detected, "a saved sign-in counts as local credentials")
        let snapshot = await provider.refresh()
        XCTAssertTrue(
            routing.requests.allSatisfy { $0.url.host != "127.0.0.1" },
            "the saved-sign-in path never queries a loopback server"
        )
        XCTAssertEqual(fileLookups.withLock { $0 }, 0, "native mode never reads T3 credential files")
        XCTAssertEqual(snapshot.plan, "Pro")
        let usedPercents = snapshot.lines.compactMap { line -> Double? in
            guard case .progress(_, let used, _, _, _, _, _, _) = line else { return nil }
            return used
        }.sorted()
        XCTAssertEqual(usedPercents.count, 2, "Session and Weekly meters both render")
        XCTAssertEqual(usedPercents[0], 20, accuracy: 0.0001, "Session 20% used")
        XCTAssertEqual(usedPercents[1], 40, accuracy: 0.0001, "Weekly 40% used")
    }

    /// macOS can refuse the saved-sign-in read without a grant: the card reports the actionable
    /// permission error instead of silently trying credential files or endpoints.
    @MainActor
    func testNativeDeniedKeychainPermissionReportsActionableError() async {
        // The shared gate remembers the silent refusal; restore it so later fixtures read normally.
        let permissionKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        defer { KeychainPermissionGate.shared.reset(permissionKey) }
        let fileLookups = OSAllocatedUnfairLock(initialState: 0)
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
        let provider = AntigravityProvider(
            authStore: AntigravityAuthStore(
                keychain: InteractionRequiredKeychain(),
                files: FakeFiles(),
                fileCredentialPaths: {
                    fileLookups.withLock { $0 += 1 }
                    return []
                }
            ),
            usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory?.rawValue, "credential_access")
        XCTAssertTrue(http.requests.isEmpty, "a denied read must not fire endpoints")
        XCTAssertEqual(fileLookups.withLock { $0 }, 0)
        let text = snapshot.lines.compactMap { line -> String? in
            guard case .badge(_, let text, _, _) = line else { return nil }
            return text
        }.first
        XCTAssertTrue(text?.contains("Allow QuotaBar to read Antigravity's saved sign-in") == true,
                      "the error tells the user how to grant: \(String(describing: text))")
    }

    /// A manual grant authorizes the read + OAuth refresh only: the follow-up silent revalidation is
    /// refused, so the renewed token serves this refresh without touching the derived-token cache.
    @MainActor
    func testManualRefreshUsesRenewedSignInWithoutCachingWhenRevalidationIsRefused() async {
        let permissionKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(permissionKey)
        defer { KeychainPermissionGate.shared.reset(permissionKey) }
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"access_token":"ya29.renewed","expires_in":3600}"#.utf8)
                )
            }
            switch request.url.path {
            case AntigravityUsageClient.loadCodeAssistPath:
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"paidTier":{"name":"Pro"},"cloudaicompanionProject":"proj-1"}"#.utf8)
                )
            case AntigravityUsageClient.quotaSummaryPath:
                let body = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8},{"bucketId":"gemini-weekly","remainingFraction":0.6}]}]}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let files = FakeFiles()
        let provider = AntigravityProvider(
            authStore: AntigravityAuthStore(
                keychain: InteractiveReadOnlyKeychain(#"{"token":{"access_token":"ya29.dead","expiry":"2000-01-01T00:00:00Z","refresh_token":"1//r"}}"#),
                files: files
            ),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )
        let snapshot = await ProviderRefreshContext.$isManual.withValue(true) {
            await provider.refresh()
        }
        let usedPercents = snapshot.lines.compactMap { line -> Double? in
            guard case .progress(_, let used, _, _, _, _, _, _) = line else { return nil }
            return used
        }.sorted()
        XCTAssertEqual(usedPercents.count, 2, "the renewed sign-in still renders real meters")
        XCTAssertEqual(files.files[AntigravityAuthStore.cachePath], nil,
                       "a refused silent re-read must not write the derived cache")
    }

    /// The native app's own language_server answers the quota summary on its discovered port; the
    /// saved sign-in is never consulted while the app itself can speak.
    @MainActor
    func testNativeAppLanguageServerSuppliesQuota() async {
        let command = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --csrf_token tok --extension_server_port 45000"
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("RetrieveUserQuotaSummary") {
                let body = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8}]}]}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            authStore: AntigravityAuthStore(
                keychain: FakeKeychain(#"{"token":{"access_token":"ya29.kc","expiry":"2099-01-01T00:00:00Z","refresh_token":"1//r"}}"#),
                files: FakeFiles()
            ),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: LocalCredentialProcessRunner(command: command)),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )
        let detected = await provider.hasLocalCredentials()
        XCTAssertTrue(detected)
        let snapshot = await provider.refresh()
        XCTAssertFalse(routing.requests.isEmpty, "the native server must be queried")
        XCTAssertTrue(
            routing.requests.allSatisfy { $0.url.host == "127.0.0.1" },
            "a live app answers locally; the saved sign-in is not called"
        )
        XCTAssertFalse(snapshot.lines.isEmpty, "the native summary must render real meters")
    }

    @MainActor
    func testHasLocalCredentialsReadsProcessTableOnceForBothStrategies() async {
        let psCalls = Counter()
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: FakeKeychain(nil), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
            discovery: LanguageServerDiscovery(processRunner: CountingProcessRunner(psCalls: psCalls)),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let detected = await provider.hasLocalCredentials()
        XCTAssertFalse(detected)
        XCTAssertEqual(psCalls.next(), 1, "credential discovery reuses one process-table snapshot")
    }

    @MainActor
    func testQuotaRefreshReadsTheProcessTableOnceForBothLocalStrategies() async {
        let psCalls = Counter()
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: FakeKeychain(nil), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
            discovery: LanguageServerDiscovery(processRunner: CountingProcessRunner(psCalls: psCalls)),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        _ = await provider.refresh()

        XCTAssertEqual(psCalls.next(), 1, "the app and agy matching strategies share one process-table snapshot")
        XCTAssertTrue(http.requests.isEmpty, "a signed-out provider should not issue quota requests")
    }

    @MainActor
    func testCancelledKeychainProbeDoesNotCountAsCredentials() async {
        let key = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(key)
        defer { KeychainPermissionGate.shared.reset(key) }
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: CancellationKeychain(), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let detected = await provider.hasLocalCredentials()
        XCTAssertFalse(detected)
    }

    // MARK: - Provider integration (Cloud Code path, no language server)

    /// A provider on the Cloud Code path (no language server), signed in via a wrapped keychain
    /// token. Pass `keychainExpiry: nil` for a signed-out provider (empty keychain).
    @MainActor
    private func makeCloudCodeProvider(
        routing: RoutingHTTPClient,
        keychainExpiry: String? = "2099-01-01T00:00:00Z",
        refreshToken: String? = "1//r"
    ) -> AntigravityProvider {
        let wrapped = keychainExpiry.map { expiry in
            var token: [String: Any] = ["access_token": "ya29.kc", "expiry": expiry]
            if let refreshToken { token["refresh_token"] = refreshToken }
            let json = (try? JSONSerialization.data(withJSONObject: ["token": token], options: [.sortedKeys])) ?? Data()
            return "go-keyring-base64:" + json.base64EncodedString()
        }
        return AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )
    }

    @MainActor
    func testRefreshUsesCloudCodeWhenNoLanguageServer() async {
        let modelsJSON = """
        {"models":{
          "p":{"model":"MODEL_P","displayName":"Gemini 3.1 Pro (High)","quotaInfo":{"remainingFraction":0.4,"resetTime":"2026-06-26T09:37:05Z"}},
          "f":{"model":"MODEL_F","displayName":"Gemini 3.5 Flash (Low)","quotaInfo":{"remainingFraction":1,"resetTime":"2026-06-26T09:37:05Z"}},
          "c":{"model":"MODEL_C","displayName":"Claude Opus 4.6 (Thinking)","quotaInfo":{"remainingFraction":0.7,"resetTime":"2026-06-26T09:44:00Z"}}
        }}
        """
        let planJSON = #"{"paidTier":{"name":"Google AI Pro"}}"#
        let codeAssistCalls = Counter()

        let routing = RoutingHTTPClient { request in
            let path = request.url.path
            // Builds without the summary RPC 404 it — this test also covers summary-404 → legacy.
            if path.contains("retrieveUserQuotaSummary") {
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            if path.contains("fetchAvailableModels") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(modelsJSON.utf8))
            }
            if path.contains("loadCodeAssist") {
                _ = codeAssistCalls.next()
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(planJSON.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }

        let provider = makeCloudCodeProvider(routing: routing)

        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.plan, "Pro")
        // Legacy per-model data merges into the two pool meters (worst fraction per pool).
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Claude"])
        XCTAssertEqual(used(snapshot.lines[0]) ?? -1, 60, accuracy: 0.0001)
        XCTAssertEqual(used(snapshot.lines[1]) ?? -1, 30, accuracy: 0.0001)
        XCTAssertEqual(
            codeAssistCalls.next(),
            1,
            "summary fallback should reuse the concurrently started plan/project request"
        )
    }

    @MainActor
    func testQuotaSummaryAndPlanLookupRunConcurrently() async {
        let http = AntigravityPlanConcurrencyHTTPClient()
        let wrapped = #"{"token":{"access_token":"ya29.kc","expiry":"2099-01-01T00:00:00Z","refresh_token":"1//r"}}"#
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: http, http: http),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let refresh = Task { await provider.refresh() }
        let planStartedBeforeSummaryFinished = await http.waitForPlanStart(timeout: .seconds(2))
        await http.releaseSummary()
        let snapshot = await refresh.value

        XCTAssertTrue(planStartedBeforeSummaryFinished, "plan lookup should overlap the quota summary request")
        XCTAssertEqual(snapshot.plan, "Pro")
    }

    @MainActor
    func testRefreshErrorsWhenNothingAvailable() async {
        let routing = RoutingHTTPClient { _ in HTTPResponse(statusCode: 500, headers: [:], body: Data()) }
        let provider = makeCloudCodeProvider(routing: routing, keychainExpiry: nil)
        let snapshot = await provider.refresh()
        XCTAssertTrue(snapshot.lines.contains { $0.isError })
        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
    }

    @MainActor
    func testRefreshReportsUnavailableWhenSignedInButCloudCodeDown() async {
        // Valid keychain token, but every Cloud Code endpoint is down. A signed-in user should see a
        // transient failure (.network), not "not signed in" (.notLoggedIn).
        let routing = RoutingHTTPClient { _ in HTTPResponse(statusCode: 503, headers: [:], body: Data()) }
        let provider = makeCloudCodeProvider(routing: routing)
        let snapshot = await provider.refresh()
        XCTAssertTrue(snapshot.lines.contains { $0.isError })
        XCTAssertEqual(snapshot.errorCategory, .network)
    }

    @MainActor
    func testUnusableSuccessfulCloudCodeResponsesAreNotReportedAsNetworkOutages() async {
        let routing = RoutingHTTPClient { request in
            switch request.url.path {
            case AntigravityUsageClient.quotaSummaryPath:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            case AntigravityUsageClient.fetchModelsPath:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"models":{}}"#.utf8))
            case AntigravityUsageClient.loadCodeAssistPath:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"projectId":"p"}"#.utf8))
            case AntigravityUsageClient.retrieveQuotaPath:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"buckets":[]}"#.utf8))
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let provider = makeCloudCodeProvider(routing: routing)

        let snapshot = await provider.refresh()

        XCTAssertNotEqual(snapshot.errorCategory, .network)
        guard case .badge(_, let message, _, _)? = snapshot.lines.first else {
            return XCTFail("expected an unsupported quota endpoint message")
        }
        XCTAssertTrue(message.contains("supported usage endpoint"))
    }

    @MainActor
    func testCloudCode404FromOneTokenDoesNotHideTransientFailureFromAnother() async throws {
        let wrapped = #"{"token":{"access_token":"ya29.kc","expiry":"2099-01-01T00:00:00Z","refresh_token":"1//r"}}"#
        let files = FakeFiles()
        let authStore = AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: files)
        guard let source = try authStore.loadKeychainToken() else {
            return XCTFail("expected a keychain credential")
        }
        XCTAssertTrue(try authStore.cacheToken("ya29.cached", expiresIn: 3_600, matching: source))

        let routing = RoutingHTTPClient { request in
            let token = request.headers["Authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
            if token == "ya29.cached", request.url.path == AntigravityUsageClient.quotaSummaryPath {
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: authStore,
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let snapshot = await provider.refresh()
        let text = snapshot.lines.compactMap { line -> String? in
            guard case .badge(_, let text, _, _) = line else { return nil }
            return text
        }.first
        XCTAssertEqual(snapshot.errorCategory, .network)
        XCTAssertTrue(text?.contains("temporarily unavailable") == true)
        XCTAssertTrue(Set(routing.requests.compactMap { $0.headers["Authorization"] }).contains("Bearer ya29.kc"))
        XCTAssertTrue(Set(routing.requests.compactMap { $0.headers["Authorization"] }).contains("Bearer ya29.cached"))
    }

    @MainActor
    func testCloudCodeForbiddenTokenDoesNotPreventTryingAnotherCachedToken() async throws {
        let wrapped = #"{"token":{"access_token":"ya29.kc","expiry":"2099-01-01T00:00:00Z","refresh_token":"1//r"}}"#
        let files = FakeFiles()
        let authStore = AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: files)
        let source = try XCTUnwrap(authStore.loadKeychainToken())
        XCTAssertTrue(try authStore.cacheToken("ya29.cached", expiresIn: 3_600, matching: source))
        let routing = RoutingHTTPClient { request in
            let token = request.headers["Authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
            if request.url.path == AntigravityUsageClient.quotaSummaryPath {
                if token == "ya29.kc" { return HTTPResponse(statusCode: 403, headers: [:], body: Data()) }
                if token == "ya29.cached" {
                    let body = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8}]}]}"#
                    return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
                }
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: authStore,
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(used(snapshot.line(label: "Session")) ?? -1, 20, accuracy: 0.0001)
        let summaryTokens = routing.requests
            .filter { $0.url.path == AntigravityUsageClient.quotaSummaryPath }
            .compactMap { $0.headers["Authorization"] }
        XCTAssertTrue(summaryTokens.contains("Bearer ya29.kc"))
        XCTAssertTrue(summaryTokens.contains("Bearer ya29.cached"))
    }

    @MainActor
    func testRejectedDerivedTokenIsRemovedFromCache() async throws {
        let wrapped = #"{"token":{"access_token":"ya29.kc","expiry":"2099-01-01T00:00:00Z","refresh_token":"1//r"}}"#
        let files = FakeFiles()
        let authStore = AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: files)
        let source = try XCTUnwrap(authStore.loadKeychainToken())
        XCTAssertTrue(try authStore.cacheToken("ya29.cached", expiresIn: 3_600, matching: source))
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 401, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: authStore,
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        _ = await provider.refresh()

        XCTAssertNil(files.files[AntigravityAuthStore.cachePath])
    }

    @MainActor
    func testCloudCodeCancellationDoesNotTryAnotherBaseOrFallbackEndpoint() async {
        let routing = RoutingHTTPClient { _ in throw URLError(.cancelled) }
        let provider = makeCloudCodeProvider(routing: routing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .cancelled)
        let quotaRequests = routing.requests.filter { $0.url.path == AntigravityUsageClient.quotaSummaryPath }
        let planRequests = routing.requests.filter { $0.url.path == AntigravityUsageClient.loadCodeAssistPath }
        XCTAssertEqual(quotaRequests.count, 1, "cancellation must not retry the quota request: \(routing.requests.map { $0.url.absoluteString })")
        XCTAssertLessThanOrEqual(planRequests.count, 1, "the independent plan lookup must not retry")
        XCTAssertTrue(planRequests.allSatisfy { $0.url.host == "cloudcode-pa.googleapis.com" },
                      "the plan lookup prefers production")
        XCTAssertEqual(routing.requests.count, quotaRequests.count + planRequests.count,
                       "cancellation must stop before alternate hosts and legacy endpoints")
    }

    @MainActor
    func testCancellationDuringSuccessfulKeychainReadStopsCloudCodeRequests() async {
        let keychainKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(keychainKey)
        defer { KeychainPermissionGate.shared.reset(keychainKey) }

        let rawToken = "go-keyring-base64:" + Data(
            #"{"token":{"access_token":"ya29.kc","refresh_token":"1//r","expiry":"2099-01-01T00:00:00Z"}}"#.utf8
        ).base64EncodedString()
        let keychain = BlockingSuccessfulKeychain(value: rawToken)
        let routing = RoutingHTTPClient { request in
            XCTFail("Cloud Code must not run after cancellation: \(request.url)")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: keychain, files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let refresh = Task { @MainActor in await provider.refresh() }
        defer { keychain.releaseRead.signal() }
        let keychainReadStarted = await Task.detached {
            waitForAntigravityTestSignal(keychain.readStarted)
        }.value
        XCTAssertEqual(keychainReadStarted, .success)
        refresh.cancel()
        keychain.releaseRead.signal()

        let snapshot = await refresh.value
        XCTAssertEqual(snapshot.errorCategory, .cancelled)
        XCTAssertTrue(routing.requests.isEmpty)
    }

    @MainActor
    func testCancellationAfterSuccessfulCachedTokenReadStopsCloudCodeRequests() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let keychainKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(keychainKey)
        defer { KeychainPermissionGate.shared.reset(keychainKey) }

        let rawToken = "go-keyring-base64:" + Data(
            #"{"token":{"access_token":"ya29.expired","refresh_token":"1//r","expiry":"2000-01-01T00:00:00Z"}}"#.utf8
        ).base64EncodedString()
        let files = BlockingAntigravityFiles()
        let authStore = AntigravityAuthStore(
            keychain: FakeKeychain(rawToken),
            files: files,
            now: { now }
        )
        XCTAssertTrue(try authStore.cacheToken(
            "ya29.cached",
            expiresIn: 3600,
            matching: AntigravityKeychainToken(accessToken: "ya29.expired", refreshToken: "1//r", expiry: Date(timeIntervalSince1970: 0))
        ))
        files.blockNextRead()

        let routing = RoutingHTTPClient { request in
            XCTFail("Cloud Code must not run after cancellation: \(request.url)")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: authStore,
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            now: { now },
            quotaAccess: .ownerBuild
        )

        let refresh = Task { @MainActor in await provider.refresh() }
        defer { files.releaseRead.signal() }
        let cachedReadStarted = await Task.detached {
            waitForAntigravityTestSignal(files.readStarted)
        }.value
        XCTAssertEqual(cachedReadStarted, .success)
        refresh.cancel()
        files.releaseRead.signal()

        let snapshot = await refresh.value
        XCTAssertEqual(snapshot.errorCategory, .cancelled)
        XCTAssertTrue(routing.requests.isEmpty)
    }

    @MainActor
    func testCancellationAfterDuplicateCachedTokenReadStopsCloudCodeRequests() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let keychainKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(keychainKey)
        defer { KeychainPermissionGate.shared.reset(keychainKey) }

        let rawToken = "go-keyring-base64:" + Data(
            #"{"token":{"access_token":"ya29.cached","refresh_token":"1//r","expiry":"2099-01-01T00:00:00Z"}}"#.utf8
        ).base64EncodedString()
        let files = BlockingAntigravityFiles()
        let authStore = AntigravityAuthStore(
            keychain: FakeKeychain(rawToken),
            files: files,
            now: { now }
        )
        XCTAssertTrue(try authStore.cacheToken(
            "ya29.cached",
            expiresIn: 3600,
            matching: AntigravityKeychainToken(accessToken: "ya29.cached", refreshToken: "1//r", expiry: Date(timeIntervalSince1970: 4_102_444_800))
        ))
        files.blockNextRead()

        let routing = RoutingHTTPClient { request in
            XCTFail("Cloud Code must not run after cancellation: \(request.url)")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: authStore,
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            now: { now },
            quotaAccess: .ownerBuild
        )

        let refresh = Task { @MainActor in await provider.refresh() }
        defer { files.releaseRead.signal() }
        let cachedReadStarted = await Task.detached {
            waitForAntigravityTestSignal(files.readStarted)
        }.value
        XCTAssertEqual(cachedReadStarted, .success)
        refresh.cancel()
        files.releaseRead.signal()

        let snapshot = await refresh.value
        XCTAssertEqual(snapshot.errorCategory, .cancelled)
        XCTAssertTrue(routing.requests.isEmpty)
    }

    @MainActor
    func testOAuthRefreshCancellationDoesNotBecomeTransientFailureOrRetry() async {
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                throw URLError(.cancelled)
            }
            return HTTPResponse(statusCode: 401, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .cancelled)
        // The plan lookup is launched alongside the first quota request, but the auth-failure branch
        // can cancel it before the mock records its request. The summary asks both hosts before
        // classifying a 401 (daily can refuse a token production accepts), so both are asked before
        // the OAuth branch. The OAuth exchange itself is required; once it is cancelled, quota/models
        // fallback requests must not be retried.
        let requests = routing.requests
        XCTAssertEqual(requests.filter { $0.url.host == "oauth2.googleapis.com" }.count, 1)
        XCTAssertEqual(requests.filter { $0.url.path == AntigravityUsageClient.quotaSummaryPath }.count, 2)
        XCTAssertFalse(requests.contains { $0.url.path == AntigravityUsageClient.fetchModelsPath })
        XCTAssertFalse(requests.contains { $0.url.path == AntigravityUsageClient.retrieveQuotaPath })
    }

    @MainActor
    func testLateOAuthRefreshDoesNotCacheAfterKeychainLogoutOrAccountSwitch() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let keychainKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(keychainKey)
        defer { KeychainPermissionGate.shared.reset(keychainKey) }

        func wrappedToken(access: String, refresh: String, expiry: String) -> String {
            let json = #"{"token":{"access_token":"\#(access)","refresh_token":"\#(refresh)","expiry":"\#(expiry)"}}"#
            return "go-keyring-base64:" + Data(json.utf8).base64EncodedString()
        }
        for replacementRefreshToken in [Optional<String>.none, Optional("2//new")] {
            let keychain = FakeKeychain(wrappedToken(access: "ya29.old", refresh: "1//old", expiry: "2000-01-01T00:00:00Z"))
            let files = FakeFiles()
            let gate = AntigravityOAuthResponseGate()
            let routing = RoutingHTTPClient { request in
                if request.url.host == "oauth2.googleapis.com" {
                    await gate.pause()
                    return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"access_token":"late-access","expires_in":3600}"#.utf8))
                }
                return HTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            let authStore = AntigravityAuthStore(keychain: keychain, files: files, now: { now })
            let provider = AntigravityProvider(
                quotaSource: .legacyTestFixture,
                authStore: authStore,
                usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
                discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
                dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
                now: { now },
                quotaAccess: .ownerBuild
            )
            let refresh = Task { @MainActor in await provider.refresh() }

            await gate.waitUntilPaused()
            keychain.value = replacementRefreshToken.map {
                wrappedToken(access: "ya29.new-account", refresh: $0, expiry: "2099-01-01T00:00:00Z")
            }
            await gate.open()

            let snapshot = await refresh.value
            XCTAssertEqual(snapshot.errorCategory, .authExpired)
            XCTAssertNil(files.files[AntigravityAuthStore.cachePath], "the derived token cache must stay empty after logout/account switch")
            XCTAssertEqual(routing.requests.last?.url.host, "oauth2.googleapis.com", "no request may use the late token after the source changes")
        }
    }

    @MainActor
    func testCloudCode403IsPermissionDeniedAndDoesNotRefreshOAuth() async {
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"access_token":"refreshed","expires_in":3600}"#.utf8))
            }
            return HTTPResponse(statusCode: 403, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing)

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .http4xx)
        XCTAssertFalse(
            routing.requests.contains { $0.url.host == "oauth2.googleapis.com" },
            "permission denial must not start a token refresh"
        )
    }

    @MainActor
    func testExpiredAccessTokenWithoutRefreshTokenReportsExpiredAuth() async {
        let routing = RoutingHTTPClient { _ in HTTPResponse(statusCode: 503, headers: [:], body: Data()) }
        let provider = makeCloudCodeProvider(
            routing: routing,
            keychainExpiry: "2000-01-01T00:00:00Z",
            refreshToken: nil
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .authExpired)
        XCTAssertTrue(routing.requests.isEmpty, "an already-expired access token must not be sent")
    }

    @MainActor
    func testDeadRefreshTokenReportsAuthExpired() async {
        // Access token already expired (skipped); refresh returns 400 invalid_grant. A dead refresh
        // token is expired auth (.authExpired), not a transient outage.
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(statusCode: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8))
            }
            return HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing, keychainExpiry: "2000-01-01T00:00:00Z")
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .authExpired)
    }

    @MainActor
    func testUnrecognizedOAuthClientErrorIsReportedAsExpiredAuth() async {
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(statusCode: 400, headers: [:], body: Data("not JSON".utf8))
            }
            return HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing, keychainExpiry: "2000-01-01T00:00:00Z")

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .authExpired)
        XCTAssertFalse(routing.requests.contains { $0.url.path == AntigravityUsageClient.quotaSummaryPath })
    }

    @MainActor
    func testInvalidOAuthClientIsConfigurationErrorNotExpiredSignIn() async {
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(
                    statusCode: 401,
                    headers: [:],
                    body: Data(#"{"error":"invalid_client"}"#.utf8)
                )
            }
            return HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing, keychainExpiry: "2000-01-01T00:00:00Z")

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .authInvalid)
        guard case .badge(_, let message, _, _) = snapshot.lines.first else {
            return XCTFail("expected the OAuth client configuration error badge")
        }
        XCTAssertTrue(message.contains("OAuth client configuration"))
        XCTAssertFalse(message.contains("sign-in expired"))
    }

    @MainActor
    func testDeletedClientAndInvalidOAuthRequestAreNotExpiredSignIn() async {
        for oauthError in ["deleted_client", "invalid_request"] {
            let routing = RoutingHTTPClient { request in
                if request.url.host == "oauth2.googleapis.com" {
                    return HTTPResponse(
                        statusCode: 400,
                        headers: [:],
                        body: Data("{\"error\":\"\(oauthError)\"}".utf8)
                    )
                }
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            let provider = makeCloudCodeProvider(routing: routing, keychainExpiry: "2000-01-01T00:00:00Z")

            let snapshot = await provider.refresh()

            XCTAssertEqual(snapshot.errorCategory, .authInvalid, oauthError)
            guard case .badge(_, let message, _, _) = snapshot.lines.first else {
                XCTFail("expected an OAuth request configuration error for \(oauthError)")
                continue
            }
            XCTAssertTrue(message.contains("OAuth client configuration"), oauthError)
            XCTAssertFalse(message.contains("sign-in expired"), oauthError)
        }
    }

    @MainActor
    func testAuthFailureThenThrottledRefreshReportsUnavailable() async {
        // A usable token 401s (sawAuthFailure), then the OAuth refresh hits 503. An expired access token
        // is normal and the refresh token may be fine, so this is a transient outage (.network), not
        // authExpired.
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 401, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing)
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .network)
    }

    @MainActor
    func testRateLimitedRefreshReportsUnavailable() async {
        // Access token expired; refresh hits 429 (rate limited). Transient, not a revoked token — so
        // .network, not .authExpired.
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(statusCode: 429, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing, keychainExpiry: "2000-01-01T00:00:00Z")
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .network)
    }

    @MainActor
    func testExpiredAccessTokenWithFailingDerivedTokenStillRefreshesOAuth() async throws {
        // The Keychain access token is expired and the derived cached token hits a transient
        // outage. That is still expired-auth evidence worth an OAuth refresh — the outage must not
        // be misreported as a dead sign-in without even trying the refresh credential.
        let wrapped = #"{"token":{"access_token":"ya29.kc","refresh_token":"1//r","expiry":"2000-01-01T00:00:00Z"}}"#
        let files = FakeFiles()
        let authStore = AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: files)
        let source = try XCTUnwrap(authStore.loadKeychainToken())
        XCTAssertTrue(try authStore.cacheToken("ya29.cached", expiresIn: 3_600, matching: source))
        let routing = RoutingHTTPClient { request in
            let token = request.headers["Authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"access_token":"ya29.new","expires_in":3600}"#.utf8)
                )
            }
            if token == "ya29.new", request.url.path == AntigravityUsageClient.quotaSummaryPath {
                let body = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8}]}]}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            return HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: authStore,
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(used(snapshot.line(label: "Session")) ?? -1, 20, accuracy: 0.0001)
        XCTAssertEqual(
            routing.requests.filter { $0.url.host == "oauth2.googleapis.com" }.count,
            1,
            "a known-expired access token must attempt the refresh credential"
        )
    }

    @MainActor
    func testExpiredAccessTokenDerivedOutageWithFailedRefreshReportsUnavailable() async throws {
        // Same layout, but the OAuth refresh is down too. The failed refresh is transient, so the
        // snapshot reports .network — not .authExpired.
        let wrapped = #"{"token":{"access_token":"ya29.kc","refresh_token":"1//r","expiry":"2000-01-01T00:00:00Z"}}"#
        let files = FakeFiles()
        let authStore = AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: files)
        let source = try XCTUnwrap(authStore.loadKeychainToken())
        XCTAssertTrue(try authStore.cacheToken("ya29.cached", expiresIn: 3_600, matching: source))
        let routing = RoutingHTTPClient { _ in
            HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: authStore,
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .network)
        XCTAssertEqual(routing.requests.filter { $0.url.host == "oauth2.googleapis.com" }.count, 1)
    }

    @MainActor
    func testRefreshAfterSuccessfulRefreshTreatsOutageAsUnavailable() async {
        // First fetch 401 -> OAuth refresh succeeds -> retry fetch 503. The refreshed token is valid, so
        // this is a transient outage (.network), not authExpired.
        let fetchCount = Counter()
        let routing = RoutingHTTPClient { request in
            if request.url.host == "oauth2.googleapis.com" {
                return HTTPResponse(statusCode: 200, headers: [:],
                                    body: Data(#"{"access_token":"ya29.new","expires_in":3600}"#.utf8))
            }
            if request.url.path.contains("fetchAvailableModels") {
                return HTTPResponse(statusCode: fetchCount.next() == 0 ? 401 : 503, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing)
        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.errorCategory, .network)
    }
}

/// Returns empty output for every subprocess — makes language-server discovery find nothing, so a
/// provider test exercises the Cloud Code path deterministically.
struct EmptyProcessRunner: ProcessRunning {
    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

private struct LocalCredentialProcessRunner: ProcessRunning {
    var command: String

    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        if executable.hasSuffix("/ps") {
            return ProcessResult(exitCode: 0, stdout: "4276 \(command)\n", stderr: "")
        }
        let lsof = "language_ 4276 user 6u IPv4 0x0 0t0 TCP 127.0.0.1:52168 (LISTEN)\n"
        return ProcessResult(exitCode: 0, stdout: lsof, stderr: "")
    }
}

private struct CountingProcessRunner: ProcessRunning {
    let psCalls: Counter

    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        if executable == "/bin/ps" { _ = psCalls.next() }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

/// Serial call counter for routing handlers that must vary their response across requests.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        defer { value += 1 }
        return value
    }
}

extension AntigravityProviderTests {
    /// A Keychain item whose ACL does not trust QuotaBar: a silent read reports that interaction is
    /// required, and only an interactive one succeeds.
    private final class NeedingInteractionKeychain: KeychainAccessing, @unchecked Sendable {
        private let lock = NSLock()
        private var readCount = 0
        /// Models the real ACL: once the user answers the dialog the item is trusted, and later
        /// silent reads succeed. Before that, only an interactive read can release it.
        private var granted = false

        var reads: Int {
            lock.lock(); defer { lock.unlock() }; return readCount
        }

        private func read(allowInteraction: Bool) throws -> String? {
            lock.lock()
            readCount += 1
            let isGranted = granted
            if allowInteraction { granted = true }
            lock.unlock()
            if isGranted || allowInteraction { return #"{"accessToken":"a"}"# }
            throw KeychainError.interactionNotAllowed
        }

        func readGenericPassword(service: String) throws -> String? { try read(allowInteraction: true) }
        func readGenericPassword(service: String, allowInteraction: Bool) throws -> String? { try read(allowInteraction: allowInteraction) }
        func readGenericPassword(service: String, account: String) throws -> String? { try read(allowInteraction: true) }
        func readGenericPassword(service: String, account: String, allowInteraction: Bool) throws -> String? { try read(allowInteraction: allowInteraction) }
        func writeGenericPassword(service: String, value: String) throws {}
    }

    /// Regression: a background refresh can never grant Keychain access, so re-attempting the read
    /// every five minutes only produced an error log and a failed card, forever. The old error text
    /// ("Unlock Keychain or sign in to Antigravity again") described an action a background pass
    /// cannot take, which is why it never recovered on its own.
    func testBackgroundRefreshStopsRetryingAKeychainReadThatNeedsInteraction() throws {
        let keychain = NeedingInteractionKeychain()
        let store = AntigravityAuthStore(
            keychain: keychain,
            files: FakeFiles([:]),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        func attempt(isManual: Bool) -> (any Error)? {
            var thrown: Error?
            ProviderRefreshContext.$isManual.withValue(isManual) {
                do { _ = try store.loadKeychainToken() } catch { thrown = error }
            }
            return thrown
        }

        // First background attempt: fails, and says why in terms a user can act on.
        let first = attempt(isManual: false)
        guard let error = first as? AntigravityError,
              error == .credentialPermissionRequired else {
            return XCTFail("expected credentialPermissionRequired, got \(String(describing: first))")
        }
        XCTAssertEqual(keychain.reads, 1)

        // Subsequent background attempts must not touch the Keychain at all.
        for _ in 0..<4 { _ = attempt(isManual: false) }
        XCTAssertEqual(
            keychain.reads, 1,
            "a background refresh must not re-attempt a read that cannot succeed without a dialog"
        )

        // A manual refresh is the one context that can show the dialog, so it retries — first
        // silently, and only then interactively, which is two reads.
        _ = attempt(isManual: true)
        XCTAssertEqual(keychain.reads, 3, "Refresh Now must be able to grant access")

        // Having been granted, the block is cleared and background reads work silently again.
        XCTAssertNil(
            attempt(isManual: false),
            "a successful interactive read must clear the block"
        )
        XCTAssertEqual(keychain.reads, 4)
    }

    @MainActor
    func testBackgroundProviderRefreshNeverOpensGeminiKeychainPrompt() async {
        let keychainKey = KeychainItemKey(
            service: AntigravityAuthStore.keychainService,
            account: AntigravityAuthStore.keychainAccount
        )
        KeychainPermissionGate.shared.reset(keychainKey)
        defer { KeychainPermissionGate.shared.reset(keychainKey) }

        let keychain = NeedingInteractionKeychain()
        let routing = RoutingHTTPClient { request in
            XCTFail("a blocked background Keychain read must stop before network work: \(request.url)")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: keychain, files: FakeFiles([:])),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: EmptyProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )

        let snapshots = await ProviderRefreshContext.$isManual.withValue(false) {
            let first = await provider.refresh()
            let second = await provider.refresh()
            return [first, second]
        }

        XCTAssertTrue(snapshots.allSatisfy { $0.lines.contains(where: \.isError) })
        XCTAssertEqual(keychain.reads, 1, "later background refreshes reuse the remembered silent refusal")
        XCTAssertTrue(routing.requests.isEmpty)
    }
}

private struct CancellationKeychain: KeychainAccessing {
    func readGenericPassword(service: String) throws -> String? { throw CancellationError() }
    func writeGenericPassword(service: String, value: String) throws {}
}

private final class BlockingSuccessfulKeychain: KeychainAccessing, @unchecked Sendable {
    let value: String
    let readStarted = DispatchSemaphore(value: 0)
    let releaseRead = DispatchSemaphore(value: 0)

    init(value: String) {
        self.value = value
    }

    func readGenericPassword(service: String) throws -> String? {
        readStarted.signal()
        _ = releaseRead.wait(timeout: .now() + 5)
        return value
    }

    func writeGenericPassword(service: String, value: String) throws {}
}

private final class BlockingAntigravityFiles: TextFileAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: [String: String] = [:]
    private var shouldBlockNextRead = false
    let readStarted = DispatchSemaphore(value: 0)
    let releaseRead = DispatchSemaphore(value: 0)

    func blockNextRead() {
        lock.lock()
        shouldBlockNextRead = true
        lock.unlock()
    }

    func exists(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return contents[path] != nil
    }

    func readTextIfPresent(_ path: String) throws -> String? {
        lock.lock()
        let content = contents[path]
        let shouldBlock = shouldBlockNextRead
        shouldBlockNextRead = false
        lock.unlock()
        if shouldBlock {
            readStarted.signal()
            _ = releaseRead.wait(timeout: .now() + 5)
        }
        return content
    }

    func readText(_ path: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        return contents[path] ?? ""
    }

    func writeText(_ path: String, _ text: String) throws {
        lock.lock()
        contents[path] = text
        lock.unlock()
    }

    func remove(_ path: String) throws {
        lock.lock()
        contents.removeValue(forKey: path)
        lock.unlock()
    }
}

private actor AntigravityPlanConcurrencyHTTPClient: HTTPClient {
    private var summaryReleased = false
    private var summaryContinuation: CheckedContinuation<HTTPResponse, Never>?
    private var planStarted = false
    private var planStartContinuation: CheckedContinuation<Bool, Never>?

    private let summaryResponse = HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"groups":[]}"#.utf8))
    private let planResponse = HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"paidTier":{"name":"Google AI Pro"}}"#.utf8))

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        switch request.url.path {
        case AntigravityUsageClient.quotaSummaryPath:
            guard !summaryReleased else { return summaryResponse }
            return await withCheckedContinuation { summaryContinuation = $0 }
        case AntigravityUsageClient.loadCodeAssistPath:
            planStarted = true
            planStartContinuation?.resume(returning: true)
            planStartContinuation = nil
            return planResponse
        default:
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
    }

    func waitForPlanStart(timeout: Duration) async -> Bool {
        guard !planStarted else { return true }
        return await withCheckedContinuation { continuation in
            planStartContinuation = continuation
            Task {
                try? await Task.sleep(for: timeout)
                self.finishPlanWaitAsTimedOut()
            }
        }
    }

    func releaseSummary() {
        summaryReleased = true
        summaryContinuation?.resume(returning: summaryResponse)
        summaryContinuation = nil
    }

    private func finishPlanWaitAsTimedOut() {
        planStartContinuation?.resume(returning: planStarted)
        planStartContinuation = nil
    }
}

private func waitForAntigravityTestSignal(_ semaphore: DispatchSemaphore) -> DispatchTimeoutResult {
    semaphore.wait(timeout: .now() + 2)
}

private actor AntigravityOAuthResponseGate {
    private var paused = false
    private var released = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?

    func pause() async {
        paused = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        guard !released else { return }
        await withCheckedContinuation { pauseContinuation = $0 }
    }

    func waitUntilPaused() async {
        guard !paused else { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func open() {
        released = true
        pauseContinuation?.resume()
        pauseContinuation = nil
    }
}

private func captureAntigravityAuthStoreLogs(
    _ operation: () throws -> Void
) throws -> (error: Error?, logs: String) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("OpenUsageTests.AntigravityCancellation.\(UUID().uuidString)", isDirectory: true)
    let sink = LogFile(directory: directory, fileName: "OpenUsage.log")
    sink.open()
    let originalSink = AppLog.sink
    AppLog.sink = sink
    AppLog.reloadLevel(.info)
    defer {
        AppLog.sink = originalSink
        AppLog.reloadLevel()
        try? FileManager.default.removeItem(at: directory)
    }

    var caught: Error?
    do { try operation() } catch { caught = error }
    return (caught, try String(contentsOf: sink.fileURL, encoding: .utf8))
}

/// Answers the interactive read granted by a manual refresh, then refuses the silent re-read
/// `cacheToken` performs before persisting — matching macOS's per-attempt authorization model.
private final class InteractiveReadOnlyKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let wrapped: String

    init(_ wrapped: String) {
        self.wrapped = wrapped
    }

    private func next() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        if reads == 1 { return wrapped }
        throw KeychainError.interactionNotAllowed
    }

    func readGenericPassword(service: String) throws -> String? {
        try next()
    }

    func readGenericPassword(service: String, allowInteraction: Bool) throws -> String? {
        try next()
    }

    func writeGenericPassword(service: String, value: String) throws {}
}

private final class InteractionRequiredKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var _readCount = 0

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _readCount
    }

    func readGenericPassword(service: String) throws -> String? {
        lock.lock()
        _readCount += 1
        lock.unlock()
        throw KeychainError.interactionNotAllowed
    }

    func writeGenericPassword(service: String, value: String) throws {}
}

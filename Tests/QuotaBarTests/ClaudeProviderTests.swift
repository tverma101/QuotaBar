import XCTest
@testable import QuotaBar

final class ClaudeAuthStoreTests: XCTestCase {
    func testParsesHexEncodedCredentials() {
        let raw = #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"pro"}}"#
        let hex = raw.utf8.map { String(format: "%02x", $0) }.joined()

        let credentials = ClaudeAuthStore.parseCredentials(hex)

        XCTAssertEqual(credentials?.claudeAiOauth?.accessToken, "token")
        XCTAssertEqual(credentials?.claudeAiOauth?.subscriptionType, "pro")
    }

    func testPatchCredentialsPreservesUnknownFieldsAndUpdatesOAuth() throws {
        let original = """
        {
          "mcpServers": {"test": {"command": "node"}},
          "customSetting": 42,
          "claudeAiOauth": {
            "accessToken": "old-token",
            "refreshToken": "old-refresh",
            "futureField": "keep-me"
          }
        }
        """
        let newOAuth = ClaudeOAuth(
            accessToken: "new-token",
            refreshToken: "new-refresh",
            expiresAt: 5_000_000_000_000,
            subscriptionType: "max"
        )

        let patched = try XCTUnwrap(ClaudeAuthStore.patchCredentials(rawText: original, newOAuth: newOAuth))
        let data = try XCTUnwrap(patched.data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json["customSetting"] as? Int, 42)
        let mcp = try XCTUnwrap(json["mcpServers"] as? [String: Any])
        XCTAssertNotNil(mcp["test"])

        let oauth = try XCTUnwrap(json["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(oauth["accessToken"] as? String, "new-token")
        XCTAssertEqual(oauth["refreshToken"] as? String, "new-refresh")
        XCTAssertEqual(oauth["futureField"] as? String, "keep-me")
        XCTAssertEqual(oauth["subscriptionType"] as? String, "max")
    }

    func testCredentialDiagnosticsLabelIsTokenFreeWithSourceRefreshAndExpiredFlags() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let cases: [(oauth: ClaudeOAuth, source: ClaudeCredentialState.Source, expected: String)] = [
            (ClaudeOAuth(accessToken: "ACCESS_SECRET", refreshToken: "REFRESH_SECRET", expiresAt: 2_000_000_000_000),
             .keychainCurrentUser(service: "Claude Code-credentials"), "keychainCurrentUser refresh=yes expired=no"),
            (ClaudeOAuth(accessToken: "a", expiresAt: 1), .file, "file refresh=no expired=yes"),
            (ClaudeOAuth(accessToken: "a", refreshToken: ""), .keychainLegacy(service: "svc"),
             "keychainLegacy refresh=no expired=unknown")
        ]

        for entry in cases {
            let state = ClaudeCredentialState(oauth: entry.oauth, source: entry.source, fullData: nil, inferenceOnly: false)
            let label = state.diagnosticsLabel(now: now)
            XCTAssertEqual(label, entry.expected)
            XCTAssertFalse(label.contains("SECRET"))
        }
    }

    func testPrefersKeychainOverFileEvenWhenFileTokenExpiresLater() {
        // #738 regression: the keychain is Claude Code's live source of truth, so it must win even when a
        // stale `~/.claude/.credentials.json` carries a *later* expiry. Ranking purely by expiry (the old
        // #694 behavior) let that stale file outrank the live keychain and starved token refresh. Both
        // candidates stay available so the refresh loop can still fall back keychain → file on auth expiry.
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"file-token","expiresAt":4102444800000,"subscriptionType":"pro"}}"#
        ])
        let keychain = ServiceKeychain()
        let store = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
            files: files,
            keychain: keychain
        )
        let hashedService = store.keychainServiceCandidates().first!
        keychain.currentUserValues[hashedService] = #"{"claudeAiOauth":{"accessToken":"keychain-token","expiresAt":4070908800000,"subscriptionType":"max"}}"#

        let candidates = store.loadCredentialCandidates()

        XCTAssertEqual(candidates.map(\.oauth.accessToken), ["keychain-token", "file-token"])
        XCTAssertEqual(candidates.first?.oauth.subscriptionType, "max")
    }

    func testEnvironmentTokenIsInferenceOnly() {
        let store = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CODE_OAUTH_TOKEN": "env-token"]),
            files: FakeFiles(),
            keychain: FakeKeychain()
        )

        let credentials = store.loadCredentialCandidates().first

        XCTAssertEqual(credentials?.oauth.accessToken, "env-token")
        XCTAssertEqual(store.liveUsageAvailability(credentials!), .inferenceOnlyToken)
    }

    func testEnvTokenDoesNotShadowProfileScopedStoredLogin() {
        // An inference-only CLAUDE_CODE_OAUTH_TOKEN (often just ambiently exported and captured from the
        // login shell) must not shadow a real stored login that CAN read usage. The profile-scoped login
        // is preferred for the live usage call; the env token trails as an inference-only fallback.
        let keychain = ServiceKeychain()
        keychain.currentUserValues["Claude Code-credentials"] =
            #"{"claudeAiOauth":{"accessToken":"keychain-token","subscriptionType":"max","scopes":["user:inference","user:profile"]}}"#
        let store = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CODE_OAUTH_TOKEN": "env-token"]),
            files: FakeFiles(),
            keychain: keychain
        )

        let candidates = store.loadCredentialCandidates()

        XCTAssertEqual(candidates.map(\.oauth.accessToken), ["keychain-token", "env-token"])
        // The keychain login (first) can fetch live usage; the env token is the inference-only fallback.
        XCTAssertEqual(store.liveUsageAvailability(candidates[0]), .available)
        XCTAssertFalse(candidates[0].inferenceOnly)
        XCTAssertEqual(store.liveUsageAvailability(candidates[1]), .inferenceOnlyToken)
    }

    func testEnvTokenIsSoleCandidateWhenStoredLoginCannotReadUsage() {
        // A stored login that itself lacks user:profile can't read usage either, so it is not preferred
        // over the env token; the env token stays the sole inference-only candidate (spend tiles still
        // load) — the headless/no-usable-login behavior is unchanged.
        let keychain = ServiceKeychain()
        keychain.currentUserValues["Claude Code-credentials"] =
            #"{"claudeAiOauth":{"accessToken":"inference-login","subscriptionType":"max","scopes":["user:inference"]}}"#
        let store = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CODE_OAUTH_TOKEN": "env-token"]),
            files: FakeFiles(),
            keychain: keychain
        )

        let candidates = store.loadCredentialCandidates()

        XCTAssertEqual(candidates.map(\.oauth.accessToken), ["env-token"])
        XCTAssertEqual(store.liveUsageAvailability(candidates[0]), .inferenceOnlyToken)
    }

    func testEnvFallbackBorrowsMetadataFromThePreferredLiveCapableLogin() {
        // When the first stored login is NOT live-capable but a later one is (an inference-only keychain
        // login plus a profile-scoped file login), the env fallback should inherit its display metadata
        // from the credential actually preferred (the file login), not from the keychain login we skipped.
        let files = FakeFiles([
            "/tmp/claude/.credentials.json":
                #"{"claudeAiOauth":{"accessToken":"file-token","subscriptionType":"max","scopes":["user:inference","user:profile"]}}"#
        ])
        let keychain = ServiceKeychain()
        let store = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude", "CLAUDE_CODE_OAUTH_TOKEN": "env-token"]),
            files: files,
            keychain: keychain
        )
        keychain.currentUserValues[store.keychainServiceCandidates().first!] =
            #"{"claudeAiOauth":{"accessToken":"keychain-token","subscriptionType":"pro","scopes":["user:inference"]}}"#

        let candidates = store.loadCredentialCandidates()

        // Keychain login (no user:profile) is dropped from the usage-capable set; the file login is
        // preferred and the env token trails.
        XCTAssertEqual(candidates.map(\.oauth.accessToken), ["file-token", "env-token"])
        // The env fallback borrows the preferred (file) login's plan, not the skipped keychain login's.
        XCTAssertEqual(candidates[1].oauth.subscriptionType, "max")
    }

    func testLiveUsageAvailabilityReflectsProfileScope() {
        let store = ClaudeAuthStore(environment: FakeEnvironment(), files: FakeFiles(), keychain: FakeKeychain())
        func state(_ scopes: [String]?, inferenceOnly: Bool = false) -> ClaudeCredentialState {
            ClaudeCredentialState(
                oauth: ClaudeOAuth(accessToken: "token", scopes: scopes),
                source: .keychainCurrentUser(service: "Claude Code-credentials"),
                fullData: nil,
                inferenceOnly: inferenceOnly
            )
        }

        // Older credentials predate the scopes field; an absent/empty list is "unknown, allow".
        XCTAssertEqual(store.liveUsageAvailability(state(nil)), .available)
        XCTAssertEqual(store.liveUsageAvailability(state([])), .available)
        XCTAssertEqual(store.liveUsageAvailability(state(["user:inference", "user:profile"])), .available)
        // An inference-only token (e.g. from `claude setup-token`) lacks user:profile → can't read usage.
        XCTAssertEqual(store.liveUsageAvailability(state(["user:inference"])), .missingProfileScope)
        // An explicit env token is inference-only by design: silent, not a missing-scope notice.
        XCTAssertEqual(store.liveUsageAvailability(state(["user:inference"], inferenceOnly: true)), .inferenceOnlyToken)
    }

    func testMalformedCustomOAuthURLThrowsInsteadOfCrashing() {
        // A malformed custom OAuth URL is system-boundary input: oauthConfig() must fail loudly
        // rather than force-unwrap a nil URL (which crashes) or silently fall back to prod.
        let store = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CODE_CUSTOM_OAUTH_URL": "http://exa mple.com"]),
            files: FakeFiles(),
            keychain: FakeKeychain()
        )

        XCTAssertThrowsError(try store.oauthConfig()) { error in
            guard case ClaudeAuthError.invalidOAuthURL = error else {
                return XCTFail("expected ClaudeAuthError.invalidOAuthURL, got \(error)")
            }
        }

        // The forgiving credential-load path only needs the file suffix, so a malformed URL must not
        // break keychain candidate resolution.
        XCTAssertEqual(store.keychainServiceCandidates(), ["Claude Code-custom-oauth-credentials"])
    }
}

final class ClaudeUsageMapperTests: XCTestCase {
    func testMapsUsageWindowsExtraUsageAndPlan() throws {
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data("""
            {
              "five_hour": { "utilization": 10, "resets_at": "2099-01-01T00:00:00.000Z" },
              "seven_day": { "utilization": 20, "resets_at": "2099-01-01T00:00:00.000Z" },
              "seven_day_sonnet": { "utilization": 5, "resets_at": "2099-01-01T00:00:00.000Z" },
              "extra_usage": { "is_enabled": true, "used_credits": 500, "monthly_limit": 1000 }
            }
            """.utf8)
        )

        let mapped = try ClaudeUsageMapper.mapUsageResponse(
            response,
            credentials: ClaudeOAuth(subscriptionType: "max", rateLimitTier: "claude_max_subscription_20x")
        )

        XCTAssertEqual(mapped.plan, "Max 20x")
        XCTAssertEqual(progress(mapped.lines, "Session")?.used, 10)
        XCTAssertEqual(progress(mapped.lines, "Weekly")?.periodDurationMs, ClaudeUsageMapper.weeklyPeriodMs)
        XCTAssertEqual(progress(mapped.lines, "Sonnet")?.used, 5)
        XCTAssertEqual(progress(mapped.lines, "Extra usage spent")?.used, 5)
        XCTAssertEqual(progress(mapped.lines, "Extra usage spent")?.limit, 10)
    }

    func testMapsFableScopedWeeklyLimitFromLimitsArray() throws {
        // Anthropic moved per-model weekly windows into `limits[]` as `weekly_scoped` rows keyed by
        // `scope.model.display_name`; the legacy `seven_day_<model>` top-level keys now come back null.
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data("""
            {
              "seven_day_sonnet": null,
              "limits": [
                { "kind": "weekly_scoped", "group": "weekly", "percent": 7,
                  "resets_at": "2099-01-08T00:00:00.000Z",
                  "scope": { "model": { "display_name": "Fable", "id": null }, "surface": null } }
              ]
            }
            """.utf8)
        )

        let mapped = try ClaudeUsageMapper.mapUsageResponse(
            response,
            credentials: ClaudeOAuth(subscriptionType: "max")
        )

        XCTAssertEqual(progress(mapped.lines, "Fable")?.used, 7)
        XCTAssertEqual(progress(mapped.lines, "Fable")?.limit, 100)
        XCTAssertEqual(progress(mapped.lines, "Fable")?.periodDurationMs, ClaudeUsageMapper.weeklyPeriodMs)
    }

    func testUncappedExtraUsageIsAnUnboundedValuesRow() throws {
        // No `monthly_limit`: the spend has no cap, so it's an unbounded `.values` row (which formats
        // through `MetricFormatter`, matching the spend tiles) rather than a baked full-currency `.text`.
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"extra_usage":{"is_enabled":true,"used_credits":123456}}"#.utf8)
        )

        let mapped = try ClaudeUsageMapper.mapUsageResponse(
            response,
            credentials: ClaudeOAuth(subscriptionType: "max")
        )

        guard case .values(_, let values, _, _, _, _)? = mapped.lines.first(where: { $0.label == "Extra usage spent" }) else {
            return XCTFail("Expected an Extra usage spent .values line")
        }
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values.first?.kind, .dollars)
        XCTAssertEqual(try XCTUnwrap(values.first?.number), 1234.56, accuracy: 0.0001)
        XCTAssertNil(progress(mapped.lines, "Extra usage spent"))
    }

    func testExtraUsageUsesBillingCurrencyAndMinorUnitScale() throws {
        func lines(_ extra: String) throws -> [MetricLine] {
            let response = HTTPResponse(statusCode: 200, headers: [:], body: Data("{\"extra_usage\":\(extra)}".utf8))
            return try ClaudeUsageMapper.mapUsageResponse(response, credentials: ClaudeOAuth(subscriptionType: "pro")).lines
        }
        let capped = try XCTUnwrap(lines(#"{"is_enabled":true,"used_credits":1234,"monthly_limit":5000,"currency":"eur","decimal_places":2}"#).first)
        guard case .progress(_, let used, let limit, let format, _, _, _, _) = capped else {
            return XCTFail("Expected capped currency progress")
        }
        XCTAssertEqual(used, 12.34, accuracy: 0.000_001)
        XCTAssertEqual(limit, 50)
        XCTAssertEqual(format, .currency(code: "EUR"))

        let uncapped = try XCTUnwrap(lines(#"{"is_enabled":true,"used_credits":1500,"currency":"JPY","decimal_places":0}"#).first)
        guard case .values(_, let values, _, _, _, _) = uncapped else {
            return XCTFail("Expected uncapped currency value")
        }
        XCTAssertEqual(values.first?.number, 1500)
        XCTAssertEqual(values.first?.currencyCode, "JPY")
        for line in [capped, uncapped] {
            XCTAssertEqual(try JSONDecoder().decode(MetricLine.self, from: JSONEncoder().encode(line)), line)
        }
        struct LegacyFormat: Decodable {
            enum Kind: String, Decodable { case percent, dollars, count }
            let kind: Kind
        }
        let encodedFormat = try JSONEncoder().encode(format)
        XCTAssertEqual(try JSONDecoder().decode(LegacyFormat.self, from: encodedFormat).kind, .dollars)
        XCTAssertEqual(try JSONDecoder().decode(ProgressFormat.self, from: encodedFormat), .currency(code: "EUR"))

        let legacy = try XCTUnwrap(lines(#"{"is_enabled":true,"used_credits":500,"monthly_limit":1000}"#).first)
        guard case .progress(_, let legacyUsed, _, let legacyFormat, _, _, _, _) = legacy else {
            return XCTFail("Expected USD progress")
        }
        XCTAssertEqual(legacyUsed, 5)
        XCTAssertEqual(legacyFormat, .dollars)
        XCTAssertThrowsError(try lines(#"{"is_enabled":true,"used_credits":123,"currency":"EUR","decimal_places":-1}"#))
        XCTAssertThrowsError(try lines(#"{"is_enabled":true,"used_credits":123,"currency":"EURO"}"#))
    }

    func testMapsResetDatesFromMicrosecondTimestampsAndUnixEpochs() throws {
        let cases: [(value: String, expected: Date)] = [
            (#""2099-06-01T12:00:00.123456""#, OpenUsageISO8601.date(from: "2099-06-01T12:00:00.123Z")!),
            ("2099010100", Date(timeIntervalSince1970: 2_099_010_100))
        ]

        for entry in cases {
            let response = HTTPResponse(statusCode: 200, headers: [:], body: Data("""
            {"five_hour":{"utilization":0,"resets_at":\(entry.value)}}
            """.utf8))
            let mapped = try ClaudeUsageMapper.mapUsageResponse(response, credentials: ClaudeOAuth(subscriptionType: "pro"))
            let resetsAt = try XCTUnwrap(progress(mapped.lines, "Session")?.resetsAt)
            XCTAssertEqual(resetsAt.timeIntervalSince1970, entry.expected.timeIntervalSince1970, accuracy: 0.001)
        }
    }

    func testRateLimitRetryAfterBadge() {
        let mapped = ClaudeUsageMapper.rateLimitedUsage(
            credentials: ClaudeOAuth(subscriptionType: "pro"),
            retryAfterSeconds: 600
        )

        XCTAssertEqual(mapped.plan, "Pro")
        XCTAssertEqual(badge(mapped.lines, "Status"), "Rate limited, retry in ~10m")
        XCTAssertEqual(text(mapped.lines, "Note"), "Live usage rate limited - retry in ~10m")
    }

    private func progress(_ lines: [MetricLine], _ label: String) -> (used: Double, limit: Double, resetsAt: Date?, periodDurationMs: Int?)? {
        guard case .progress(_, let used, let limit, _, let resetsAt, let periodDurationMs, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return (used, limit, resetsAt, periodDurationMs)
    }

    private func badge(_ lines: [MetricLine], _ label: String) -> String? {
        guard case .badge(_, let text, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return text
    }

    private func text(_ lines: [MetricLine], _ label: String) -> String? {
        guard case .text(_, let value, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return value
    }
}

@MainActor
final class ClaudeProviderTests: XCTestCase {
    func testProfileVerificationPreservesCancellation() async throws {
        let config = try configuredAuthStore(files: FakeFiles(), now: { Date() }).oauthConfig()
        let client = ClaudeUsageClient(httpClient: ClaudeCancellationHTTPClient())

        do {
            _ = try await client.verifyAccount(
                accessToken: "test-token",
                expectedIdentityKey: "user-id|organization-id",
                config: config
            )
            XCTFail("expected profile request cancellation")
        } catch is CancellationError {
            // A canceled profile check is not a connection failure.
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    func testRefreshFetchesLiveUsageAndScansConfigDirLogs() async throws {
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"five_hour":{"utilization":25,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
        ))
        // The spend tiles come from the scanner reading `CLAUDE_CONFIG_DIR/projects/**/*.jsonl` —
        // the fixture line carries costUSD so the tile is a carried (not computed) dollar figure.
        let home = try ClaudeLogFixture.makeHome(files: [
            "project-a/session.jsonl": ClaudeLogFixture.usageLine(
                timestamp: "2026-02-20T16:00:00.000Z", input: 100, output: 50, costUSD: 0.25
            )
        ])
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: FakeFiles([
                "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"pro","scopes":["user:profile"]}}"#
            ]), now: { now }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: home),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.plan, "Pro")
        XCTAssertNotNil(snapshot.lines.first(where: { $0.label == "Session" }))
        XCTAssertEqual(values(snapshot.lines, "Today"),
                       [MetricValue(number: 0.25, kind: .dollars, estimated: true),
                        MetricValue(number: 150, kind: .count, label: "tokens")])
        XCTAssertTrue(httpClient.requests.contains { $0.url.absoluteString == "https://api.anthropic.com/api/oauth/usage" })
    }

    func testFailedHistoryScanIsVisibleAndWarningClearsOnRecovery() async throws {
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00Z")!
        let home = try ClaudeLogFixture.makeHome(files: ["project/session.jsonl":
            #"{"timestamp":"2026-02-20T12:00:00Z","message":{"usage":{"input_tokens":-1,"output_tokens":2}}}"#
        ])
        defer { try? FileManager.default.trashItem(at: home, resultingItemURL: nil) }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: FakeFiles([
                "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","scopes":["user:profile"]}}"#
            ]), now: { now }),
            usageClient: ClaudeUsageClient(httpClient: FakeHTTPClient(response: HTTPResponse(
                statusCode: 200, headers: [:], body: Data(#"{"five_hour":{"utilization":25}}"#.utf8)
            ))),
            logUsageScanner: ClaudeLogFixture.scanner(home: home),
            now: { now }, pricing: { TestPricing.bundled }
        )
        let failed = await provider.refresh()
        XCTAssertNotNil(failed.lines.first { $0.label == "Session" })
        XCTAssertNil(failed.usageHistory)
        XCTAssertTrue(failed.historyWarning?.contains("stale") == true)
        try ClaudeLogFixture.usageLine(timestamp: "2026-02-20T12:00:00Z", input: 10, output: 2)
            .write(to: home.appendingPathComponent("projects/project/session.jsonl"), atomically: true, encoding: .utf8)
        let recovered = await provider.refresh()
        XCTAssertEqual(recovered.usageHistory?.series.daily.first?.totalTokens, 12)
        XCTAssertNil(recovered.historyWarning)
    }

    func testNoCredentialsStillScansLocalSpendAndPreservesNotLoggedInWarning() async throws {
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let home = try ClaudeLogFixture.makeHome(files: [
            "project-a/today.jsonl": ClaudeLogFixture.usageLine(
                timestamp: "2026-02-20T16:00:00.000Z", input: 100, output: 50, costUSD: 0.25
            )
        ])
        let httpClient = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(),
                files: FakeFiles(),
                keychain: FakeKeychain(),
                now: { now }
            ),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: home),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.warning, ClaudeAuthError.notLoggedIn.localizedDescription)
        XCTAssertNil(badge(snapshot.lines, "Error"))
        XCTAssertNil(snapshot.line(label: "Session"))
        XCTAssertNil(snapshot.plan)
        XCTAssertNotNil(snapshot.usageHistory)
        XCTAssertEqual(values(snapshot.lines, "Today"), [
            MetricValue(number: 0.25, kind: .dollars, estimated: true),
            MetricValue(number: 150, kind: .count, label: "tokens")
        ])
        XCTAssertTrue(httpClient.requests.isEmpty)
    }

    func testIncompletePiDiscoveryDoesNotPublishNativeOnlyHistory() async throws {
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let home = try ClaudeLogFixture.makeHome(files: [
            "project-a/today.jsonl": ClaudeLogFixture.usageLine(
                timestamp: "2026-02-20T16:00:00.000Z", input: 100, output: 50, costUSD: 0.25
            )
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let piSessionsPath = home.appendingPathComponent("pi-sessions")
        try Data("not a directory".utf8).write(to: piSessionsPath)
        let piScanner = PiUsageScanner(
            environment: FakeEnvironment(["PI_CODING_AGENT_SESSION_DIR": piSessionsPath.path]),
            homeDirectory: { home },
            incrementalScanner: IncrementalJSONLScanner<PiUsageScanner.Entry>()
        )
        let provider = ClaudeSwiftReferenceProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(), files: FakeFiles(), keychain: FakeKeychain(), now: { now }
            ),
            logUsageScanner: ClaudeLogFixture.scanner(home: home),
            piUsageScanner: piScanner,
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        XCTAssertNil(snapshot.usageHistory, "a failed Pi walk must not publish the native-only subtotal")
        XCTAssertNil(values(snapshot.lines, "Today"))
    }

    func testUnreadableClaudeOwnershipPreambleDoesNotPublishOtherAccountFiles() async throws {
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let timestamp = OpenUsageISO8601.string(from: now)
        let usage = ClaudeLogFixture.usageLine(
            timestamp: timestamp, input: 100, output: 50, costUSD: 0.25
        )
        let home = try ClaudeLogFixture.makeUserHome(claudeFiles: [
            "workspace/a-owned.jsonl": #"{"ownerOrganizationUuid":"org-a","ownerAccountUuid":"user-a"}"# + "\n" + usage,
            "workspace/z-unreadable.jsonl": #"{"ownerOrganizationUuid":"org-a","ownerAccountUuid":"user-a"}"# + "\n" + usage
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let scanner = ClaudeLogUsageScanner(
            environment: FakeEnvironment([:]),
            homeDirectory: { home },
            incrementalScanner: IncrementalJSONLScanner<ClaudeLogUsageScanner.Entry>(),
            accountUUID: "user-a",
            organizationUUID: "org-a",
            ownershipLookup: { file in
                if file.path.hasSuffix("z-unreadable.jsonl") { return .unreadable }
                return .readable(organizationID: "org-a", accountID: "user-a", isAmbiguous: false)
            }
        )
        let provider = ClaudeSwiftReferenceProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(), files: FakeFiles(), keychain: FakeKeychain(), now: { now }
            ),
            logUsageScanner: scanner,
            allowsUnattributedPiUsage: false,
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .notLoggedIn)
        XCTAssertNil(snapshot.usageHistory, "the readable subset cannot replace the last-good account history")
        XCTAssertNil(values(snapshot.lines, "Today"))
    }

    func testNoCredentialsWithLogsThatContainNoSpendStillReportsNotLoggedIn() async throws {
        // The two no-credential states must stay distinct. A log line that folds into nothing
        // (zero tokens, zero cost) is "no spend": the provider reports not-logged-in as a hard
        // error badge with no history. A line with real spend — even one the 30-day tiles can't
        // show — is local usage: the not-logged-in state demotes to the soft warning (like the
        // inference-only case) and the history carries it.
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!

        let zeroHome = try ClaudeLogFixture.makeHome(files: [
            "project-a/session.jsonl": ClaudeLogFixture.usageLine(
                timestamp: "2026-02-20T16:00:00.000Z", input: 0, output: 0, costUSD: 0
            )
        ])
        let zeroProvider = ClaudeSwiftReferenceProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(),
                files: FakeFiles(),
                keychain: FakeKeychain(),
                now: { now }
            ),
            logUsageScanner: ClaudeLogFixture.scanner(home: zeroHome),
            now: { now },
            pricing: { TestPricing.bundled }
        )
        let zeroSnapshot = await zeroProvider.refresh()
        XCTAssertEqual(badge(zeroSnapshot.lines, "Error"), ClaudeAuthError.notLoggedIn.localizedDescription)
        XCTAssertEqual(zeroSnapshot.errorCategory, .notLoggedIn)
        XCTAssertNil(zeroSnapshot.warning)
        XCTAssertNil(zeroSnapshot.usageHistory, "zero-token, zero-cost usage is no history at all")

        let decemberHome = try ClaudeLogFixture.makeHome(files: [
            "project-a/session.jsonl": ClaudeLogFixture.usageLine(
                timestamp: "2025-12-20T16:00:00.000Z", input: 100, output: 50, costUSD: 0.25
            )
        ])
        let decemberProvider = ClaudeSwiftReferenceProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(),
                files: FakeFiles(),
                keychain: FakeKeychain(),
                now: { now }
            ),
            logUsageScanner: ClaudeLogFixture.scanner(home: decemberHome),
            now: { now },
            pricing: { TestPricing.bundled }
        )
        let decemberSnapshot = await decemberProvider.refresh()
        XCTAssertEqual(decemberSnapshot.warning, ClaudeAuthError.notLoggedIn.localizedDescription,
                       "real local spend demotes not-logged-in to the soft warning")
        XCTAssertNil(badge(decemberSnapshot.lines, "Error"), decemberSnapshot.warning ?? "no warning")
        let decemberHistory = try XCTUnwrap(decemberSnapshot.usageHistory, "lifetime folding keeps pre-window spend")
        XCTAssertEqual(
            decemberHistory.series.daily.first?.date, "2025-12-20",
            "the fold reaches the whole log corpus, not just the 30-day tiles' window"
        )
        XCTAssertFalse(
            decemberHistory.series.daily.contains { $0.totalTokens == 0 && $0.costUSD == nil },
            "a zero-usage line must not fabricate an idle day entry"
        )
    }

    func testInferenceOnlyScopeSurfacesReloginWarningAndSkipsUsageCallButKeepsSpendTiles() async throws {
        // A credential that authenticates for inference but lacks the `user:profile` scope (e.g. a
        // `claude setup-token` token) can't read the usage endpoint. The provider must NOT silently leave
        // Session/Weekly blank: it surfaces a soft provider warning (the header's amber triangle, like
        // Z.ai's "no coding plan" notice) telling the user to re-login, skips the usage HTTP call, and
        // still loads the local log-scanned spend tiles.
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"five_hour":{"utilization":25,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
        ))
        let home = try ClaudeLogFixture.makeHome(files: [
            "project-a/session.jsonl": ClaudeLogFixture.usageLine(
                timestamp: "2026-02-20T16:00:00.000Z", input: 100, output: 50, costUSD: 0.25
            )
        ])
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: FakeFiles([
                "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"max","rateLimitTier":"default_claude_max_5x","scopes":["user:inference"]}}"#
            ]), now: { now }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: home),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        // A soft provider warning explains the missing scope — not a hard error badge, and the live-usage
        // meters stay blank (no "Session" line) rather than silently loading nothing.
        XCTAssertEqual(snapshot.warning, ClaudeUsageMapper.missingProfileScopeWarning)
        XCTAssertNil(badge(snapshot.lines, "Error"))
        XCTAssertNil(snapshot.line(label: "Session"))
        // The usage endpoint was never called — that's the whole point of the scope gate.
        XCTAssertFalse(httpClient.requests.contains { $0.url.absoluteString.hasSuffix("/api/oauth/usage") })
        // Local spend tiles are unaffected and still load.
        XCTAssertNotNil(values(snapshot.lines, "Today"))
        XCTAssertEqual(snapshot.plan, "Max 5x")
    }

    func testUnknownScopesWithExplicitProfileScope403WarnsWithoutCallingTokenExpired() async {
        // Older credential files can omit `scopes`. Keep allowing those tokens through, then classify
        // Anthropic's documented 403 body before the generic 401/403 token-refresh path can call it expired.
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"max"}}"#
        ])
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 403,
            headers: [:],
            body: Data("OAuth token does not meet scope requirement user:profile".utf8)
        ))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: files, now: { Date() }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.warning, ClaudeUsageMapper.missingProfileScopeWarning)
        XCTAssertNil(badge(snapshot.lines, "Error"))
        XCTAssertNil(snapshot.line(label: "Session"))
        XCTAssertEqual(httpClient.requests.filter { $0.url.path == "/api/oauth/usage" }.count, 1)
        XCTAssertFalse(httpClient.requests.contains { $0.url.path == "/v1/oauth/token" })
    }

    func testGeneric403WithoutMissingProfileScopeRemainsAuthFailure() async {
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"max"}}"#
        ])
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 403,
            headers: [:],
            body: Data("Forbidden".utf8)
        ))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: files, now: { Date() }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeAuthError.tokenExpired.localizedDescription)
        XCTAssertNil(snapshot.warning)
        XCTAssertEqual(httpClient.requests.filter { $0.url.path == "/api/oauth/usage" }.count, 1)
    }

    func testPermissionRequiredClaudeCodeKeychainRemainsDetectedWithoutPrompt() async {
        let keychain = PermissionRequiredClaudeCodeKeychain()
        let authStore = configuredAuthStore(files: FakeFiles(), keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        defer { resetKeychainPermissionState(for: authStore) }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: FakeHTTPClient(response: HTTPResponse(
                statusCode: 200, headers: [:], body: Data()
            ))),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let hasLocalCredentials = await provider.hasLocalCredentials()

        XCTAssertTrue(hasLocalCredentials)
        assertClaudeKeychainProbesStayedSilent(keychain, authStore: authStore)
        XCTAssertFalse(keychain.existenceProbes.isEmpty, "detection should use the attributes-only presence probe")
    }

    func testPermissionRequiredClaudeCodeKeychainShowsActionableErrorWithoutAlternate() async {
        let keychain = PermissionRequiredClaudeCodeKeychain()
        let authStore = configuredAuthStore(files: FakeFiles(), keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        defer { resetKeychainPermissionState(for: authStore) }
        let httpClient = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeAuthError.credentialPermissionRequired.localizedDescription)
        XCTAssertEqual(snapshot.errorCategory, .credentialAccess)
        assertClaudeKeychainProbesStayedSilent(keychain, authStore: authStore)
        XCTAssertTrue(httpClient.requests.isEmpty, "no unreadable credential should be sent to the API")
    }

    func testClaudeCodeKeychainReadFailureStaysDetectedAndShowsCredentialAccessError() async {
        let keychain = ReadFailedClaudeCodeKeychain()
        let authStore = configuredAuthStore(files: FakeFiles(), keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        defer { resetKeychainPermissionState(for: authStore) }
        let httpClient = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let hasLocalCredentials = await provider.hasLocalCredentials()
        let snapshot = await provider.refresh()

        XCTAssertTrue(hasLocalCredentials, "an unavailable Keychain must remain detectable")
        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeAuthError.credentialKeychainReadFailed.localizedDescription)
        XCTAssertEqual(snapshot.errorCategory, .credentialAccess)
        XCTAssertTrue(httpClient.requests.isEmpty, "there is no usable credential to send to the API")
        XCTAssertFalse(keychain.interactionFlags.contains(true), "detection and background refresh stay prompt-free")
    }

    func testIndeterminateClaudeKeychainPresenceProbeKeepsProviderDetected() async {
        let keychain = IndeterminateClaudeCodeKeychain()
        let authStore = configuredAuthStore(files: FakeFiles(), keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        defer { resetKeychainPermissionState(for: authStore) }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: FakeHTTPClient(response: HTTPResponse(
                statusCode: 200, headers: [:], body: Data()
            ))),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let hasLocalCredentials = await provider.hasLocalCredentials()

        XCTAssertTrue(hasLocalCredentials, "a failed attributes probe means unknown, not absent")
        XCTAssertFalse(keychain.interactionFlags.contains(true))
    }

    func testClaudeCodeKeychainReadFailureDoesNotShadowValidFileCredential() async {
        let keychain = ReadFailedClaudeCodeKeychain()
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"file-token","subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let authStore = configuredAuthStore(files: files, keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        defer { resetKeychainPermissionState(for: authStore) }
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"five_hour":{"utilization":41,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
        ))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(Self.progress(snapshot.lines, "Session")?.used, 41)
        XCTAssertNil(badge(snapshot.lines, "Error"))
        XCTAssertFalse(httpClient.requests.isEmpty)
    }

    func testPermissionRequiredKeychainDoesNotShadowValidFileCredential() async {
        let keychain = PermissionRequiredClaudeCodeKeychain()
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"file-token","subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let authStore = configuredAuthStore(files: files, keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        defer { resetKeychainPermissionState(for: authStore) }
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"five_hour":{"utilization":27,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
        ))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(Self.progress(snapshot.lines, "Session")?.used, 27)
        XCTAssertNil(badge(snapshot.lines, "Error"))
        assertClaudeKeychainProbesStayedSilent(keychain, authStore: authStore)
    }

    func testPermissionRequiredKeychainSurvivesRejectedFileTokenAndMissingDesktop() async {
        let keychain = PermissionRequiredClaudeCodeKeychain()
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"file-token","subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let authStore = configuredAuthStore(files: files, keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        defer { resetKeychainPermissionState(for: authStore) }
        let httpClient = FakeHTTPClient(response: HTTPResponse(statusCode: 401, headers: [:], body: Data()))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeAuthError.credentialPermissionRequired.localizedDescription)
        XCTAssertEqual(snapshot.errorCategory, .credentialAccess)
        XCTAssertEqual(httpClient.requests.filter { $0.url.path == "/api/oauth/usage" }.count, 1)
        XCTAssertFalse(httpClient.requests.contains { $0.url.path == "/v1/oauth/token" })
        assertClaudeKeychainProbesStayedSilent(keychain, authStore: authStore)
    }

    func testSupersededManualRefreshStopsBeforeFileFallbackAndUsageRequest() async throws {
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"file-token","subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let authStore = configuredAuthStore(files: files, now: { Date() })
        let keychain = BlockingClaudeCodeKeychain(service: try XCTUnwrap(authStore.keychainServiceCandidates().first))
        let store = configuredAuthStore(files: files, keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: store)
        defer { resetKeychainPermissionState(for: store) }
        defer { keychain.releaseFirstRead.signal() }
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"five_hour":{"utilization":27,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
        ))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: store,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let olderRefresh = Task {
            await withManualRefresh { await provider.refresh() }
        }
        let firstReadStarted = await withCheckedContinuation {
            (continuation: CheckedContinuation<DispatchTimeoutResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: keychain.firstReadStarted.wait(timeout: .now() + TestLimit.hang))
            }
        }
        XCTAssertEqual(firstReadStarted, .success)

        _ = await withManualRefresh { ProviderRefreshContext.manualActionID }
        keychain.releaseFirstRead.signal()
        _ = await olderRefresh.value

        XCTAssertEqual(keychain.reads.map(\.interactionAllowed), [false])
        XCTAssertTrue(httpClient.requests.isEmpty, "a superseded refresh must not try the valid file fallback")
    }

    func testMalformedPresentCredentialsFileStaysDetectedAndRefreshShowsRepairError() async {
        let malformedFiles = [
            "not-json",
            #"{"claudeAiOauth":{"accessToken":"   "}}"#
        ]
        for fileContents in malformedFiles {
            let files = FakeFiles(["/tmp/claude/.credentials.json": fileContents])
            let authStore = configuredAuthStore(files: files, keychain: FakeKeychain(), now: { Date() })
            resetKeychainPermissionState(for: authStore)
            let provider = ClaudeSwiftReferenceProvider(
                authStore: authStore,
                usageClient: ClaudeUsageClient(httpClient: FakeHTTPClient(response: HTTPResponse(
                    statusCode: 200, headers: [:], body: Data()
                ))),
                logUsageScanner: ClaudeLogFixture.scanner(home: nil),
                pricing: { TestPricing.bundled }
            )

            let hasLocalCredentials = await provider.hasLocalCredentials()
            XCTAssertTrue(hasLocalCredentials, "present invalid credentials must remain detected")
            let snapshot = await provider.refresh()
            XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeCredentialsInvalidError().localizedDescription)
            XCTAssertEqual(snapshot.errorCategory, .authInvalid)
        }
    }

    func testMalformedCredentialsFileDoesNotShadowValidKeychainCredential() async {
        let files = FakeFiles(["/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":" "}}"#])
        let keychain = ServiceKeychain()
        let authStore = configuredAuthStore(files: files, keychain: keychain, now: { Date() })
        resetKeychainPermissionState(for: authStore)
        keychain.currentUserValues[authStore.keychainServiceCandidates().first!] =
            #"{"claudeAiOauth":{"accessToken":"keychain-token","subscriptionType":"max","scopes":["user:profile"]}}"#
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"five_hour":{"utilization":35,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
        ))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(Self.progress(snapshot.lines, "Session")?.used, 35)
        XCTAssertNil(badge(snapshot.lines, "Error"))
    }

    func testUnreadableCredentialsFileCountsAsConfiguredAndRefreshShowsRepairError() async {
        let authStore = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
            files: ClaudeUnreadableCredentialFiles(),
            keychain: FakeKeychain()
        )
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: FakeHTTPClient(response: HTTPResponse(
                statusCode: 200, headers: [:], body: Data()
            ))),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let hasLocalCredentials = await provider.hasLocalCredentials()
        XCTAssertTrue(hasLocalCredentials)

        let snapshot = await provider.refresh()

        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeCredentialsUnreadableError().localizedDescription)
        XCTAssertEqual(snapshot.errorCategory, .credentialAccess)
        XCTAssertFalse(snapshot.lines.contains { $0.label == "Not logged in" })
    }

    func testUnreadableDesktopConfigCountsAsConfiguredAndRefreshShowsRepairErrorWithoutPrompt() async {
        let keyReader = NoPromptClaudeDesktopKeyReader()
        let desktop = ClaudeDesktopAuthStore(
            files: ClaudeUnreadableDesktopConfigFiles(
                path: "/fixture-home/Library/Application Support/Claude/config.json"
            ),
            keyReader: keyReader,
            homeDirectory: { URL(fileURLWithPath: "/fixture-home", isDirectory: true) }
        )
        let authStore = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
            files: FakeFiles(),
            keychain: FakeKeychain(),
            desktop: desktop,
            desktopOnly: true
        )
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: FakeHTTPClient(response: HTTPResponse(
                statusCode: 200, headers: [:], body: Data()
            ))),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            pricing: { TestPricing.bundled }
        )

        let hasLocalCredentials = await provider.hasLocalCredentials()
        XCTAssertTrue(hasLocalCredentials)

        let snapshot = await provider.refresh()

        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeDesktopCredentialsUnreadableError().localizedDescription)
        XCTAssertEqual(snapshot.errorCategory, .credentialAccess)
        XCTAssertTrue(keyReader.calls.isEmpty, "first-run detection and the failed config probe must not prompt")
    }

    func testLiveClaudeUsageReportsResetFields() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENUSAGE_LIVE_CLAUDE"] == "1")

        let store = ClaudeAuthStore()
        guard let state = store.loadCredentialCandidates().first else {
            throw XCTSkip("No Claude credentials on this machine")
        }

        let response = try await ClaudeUsageClient().fetchUsage(
            accessToken: state.oauth.accessToken ?? "",
            config: store.oauthConfig()
        )
        XCTAssertTrue((200..<300).contains(response.statusCode))
        let resetHeaders = response.headers.filter { $0.key.localizedCaseInsensitiveContains("reset") }
        print("LIVE response reset headers:", resetHeaders)

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        for key in ["five_hour", "seven_day", "seven_day_sonnet"] {
            guard let window = body[key] as? [String: Any] else { continue }
            print("LIVE \(key)=", window)
        }

        let mapped = try ClaudeUsageMapper.mapUsageResponse(
            response,
            credentials: state.oauth
        )
        for label in ["Session", "Weekly", "Sonnet"] {
            let resetsAt = Self.progress(mapped.lines, label)?.resetsAt
            print("LIVE mapped \(label) resetsAt=", resetsAt as Any)
        }
    }

    func testRetriesOnceAfter401AndPersistsRefreshedCredentials() async {
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"stale-token","refreshToken":"refresh-1","expiresAt":4102444800000,"subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let httpClient = RoutingHTTPClient { request in
            if request.url.absoluteString.hasSuffix("/api/oauth/usage") {
                let authorization = request.headers["Authorization"] ?? ""
                guard authorization.contains("fresh-token") else {
                    return HTTPResponse(statusCode: 401, headers: [:], body: Data())
                }
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"five_hour":{"utilization":25,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
                )
            }
            return HTTPResponse(
                statusCode: 200,
                headers: [:],
                body: Data(#"{"access_token":"fresh-token","refresh_token":"refresh-2","expires_in":3600}"#.utf8)
            )
        }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: files, now: { now }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertNotNil(snapshot.lines.first(where: { $0.label == "Session" }))
        let usageCalls = httpClient.requests.filter { $0.url.absoluteString.hasSuffix("/api/oauth/usage") }
        XCTAssertEqual(usageCalls.count, 2)
        let saved = files.files["/tmp/claude/.credentials.json"] ?? ""
        XCTAssertTrue(saved.contains("fresh-token"))
        XCTAssertTrue(saved.contains("refresh-2"))
    }

    func testFallsBackToFileWhenKeychainTokenIsLockedOut() async {
        // #687: a stale/locked-out token sits in the keychain (its refresh token is server-revoked →
        // invalid_grant → "session expired") while a fresh external `claude` re-login wrote a working
        // token to the file. The refresh must fall through to the file source and recover instead of
        // surfacing the stale keychain error until the app is restarted.
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"fresh-access","refreshToken":"fresh-refresh","expiresAt":4070908800000,"subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let keychain = ServiceKeychain()
        let authStore = configuredAuthStore(files: files, keychain: keychain, now: { now })
        // The keychain is always probed first (it's the source of truth), so this exercises the
        // auth-failure fallback: the stale keychain token's refresh is revoked, and recovery comes from
        // falling through to the fresh file token — not from any expiry-based reordering.
        let hashedService = authStore.keychainServiceCandidates().first!
        keychain.currentUserValues[hashedService] = #"{"claudeAiOauth":{"accessToken":"stale-access","refreshToken":"stale-refresh","expiresAt":4102444800000,"subscriptionType":"max","scopes":["user:profile"]}}"#

        let httpClient = RoutingHTTPClient { request in
            if request.url.absoluteString.hasSuffix("/api/oauth/usage") {
                let authorization = request.headers["Authorization"] ?? ""
                guard authorization.contains("fresh-access") else {
                    return HTTPResponse(statusCode: 401, headers: [:], body: Data())
                }
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"five_hour":{"utilization":42,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
                )
            }
            // Refresh endpoint: only the stale candidate reaches here, and its refresh token is revoked.
            return HTTPResponse(statusCode: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8))
        }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        // Recovered from the file source: plan + usage reflect the fresh token, with no error badge.
        XCTAssertEqual(snapshot.plan, "Pro")
        XCTAssertEqual(Self.progress(snapshot.lines, "Session")?.used, 42)
        XCTAssertNil(badge(snapshot.lines, "Error"))
    }

    func testOrganizationBoundProviderRejectsForeignTokensBeforeFetchingUsage() async {
        let account = "11111111-1111-4111-8111-111111111111"
        let organization = "22222222-2222-4222-8222-222222222222"
        let wrongOrganization = "33333333-3333-4333-8333-333333333333"
        let files = FakeFiles([
            "/tmp/claude/.credentials.json":
                #"{"claudeAiOauth":{"accessToken":"owned-token","expiresAt":4102444800000,"subscriptionType":"team","scopes":["user:profile"]}}"#
        ])
        let keychain = ServiceKeychain()
        let authStore = ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
            files: files, keychain: keychain, expectedIdentityKey: "\(account)|\(organization)"
        )
        keychain.currentUserValues[authStore.keychainServiceCandidates().first!] =
            #"{"claudeAiOauth":{"accessToken":"foreign-token","expiresAt":4102444800000,"subscriptionType":"max","scopes":["user:profile"]}}"#
        let httpClient = RoutingHTTPClient { request in
            let authorization = request.headers["Authorization"] ?? ""
            if request.url.path == "/api/oauth/profile" {
                let tokenOrganization = authorization == "Bearer foreign-token" ? wrongOrganization : organization
                return HTTPResponse(
                    statusCode: 200, headers: [:],
                    body: Data(#"{"account":{"uuid":"\#(account)"},"organization":{"uuid":"\#(tokenOrganization)"}}"#.utf8)
                )
            }
            XCTAssertEqual(request.url.path, "/api/oauth/usage")
            XCTAssertEqual(authorization, "Bearer owned-token")
            return HTTPResponse(
                statusCode: 200, headers: [:],
                body: Data(#"{"five_hour":{"utilization":42,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
            )
        }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore, usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil), pricing: { TestPricing.bundled }
        )

        let first = await provider.refresh()
        let second = await provider.refresh()

        XCTAssertEqual(Self.progress(first.lines, "Session")?.used, 42)
        XCTAssertEqual(Self.progress(second.lines, "Session")?.used, 42)
        XCTAssertEqual(httpClient.requests.filter {
            $0.url.path == "/api/oauth/profile" && $0.headers["Authorization"] == "Bearer owned-token"
        }.count, 1)
        XCTAssertEqual(httpClient.requests.filter { $0.url.path == "/api/oauth/usage" }.count, 2)
    }

    func testSurfacesAuthErrorWhenAllCredentialSourcesAreExpired() async {
        // The fallback must not mask a genuine all-sources-expired state: when both keychain and file
        // tokens are revoked, the refresh fails loudly with the auth error rather than silently
        // recovering or dropping it.
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"file-stale","refreshToken":"file-refresh","expiresAt":4070908800000,"subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let keychain = ServiceKeychain()
        let authStore = configuredAuthStore(files: files, keychain: keychain, now: { now })
        let hashedService = authStore.keychainServiceCandidates().first!
        keychain.currentUserValues[hashedService] = #"{"claudeAiOauth":{"accessToken":"keychain-stale","refreshToken":"keychain-refresh","expiresAt":4102444800000,"subscriptionType":"max","scopes":["user:profile"]}}"#

        // Every usage call 401s and every refresh is revoked → both sources are dead.
        let httpClient = RoutingHTTPClient { request in
            if request.url.absoluteString.hasSuffix("/api/oauth/usage") {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8))
        }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: authStore,
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeAuthError.sessionExpired.localizedDescription)
    }

    func testNoCredentialsReportsNotLoggedIn() async {
        func makeProvider(files: FakeFiles) -> ClaudeSwiftReferenceProvider {
            ClaudeSwiftReferenceProvider(
                authStore: ClaudeAuthStore(
                    environment: FakeEnvironment(),
                    files: files,
                    keychain: FakeKeychain()
                ),
                usageClient: ClaudeUsageClient(httpClient: FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data()))),
                logUsageScanner: ClaudeLogFixture.scanner(home: nil),
                pricing: { TestPricing.bundled }
            )
        }

        let snapshot = await makeProvider(files: FakeFiles()).refresh()
        XCTAssertEqual(badge(snapshot.lines, "Error"), ClaudeAuthError.notLoggedIn.localizedDescription)
    }

    func testRateLimitedResponseMapsToRetryBadgeNotError() async {
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let httpClient = FakeHTTPClient(response: HTTPResponse(
            statusCode: 429,
            headers: ["retry-after": "600"],
            body: Data()
        ))
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: FakeFiles([
                "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"pro","scopes":["user:profile"]}}"#
            ]), now: { now }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.plan, "Pro")
        XCTAssertEqual(badge(snapshot.lines, "Status")?.hasPrefix("Rate limited"), true)
        // The badge/note lines only render when enabled in the layout, so the state must also reach the
        // provider header warning (amber triangle) — without it the default dashboard is silently blank.
        XCTAssertEqual(
            snapshot.warning,
            "Updates blocked by Anthropic. Be patient — manual refreshes will make it worse. Retrying in ~10m."
        )
    }

    func testRateLimitServesLastGoodUsageThenBacksOff() async {
        // Tier 2: once a live fetch succeeds, a subsequent 429 keeps showing the cached bars (with a
        // staleness note) instead of a bare badge, and the cooldown then skips the live call entirely so
        // a constantly-limited endpoint isn't hammered. Mirrors the legacy plugin's cache + 429 backoff.
        let t0 = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let clock = TestClock(t0)
        let usageCalls = CallCounter()
        let httpClient = RoutingHTTPClient { request in
            guard request.url.absoluteString.hasSuffix("/api/oauth/usage") else {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data())
            }
            if usageCalls.next() == 1 {
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"five_hour":{"utilization":25,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8)
                )
            }
            return HTTPResponse(statusCode: 429, headers: ["retry-after": "600"], body: Data())
        }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: FakeFiles([
                "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"pro","scopes":["user:profile"]}}"#
            ]), now: { clock.now }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { clock.now },
            pricing: { TestPricing.bundled }
        )

        // 1) Live fetch succeeds and is cached; no warning rides along.
        let first = await provider.refresh()
        XCTAssertEqual(Self.progress(first.lines, "Session")?.used, 25)
        XCTAssertNil(first.warning)

        // 2) 429: still shows the cached Session bar plus the staleness note, not a bare "Status" badge —
        // and the header warning flags the rate-limited state even when the note line isn't in the layout.
        let second = await provider.refresh()
        XCTAssertEqual(Self.progress(second.lines, "Session")?.used, 25)
        XCTAssertEqual(text(second.lines, "Note")?.contains("rate limited"), true)
        XCTAssertNil(badge(second.lines, "Status"))
        XCTAssertEqual(second.warning?.hasPrefix("Updates blocked by Anthropic"), true)

        // 3) Within the cooldown the live call is skipped entirely; the cached bar is still shown and the
        // warning persists.
        clock.set(t0.addingTimeInterval(60))
        let third = await provider.refresh()
        XCTAssertEqual(Self.progress(third.lines, "Session")?.used, 25)
        XCTAssertEqual(third.warning?.hasPrefix("Updates blocked by Anthropic"), true)
        XCTAssertEqual(httpClient.requests.filter { $0.url.absoluteString.hasSuffix("/api/oauth/usage") }.count, 2)
    }

    func testRefreshSurfacesRequestFailureForNonOAuthRefreshErrorBody() async {
        // The usage call 401s (forcing a refresh); the refresh endpoint then returns a non-OAuth 400
        // (an HTML proxy/WAF page). The snapshot must report a request failure, NOT "token expired" —
        // a transport/infra error the user can't fix by re-logging in.
        let now = OpenUsageISO8601.date(from: "2026-02-20T16:00:00.000Z")!
        let files = FakeFiles([
            "/tmp/claude/.credentials.json": #"{"claudeAiOauth":{"accessToken":"stale-token","refreshToken":"refresh-1","expiresAt":4102444800000,"subscriptionType":"pro","scopes":["user:profile"]}}"#
        ])
        let httpClient = RoutingHTTPClient { request in
            if request.url.absoluteString.hasSuffix("/api/oauth/usage") {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            return HTTPResponse(statusCode: 400, headers: [:], body: Data("<html>Bad Gateway</html>".utf8))
        }
        let provider = ClaudeSwiftReferenceProvider(
            authStore: configuredAuthStore(files: files, now: { now }),
            usageClient: ClaudeUsageClient(httpClient: httpClient),
            logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            now: { now },
            pricing: { TestPricing.bundled }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(badge(snapshot.lines, "Error"), ProviderUsageErrorText.requestFailed(statusCode: 400))
    }

    private func configuredAuthStore(
        files: FakeFiles,
        keychain: KeychainAccessing = FakeKeychain(),
        now: @escaping @Sendable () -> Date
    ) -> ClaudeAuthStore {
        ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
            files: files,
            keychain: keychain,
            now: now
        )
    }

    private func resetKeychainPermissionState(for authStore: ClaudeAuthStore) {
        for service in authStore.keychainServiceCandidates() {
            KeychainPermissionGate.shared.reset(KeychainItemKey(
                service: service,
                account: currentUserKeychainAccount()
            ))
            KeychainPermissionGate.shared.reset(KeychainItemKey(service: service))
        }
    }

    private func assertClaudeKeychainProbesStayedSilent(
        _ keychain: PermissionRequiredClaudeCodeKeychain,
        authStore: ClaudeAuthStore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let services = authStore.keychainServiceCandidates()
        XCTAssertEqual(
            keychain.readInteractionFlags,
            Array(repeating: false, count: services.count),
            "every current-user candidate must stay prompt-free",
            file: file,
            line: line
        )
        XCTAssertEqual(
            keychain.readServices,
            services,
            "each distinct service candidate is tried once",
            file: file,
            line: line
        )
        XCTAssertEqual(
            keychain.readScopes,
            Array(repeating: "current-user", count: services.count),
            file: file,
            line: line
        )
    }

    private func badge(_ lines: [MetricLine], _ label: String) -> String? {
        guard case .badge(_, let value, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return value
    }

    private func values(_ lines: [MetricLine], _ label: String) -> [MetricValue]? {
        guard case .values(_, let values, _, _, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return values
    }

    private func text(_ lines: [MetricLine], _ label: String) -> String? {
        guard case .text(_, let value, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return value
    }

    private static func progress(_ lines: [MetricLine], _ label: String) -> (used: Double, limit: Double, resetsAt: Date?, periodDurationMs: Int?)? {
        guard case .progress(_, let used, let limit, _, let resetsAt, let periodDurationMs, _, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return (used, limit, resetsAt, periodDurationMs)
    }
}

private struct ClaudeCancellationHTTPClient: HTTPClient {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw CancellationError()
    }
}

/// A monotonic call counter for stateful `RoutingHTTPClient` handlers (e.g. "succeed once, then 429").
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}

/// A mutable clock so a test can advance `now` between refreshes to exercise time-based gates.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func set(_ value: Date) {
        lock.lock(); defer { lock.unlock() }
        self.value = value
    }
}

/// Models a credentials file that exists but whose contents cannot be read.
private struct ClaudeUnreadableCredentialFiles: TextFileAccessing {
    private let credentialsPath = "/tmp/claude/.credentials.json"

    func exists(_ path: String) -> Bool {
        path == credentialsPath
    }

    func readTextIfPresent(_ path: String) throws -> String? {
        guard exists(path) else { return nil }
        throw CocoaError(.fileReadNoPermission)
    }

    func readText(_ path: String) throws -> String {
        throw CocoaError(.fileReadNoPermission)
    }

    func writeText(_ path: String, _ text: String) throws {
        throw CocoaError(.fileWriteNoPermission)
    }

    func remove(_ path: String) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

private final class PermissionRequiredClaudeCodeKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedReadFlags: [Bool] = []
    private var recordedReadServices: [String] = []
    private var recordedReadScopes: [String] = []
    private var recordedExistenceProbes: [String] = []

    var readInteractionFlags: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return recordedReadFlags
    }

    var existenceProbes: [String] {
        lock.lock(); defer { lock.unlock() }
        return recordedExistenceProbes
    }

    var readServices: [String] {
        lock.lock(); defer { lock.unlock() }
        return recordedReadServices
    }

    var readScopes: [String] {
        lock.lock(); defer { lock.unlock() }
        return recordedReadScopes
    }

    func readGenericPassword(service: String) throws -> String? { nil }

    func readGenericPassword(service: String, allowInteraction: Bool) throws -> String? {
        recordRead(service: service, scope: "legacy", allowInteraction: allowInteraction)
        throw KeychainError.interactionNotAllowed
    }

    func readGenericPasswordForCurrentUser(service: String, allowInteraction: Bool) throws -> String? {
        recordRead(service: service, scope: "current-user", allowInteraction: allowInteraction)
        throw KeychainError.interactionNotAllowed
    }

    private func recordRead(service: String, scope: String, allowInteraction: Bool) {
        lock.lock()
        recordedReadFlags.append(allowInteraction)
        recordedReadServices.append(service)
        recordedReadScopes.append(scope)
        lock.unlock()
    }

    func genericPasswordExists(service: String) -> Bool? {
        lock.lock(); recordedExistenceProbes.append(service); lock.unlock()
        return true
    }

    func writeGenericPassword(service: String, value: String) throws {}
}

private final class BlockingClaudeCodeKeychain: KeychainAccessing, @unchecked Sendable {
    struct Read: Sendable {
        let service: String
        let interactionAllowed: Bool
    }

    private let serviceToBlock: String
    private let lock = NSLock()
    private var recordedReads: [Read] = []
    private var didBlockFirstRead = false
    let firstReadStarted = DispatchSemaphore(value: 0)
    let releaseFirstRead = DispatchSemaphore(value: 0)

    var reads: [Read] {
        lock.lock()
        defer { lock.unlock() }
        return recordedReads
    }

    init(service: String) {
        serviceToBlock = service
    }

    func readGenericPassword(service: String) throws -> String? { nil }

    func readGenericPassword(service: String, allowInteraction: Bool) throws -> String? {
        try recordAndRead(service: service, allowInteraction: allowInteraction)
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? { nil }

    func readGenericPasswordForCurrentUser(service: String, allowInteraction: Bool) throws -> String? {
        try recordAndRead(service: service, allowInteraction: allowInteraction)
    }

    func genericPasswordExists(service: String) -> Bool? { true }

    func writeGenericPassword(service: String, value: String) throws {}

    private func recordAndRead(service: String, allowInteraction: Bool) throws -> String? {
        lock.lock()
        recordedReads.append(Read(service: service, interactionAllowed: allowInteraction))
        let shouldBlock = service == serviceToBlock && !allowInteraction && !didBlockFirstRead
        if shouldBlock { didBlockFirstRead = true }
        lock.unlock()

        if shouldBlock {
            firstReadStarted.signal()
            guard releaseFirstRead.wait(timeout: .now() + TestLimit.hold) == .success else {
                throw KeychainError.readFailed("Timed out waiting for the test to release the Keychain read.")
            }
        }
        if allowInteraction {
            throw KeychainError.interactionNotAllowed
        }
        throw KeychainError.interactionNotAllowed
    }
}

private final class ReadFailedClaudeCodeKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedInteractionFlags: [Bool] = []

    var interactionFlags: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return recordedInteractionFlags
    }

    func readGenericPassword(service: String) throws -> String? {
        throw KeychainError.readFailed("test Keychain read failure")
    }

    func readGenericPassword(service: String, allowInteraction: Bool) throws -> String? {
        record(allowInteraction)
        throw KeychainError.readFailed("test Keychain read failure")
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? {
        throw KeychainError.readFailed("test Keychain read failure")
    }

    func readGenericPasswordForCurrentUser(service: String, allowInteraction: Bool) throws -> String? {
        record(allowInteraction)
        throw KeychainError.readFailed("test Keychain read failure")
    }

    func genericPasswordExists(service: String) -> Bool? { nil }

    func writeGenericPassword(service: String, value: String) throws {}

    private func record(_ allowInteraction: Bool) {
        lock.lock(); recordedInteractionFlags.append(allowInteraction); lock.unlock()
    }
}

private final class IndeterminateClaudeCodeKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedInteractionFlags: [Bool] = []

    var interactionFlags: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return recordedInteractionFlags
    }

    func readGenericPassword(service: String) throws -> String? { nil }

    func readGenericPassword(service: String, allowInteraction: Bool) throws -> String? {
        record(allowInteraction)
        return nil
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? { nil }

    func readGenericPasswordForCurrentUser(service: String, allowInteraction: Bool) throws -> String? {
        record(allowInteraction)
        return nil
    }

    func genericPasswordExists(service: String) -> Bool? { nil }

    func writeGenericPassword(service: String, value: String) throws {}

    private func record(_ allowInteraction: Bool) {
        lock.lock(); recordedInteractionFlags.append(allowInteraction); lock.unlock()
    }
}

private struct ClaudeUnreadableDesktopConfigFiles: TextFileAccessing {
    let path: String

    func exists(_ candidate: String) -> Bool { candidate == path }

    func readTextIfPresent(_ candidate: String) throws -> String? {
        guard exists(candidate) else { return nil }
        throw CocoaError(.fileReadNoPermission)
    }

    func readText(_ candidate: String) throws -> String {
        throw CocoaError(.fileReadNoPermission)
    }

    func writeText(_ candidate: String, _ text: String) throws {
        throw CocoaError(.fileWriteNoPermission)
    }

    func remove(_ candidate: String) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

private final class NoPromptClaudeDesktopKeyReader: ClaudeDesktopSafeStorageKeyReading, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCalls: [Bool] = []

    var calls: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return recordedCalls
    }

    func readPassword(allowInteraction: Bool) throws -> String? {
        lock.lock(); recordedCalls.append(allowInteraction); lock.unlock()
        return nil
    }
}

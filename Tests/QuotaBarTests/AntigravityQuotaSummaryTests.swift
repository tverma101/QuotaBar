import XCTest
@testable import QuotaBar

/// Covers the `RetrieveUserQuotaSummary` support added by the merged-pools + weekly-limits fix:
/// the lenient summary parser and the "a parsed summary is authoritative — even empty — and never
/// falls through to the legacy per-model endpoints" control flow on both transports.
final class AntigravityQuotaSummaryTests: XCTestCase {

    // MARK: - Helpers

    private func used(_ line: MetricLine?) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _, _)? = line else { return nil }
        return used
    }

    private func assertUsed(_ lines: [MetricLine]?, _ expected: [Double], file: StaticString = #filePath, line: UInt = #line) {
        let actual = lines?.map { used($0) } ?? []
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (actualValue, expectedValue) in zip(actual, expected) {
            XCTAssertEqual(actualValue ?? -1, expectedValue, accuracy: 0.0001, file: file, line: line)
        }
    }

    private func resetsAt(_ line: MetricLine?) -> Date? {
        guard case .progress(_, _, _, _, let resetsAt, _, _, _)? = line else { return nil }
        return resetsAt
    }

    private func periodMs(_ line: MetricLine?) -> Int? {
        guard case .progress(_, _, _, _, _, let periodMs, _, _)? = line else { return nil }
        return periodMs
    }

    /// All four buckets, in scrambled group order, with the shapes seen in live probes.
    private let fullGroupsJSON = """
    "groups":[
      {"displayName":"Claude and other models","buckets":[
        {"bucketId":"3p-weekly","displayName":"Weekly","window":"weekly","remainingFraction":1,"resetTime":"2026-07-06T07:00:00Z"},
        {"bucketId":"3p-5h","displayName":"5-hour","window":"5h","remainingFraction":0.4,"resetTime":"2026-07-02T15:30:00Z"}
      ]},
      {"displayName":"Gemini models","buckets":[
        {"bucketId":"gemini-5h","displayName":"5-hour","window":"5h","remainingFraction":0.75,"resetTime":"2026-07-02T16:00:00Z"},
        {"bucketId":"gemini-weekly","displayName":"Weekly","window":"weekly","remainingFraction":0.9,"resetTime":"2026-07-06T07:00:00Z"}
      ]}
    ]
    """

    // MARK: - Parser

    func testWrappedAndBarePayloadsProduceIdenticalFourLines() {
        let bare = AntigravityUsageMapper.parseQuotaSummary(Data("{\(fullGroupsJSON)}".utf8))
        let wrapped = AntigravityUsageMapper.parseQuotaSummary(Data("{\"response\":{\(fullGroupsJSON)}}".utf8))
        XCTAssertEqual(bare, wrapped)

        guard let lines = bare else { return XCTFail("full summary did not parse") }
        XCTAssertEqual(lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        assertUsed(lines, [25, 10, 60, 0])
        XCTAssertEqual(resetsAt(lines[0]), OpenUsageISO8601.date(from: "2026-07-02T16:00:00Z"))
        XCTAssertEqual(resetsAt(lines[2]), OpenUsageISO8601.date(from: "2026-07-02T15:30:00Z"))
        XCTAssertEqual(lines.map { periodMs($0) }, [
            MetricPeriod.sessionMs, MetricPeriod.weekMs, MetricPeriod.sessionMs, MetricPeriod.weekMs
        ])
    }

    func testBucketWithoutRemainingFractionDropsItsLineOnly() {
        // Never fabricate 0% or 100% from an absent fraction (a real-world third-party parser
        // regression came from defaulting to "full") — the bucket's line just drops.
        let json = """
        {"groups":[{"buckets":[
          {"bucketId":"gemini-5h","resetTime":"2026-07-02T16:00:00Z"},
          {"bucketId":"gemini-weekly","remainingFraction":0.5,"resetTime":"2026-07-06T07:00:00Z"}
        ]}]}
        """
        let lines = AntigravityUsageMapper.parseQuotaSummary(Data(json.utf8))
        XCTAssertEqual(lines?.map(\.label), ["Weekly"])
        XCTAssertEqual(used(lines?.first), 50)
        XCTAssertEqual(
            AntigravityUsageMapper.parseQuotaSummaryResult(Data(json.utf8))?.isComplete,
            false,
            "A missing known fraction cannot prove the omitted meter is gone"
        )
    }

    func testMalformedBucketDoesNotVoidTheEnvelope() {
        // One garbage element (not an object) and one wrong-typed fraction must not fail the whole
        // summary into the legacy fallback — the valid bucket survives.
        let json = """
        {"groups":[{"buckets":[
          "junk",
          {"bucketId":"3p-5h","remainingFraction":"lots"},
          {"bucketId":"gemini-5h","remainingFraction":0.25,"resetTime":"2026-07-02T16:00:00Z"}
        ]}]}
        """
        let lines = AntigravityUsageMapper.parseQuotaSummary(Data(json.utf8))
        XCTAssertEqual(lines?.map(\.label), ["Session"])
        XCTAssertEqual(used(lines?.first), 75)
    }

    func testMalformedGroupDoesNotDiscardReadableGroups() {
        let json = #"{"groups":["not a group",{"buckets":"wrong type"},{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.25}]}]}"#

        let parsed = AntigravityUsageMapper.parseQuotaSummaryResult(Data(json.utf8))

        XCTAssertEqual(parsed?.lines.map(\.label), ["Session"])
        XCTAssertEqual(used(parsed?.lines.first), 75)
        XCTAssertEqual(parsed?.isComplete, false)
    }

    func testMissingResetTimeYieldsNilResetsAt() {
        let json = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.5}]}]}"#
        let lines = AntigravityUsageMapper.parseQuotaSummary(Data(json.utf8))
        XCTAssertEqual(lines?.count, 1)
        XCTAssertEqual(used(lines?.first), 50)
        XCTAssertNil(resetsAt(lines?.first))
    }

    func testUnknownOrAbsentBucketIDIsSkippedNeverPooledByDisplayName() {
        // A future bucket (gemini-image-5h) and an id-less bucket must never join a pool via their
        // displayName — only the exact known bucketIds bind.
        let json = """
        {"groups":[{"buckets":[
          {"bucketId":"gemini-image-5h","displayName":"Session","window":"5h","remainingFraction":0.1},
          {"displayName":"Session","window":"5h","remainingFraction":0.2},
          {"bucketId":"gemini-5h","remainingFraction":0.75}
        ]}]}
        """
        let lines = AntigravityUsageMapper.parseQuotaSummary(Data(json.utf8))
        XCTAssertEqual(lines?.map(\.label), ["Session"])
        XCTAssertEqual(used(lines?.first), 25)
        XCTAssertEqual(
            AntigravityUsageMapper.parseQuotaSummaryResult(Data(json.utf8))?.isComplete,
            false,
            "Unknown bucket IDs keep omitted prior meters until the schema is understood"
        )
    }

    func testUnknownBucketDoesNotAgeQuotaWhenEveryKnownMeterWasRefreshed() throws {
        let json = """
        {"groups":[{"buckets":[
          {"bucketId":"gemini-5h","remainingFraction":0.75},
          {"bucketId":"gemini-weekly","remainingFraction":0.8},
          {"bucketId":"3p-5h","remainingFraction":0.65},
          {"bucketId":"3p-weekly","remainingFraction":0.55},
          {"bucketId":"future-pool","remainingFraction":0.1}
        ]}]}
        """
        let parsed = try XCTUnwrap(AntigravityUsageMapper.parseQuotaSummaryResult(Data(json.utf8)))
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let old = now.addingTimeInterval(-3_600)
        let previous = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            lines: AntigravityUsageMapper.summaryBuckets.map {
                .progress(label: $0.label, used: 50, limit: 100, format: .percent)
            },
            refreshedAt: old
        )
        let incoming = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            lines: parsed.lines,
            refreshedAt: now,
            replacesPriorQuotaProgress: parsed.isComplete
        )

        XCTAssertFalse(parsed.isComplete, "Unknown IDs remain visible as schema drift")
        XCTAssertEqual(incoming.mergingMenuBarUpdate(over: previous).quotaRefreshedAt, now)
        XCTAssertEqual(incoming.preservingOmittedQuotaProgress(over: previous).quotaRefreshedAt, now)
    }

    func testDuplicateKnownBucketsKeepWorstFractionAndRemainIncomplete() throws {
        let duplicateValues = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8},{"bucketId":"gemini-5h","remainingFraction":0.2}]}]}"#
        let parsed = try XCTUnwrap(AntigravityUsageMapper.parseQuotaSummaryResult(Data(duplicateValues.utf8)))
        XCTAssertEqual(parsed.lines.map(\.label), ["Session"])
        XCTAssertEqual(used(parsed.lines.first) ?? -1, 80, accuracy: 0.0001)
        XCTAssertFalse(parsed.isComplete)

        let duplicateMissingValue = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8},{"bucketId":"gemini-5h"}]}]}"#
        let incomplete = try XCTUnwrap(AntigravityUsageMapper.parseQuotaSummaryResult(Data(duplicateMissingValue.utf8)))
        XCTAssertEqual(used(incomplete.lines.first) ?? -1, 20, accuracy: 0.0001)
        XCTAssertFalse(incomplete.isComplete)
    }

    func testWeeklyOnlyAndSessionOnlyShapes() {
        // Free tier may lack the 5h buckets; Ultra may lack the weekly ones. Both are valid summaries.
        let weeklyOnly = """
        {"response":{"groups":[{"buckets":[
          {"bucketId":"gemini-weekly","remainingFraction":0.8},
          {"bucketId":"3p-weekly","remainingFraction":0.6}
        ]}]}}
        """
        let weeklyLines = AntigravityUsageMapper.parseQuotaSummary(Data(weeklyOnly.utf8))
        XCTAssertEqual(weeklyLines?.map(\.label), ["Weekly", "Claude Weekly"])
        XCTAssertEqual(weeklyLines?.compactMap { periodMs($0) }, [MetricPeriod.weekMs, MetricPeriod.weekMs])

        let sessionOnly = """
        {"groups":[{"buckets":[
          {"bucketId":"gemini-5h","remainingFraction":0.8},
          {"bucketId":"3p-5h","remainingFraction":0.6}
        ]}]}
        """
        let sessionLines = AntigravityUsageMapper.parseQuotaSummary(Data(sessionOnly.utf8))
        XCTAssertEqual(sessionLines?.map(\.label), ["Session", "Claude"])
        XCTAssertEqual(sessionLines?.compactMap { periodMs($0) }, [MetricPeriod.sessionMs, MetricPeriod.sessionMs])
    }

    func testUndecodableOrGrouplessBodyIsNotASummary() {
        XCTAssertNil(AntigravityUsageMapper.parseQuotaSummary(Data("not json".utf8)))
        XCTAssertNil(AntigravityUsageMapper.parseQuotaSummary(Data("{}".utf8)))
        XCTAssertNil(AntigravityUsageMapper.parseQuotaSummary(Data(#"{"response":{}}"#.utf8)))
    }

    func testEmptyGroupsParseAsAuthoritativeEmptySummary() {
        // Non-nil-but-empty means "the summary answered and there are no usable buckets" — the caller
        // must stop there, never fall into the legacy chain that fabricates 100%-used.
        XCTAssertEqual(AntigravityUsageMapper.parseQuotaSummary(Data(#"{"groups":[]}"#.utf8)), [])
        XCTAssertEqual(AntigravityUsageMapper.parseQuotaSummary(Data(#"{"response":{"groups":[]}}"#.utf8)), [])
        XCTAssertEqual(
            AntigravityUsageMapper.parseQuotaSummaryResult(Data(#"{"groups":[]}"#.utf8))?.isComplete,
            true
        )
    }

    func testMissingOrNullGroupBucketsAreIncompleteButExplicitEmptyBucketsAreComplete() {
        for json in [#"{"groups":[{}]}"#, #"{"groups":[{"buckets":null}]}"#] {
            let parsed = AntigravityUsageMapper.parseQuotaSummaryResult(Data(json.utf8))
            XCTAssertEqual(parsed?.lines, [])
            XCTAssertEqual(parsed?.isComplete, false, "Missing bucket data cannot clear cached quota meters")
        }

        let empty = AntigravityUsageMapper.parseQuotaSummaryResult(
            Data(#"{"groups":[{"buckets":[]},{"buckets":[]}]}"#.utf8)
        )
        XCTAssertEqual(empty?.lines, [])
        XCTAssertEqual(empty?.isComplete, true, "Explicit empty arrays remain authoritative")
    }

    // MARK: - Label binding (metricLabel == MetricLine.label, exact string)

    @MainActor
    func testDescriptorLabelsMatchMapperEmittedLabels() {
        let descriptorLabels = Set(
            AntigravityProvider(quotaAccess: .ownerBuild).widgetDescriptors
                .filter { !$0.limitResources.isEmpty }
                .map(\.metricLabel)
        )
        let sharedLabels = descriptorLabels.subtracting([AntigravityMetric.argonWeeklyLabel])
        XCTAssertEqual(Set(AntigravityUsageMapper.summaryBuckets.map(\.label)), sharedLabels)

        let summaryLines = AntigravityUsageMapper.parseQuotaSummary(Data("{\(fullGroupsJSON)}".utf8)) ?? []
        XCTAssertEqual(Set(summaryLines.map(\.label)), sharedLabels)

        // The legacy path emits the two 5h pool labels — a strict subset of the descriptors.
        let legacyLabels = Set(AntigravityUsageMapper.buildLines([
            AntigravityModelConfig(label: "Gemini 3 Pro", modelID: "a", remainingFraction: 1, resetTime: nil),
            AntigravityModelConfig(label: "Claude Opus", modelID: "b", remainingFraction: 1, resetTime: nil)
        ]).map(\.label))
        XCTAssertEqual(legacyLabels, ["Session", "Claude"])
        XCTAssertTrue(legacyLabels.isSubset(of: descriptorLabels))
    }

    // MARK: - Provider integration: Cloud Code transport

    @MainActor
    private func makeCloudCodeProvider(routing: RoutingHTTPClient) -> AntigravityProvider {
        let inner = #"{"token":{"access_token":"ya29.kc","refresh_token":"1//r","expiry":"2099-01-01T00:00:00Z"}}"#
        let wrapped = "go-keyring-base64:" + Data(inner.utf8).base64EncodedString()
        return AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: FakeKeychain(wrapped), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: NoProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )
    }

    @MainActor
    func testCloudCodeSummaryProducesFourMetersAndPlan() async {
        let groupsJSON = fullGroupsJSON
        let routing = RoutingHTTPClient { request in
            let path = request.url.path
            if path.contains("retrieveUserQuotaSummary") {
                // The remote endpoint returns the payload bare (no "response" wrapper).
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("{\(groupsJSON)}".utf8))
            }
            if path.contains("loadCodeAssist") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"paidTier":{"name":"Google AI Pro"}}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing)

        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.plan, "Pro")
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        assertUsed(snapshot.lines, [25, 10, 60, 0])
        XCTAssertFalse(routing.requests.contains { $0.url.path.contains("fetchAvailableModels") },
                       "a parsed summary must not touch the legacy model endpoints")
    }

    @MainActor
    func testCloudCodeAuthoritativeEmptySummarySkipsLegacyChain() async {
        // A 200 summary with zero usable buckets is still the answer: the provider must return a
        // non-error snapshot with empty lines ("No data" rows) — even when the plan lookup fails —
        // and must never call fetchAvailableModels / retrieveUserQuota, which would fabricate
        // 100%-used meters from missing quota info.
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("retrieveUserQuotaSummary") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"groups":[]}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing)

        let snapshot = await ProviderRefreshContext.$scope.withValue(.menuBar) {
            await provider.refresh()
        }
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertTrue(snapshot.lines.isEmpty)
        XCTAssertNil(snapshot.plan)
        XCTAssertEqual(snapshot.replacesPriorQuotaProgress, true)
        XCTAssertFalse(routing.requests.contains { $0.url.path.contains("fetchAvailableModels") })
        XCTAssertFalse(routing.requests.contains { $0.url.path == AntigravityUsageClient.retrieveQuotaPath })

        let previous = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            plan: "Pro",
            lines: [.progress(label: "Session", used: 40, limit: 100, format: .percent)]
        )
        let merged = snapshot.mergingMenuBarUpdate(over: previous)
        XCTAssertNil(merged.lines.first { if case .progress = $0 { return true }; return false })
        XCTAssertEqual(merged.plan, "Pro", "Quota replacement must preserve independently fetched plan state")
        XCTAssertEqual(merged.quotaRefreshedAt, snapshot.refreshedAt)
    }

    @MainActor
    func testMalformedCloudCodeSummaryDoesNotFallThroughToFabricatedLegacyMeters() async {
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("retrieveUserQuotaSummary") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"groups":[{"buckets":"broken"}]}"#.utf8))
            }
            if request.url.path.contains("loadCodeAssist") {
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            if request.url.path.contains("fetchAvailableModels") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"models":{"m":{"model":"m","displayName":"Gemini 3.6 Flash"}}}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }

        let snapshot = await makeCloudCodeProvider(routing: routing).refresh()

        XCTAssertFalse(snapshot.lines.contains { if case .progress = $0 { return true }; return false })
        XCTAssertEqual(snapshot.replacesPriorQuotaProgress, false)
        XCTAssertTrue(snapshot.warning?.contains("could not be read") == true)
        XCTAssertFalse(routing.requests.contains { $0.url.path.contains("fetchAvailableModels") })
        XCTAssertFalse(routing.requests.contains { $0.url.path == AntigravityUsageClient.retrieveQuotaPath })
    }

    @MainActor
    func testUnreadableConversationStoresProducePersistentHistoryWarningWithoutPriorCache() async {
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("retrieveUserQuotaSummary") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"groups":[]}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let credentials = #"{"token":{"access_token":"ya29.test","refresh_token":"refresh-test","expiry":"2099-01-01T00:00:00Z"}}"#
        let wrappedCredentials = "go-keyring-base64:" + Data(credentials.utf8).base64EncodedString()
        let scanner = AntigravityDbUsageScanner(conversationDiscovery: {
            .init(directories: [], failures: ["/private/antigravity/conversations": "permission denied"])
        })
        let provider = AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: FakeKeychain(wrappedCredentials), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: NoProcessRunner()),
            dbUsageScanner: scanner,
            quotaAccess: .ownerBuild
        )

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.usageHistory)
        XCTAssertTrue(snapshot.historyWarning?.contains("could not be updated") == true)
        XCTAssertNil(snapshot.warning, "a history read warning must not overwrite quota warning state")
    }

    @MainActor
    func testCloudCodePartialSummaryRetainsOmittedMetersAsOldData() async {
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("retrieveUserQuotaSummary") {
                let body = #"{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8},{"bucketId":"gemini-image-5h","remainingFraction":0.2}]}]}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            if request.url.path.contains("loadCodeAssist") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"paidTier":{"name":"Google AI Pro"}}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let provider = makeCloudCodeProvider(routing: routing)
        let snapshot = await ProviderRefreshContext.$scope.withValue(.menuBar) {
            await provider.refresh()
        }
        let previousTime = snapshot.refreshedAt.addingTimeInterval(-3 * 60 * 60)
        let previous = ProviderSnapshot(
            providerID: "antigravity",
            displayName: "Antigravity",
            plan: "Pro",
            lines: [
                .progress(label: "Session", used: 50, limit: 100, format: .percent),
                .progress(label: "Weekly", used: 70, limit: 100, format: .percent)
            ],
            refreshedAt: previousTime
        )

        let merged = snapshot.mergingMenuBarUpdate(over: previous)

        XCTAssertEqual(snapshot.lines.map(\.label), ["Session"])
        XCTAssertEqual(snapshot.replacesPriorQuotaProgress, false)
        XCTAssertEqual(merged.lines.compactMap { line -> String? in
            guard case .progress = line else { return nil }
            return line.label
        }, ["Session", "Weekly"])
        XCTAssertEqual(merged.quotaRefreshedAt, previousTime)
        XCTAssertEqual(merged.plan, "Pro")
    }

    @MainActor
    func testAllCloudCodeQuotaEndpointsMissingIsNotReportedAsTransientOutage() async {
        let routing = RoutingHTTPClient { _ in HTTPResponse(statusCode: 404, headers: [:], body: Data()) }
        let snapshot = await makeCloudCodeProvider(routing: routing).refresh()

        XCTAssertEqual(snapshot.errorCategory, .notAvailable)
        guard case .badge(_, let text, _, _)? = snapshot.lines.first else {
            return XCTFail("The missing endpoint should surface a provider error row")
        }
        XCTAssertTrue(text.contains("supported usage endpoint"))
    }

    // MARK: - Provider integration: language-server transport

    @MainActor
    private func makeLSProvider(routing: RoutingHTTPClient) -> AntigravityProvider {
        AntigravityProvider(
            quotaSource: .legacyTestFixture,
            authStore: AntigravityAuthStore(keychain: FakeKeychain(nil), files: FakeFiles()),
            usageClient: AntigravityUsageClient(lsHTTP: routing, http: routing),
            discovery: LanguageServerDiscovery(processRunner: FakeLSProcessRunner()),
            dbUsageScanner: AntigravityDbUsageScanner(conversationsDirectory: { "/nonexistent-antigravity-tests" }),
            quotaAccess: .ownerBuild
        )
    }

    @MainActor
    func testLSWrappedSummaryWinsOverLegacyEndpointsAndTakesPlanFromUserStatus() async {
        let groupsJSON = fullGroupsJSON
        let routing = RoutingHTTPClient { request in
            let path = request.url.path
            if path.hasSuffix("/RetrieveUserQuotaSummary") {
                // The LS wraps the payload in {"response": ...}.
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("{\"response\":{\(groupsJSON)}}".utf8))
            }
            if path.hasSuffix("/GetUserStatus") {
                let body = """
                {"userStatus":{"userTier":{"name":"Google AI Pro"},
                "cascadeModelConfigData":{"clientModelConfigs":[
                  {"label":"Gemini 3 Pro","quotaInfo":{"remainingFraction":0.99}}
                ]}}}
                """
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let provider = makeLSProvider(routing: routing)

        let snapshot = await provider.refresh()
        // Summary values win — not the single 1%-used line the legacy GetUserStatus configs would pool to.
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        assertUsed(snapshot.lines, [25, 10, 60, 0])
        XCTAssertEqual(snapshot.plan, "Pro")
        XCTAssertFalse(routing.requests.contains { $0.url.path.hasSuffix("/GetCommandModelConfigs") })
    }

    @MainActor
    func testLSAuthoritativeEmptySummaryStopsProbeEvenWhenPlanCallFails() async {
        let routing = RoutingHTTPClient { request in
            if request.url.path.hasSuffix("/RetrieveUserQuotaSummary") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"response":{"groups":[]}}"#.utf8))
            }
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let provider = makeLSProvider(routing: routing)

        let snapshot = await provider.refresh()
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertTrue(snapshot.lines.isEmpty)
        XCTAssertNil(snapshot.plan)
        XCTAssertFalse(routing.requests.contains { $0.url.path.hasSuffix("/GetCommandModelConfigs") })
        // The authoritative answer stops the probe on the first endpoint: no other LS port, and
        // never the Cloud Code fallback.
        XCTAssertTrue(routing.requests.allSatisfy { $0.url.host == "127.0.0.1" && $0.url.port == 52168 })
    }

    @MainActor
    func testLSSummary404FallsBackToLegacyMergedPools() async {
        // Builds without the RPC 404 it; the legacy GetUserStatus flow stays the source (5h-only).
        let routing = RoutingHTTPClient { request in
            let path = request.url.path
            if path.hasSuffix("/RetrieveUserQuotaSummary") {
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            if path.hasSuffix("/GetUserStatus") {
                let body = """
                {"userStatus":{"userTier":{"name":"Google AI Pro"},
                "cascadeModelConfigData":{"clientModelConfigs":[
                  {"label":"Gemini 3 Pro","quotaInfo":{"remainingFraction":0.5}},
                  {"label":"Claude Sonnet 4.6","quotaInfo":{"remainingFraction":0.8}}
                ]}}}
                """
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let provider = makeLSProvider(routing: routing)

        let snapshot = await provider.refresh()
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Claude"])
        assertUsed(snapshot.lines, [50, 20])
        XCTAssertEqual(snapshot.plan, "Pro")
    }
}

/// Returns empty output for every subprocess, so language-server discovery finds nothing and the
/// provider deterministically exercises the Cloud Code path.
private struct NoProcessRunner: ProcessRunning {
    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

/// Fakes a running Antigravity `language_server` (pid 4276, one listening port 52168) so provider
/// tests exercise the LS probe without real subprocesses.
private struct FakeLSProcessRunner: ProcessRunning {
    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        if executable.hasSuffix("/ps") {
            let ps = "4276 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --csrf_token tok --app_data_dir antigravity\n"
            return ProcessResult(exitCode: 0, stdout: ps, stderr: "")
        }
        let lsof = "language_ 4276 user 6u IPv4 0x0 0t0 TCP 127.0.0.1:52168 (LISTEN)\n"
        return ProcessResult(exitCode: 0, stdout: lsof, stderr: "")
    }
}

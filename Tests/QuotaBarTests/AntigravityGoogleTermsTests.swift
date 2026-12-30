import XCTest
@testable import QuotaBar

/// QuotaBar must follow Google's Antigravity terms: it reads only local conversation history here, never
/// a Google login, a Google endpoint, or the local language server.
final class AntigravityGoogleTermsTests: XCTestCase {
    func testBuildUsesTheExpectedQuotaPolicy() {
        XCTAssertFalse(GoogleTermsPolicy.allowsPrivateGoogleAccess)
    }

    @MainActor
    func testSetupDetectionFollowsLocalHistory() async throws {
        let withoutHistory = try makeProvider(withDatabase: false)
        let detectedWithoutHistory = await withoutHistory.hasLocalCredentials()
        XCTAssertFalse(detectedWithoutHistory)

        let withHistory = try makeProvider(withDatabase: true)
        let detectedWithHistory = await withHistory.hasLocalCredentials()
        XCTAssertTrue(detectedWithHistory)
    }

    @MainActor
    func testRefreshWithoutHistoryExplainsTheLocalOnlySource() async throws {
        let provider = try makeProvider(withDatabase: false)
        for scope in [ProviderRefreshContext.Scope.full, .menuBar, .panelMeters] {
            let snapshot = await ProviderRefreshContext.$scope.withValue(scope) { await provider.refresh() }
            XCTAssertEqual(snapshot.errorCategory, .notLoggedIn, "\(scope)")
            XCTAssertEqual(snapshot.lines.first?.label, MetricLine.errorBadgeLabel, "\(scope)")
        }
    }

    @MainActor
    func testMeterPassWithHistoryIsQuietAndEmpty() async throws {
        let provider = try makeProvider(withDatabase: true)
        let snapshot = await ProviderRefreshContext.$scope.withValue(.panelMeters) { await provider.refresh() }

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertNil(snapshot.warning)
        XCTAssertFalse(snapshot.lines.contains { if case .progress = $0 { return true } else { return false } })
    }

    func testConversationRootsIncludeT3CodeAndXDGStores() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let gemini = home.appendingPathComponent(".gemini/antigravity/conversations")
        let xdg = home.appendingPathComponent(".config/antigravity/conversations")
        let t3 = home.appendingPathComponent(".t3/userdata/providers/antigravity/abc123/antigravity-acp/conversations")
        let t3WithoutStore = home.appendingPathComponent(".t3/userdata/providers/antigravity/empty/antigravity-acp")
        for directory in [gemini, xdg, t3, t3WithoutStore] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let discovery = AntigravityConversationRoots.discover(home: home)

        XCTAssertEqual(
            Set(discovery.directories.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }),
            Set([gemini, xdg, t3].map { $0.resolvingSymlinksInPath().path })
        )
        XCTAssertTrue(discovery.failures.isEmpty)
    }

    func testMissingRootsAreNotFailures() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let discovery = AntigravityConversationRoots.discover(home: home)
        XCTAssertTrue(discovery.directories.isEmpty)
        XCTAssertTrue(discovery.failures.isEmpty)
    }

    // MARK: - Helpers

    @MainActor
    private func makeProvider(withDatabase: Bool) throws -> AntigravityProvider {
        let directory = try makeConversationDirectory(withDatabase: withDatabase)
        return AntigravityProvider(dbUsageScanner: AntigravityDbUsageScanner(
            sqlite: AntigravityFakeSQLite(),
            conversationsDirectory: { directory.path }
        ))
    }

    private func makeConversationDirectory(withDatabase: Bool) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if withDatabase {
            try Data().write(to: directory.appendingPathComponent("conversation.db"))
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}

import Foundation
import XCTest
@testable import QuotaBar

final class CodexHistorySourcesTests: XCTestCase {
    private func fixture() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    func testNamedSourcesCanonicalizeDeduplicateUpdateAndRemoveWithoutChangingIdentity() throws {
        let home = try fixture()
        let a = home.appendingPathComponent("a")
        let b = home.appendingPathComponent("b")
        let link = home.appendingPathComponent("alias")
        for url in [a, b] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        let store = CodexHistorySources(home: home)
        XCTAssertEqual(try store.sources(), [])
        let source = try store.set(id: "chatgpt", name: "ChatGPT", homes: [a.path, b.path, link.path])
        XCTAssertEqual(source.homes, [a, b].map { $0.resolvingSymlinksInPath().path }.sorted())
        let renamed = try store.set(id: "chatgpt", name: "My ChatGPT")
        XCTAssertEqual(renamed.providerID, source.providerID)
        XCTAssertEqual(renamed.homes, source.homes)
        let moved = try store.set(id: "chatgpt", homes: [b.path])
        XCTAssertEqual(moved.name, "My ChatGPT")
        XCTAssertEqual(moved.providerID, source.providerID)
        XCTAssertEqual(try CodexHistorySources(home: home).homes(), [b.resolvingSymlinksInPath().path])
        try store.remove(id: "chatgpt")
        XCTAssertEqual(try store.sources(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path))
    }

    func testInvalidInputDoesNotOverwriteSavedSourcesAndCorruptionStaysVisible() throws {
        let home = try fixture()
        let store = CodexHistorySources(home: home)
        let source = try store.set(id: "chatgpt", homes: [home.path])
        for id in ["../bad", "Mixed", "-bad", "", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try store.set(id: id, homes: [home.path]))
        }
        XCTAssertThrowsError(try store.set(id: "chatgpt", homes: ["relative"]))
        XCTAssertThrowsError(try store.set(id: "chatgpt", homes: ["/nonexistent/codex/home"]))
        XCTAssertThrowsError(try store.set(id: "chatgpt", homes: []))
        XCTAssertThrowsError(try store.set(id: "chatgpt", name: " "))
        XCTAssertEqual(try store.sources(), [source])
        try Data("broken".utf8).write(to: store.directory.appendingPathComponent("chatgpt.json"))
        XCTAssertThrowsError(try store.sources())
        let entry = try XCTUnwrap(store.catalogSources().first)
        XCTAssertEqual(entry.source.providerID, source.providerID)
        XCTAssertNotNil(entry.error)
        try store.remove(id: "chatgpt")
        XCTAssertEqual(try store.sources(), [])
    }

    func testCostModeMigratesExistingSourcesAndSurvivesPartialEdits() throws {
        let home = try fixture()
        let store = CodexHistorySources(home: home)
        let source = try store.set(id: "chatgpt", homes: [home.path])
        let file = store.directory.appendingPathComponent("chatgpt.json")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        legacy.removeValue(forKey: "cost")
        try JSONSerialization.data(withJSONObject: legacy).write(to: file)
        XCTAssertEqual(try store.sources().first?.cost, .estimates)
        let disabled = try store.set(id: "chatgpt", cost: .disabled)
        XCTAssertEqual(disabled.cost, .disabled)
        XCTAssertEqual(disabled.providerID, source.providerID)
        XCTAssertEqual(try store.set(id: "chatgpt", name: "Renamed").cost, .disabled)
        XCTAssertEqual(try store.set(id: "chatgpt", cost: .estimates).cost, .estimates)
        legacy["cost"] = "billed"
        try JSONSerialization.data(withJSONObject: legacy).write(to: file)
        XCTAssertThrowsError(try store.sources())
    }

    @MainActor
    func testCatalogBundlesHistoryUnderCodexWithoutQuotaDescriptorsOrSignIn() throws {
        let home = try fixture()
        let store = CodexHistorySources(home: home)
        let registered = try store.set(id: "chatgpt", name: "ChatGPT", homes: [home.path])
        let runtimes = ProviderCatalog.make(codexHistorySources: store)
        let source = try XCTUnwrap(runtimes.first {
            $0.provider.id == registered.providerID
        } as? CodexProvider)
        XCTAssertTrue(source.isHistoryOnly)
        XCTAssertNil(source.reloginHome)
        XCTAssertFalse(source.allowsKeychainFallback)
        XCTAssertEqual(source.logHomes, [home.resolvingSymlinksInPath().path])
        XCTAssertEqual(ProviderAccountID.family(of: source.provider.id), "codex")
        XCTAssertTrue(source.widgetDescriptors.allSatisfy { $0.limitResources.isEmpty })
        XCTAssertEqual(source.widgetDescriptors.compactMap(\.historyResource).first?.estimatedCost, true)
        XCTAssertEqual(source.rawConfig["estimateCosts"] as? Bool, true)
        try store.set(id: "chatgpt", cost: .disabled)
        let tokensOnly = try XCTUnwrap(ProviderCatalog.make(codexHistorySources: store)
            .compactMap { $0 as? CodexProvider }.first { $0.provider.id == registered.providerID })
        XCTAssertEqual(tokensOnly.widgetDescriptors.compactMap(\.historyResource).first?.estimatedCost, false)
        XCTAssertEqual(tokensOnly.rawConfig["estimateCosts"] as? Bool, false)
        XCTAssertEqual(CodexAccountPool.poolIDs(in: ["codex", source.provider.id], enabled: true),
                       ["codex", source.provider.id])
        let providers: [ProviderRuntime] = [CodexProvider(), source]
        let suite = "CodexHistorySourcesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dataStore = WidgetDataStore(
            registry: WidgetRegistry(providers: providers.map(\.provider), descriptors: providers.flatMap(\.widgetDescriptors)),
            providers: providers,
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults
        )
        let accounts = CodexAccountPool.accounts(
            poolIDs: ["codex", source.provider.id], displayNames: [:], dataStore: dataStore,
            isMetricEnabled: { _ in true }
        )
        XCTAssertEqual(accounts.compactMap(\.providerID), ["codex"], "History sources must not show missing-quota notices")
    }

    @MainActor
    func testCatalogExcludesHomesAlreadyOwnedBySubscriptionsOrAnotherSource() throws {
        let home = try fixture()
        let a = home.appendingPathComponent("a")
        let b = home.appendingPathComponent("b")
        for url in [a, b] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let store = CodexHistorySources(home: home)
        let first = try store.set(id: "first", homes: [a.path, b.path])
        let second = try store.set(id: "second", homes: [b.path])
        let runtimes = ProviderCatalog.make(codexDefaultIdentityKey: "verified", codexDefaultHome: a.path, codexHistorySources: store)
            .compactMap { $0 as? CodexProvider }
        XCTAssertEqual(runtimes.first { $0.provider.id == first.providerID }?.logHomes, [b.resolvingSymlinksInPath().path])
        XCTAssertEqual(runtimes.first { $0.provider.id == second.providerID }?.logHomes, [])
    }

    @MainActor
    func testUnverifiedDefaultHomeDoesNotClaimNonSubscriptionHistory() throws {
        let home = try fixture()
        let store = CodexHistorySources(home: home)
        let registered = try store.set(id: "chatgpt", homes: [home.path])
        let source = try XCTUnwrap(ProviderCatalog.make(codexDefaultHome: home.path, codexHistorySources: store)
            .compactMap { $0 as? CodexProvider }.first { $0.provider.id == registered.providerID })
        XCTAssertEqual(source.logHomes, [home.resolvingSymlinksInPath().path])
    }

    func testChatGPTHomesFeedCodexTPSOnceAndRespectSourceEnablement() async throws {
        let home = try fixture()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-1))
        for name in ["a", "b"] {
            let sessions = home.appendingPathComponent("\(name)/sessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let rows: [[String: Any]] = [
                ["type": "event_msg", "payload": ["type": "task_started"]],
                ["type": "event_msg", "payload": ["type": "item_completed", "thread_id": name,
                    "turn_id": "turn", "started_at_ms": 1_799_999_997_000, "completed_at_ms": 1_799_999_999_000,
                    "item": ["type": "Reasoning", "id": "reply"]]],
                ["type": "response_item", "payload": ["type": "reasoning", "id": "reply"]],
                ["type": "token_usage_record", "timestamp": stamp, "payload": ["thread_id": name,
                    "turn_id": "turn", "response_id": "\(name)-response", "model": "gpt-example",
                    "usage": ["output_tokens": 100]]]
            ]
            var data = Data()
            for row in rows { data.append(try JSONSerialization.data(withJSONObject: row)); data.append(10) }
            let file = sessions.appendingPathComponent("\(name).jsonl")
            try data.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        try CodexHistorySources(home: home).set(id: "chatgpt", homes: ["a", "b", "a"].map {
            home.appendingPathComponent($0).path
        })
        let scan = try await GenerationSpeedScanner(home: home, enabledSources: ["codex"], includePoints: true).scan(now: now)
        XCTAssertEqual(scan.codex.today.tokens, 200)
        XCTAssertEqual(scan.codex.today.samples, 2)
        XCTAssertEqual(scan.codex.today.seconds, 4)
        let disabled = try await GenerationSpeedScanner(home: home, enabledSources: []).scan(now: now)
        XCTAssertEqual(disabled.codex.today.samples, 0)
    }
}

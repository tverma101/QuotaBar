import Foundation
import XCTest
@testable import QuotaBarCLI

final class CustomProviderCommandTests: XCTestCase {
    func testCommandsKeepStableProviderAndSubscriptionIDsSeparate() throws {
        XCTAssertEqual(try CustomProviderCommand.parse(["add", "lab", "personal", "--name", "My Lab"]),
                       .add(provider: "lab", subscription: "personal", name: "My Lab"))
        XCTAssertEqual(try CustomProviderCommand.parse(["add", "lab", "team"]),
                       .add(provider: "lab", subscription: "team", name: nil))
        XCTAssertEqual(try CustomProviderCommand.parse(["receive", "lab", "personal"]),
                       .receive(provider: "lab", subscription: "personal"))
        XCTAssertEqual(try CustomProviderCommand.parse(["list"]), .list)
    }

    func testRejectsMissingSubscriptionAndUnexpectedArguments() {
        XCTAssertThrowsError(try CustomProviderCommand.parse(["receive", "lab"]))
        XCTAssertThrowsError(try CustomProviderCommand.parse(["list", "--force"]))
        XCTAssertThrowsError(try CustomProviderCommand.parse(["add", "lab", "team", "--name"]))
    }

    func testAntigravityAccountCommands() throws {
        XCTAssertEqual(try CustomProviderCommand.parse(["account", "add", "antigravity", "Work"]),
                       .addAntigravityAccount(name: "Work", folder: nil))
        XCTAssertEqual(try CustomProviderCommand.parse(["account", "add", "Antigravity", "Work", "--home", "~/agy-work"]),
                       .addAntigravityAccount(name: "Work", folder: "~/agy-work"))
        XCTAssertEqual(try CustomProviderCommand.parse(["account", "list"]), .listAntigravityAccounts)
        XCTAssertEqual(try CustomProviderCommand.parse(["account", "remove", "antigravity", "Work"]),
                       .removeAntigravityAccount(name: "Work"))
        XCTAssertThrowsError(try CustomProviderCommand.parse(["account", "add", "codex", "Work"]))
        XCTAssertThrowsError(try CustomProviderCommand.parse(["account", "add", "antigravity"]))
        XCTAssertThrowsError(try CustomProviderCommand.parse(["account", "add", "antigravity", "Work", "--home"]))
    }

    func testLiveQuotaCommandsAreIndependentOfTokenSpeed() throws {
        XCTAssertEqual(try CustomProviderCommand.parse(["quota", "set", "freebuff", "/example/quota.json"]),
                       .setQuota(provider: "freebuff", configuration: "/example/quota.json"))
        XCTAssertEqual(try CustomProviderCommand.parse(["quota", "list"]), .listQuotas)
        XCTAssertEqual(try CustomProviderCommand.parse(["quota", "remove", "freebuff"]), .removeQuota(provider: "freebuff"))
        XCTAssertThrowsError(try CustomProviderCommand.parse(["quota", "set", "freebuff"]))
        XCTAssertEqual(try CustomProviderCommand.parse(["quota", "set", "Freebuff", "/example/quota.json"]),
                       .setQuota(provider: "freebuff", configuration: "/example/quota.json"))
        XCTAssertEqual(try CustomProviderCommand.parse(["quota", "remove", "FREEBUFF"]),
                       .removeQuota(provider: "freebuff"))
    }

    func testCardBuilderCommandsKeepTheirArguments() throws {
        XCTAssertEqual(try CustomProviderCommand.parse(["card", "new", "https://api.example.com/v1", "--name", "My Lab"]),
                       .card(["new", "https://api.example.com/v1", "--name", "My Lab"]))
        XCTAssertEqual(try CustomProviderCommand.parse(["card", "add", "card.json"]), .addCard(file: "card.json"))
        XCTAssertThrowsError(try CustomProviderCommand.parse(["card", "nope"]))
    }

    func testMissingQuotaConfigurationNamesTheFile() async throws {
        let command = try CustomProviderCommand.parse(["quota", "set", "freebuff", "/nonexistent/quota.json"])
        do {
            try await command.run()
            XCTFail("The command accepted a missing configuration file.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Quota configuration file not found: /nonexistent/quota.json"))
        }
    }

    func testReceiverBatchesJSONLinesAndAcceptsCRLFAndUnterminatedLastLine() async throws {
        let lines = (0...129).map { #"{"responseId":"\#($0)"}"# }
        try await withInput(lines.joined(separator: "\r\n")) { handle in
            var sizes: [Int] = []
            var received: [String] = []
            let reply = try await CustomProviderCommand.receive(
                provider: "lab", subscription: "team", input: handle
            ) { provider, subscription, records in
                XCTAssertEqual(provider, "lab")
                XCTAssertEqual(subscription, "team")
                sizes.append(records.count)
                received += records.compactMap { $0["responseId"] as? String }
                return try JSONSerialization.data(withJSONObject: ["recorded": records.count, "duplicates": 0])
            }

            XCTAssertTrue(sizes.allSatisfy { (1...64).contains($0) })
            XCTAssertEqual(sizes.reduce(0, +), 130)
            XCTAssertEqual(received, (0...129).map(String.init))
            XCTAssertEqual(try JSONSerialization.jsonObject(with: reply) as? [String: Int],
                           ["recorded": 130, "duplicates": 0])
        }
    }

    func testReceiverRejectsMalformedAndOversizedLinesBeforeWriting() async throws {
        for input in ["not JSON", String(repeating: "a", count: 8193)] {
            try await withInput(input) { handle in
                do {
                    _ = try await CustomProviderCommand.receive(provider: "lab", subscription: "team", input: handle) { _, _, _ in
                        XCTFail("Invalid input reached the store.")
                        return Data()
                    }
                    XCTFail("The receiver accepted invalid input.")
                } catch CLIError.usage(let message) {
                    XCTAssertTrue(message.contains("line 1"))
                }
            }
        }
    }

    private func withInput(_ input: String, check: (FileHandle) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(input.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try await check(handle)
    }
}

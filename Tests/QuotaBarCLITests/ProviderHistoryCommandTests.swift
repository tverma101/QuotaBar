import Foundation
import XCTest
@testable import QuotaBar
@testable import QuotaBarCLI

final class ProviderHistoryCommandTests: XCTestCase {
    func testHistoryRoutingAndEditableFields() throws {
        XCTAssertEqual(try CustomProviderCommand.parse(["history", "list"]), .history(.list))
        XCTAssertEqual(try ProviderHistoryCommand.parse(["set", "ChatGPT", "--home", "/a", "--name", "My ChatGPT", "--home", "/b"]),
                       .set(id: "chatgpt", name: "My ChatGPT", homes: ["/a", "/b"]))
        XCTAssertEqual(try ProviderHistoryCommand.parse(["set", "chatgpt", "--name", "Renamed"]),
                       .set(id: "chatgpt", name: "Renamed", homes: nil))
        XCTAssertEqual(try ProviderHistoryCommand.parse(["remove", "CHATGPT"]), .remove(id: "chatgpt"))
        XCTAssertEqual(try ProviderHistoryCommand.parse(["set", "chatgpt", "--cost", "estimates"]),
                       .set(id: "chatgpt", name: nil, homes: nil, cost: .estimates))
        XCTAssertEqual(try ProviderHistoryCommand.parse(["set", "chatgpt", "--cost", "none"]),
                       .set(id: "chatgpt", name: nil, homes: nil, cost: .disabled))
        for arguments in [["set"], ["set", "a", "--home"], ["set", "a", "--unknown", "x"],
                          ["set", "a", "--cost", "billed"], ["set", "a", "--cost"],
                          ["set", "a", "--cost", "none", "--cost", "estimates"],
                          ["set", "a", "--name", "x", "--name", "y"], ["remove"], ["list", "extra"]] {
            XCTAssertThrowsError(try ProviderHistoryCommand.parse(arguments))
        }
    }

    func testRegistrationEditsAndRemovalNotifyOnlyAfterSuccessfulWrites() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = CodexHistorySources(home: home)
        var notifications = 0
        let command = try ProviderHistoryCommand.parse(["set", "chatgpt", "--name", "ChatGPT", "--home", home.path])
        let data = try command.run(store: store, notify: { notifications += 1 })
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(data.utf8)) as? [[String: Any]])
        XCTAssertEqual(reply.first?["name"] as? String, "ChatGPT")
        XCTAssertEqual(reply.first?["format"] as? String, "codex")
        XCTAssertEqual(reply.first?["cost"] as? String, "estimates")
        XCTAssertEqual(reply.first?["providerID"] as? String, try store.sources().first?.providerID)
        _ = try ProviderHistoryCommand.list.run(store: store, notify: { notifications += 1 })
        XCTAssertEqual(notifications, 1)
        XCTAssertThrowsError(try ProviderHistoryCommand.set(id: "chatgpt", name: nil, homes: ["relative"])
            .run(store: store, notify: { notifications += 1 }))
        XCTAssertEqual(notifications, 1)
        _ = try ProviderHistoryCommand.remove(id: "chatgpt").run(store: store, notify: { notifications += 1 })
        XCTAssertEqual(notifications, 2)
        XCTAssertEqual(try store.sources(), [])
    }
}

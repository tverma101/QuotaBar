import Foundation

/// Calls the local receipt store shared by the app and CLI.
public enum CustomProviderUsage {
    public static func add(provider: String, subscription: String, name: String?) async throws -> Data {
        var arguments: [String: Any] = [
            "action": "add", "providerId": provider, "subscriptionId": subscription
        ]
        arguments["name"] = name
        return try await command(arguments)
    }

    public static func list() async throws -> Data {
        try await command(["action": "list"])
    }

    public static func receive(
        provider: String, subscription: String, records: [[String: Any]]
    ) async throws -> Data {
        try await command([
            "action": "receive", "providerId": provider, "subscriptionId": subscription, "records": records
        ])
    }

    private static func command(_ arguments: [String: Any]) async throws -> Data {
        RustEngine.prepare()
        let reply = try await RustEngine.call(["method": "customProviderUsage", "params": arguments]).get()
        guard let result = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let value = result["ok"] else {
            throw RustEngine.EngineError.failed("Missing custom provider result.")
        }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
}

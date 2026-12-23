import Foundation

/// Capy caches the usage popover separately from the chat. Its counters are cumulative.
struct CapyThreadSummary: Codable, Equatable, Sendable {
    static let prefix = "ep:jams.usageSummary:"
    let chat: String
    let date: Date
    let model: String?
    let usage: TokenBreakdown
    let models: [String: TokenBreakdown]?

    init?(_ record: V8Value) {
        guard let key = record["key"]?.string, key.hasPrefix(Self.prefix),
              let query = try? JSONSerialization.jsonObject(with: Data(key.dropFirst(Self.prefix.count).utf8)) as? [String: Any],
              let chat = (query["params"] as? [String: Any])?["jamId"] as? String, !chat.isEmpty,
              let time = record["updatedAtMs"]?.number, (0...32_503_680_000_000).contains(time),
              let value = record["value"], let tokens = value["totalTokens"] else { return nil }
        guard let total = Self.breakdown(tokens) else { return nil }
        var breakdowns: [String: TokenBreakdown] = [:]
        for row in value["models"]?.elements ?? [] {
            guard let id = row["entryId"]?.string, !id.isEmpty,
                  let parts = row["tokens"], let usage = Self.breakdown(parts) else { continue }
            breakdowns[id] = usage
        }
        self.chat = chat
        date = Date(timeIntervalSince1970: time / 1000)
        usage = total
        models = breakdowns
        model = breakdowns.max { $0.value.totalTokens < $1.value.totalTokens }?.key
    }

    private static func breakdown(_ tokens: V8Value) -> TokenBreakdown? {
        func count(_ key: String) -> Int? {
            guard let number = tokens[key]?.number, (0...1e15).contains(number) else { return nil }
            return Int(exactly: number)
        }
        guard let input = count("input"), let output = count("output"), input + output > 0 else { return nil }
        let read = min(input, count("cacheRead") ?? 0)
        let write = min(input - read, count("cacheWrite") ?? 0)
        return TokenBreakdown(input: input - read - write, cacheWrite5m: write, cacheRead: read, output: output)
    }
}

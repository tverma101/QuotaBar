import Foundation

/// Reads a sample usage response: every number in it, and the rows its field names point to.
enum ProviderCardSuggestions {
    struct Field: Equatable {
        let path: String
        let value: Double
    }

    private static let maximumFields = 60
    static let maximumRows = 6

    /// Every number, in a stable order. Long lists show their first two items.
    static func fields(in response: [String: Any]) -> [Field] {
        var found: [Field] = []
        func visit(_ value: Any, _ path: [String]) {
            guard found.count < maximumFields, path.count <= 8 else { return }
            if let object = value as? [String: Any] {
                for key in object.keys.sorted() where ProviderCardRecipe.isField(key) && !key.contains(".") {
                    visit(object[key]!, path + [key])
                }
            } else if let list = value as? [Any] {
                for (index, item) in list.prefix(2).enumerated() { visit(item, path + ["\(index)"]) }
            } else if let number = ProviderParse.number(value) {
                found.append(Field(path: path.joined(separator: "."), value: number))
            }
        }
        visit(response, [])
        return found
    }

    /// Rows for well-named fields only: a used or remaining amount beside its limit, a percentage, money,
    /// tokens, requests, or credits. Anything else is left for the person to name.
    static func rows(for response: [String: Any], request: ProviderCardRecipe.Request) -> [ProviderCardRecipe.Metric] {
        let fields = fields(in: response)
        let paths = Set(fields.map(\.path))
        var claimed: Set<String> = []
        var rows: [ProviderCardRecipe.Metric] = []

        func add(_ path: String, meter: ProviderCardRecipe.Meter? = nil, unit: String? = nil) {
            guard rows.count < maximumRows else { return }
            var title = self.title(path, depth: 1)
            if rows.contains(where: { $0.title == title || $0.id == ProviderCardDraft.slug(title) }) { title = self.title(path, depth: 2) }
            guard !rows.contains(where: { $0.title == title || $0.id == ProviderCardDraft.slug(title) }) else { return }
            rows.append(.init(id: ProviderCardDraft.slug(title), title: title, request: request,
                              values: unit.map { [.init(fields: [path], unit: $0)] }, meter: meter))
        }

        let parents = fields.map { parent(of: $0.path) }
        for (index, parent) in parents.enumerated() where parents.firstIndex(of: parent) == index {
            let siblings = fields.filter { self.parent(of: $0.path) == parent }
            func first(_ names: Set<String>) -> Field? { siblings.first { names.contains(key($0.path)) } }
            guard let limit = first(["limit", "max", "maximum", "quota", "cap", "allowance", "total"]), limit.value > 0 else { continue }
            let used = first(["used", "usage", "consumed", "spent", "current"])
            guard let amount = used ?? first(["remaining", "left", "available"]), amount.value >= 0 else { continue }
            let names = [amount.path, limit.path, parent]
            let unit = names.lazy.map(self.unit).first { $0 != fallbackUnit } ?? fallbackUnit
            add(parent.isEmpty ? amount.path : parent, meter: .init(
                used: amount.path, limit: limit.path, unit: unit, resetsAt: resetField(under: parent, in: response),
                remaining: used == nil ? true : nil
            ))
            claimed.formUnion(siblings.filter {
                ["used", "usage", "consumed", "spent", "current", "remaining", "left", "available", key(limit.path)].contains(key($0.path))
            }.map(\.path))
        }
        for field in fields where !claimed.contains(field.path) {
            let words = self.words(field.path.split(separator: ".").last.map(String.init) ?? "")
            // Prices and limits describe the plan, not usage. A timestamp is not an amount.
            guard Set(words).isDisjoint(with: ["price", "rate", "limit", "max", "reset", "resets", "at", "id"]) else { continue }
            if !Set(words).isDisjoint(with: ["percent", "percentage", "pct"]) {
                if (0...100).contains(field.value) {
                    let owner = parent(of: field.path)
                    add(field.path, meter: .init(used: field.path, resetsAt: resetField(under: owner, in: response),
                                                 remaining: words.contains("remaining") || words.contains("left") ? true : nil))
                }
                continue
            }
            let unit = unit(for: field.path)
            if unit != fallbackUnit, paths.contains(field.path) { add(field.path, unit: unit) }
        }
        return rows
    }

    static let fallbackUnit = "units"

    /// A unit guessed from a field name, or `units` when the name says nothing.
    static func unit(for path: String) -> String {
        for part in path.split(separator: ".").reversed() {
            let words = Set(words(String(part)))
            if !words.isDisjoint(with: ["cents"]) { return "cents" }
            if !words.isDisjoint(with: ["usd", "dollar", "dollars", "cost", "spend", "spent"]) { return "dollars" }
            for unit in ["token", "request", "credit", "message"] where words.contains(unit) || words.contains(unit + "s") {
                return unit + "s"
            }
        }
        return fallbackUnit
    }

    private static func resetField(under parent: String, in response: [String: Any]) -> String? {
        let object = parent.split(separator: ".").reduce(response as Any?) { value, part in
            if let list = value as? [Any] { return Int(part).flatMap { list.indices.contains($0) ? list[$0] : nil } }
            return (value as? [String: Any])?[String(part)]
        } as? [String: Any]
        // "resetsInSeconds" is a duration, not a time.
        return object?.keys.sorted().first {
            let words = Set(words($0))
            return !words.isDisjoint(with: ["reset", "resets"]) && words.isDisjoint(with: ["in", "seconds", "after"])
                && ProviderCardRecipe.isField($0) && !(object?[$0] is NSNull)
        }.map { parent.isEmpty ? $0 : "\(parent).\($0)" }
    }

    private static func parent(of path: String) -> String { path.split(separator: ".").dropLast().joined(separator: ".") }

    /// The last part of a path as one lowercase word, without its currency: `limit_usd` is `limit`.
    private static func key(_ path: String) -> String {
        words(path.split(separator: ".").last.map(String.init) ?? "")
            .filter { !["usd", "dollars", "cents", "tokens", "requests", "credits"].contains($0) }.joined()
    }

    /// `inputTokens`, `input_tokens`, and `input-tokens` are all `input tokens`.
    private static func words(_ text: String) -> [String] {
        text.replacing(/([a-z0-9])([A-Z])/) { "\($0.output.1) \($0.output.2)" }
            .split { !($0.isLetter || $0.isNumber) }.map { $0.lowercased() }
    }

    private static func title(_ path: String, depth: Int) -> String {
        let parts = path.split(separator: ".").filter { Int($0) == nil }.suffix(depth)
        let title = parts.flatMap { words(String($0)) }.map { word in
            ["usd", "api"].contains(word) ? word.uppercased() : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
        return title.isEmpty ? "Usage" : String(title.prefix(32)).trimmingCharacters(in: .whitespaces)
    }
}

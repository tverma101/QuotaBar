/// User-facing label for a model ID. Keep the original ID for row identity, totals, and pricing.
struct ModelDisplayName: Equatable, Sendable {
    let title: String
    let qualifier: String?

    init(title: String, qualifier: String? = nil) {
        self.title = title
        self.qualifier = qualifier
    }

    static func shortName(_ id: String) -> String {
        components(of: id).title
    }

    /// Resolve against the entire list so expanding a collapsed list cannot rename an existing row.
    /// Route qualifiers appear only when distinct IDs would otherwise look like the same model.
    static func labels(for ids: [String], showFullIDs: Bool = false) -> [String: Self] {
        if showFullIDs {
            return Dictionary(uniqueKeysWithValues: Set(ids).map { ($0, Self(title: $0)) })
        }
        let names = Dictionary(uniqueKeysWithValues: Set(ids).map { ($0, components(of: $0)) })
        let byTitle = Dictionary(grouping: names.values) { $0.title.lowercased() }
        return names.mapValues { name in
            byTitle[name.title.lowercased(), default: []].count > 1 ? name : Self(title: name.title)
        }
    }

    private static func components(of id: String) -> Self {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        // A path, URL, or descriptive label with a slash isn't necessarily a routed model ID.
        guard parts.count > 1,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !id.contains(where: \.isWhitespace) else {
            return Self(title: id)
        }
        return Self(title: String(parts[parts.count - 1]), qualifier: parts.dropLast().joined(separator: "/"))
    }
}

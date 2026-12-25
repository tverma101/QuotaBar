import Foundation

/// A provider card described by JSON instead of Swift: which HTTPS host to ask, which GET requests to
/// make, and which response fields become rows. A recipe holds no executable code and no credential,
/// and it cannot name another provider's key.
struct ProviderCardRecipe: Codable, Equatable, Sendable {
    struct Link: Codable, Equatable, Sendable {
        var label: String
        var url: String
    }

    struct Request: Codable, Hashable, Sendable {
        var path: String
        /// Values may use `{start}` and `{end}`, filled from the metric's `period`.
        var query: [String: String]?
    }

    enum Period: String, Codable, Sendable {
        case today, month, last30Days

        func start(now: Date, calendar: Calendar) throws -> Date {
            let day = calendar.startOfDay(for: now)
            let start = switch self {
            case .today: day
            case .month: calendar.dateInterval(of: .month, for: now)?.start
            case .last30Days: calendar.date(byAdding: .day, value: -29, to: day)
            }
            guard let start else { throw ProviderCardError.invalidRecipe("could not work out the \(rawValue) period") }
            return start
        }
    }

    /// One number in a row: the sum of `fields`, shown as dollars or as a count of `unit`.
    /// The unit `cents` is divided by 100 and shown as dollars.
    struct Value: Codable, Equatable, Sendable {
        var fields: [String]
        var unit: String
    }

    /// A bar with a ceiling. Without `limit`, `used` is a 0–100 percentage.
    struct Meter: Codable, Equatable, Sendable {
        var used: String
        var limit: String?
        var unit: String?
        var resetsAt: String?
        /// `used` names what is left rather than what was used.
        var remaining: Bool?
    }

    struct Metric: Codable, Equatable, Sendable {
        var id: String
        var title: String
        var request: Request
        var period: Period?
        var values: [Value]?
        var meter: Meter?
        /// Trailing word for a lone dollar amount, such as "left".
        var word: String?
        /// Starts behind the card's caret.
        var onDemand: Bool?
        /// Hidden while the service has nothing to report, such as a balance on an unlimited plan.
        var optional: Bool?
    }

    var version: Int
    var id: String
    var name: String
    var host: String
    /// Sends the key in this `X-` header instead of `Authorization: Bearer`.
    var apiKeyHeader: String?
    var links: [Link]?
    /// An SF Symbol name, such as "bolt.fill".
    var icon: String?
    var metrics: [Metric]

    /// Built-in providers and command-line words. `ProviderCardTests` keeps this in step with the catalog.
    static let reservedIDs: Set<String> = [
        "antigravity", "capy", "claude", "codex", "copilot", "cursor", "devin", "factory", "freebuff", "gemini",
        "grok", "hermes", "kimi", "muse", "opencode", "openrouter", "pi", "zai",
        "accounts", "all", "card", "claude-family", "codex-family", "custom", "customize", "headless-panel", "help",
        "provider", "scan", "settings"
    ]

    static func decode(_ data: Data) throws -> Self {
        let recipe: Self
        do {
            recipe = try JSONDecoder().decode(Self.self, from: data)
        } catch let DecodingError.keyNotFound(key, _) {
            throw ProviderCardError.invalidRecipe("\"\(key.stringValue)\" is missing")
        } catch let DecodingError.typeMismatch(_, context), let DecodingError.valueNotFound(_, context) {
            throw ProviderCardError.invalidRecipe("\"\(context.codingPath.map(\.stringValue).joined(separator: "."))\" has the wrong type")
        } catch let DecodingError.dataCorrupted(context) where !context.codingPath.isEmpty {
            throw ProviderCardError.invalidRecipe("\"\(context.codingPath.map(\.stringValue).joined(separator: "."))\" has an unknown value")
        } catch {
            throw ProviderCardError.invalidRecipe("the file is not valid JSON")
        }
        try recipe.validate()
        return recipe
    }

    /// A dotted path into the response. A number picks an item from a list, such as `data.0.cost`.
    static func isField(_ text: String) -> Bool { text.wholeMatch(of: /[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*/) != nil }

    func validate() throws {
        func require(_ condition: Bool, _ problem: String) throws {
            if !condition { throw ProviderCardError.invalidRecipe(problem) }
        }
        func isSlug(_ text: String) -> Bool { text.wholeMatch(of: /[a-z][a-z0-9-]{0,31}/) != nil }
        func isLabel(_ text: String, max: Int = 32) -> Bool {
            !text.trimmingCharacters(in: .whitespaces).isEmpty && text.count <= max
                && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        let isField = Self.isField

        try require(version == 1, "\"version\" must be 1")
        try require(isSlug(id), "\"id\" must use lowercase letters, digits, and dashes")
        try require(!Self.reservedIDs.contains(id), "\"\(id)\" is reserved for a built-in name")
        try require(isLabel(name), "\"name\" must be 1 to 32 characters")
        // Letters in the last label rule out IP addresses; requiring a dot rules out localhost.
        try require(host.count <= 253 && host.wholeMatch(of: /([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}/) != nil,
                    "\"host\" must be a lowercase domain such as api.example.com")
        if let apiKeyHeader {
            try require(apiKeyHeader.count <= 64 && apiKeyHeader.lowercased().wholeMatch(of: /x-[a-z0-9-]+/) != nil,
                        "\"apiKeyHeader\" must start with X-")
        }
        try require(icon.map { $0.count <= 64 && $0.wholeMatch(of: /[a-z0-9]+(\.[a-z0-9]+)*/) != nil } ?? true,
                    "\"icon\" must be an SF Symbol name such as bolt.fill")
        try require((links ?? []).count <= 2, "use at most two links")
        for link in links ?? [] {
            try require(isLabel(link.label) && link.url.hasPrefix("https://") && URL(string: link.url) != nil,
                        "each link needs a label and an https URL")
        }
        try require((1...12).contains(metrics.count), "use 1 to 12 metrics")
        try require(Set(metrics.map(\.id)).count == metrics.count, "metric IDs must be different")
        try require(Set(metrics.map(\.title)).count == metrics.count, "metric titles must be different")
        for metric in metrics {
            try require(isSlug(metric.id), "metric \"id\" must use lowercase letters, digits, and dashes")
            let name = "metric \"\(metric.id)\""
            try require(isLabel(metric.title) && metric.title != MetricLine.errorBadgeLabel, "\(name) needs another title")
            let segments = metric.request.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            try require(metric.request.path.hasPrefix("/") && !segments.isEmpty && segments.allSatisfy {
                $0 != "." && $0 != ".." && $0.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil
            }, "\(name) needs a plain path such as /v1/usage")
            let query = metric.request.query ?? [:]
            try require(query.count <= 16, "\(name) has too many query values")
            try require(metric.period != nil || !query.values.contains { $0.contains("{start}") || $0.contains("{end}") },
                        "\(name) uses {start} or {end}, so it needs a \"period\"")
            try require((metric.values == nil) != (metric.meter == nil), "\(name) needs either \"values\" or \"meter\"")
            try require(metric.word.map { isLabel($0, max: 16) } ?? true, "\(name) has an invalid word")
            if let values = metric.values {
                try require((1...3).contains(values.count), "\(name) needs 1 to 3 values")
                for value in values {
                    try require((1...8).contains(value.fields.count) && value.fields.allSatisfy(isField),
                                "\(name) needs 1 to 8 response fields per value")
                    try require(isLabel(value.unit, max: 16), "\(name) needs a unit")
                }
            }
            if let meter = metric.meter {
                try require(([meter.used] + [meter.limit, meter.resetsAt].compactMap { $0 }).allSatisfy(isField),
                            "\(name) has an invalid response field")
                try require((meter.limit == nil) == (meter.unit == nil), "\(name) needs \"limit\" and \"unit\" together")
                try require(meter.unit.map { isLabel($0, max: 16) } ?? true, "\(name) has an invalid unit")
            }
        }
    }
}

enum ProviderCardError: LocalizedError, Equatable, CategorizedError {
    case invalidRecipe(String)
    case usage(String)
    case notFound(String)
    case missingKey(String)
    case keyUnreadable(String)
    case keySaveFailed
    case keyDeleteFailed
    case keyRejected(String)
    case requestFailed(Int)
    case connectionFailed
    case missingField(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidRecipe(let problem): "Invalid provider card: \(problem)."
        case .usage(let problem): problem.hasSuffix(".") || problem.contains("\n") ? problem : problem + "."
        case .notFound(let id): "No provider card named \"\(id)\"."
        case .missingKey(let name): "Add your \(name) API key in Customize."
        case .keyUnreadable(let name): "The saved \(name) API key could not be read. Save it again in Customize."
        case .keySaveFailed: "Could not save the API key."
        case .keyDeleteFailed: "Could not remove the API key."
        case .keyRejected(let name): "\(name) did not accept the API key. Check it in Customize."
        case .requestFailed(let status): ProviderUsageErrorText.requestFailed(statusCode: status)
        case .connectionFailed: "Usage request failed. Check your connection."
        case .missingField(let field): "The usage response has no number at \"\(field)\"."
        case .invalidResponse: "The usage response was not valid JSON."
        }
    }

    var errorCategory: ErrorCategory {
        switch self {
        case .missingKey: .notLoggedIn
        case .keyUnreadable: .credentialAccess
        case .keyRejected: .authInvalid
        case .requestFailed(let status): .http(status)
        case .connectionFailed: .network
        case .missingField, .invalidResponse: .decoding
        case .invalidRecipe, .usage, .notFound, .keySaveFailed, .keyDeleteFailed: .other
        }
    }
}

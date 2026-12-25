import Foundation

/// Builds card rows from what someone typed: a usage URL plus short row descriptions.
enum ProviderCardDraft {
    typealias Recipe = ProviderCardRecipe

    struct Endpoint: Equatable {
        var host: String
        var request: Recipe.Request
    }

    enum RowKind { case value, meter, left }

    /// An `https` URL, or a path on `host`. The query may contain `{start}` and `{end}`.
    static func endpoint(_ text: String, host: String? = nil) throws -> Endpoint {
        let full = text.hasPrefix("/") ? host.map { "https://\($0)\(text)" } : text.contains("://") ? text : "https://\(text)"
        guard let full, let parts = URLComponents(string: full), let urlHost = parts.host, !urlHost.isEmpty else {
            throw ProviderCardError.invalidRecipe("\"\(text)\" is not a URL such as https://api.example.com/v1/usage")
        }
        guard parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil else {
            throw ProviderCardError.invalidRecipe("use a plain https URL, without a port or sign-in")
        }
        if let host, host != urlHost.lowercased() {
            throw ProviderCardError.invalidRecipe("this card only talks to \(host). Make another card for \(urlHost)")
        }
        var query: [String: String] = [:]
        for item in parts.queryItems ?? [] {
            // The card file is not secret, so a key must never end up in it.
            let name = item.name.lowercased().filter { $0.isLetter || $0.isNumber }
            guard !["key", "apikey", "token", "accesstoken", "authtoken", "secret", "password"].contains(name) else {
                throw ProviderCardError.invalidRecipe("leave the API key out of the URL. QuotaBar asks for it separately")
            }
            guard query.updateValue(item.value ?? "", forKey: item.name) == nil else {
                throw ProviderCardError.invalidRecipe("the URL repeats \"\(item.name)\"")
            }
        }
        return Endpoint(host: urlHost.lowercased(), request: .init(path: parts.path, query: query.isEmpty ? nil : query))
    }

    /// `api.my-lab.co.uk` becomes `my-lab`.
    static func suggestedID(host: String) -> String {
        var labels = host.split(separator: ".").map(String.init).dropLast()
        if labels.count > 1, let last = labels.last, ["co", "com", "net", "org", "ac", "gov"].contains(last) { labels = labels.dropLast() }
        return labels.last ?? host
    }

    static func suggestedName(id: String) -> String {
        id.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    static func slug(_ title: String) -> String {
        let words = title.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        let slug = words.first?.isLetter == true ? words : "row" + (words.isEmpty ? "" : "-\(words)")
        return String(slug.prefix(32))
    }

    /// Value: `Title=field[+field][:unit][,field:unit]`.
    /// Meter: `Title=used/limit[:unit][@reset]`, or `Title=percent[@reset]`.
    static func row(_ text: String, kind: RowKind, request: Recipe.Request) throws -> Recipe.Metric {
        let example = switch kind {
        case .value: #""Today=cost:dollars""#
        case .meter: #""Requests=used/limit:requests@resetsAt""#
        case .left: #""Credits=remaining/limit:credits""#
        }
        guard let equals = text.firstIndex(of: "=") else {
            throw ProviderCardError.invalidRecipe("\"\(text)\" needs a title and a field, like \(example)")
        }
        let title = text[..<equals].trimmingCharacters(in: .whitespaces)
        let spec = String(text[text.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
        func checked(_ field: some StringProtocol) throws -> String {
            let field = field.trimmingCharacters(in: .whitespaces)
            guard Recipe.isField(field) else {
                throw ProviderCardError.invalidRecipe("\"\(title)\" has no readable field in \"\(spec)\". Write it like \(example)")
            }
            return field
        }
        func splitUnit(_ text: String) -> (String, String?) {
            guard let colon = text.lastIndex(of: ":") else { return (text, nil) }
            return (String(text[..<colon]), text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        var metric = Recipe.Metric(id: slug(title), title: title, request: request)
        if kind == .value {
            metric.values = try spec.split(separator: ",", omittingEmptySubsequences: false).map { part in
                let (fields, unit) = splitUnit(String(part))
                let names = try fields.split(separator: "+", omittingEmptySubsequences: false).map(checked)
                return .init(fields: names, unit: unit ?? ProviderCardSuggestions.unit(for: names[0]))
            }
            return metric
        }
        let resetParts = spec.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let (fields, unit) = splitUnit(resetParts[0])
        let names = try fields.split(separator: "/", omittingEmptySubsequences: false).map(checked)
        guard names.count <= 2, names.count == 2 || unit == nil else {
            throw ProviderCardError.invalidRecipe("\"\(title)\" needs a limit to use a unit, like \(example)")
        }
        metric.meter = .init(
            used: names[0], limit: names.count == 2 ? names[1] : nil,
            unit: names.count == 2 ? unit ?? ProviderCardSuggestions.unit(for: names[0]) : nil,
            resetsAt: try resetParts.count == 2 ? checked(resetParts[1]) : nil, remaining: kind == .left ? true : nil
        )
        return metric
    }

    /// Repeats rows for each period. One period keeps the titles as typed.
    static func repeating(_ rows: [Recipe.Metric], for periods: [Recipe.Period]) -> [Recipe.Metric] {
        guard !periods.isEmpty else { return rows }
        return periods.flatMap { period in
            rows.map { row in
                var row = row
                row.period = period
                if periods.count > 1 {
                    row.title = rows.count == 1 ? period.title : "\(row.title) \(period.title)"
                    row.id = slug(row.title)
                }
                return row
            }
        }
    }
}

extension ProviderCardRecipe.Period {
    var title: String {
        switch self {
        case .today: "Today"
        case .month: "This Month"
        case .last30Days: "Last 30 Days"
        }
    }

    init(typed text: String) throws {
        switch text.lowercased().filter({ $0.isLetter || $0.isNumber }) {
        case "today", "day": self = .today
        case "month", "thismonth": self = .month
        case "last30days", "30days", "30d": self = .last30Days
        default: throw ProviderCardError.invalidRecipe("periods are today, month, and 30-days")
        }
    }
}

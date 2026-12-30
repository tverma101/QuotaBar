import Foundation

/// Turns what someone typed into the providers and metrics they mean: an exact ID first, then the
/// names shown on screen. Case, spaces and punctuation don't matter.
@MainActor
struct CustomizationNames {
    typealias Failure = ProviderCustomizationCLI.Failure

    let registry: WidgetRegistry
    let spendPeriods: SpendPeriodSettings

    /// The metric's name as the dashboard and Customize show it.
    func title(of metric: WidgetDescriptor) -> String { spendPeriods.title(for: metric) }

    /// One provider, or every account in a family: `codex`, or `codex-family` when `codex` is also
    /// the ID of a single account.
    func providers(_ text: String) throws -> [Provider] {
        if let exact = registry.provider(id: text) { return [exact] }
        let wanted = Self.key(text)
        guard !wanted.isEmpty else { throw Failure("Provide a provider name or ID.") }
        for candidates in [registry.providers.filter { Self.key($0.id) == wanted },
                           registry.providers.filter { Self.familyNames(of: $0).contains(wanted) },
                           registry.providers.filter { Self.key($0.displayName) == wanted },
                           registry.providers.filter { Self.key(Self.account(of: $0) ?? "") == wanted }] {
            // Two unrelated providers can share a display name; accounts of one family are one answer.
            guard let first = candidates.first else { continue }
            let family = ProviderAccountID.family(of: first.id)
            if candidates.count == 1 || candidates.allSatisfy({ ProviderAccountID.family(of: $0.id) == family }) {
                return candidates
            }
            throw Failure("\"\(text)\" matches more than one provider: \(Self.list(candidates.map(\.id))). Use an ID.")
        }
        let known = registry.providers.flatMap { [$0.id, ProviderAccountID.family(of: $0.id), Self.family(of: $0)] }
        throw Failure("Unknown provider \"\(text)\". " + Self.hint(for: text, among: known, list: "quotabar customize list"))
    }

    func metric(_ text: String, in provider: Provider) throws -> WidgetDescriptor {
        if let match = try matchingMetric(text, in: provider) { return match }
        let metrics = registry.descriptors(for: provider.id)
        throw Failure("\(provider.displayName) has no metric \"\(text)\". " + Self.hint(
            for: text, among: metrics.map(title(of:)), list: "quotabar customize show \(provider.id)"
        ))
    }

    private func matchingMetric(_ text: String, in provider: Provider) throws -> WidgetDescriptor? {
        if let exact = registry.descriptor(id: text) {
            return exact.providerID == provider.id ? exact : nil
        }
        let wanted = Self.key(text)
        let matches = registry.descriptors(for: provider.id).filter { Self.key(title(of: $0)) == wanted }
        guard matches.count <= 1 else {
            throw Failure("\(provider.displayName) shows \"\(text)\" more than once. Use one of these IDs: \(Self.list(matches.map(\.id))).")
        }
        return matches.first
    }

    /// The named metric for each account that has it. An ID names one account's metric.
    func metrics(_ text: String, in providers: [Provider]) throws -> [WidgetDescriptor] {
        let found = try providers.compactMap { try matchingMetric(text, in: $0) }
        if found.isEmpty, let first = providers.first {
            return [try metric(text, in: first)]
        }
        return found
    }

    /// A metric named without its provider: the full ID, or a name only one provider uses.
    func metric(_ text: String) throws -> WidgetDescriptor {
        if let exact = registry.descriptor(id: text) { return exact }
        let wanted = Self.key(text)
        let matches = registry.descriptors.filter { Self.key(title(of: $0)) == wanted }
        if matches.count == 1 { return matches[0] }
        guard matches.isEmpty else {
            throw Failure("Several providers have \"\(text)\". Name one, for example: "
                          + "quotabar customize metric \(ProviderAccountID.family(of: matches[0].providerID)) \"\(text)\" show")
        }
        throw Failure("Unknown metric \"\(text)\". " + Self.hint(
            for: text, among: registry.descriptors.map(\.id) + registry.descriptors.map(title(of:)),
            list: "quotabar customize show <provider>"
        ))
    }

    /// Saved history by ID, or by name. Accounts that share a name, such as "Grok Build", are one answer.
    static func retainedHistoryIDs(_ text: String, in histories: [RetainedProviderHistory]) throws -> [String] {
        if histories.contains(where: { $0.id == text }) { return [text] }
        let wanted = key(text)
        guard !wanted.isEmpty else { throw Failure("Provide a provider name or ID.") }
        for names in [{ key($0.id) }, { key($0.provider.displayName) },
                      { key(ProviderAccountID.family(of: $0.id)) }] as [(RetainedProviderHistory) -> String] {
            let matches = histories.filter { names($0) == wanted }.map(\.id)
            if !matches.isEmpty { return matches }
        }
        throw Failure("No saved history for \"\(text)\". " + hint(
            for: text, among: histories.flatMap { [$0.id, $0.provider.displayName] }, list: "quotabar customize history"
        ))
    }

    // MARK: - Text matching

    nonisolated static func key(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    /// "Did you mean …?" when something is close, otherwise where to look.
    nonisolated static func hint(for text: String, among names: [String], list command: String) -> String {
        let wanted = key(text)
        let limit = max(1, wanted.count / 3)
        let closest = names.lazy.map { (name: $0, distance: distance(wanted, key($0))) }.min { $0.distance < $1.distance }
        if let closest, closest.distance <= limit { return "Did you mean \"\(closest.name)\"?" }
        return "Run '\(command)' to see the names."
    }

    nonisolated static func distance(_ first: String, _ second: String) -> Int {
        let second = Array(second)
        var row = Array(0...second.count)
        for (i, a) in first.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, b) in second.enumerated() {
                let substitution = diagonal + (a == b ? 0 : 1)
                diagonal = row[j + 1]
                row[j + 1] = min(substitution, diagonal + 1, row[j] + 1)
            }
        }
        return row[second.count]
    }

    private static func familyNames(of provider: Provider) -> Set<String> {
        let id = ProviderAccountID.family(of: provider.id)
        guard ProviderAccountID.families.contains(id) else { return [] }
        return [key(id), key("\(id)-family"), key(family(of: provider))]
    }

    private static func family(of provider: Provider) -> String {
        AccountNameText.splitAccountSuffix(provider.displayName)?.family ?? provider.displayName
    }

    private static func account(of provider: Provider) -> String? {
        AccountNameText.splitAccountSuffix(provider.displayName)?.account
    }

    private static func list(_ ids: [String]) -> String { ids.joined(separator: ", ") }
}

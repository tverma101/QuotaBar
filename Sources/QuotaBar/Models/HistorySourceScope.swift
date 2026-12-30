import Foundation

enum HistorySourceScope: Hashable {
    case all
    case provider(String)
    case source(String)

    func matches(_ id: String) -> Bool {
        switch self {
        case .all: true
        case .provider(let family): ProviderAccountID.family(of: id) == family
        case .source(let source): source == id
        }
    }

    struct Choice: Equatable {
        let scope: HistorySourceScope
        let label: String
    }

    static func choices(_ providers: [(id: String, name: String)], hideAccountNames: Bool) -> [Choice] {
        let byFamily = Dictionary(grouping: providers) { ProviderAccountID.family(of: $0.id) }
        var choices = [Choice(scope: .all, label: "All Providers")]
        var seen = Set<String>()
        for provider in providers {
            let family = ProviderAccountID.family(of: provider.id)
            let members = byFamily[family, default: []]
            let familyLabel = AccountNameText.splitAccountSuffix(provider.name)?.family ?? provider.name
            if seen.insert(family).inserted && members.count > 1 {
                choices.append(.init(scope: .provider(family), label: "\(familyLabel) · All Accounts"))
            }
            let accountIndex = members.map(\.id).sorted().firstIndex(of: provider.id) ?? 0
            let name = if hideAccountNames && (members.count > 1 || provider.id != family) {
                "\(familyLabel) · Account \(accountIndex + 1)"
            } else if hideAccountNames {
                familyLabel
            } else {
                provider.name
            }
            choices.append(.init(scope: .source(provider.id), label: name))
        }
        return choices
    }
}

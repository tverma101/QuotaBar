import Foundation

/// Short names for the account rows nested under a family in the spend legend. The family row already
/// names the provider, and a whole email address does not fit beside the amounts.
enum TotalSpendAccountLabels {
    /// Labels by provider ID. A provider whose name carries no account is left out.
    static func labels(for providers: [Provider]) -> [String: String] {
        let accounts = providers.compactMap { provider in
            AccountNameText.splitAccountSuffix(provider.displayName).map { (id: provider.id, name: $0.account) }
        }
        let shortened = shorten(accounts.map(\.name))
        return Dictionary(zip(accounts.map(\.id), shortened), uniquingKeysWith: { first, _ in first })
    }

    /// Cuts each email at its `@`. Names that would then read the same keep their domain, and names
    /// that still match keep everything.
    static func shorten(_ names: [String]) -> [String] {
        let emails = names.map(email)
        let users = zip(names, emails).map { name, email in email?.user ?? name }
        let addresses = zip(names, emails).map { name, email in email.map { "\($0.user)@\($0.domain)" } ?? name }
        let userCounts = counts(users)
        let addressCounts = counts(addresses)
        return names.indices.map { index in
            if userCounts[users[index].lowercased()] == 1 { return users[index] }
            return addressCounts[addresses[index].lowercased()] == 1 ? addresses[index] : names[index]
        }
    }

    private static func counts(_ labels: [String]) -> [String: Int] {
        Dictionary(labels.map { ($0.lowercased(), 1) }, uniquingKeysWith: +)
    }

    /// The parts of a name that is an email address, including Claude's default organization name
    /// (`alice@example.com's Organization`). Any other name is not shortened.
    private static func email(in name: String) -> (user: String, domain: String)? {
        guard let match = name.wholeMatch(of: /([^@\s]+)@([^@\s'’]+)(?:['’]s Organization)?/) else { return nil }
        return (String(match.1), String(match.2))
    }
}

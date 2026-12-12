import Foundation

/// Customize → Codex → Manage Accounts → **Combine Accounts on Dashboard**. On by default: with two or more
/// Codex accounts the dashboard shows one Codex card, and reordering moves the accounts together.
enum CodexAccountPoolSetting {
    static let key = "codexCombineAccountsOnDashboard"
    static let defaultValue = true

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultValue
    }

    /// The reorder bundle a provider belongs to: every Codex account card while combining is on.
    static func bundleKey(for providerID: String, defaults: UserDefaults) -> String? {
        guard ProviderAccountID.family(of: providerID) == "codex", isEnabled(in: defaults) else { return nil }
        return "codex"
    }
}

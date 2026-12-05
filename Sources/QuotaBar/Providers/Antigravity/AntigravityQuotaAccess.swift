import Foundation

/// Which Antigravity sources a build may read. Local conversation history is always read: it is data
/// Antigravity already wrote to the user's disk, and reading it never contacts Google or Antigravity.
///
/// Live quota is different. The language server and Cloud Code go through interfaces Google does not
/// support for third parties (see `GoogleTermsPolicy`), so public builds never use them. Public builds
/// instead run the user's own `agy usage --json`, Google's official read-only limits command.
struct AntigravityQuotaAccess: Sendable, Equatable {
    /// Ask the running Antigravity app or `agy` for quota through its local language server.
    var readsLocalLanguageServer: Bool
    /// Read Antigravity's Google login from the Keychain and call Google's Cloud Code endpoints.
    var usesGoogleCloudCode: Bool
    /// Run the user's installed `agy usage --json` (the Rust engine does this; `agy` reads its own
    /// sign-in, QuotaBar never touches it).
    var runsOfficialUsageCommand = false

    /// Whether a private live source (language server or Cloud Code) is read.
    var readsLiveQuota: Bool { readsLocalLanguageServer || usesGoogleCloudCode }
    /// Whether the card offers limit rows at all.
    var showsLimitRows: Bool { readsLiveQuota || runsOfficialUsageCommand }

    /// Token history, spend estimates, and the usage trend from local conversations only.
    static let localHistoryOnly = AntigravityQuotaAccess(readsLocalLanguageServer: false, usesGoogleCloudCode: false)
    /// Public builds: local history plus limits from the official `agy usage --json` command.
    static let publicBuild = AntigravityQuotaAccess(
        readsLocalLanguageServer: false, usesGoogleCloudCode: false, runsOfficialUsageCommand: true)
    /// Private owner builds compiled with `QUOTABAR_GOOGLE_PRIVATE_ACCESS`.
    static let ownerBuild = AntigravityQuotaAccess(readsLocalLanguageServer: true, usesGoogleCloudCode: true)

    static var current: AntigravityQuotaAccess {
        GoogleTermsPolicy.allowsPrivateGoogleAccess ? .ownerBuild : .publicBuild
    }
}

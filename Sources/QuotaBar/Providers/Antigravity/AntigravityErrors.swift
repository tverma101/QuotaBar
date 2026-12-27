import Foundation

enum AntigravityError: Error, LocalizedError, Equatable {
    /// QuotaBar reads only local conversation history, and none was found.
    case noLocalHistory

    var errorDescription: String? {
        switch self {
        case .noLocalHistory:
            return "No Antigravity usage found yet. QuotaBar counts tokens from Antigravity’s local conversation history."
        }
    }
}

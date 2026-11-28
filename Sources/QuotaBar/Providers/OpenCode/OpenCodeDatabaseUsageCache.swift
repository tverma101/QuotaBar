import Foundation

struct OpenCodeDatabaseUsageRow: Codable, Sendable {
    var ms: Double
    var cost: Double?
    var tokens: Int
    var tokenCountSaturated: Bool
    var model: String
    var providerID: String
}

/// Persist parsed rows and the cycle anchor together. A database or WAL revision
/// change requires a new read since OpenCode can edit and remove existing turns.
struct OpenCodeDatabaseUsageCache: Codable, Sendable {
    var path: String
    var revision: String
    var cutoffMs: Int
    var observedAt: Date
    var rows: [OpenCodeDatabaseUsageRow]
    var anchorMs: Double?
}

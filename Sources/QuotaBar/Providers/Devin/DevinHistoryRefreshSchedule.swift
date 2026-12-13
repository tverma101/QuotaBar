import Foundation

/// The quota response cannot signal new tokens. Compare the SQLite source's modification time
/// with the last published local fold, so a quota-only update cannot hide pending usage.
struct DevinHistoryRefreshSchedule {
    private static let minimumInterval: TimeInterval = 15 * 60

    private let database: URL
    private let wal: URL
    private var lastRequestUptime: TimeInterval?

    init(database: URL = Self.sessionDatabase()) {
        self.database = database
        wal = URL(fileURLWithPath: database.path + "-wal")
    }

    mutating func requestIfChanged(historyRefreshedAt: Date?, now: Date, uptime: TimeInterval) -> Bool {
        if let lastRequestUptime, uptime - lastRequestUptime < Self.minimumInterval { return false }
        let lastFold = historyRefreshedAt.flatMap { $0 <= now ? $0 : nil } ?? .distantPast
        guard now.timeIntervalSince(lastFold) >= Self.minimumInterval,
              let changedAt = sourceModifiedAt(), changedAt > lastFold else { return false }
        lastRequestUptime = uptime
        return true
    }

    // Match the Rust reader's XDG_DATA_HOME resolution. The worker inherits the process environment.
    static func sessionDatabase() -> URL {
        let root: URL
        if let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {
            root = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        }
        return root.appendingPathComponent("devin/cli/sessions.db")
    }

    private func sourceModifiedAt() -> Date? {
        let key = "devin.history.source-modified"
        do {
            let latest = try modifiedAt(database).map { databaseTime in
                max(databaseTime, try modifiedAt(wal) ?? databaseTime)
            }
            DiagnosticGate.clearFailure(key)
            return latest
        } catch {
            DiagnosticGate.logOnce(for: key) {
                AppLog.warn(LogTag.plugin("devin"), "Could not check for changes to Devin's local session database")
            }
            return nil
        }
    }

    private func modifiedAt(_ url: URL) throws -> Date? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
            return attributes[.modificationDate] as? Date
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }
}

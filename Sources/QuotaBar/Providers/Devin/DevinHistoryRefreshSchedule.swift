import Foundation

/// The quota response cannot signal new tokens. Compare the local sources' modification times
/// with the last published local fold, so a quota-only update cannot hide pending usage. The
/// fold also reads each session's `log.jsonl`, including sessions the database has not recorded
/// yet, so the newest transcript is a source too.
struct DevinHistoryRefreshSchedule: Sendable {
    private static let minimumInterval: TimeInterval = 15 * 60

    private let database: URL
    private let wal: URL
    private let sessionsDirectory: URL
    private var lastRequestUptime: TimeInterval?
    private var lastLogDiscoveryUptime: TimeInterval?
    private var sessionsDirectoryModifiedAt: Date?
    private var newestLogFile: URL?

    init(database: URL = Self.sessionDatabase()) {
        self.database = database
        wal = URL(fileURLWithPath: database.path + "-wal")
        sessionsDirectory = database.deletingLastPathComponent().appendingPathComponent("sessions")
    }

    mutating func requestIfChanged(historyRefreshedAt: Date?, now: Date, uptime: TimeInterval) -> Bool {
        if let lastRequestUptime, uptime - lastRequestUptime < Self.minimumInterval { return false }
        let lastFold = historyRefreshedAt.flatMap { $0 <= now ? $0 : nil } ?? .distantPast
        guard now.timeIntervalSince(lastFold) >= Self.minimumInterval,
              let changedAt = sourceModifiedAt(uptime: uptime), changedAt > lastFold else { return false }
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

    private mutating func sourceModifiedAt(uptime: TimeInterval) -> Date? {
        let databaseModified = databaseSourceModifiedAt()
        let logModified = logSourceModifiedAt(uptime: uptime)
        if let databaseModified, let logModified { return max(databaseModified, logModified) }
        return databaseModified ?? logModified
    }

    private func databaseSourceModifiedAt() -> Date? {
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

    /// The newest `sessions/*/log.jsonl` modification time. Between discoveries only the sessions
    /// directory and that one active transcript are statted, so a quota tick never walks the
    /// session list. A one-level discovery reruns when the directory changes, the active
    /// transcript vanishes, or a minimum interval has passed, which bounds how long an append to
    /// any other session can wait before it is noticed.
    private mutating func logSourceModifiedAt(uptime: TimeInterval) -> Date? {
        let key = "devin.history.log-source-modified"
        do {
            let directoryModified = try modifiedAt(sessionsDirectory)
            let discoveryDue = lastLogDiscoveryUptime.map { uptime - $0 >= Self.minimumInterval } ?? true
            if !discoveryDue, directoryModified == sessionsDirectoryModifiedAt {
                if let newestLogFile {
                    if let modified = try modifiedAt(newestLogFile) { return modified }
                } else {
                    return nil
                }
            }
            let newest = try discoverLogFiles(directoryModified: directoryModified, uptime: uptime)
            DiagnosticGate.clearFailure(key)
            return newest
        } catch {
            DiagnosticGate.logOnce(for: key) {
                AppLog.warn(LogTag.plugin("devin"), "Could not check for changes to Devin's local session logs")
            }
            return nil
        }
    }

    private mutating func discoverLogFiles(directoryModified: Date?, uptime: TimeInterval) throws -> Date? {
        var newest: (file: URL, modifiedAt: Date)?
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: sessionsDirectory.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            let children = try FileManager.default.contentsOfDirectory(atPath: sessionsDirectory.path).sorted()
            for child in children {
                let candidate = sessionsDirectory
                    .appendingPathComponent(child, isDirectory: true)
                    .appendingPathComponent("log.jsonl")
                var candidateIsDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &candidateIsDirectory),
                      !candidateIsDirectory.boolValue,
                      let modified = try modifiedAt(candidate) else { continue }
                if newest.map({ modified > $0.modifiedAt }) ?? true {
                    newest = (candidate, modified)
                }
            }
        }
        lastLogDiscoveryUptime = uptime
        sessionsDirectoryModifiedAt = directoryModified
        newestLogFile = newest?.file
        return newest?.modifiedAt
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

/// Owns one `DevinHistoryRefreshSchedule` off the main actor, so its database, WAL, and
/// session-directory checks never block the refresh loop's actor.
actor DevinHistoryRefreshProbe {
    private var schedule: DevinHistoryRefreshSchedule

    init(schedule: DevinHistoryRefreshSchedule = DevinHistoryRefreshSchedule()) {
        self.schedule = schedule
    }

    func requestIfChanged(historyRefreshedAt: Date?, now: Date, uptime: TimeInterval) -> Bool {
        schedule.requestIfChanged(historyRefreshedAt: historyRefreshedAt, now: now, uptime: uptime)
    }
}

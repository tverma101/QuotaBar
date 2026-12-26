import Darwin
import Foundation

/// One atomic file per request. Unknown or damaged entries stay on disk and cannot prevent
/// other jobs from running. App and CLI transactions take the same cross-process file lock.
public struct HistoryScanQueue: Sendable {
    public enum Mode: String, Codable, Sendable {
        case automatic
        case onDemand = "on-demand"
    }

    public struct Job: Codable, Sendable {
        var version = 1
        public var id = UUID()
        public let providerID: String?
        public let requestedAt: Date
        var attempt: UUID?
        var remainingIDs: Set<String>?
        public var failures = 0
        public var nextAttemptAt: Date?
    }

    public struct Status: Encodable, Sendable {
        public let mode: Mode
        public let jobs: [Job]
        public let unreadableEntries: [String]
    }

    struct Claim: Sendable {
        let id: UUID
        let attempt: UUID
        let providerIDs: Set<String>
        /// Only the one-time archive backfill is background work; a requested scan runs at full speed.
        var paced: Bool { id == HistoryScanQueue.routerArchiveBackfillID }
    }

    static let localChange = Notification.Name("QuotaBar.HistoryScanQueueChanged")
    private static let distributedChange = Notification.Name("com.quotabar.history-scan-queue-changed")
    private static let retryLimit = 3
    private static let interruptedDelay: TimeInterval = 5 * 60
    private static let routerArchiveBackfillID = UUID(uuidString: "B2A90B01-BCCA-4654-8F89-F3875B81C7B1")!

    private let directory: URL

    public init() {
        self.init(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuotaBar/history-scan-queue", isDirectory: true))
    }

    init(directory: URL) {
        self.directory = directory
    }

    public func mode() throws -> Mode {
        let url = directory.appendingPathComponent("mode")
        do {
            guard let mode = Mode(rawValue: try String(contentsOf: url, encoding: .utf8)) else {
                throw QueueError.unsupportedMode
            }
            return mode
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .automatic
        }
    }

    public func setMode(_ mode: Mode) throws {
        try transaction { try Data(mode.rawValue.utf8).write(to: directory.appendingPathComponent("mode"), options: .atomic) }
        Self.signal()
    }

    public func status() throws -> Status {
        let entries = try readEntries()
        return Status(mode: try mode(), jobs: entries.jobs, unreadableEntries: entries.unreadable)
    }

    public func enqueue(providerID: String?, now: Date = Date()) throws -> Job {
        let job = try transaction {
            let jobs = try readEntries().jobs
            if let pending = jobs.first(where: {
                $0.providerID == providerID && $0.attempt == nil
                    && $0.remainingIDs == nil && $0.failures == 0
            }) {
                return pending
            }
            let job = Job(providerID: providerID, requestedAt: now)
            try write(job)
            return job
        }
        Self.signal()
        return job
    }

    /// Old snapshots remain visible until a new fold commits. Queue the affected cards together
    /// so this accounting upgrade does not wait for the next scheduled history pass.
    func enqueueRouterArchiveBackfill(
        enabledHistoryIDs: Set<String>, mode: Mode, now: Date = Date()
    ) throws {
        guard mode == .automatic else { return }
        let ids = enabledHistoryIDs.filter { ["codex", "opencode"].contains(ProviderAccountID.family(of: $0)) }
        guard !ids.isEmpty else { return }
        let marker = directory.appendingPathComponent(".router-archive-backfill-v1")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        // The stable request ID prevents a second job if the app stops before writing the marker.
        let id = Self.routerArchiveBackfillID
        try transaction {
            guard !FileManager.default.fileExists(atPath: marker.path) else { return }
            if !FileManager.default.fileExists(atPath: url(for: id).path) {
                var job = Job(providerID: nil, requestedAt: now)
                job.id = id
                job.remainingIDs = ids
                try write(job)
            }
            try Data().write(to: marker, options: .atomic)
        }
    }

    public func retry(id: UUID) throws -> Job {
        let job = try transaction {
            let stored: Job
            do {
                stored = try readJob(at: url(for: id))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw QueueError.notFound
            }
            var job = stored
            guard job.attempt == nil else { throw QueueError.alreadyRunning }
            job.failures = 0
            job.nextAttemptAt = nil
            try write(job)
            return job
        }
        Self.signal()
        return job
    }

    /// The menu-bar scheduler is the sole queue consumer. Restarted or replaced schedulers
    /// clear interrupted claims but keep the retry deadline set before launching a worker.
    func recoverInterrupted(didAcquireLock: (@Sendable () -> Void)? = nil) throws {
        guard !Task.isCancelled, FileManager.default.fileExists(atPath: directory.path) else { return }
        try transaction {
            didAcquireLock?()
            // A replaced scheduler may have been cancelled while waiting on the file lock.
            // Its recovery must not clear attempts owned by the replacement scheduler.
            guard !Task.isCancelled else { return }
            for var job in try readEntries().jobs where job.attempt != nil {
                guard !Task.isCancelled else { return }
                job.attempt = nil
                try write(job)
            }
        }
    }

    func claim(availableIDs: Set<String>, now: Date, mode: Mode = .automatic) throws -> Claim? {
        guard !availableIDs.isEmpty, FileManager.default.fileExists(atPath: directory.path) else { return nil }
        // Read without locking on the normal empty-queue path. Recheck the selected entry in
        // the transaction because a CLI command may edit it concurrently.
        guard let candidate = try readEntries().jobs.first(where: {
            (mode == .automatic || $0.id != Self.routerArchiveBackfillID)
                && $0.attempt == nil && $0.failures < Self.retryLimit
                && ($0.nextAttemptAt.map { $0 <= now } ?? true)
                && !Self.eligibleIDs(for: $0, available: availableIDs).isEmpty
        }) else { return nil }
        return try transaction { () -> Claim? in
            var job = try readJob(at: url(for: candidate.id))
            guard job.attempt == nil, job.failures < Self.retryLimit,
                  job.nextAttemptAt.map({ $0 <= now }) ?? true else { return nil }
            let eligibleIDs = Self.eligibleIDs(for: job, available: availableIDs)
            guard !eligibleIDs.isEmpty else { return nil }
            let attempt = UUID()
            job.attempt = attempt
            job.remainingIDs = job.remainingIDs ?? eligibleIDs
            job.nextAttemptAt = now.addingTimeInterval(Self.interruptedDelay)
            try write(job)
            return Claim(id: job.id, attempt: attempt, providerIDs: eligibleIDs)
        }
    }

    /// A cancelled scheduler may have persisted a claim but never started its scan. Release just
    /// that attempt, without counting a failure or disturbing a replacement scheduler's claim.
    func releaseUnstartedClaim(_ claim: Claim) throws {
        let released = try transaction { () -> Bool in
            var job: Job
            do {
                job = try readJob(at: url(for: claim.id))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return false
            }
            guard job.attempt == claim.attempt else { return false }
            job.attempt = nil
            // No scan started, so it need not wait for the interrupted-scan recovery delay.
            job.nextAttemptAt = nil
            try write(job)
            return true
        }
        if released { Self.signal() }
    }

    func finish(_ claim: Claim, successfulIDs: Set<String>, now: Date) throws {
        try transaction {
            let stored: Job
            do {
                stored = try readJob(at: url(for: claim.id))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // The job is already finished and removed — possibly by an earlier
                // attempt at this very finish that failed while pruning other jobs.
                // The scheduler retries a failed finish with the same claim, so a
                // repeat must be a no-op rather than a throw that wedges the queue.
                return
            }
            var job = stored
            guard job.attempt == claim.attempt else { return }
            // Claim stamps `nextAttemptAt` as its start plus `interruptedDelay`, so this success
            // only satisfies requests queued before this attempt began. Requests queued during
            // the attempt are newer work and must still run.
            let attemptStartedAt = job.nextAttemptAt?.addingTimeInterval(-Self.interruptedDelay)
                ?? job.requestedAt
            let succeededIDs = claim.providerIDs.intersection(successfulIDs)
            let remaining = (job.remainingIDs ?? claim.providerIDs).subtracting(successfulIDs)
            if remaining.isEmpty {
                try FileManager.default.removeItem(at: url(for: job.id))
            } else {
                job.remainingIDs = remaining
                job.attempt = nil
                if !claim.providerIDs.isSubset(of: successfulIDs) {
                    job.failures += 1
                    let delay: TimeInterval = job.failures == 1 ? 15 * 60 : 60 * 60
                    job.nextAttemptAt = now.addingTimeInterval(delay)
                } else {
                    job.nextAttemptAt = nil
                }
                try write(job)
            }
            guard !succeededIDs.isEmpty else { return }
            // A request queued during another job's failure backoff runs immediately. Its success
            // makes the same providers in that older, already-attempted job redundant, so drop
            // just those providers and leave its failures, deadline, and other providers intact.
            // Jobs with no explicit remaining set have not attempted yet (for example, queued
            // while this attempt was in flight) and are preserved.
            for var other in try readEntries().jobs
            where other.id != job.id && other.attempt == nil && other.remainingIDs != nil
                && other.requestedAt <= attemptStartedAt {
                guard let otherRemaining = other.remainingIDs else { continue }
                let pruned = otherRemaining.subtracting(succeededIDs)
                guard pruned != otherRemaining else { continue }
                if pruned.isEmpty {
                    try FileManager.default.removeItem(at: url(for: other.id))
                } else {
                    other.remainingIDs = pruned
                    try write(other)
                }
            }
        }
    }

    private static func eligibleIDs(for job: Job, available: Set<String>) -> Set<String> {
        if let remaining = job.remainingIDs { return remaining.intersection(available) }
        guard let providerID = job.providerID else { return available }
        return available.filter { $0 == providerID || ProviderAccountID.family(of: $0) == providerID }
    }

    static func observeChanges() -> any NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: distributedChange, object: nil, queue: nil
        ) { _ in NotificationCenter.default.post(name: localChange, object: nil) }
    }

    private static func signal() {
        DistributedNotificationCenter.default().postNotificationName(
            distributedChange, object: nil, deliverImmediately: true
        )
    }

    private func readEntries() throws -> (jobs: [Job], unreadable: [String]) {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ([], [])
        }
        var jobs: [Job] = []
        var unreadable: [String] = []
        for entry in entries where entry.pathExtension == "json" {
            do { jobs.append(try readJob(at: entry)) }
            catch { unreadable.append(entry.lastPathComponent) }
        }
        return (jobs.sorted { ($0.requestedAt, $0.id.uuidString) < ($1.requestedAt, $1.id.uuidString) },
                unreadable.sorted())
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }

    private func readJob(at url: URL) throws -> Job {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= 64 * 1_024
        else { throw QueueError.unsupportedRequest }
        let job = try JSONDecoder().decode(Job.self, from: Data(contentsOf: url))
        guard job.version == 1, job.id.uuidString + ".json" == url.lastPathComponent
        else { throw QueueError.unsupportedRequest }
        return job
    }

    private func write(_ job: Job) throws {
        try JSONEncoder().encode(job).write(to: url(for: job.id), options: .atomic)
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lockPath = directory.appendingPathComponent(".lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw QueueError.lockUnavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw QueueError.lockUnavailable }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private enum QueueError: LocalizedError {
        case unsupportedMode, unsupportedRequest, lockUnavailable, alreadyRunning, notFound

        var errorDescription: String? {
            switch self {
            case .unsupportedMode: "The stored history scan mode is unsupported."
            case .unsupportedRequest: "The scan request uses an unsupported or unreadable format."
            case .lockUnavailable: "Could not lock the history scan queue."
            case .alreadyRunning: "This history scan is already running."
            case .notFound: "No scan request with that ID. Run 'quotabar scan status' to list queued scan requests."
            }
        }
    }
}

/// Runs `HistoryScanQueue` file operations off the main actor. The refresh loop used to read the
/// mode file and scan or rewrite queue entries (plus take the cross-process lock) on the main actor
/// on every wake. The actor keeps that work on the cooperative pool while preserving the queue's
/// on-disk format and file-lock contract.
actor HistoryScanQueueWorker {
    private let queue: HistoryScanQueue
    private let didClaim: (@Sendable () -> Void)?

    init(queue: HistoryScanQueue = HistoryScanQueue(), didClaim: (@Sendable () -> Void)? = nil) {
        self.queue = queue
        self.didClaim = didClaim
    }

    func recoverInterrupted(didAcquireLock: (@Sendable () -> Void)? = nil) throws {
        try queue.recoverInterrupted(didAcquireLock: didAcquireLock)
    }

    func mode() throws -> HistoryScanQueue.Mode {
        try queue.mode()
    }

    func enqueueRouterArchiveBackfill(
        enabledHistoryIDs: Set<String>, mode: HistoryScanQueue.Mode, now: Date = Date()
    ) throws {
        try queue.enqueueRouterArchiveBackfill(enabledHistoryIDs: enabledHistoryIDs, mode: mode, now: now)
    }

    func claim(
        availableIDs: Set<String>, now: Date, mode: HistoryScanQueue.Mode = .automatic
    ) throws -> HistoryScanQueue.Claim? {
        guard !Task.isCancelled else { return nil }
        guard let claim = try queue.claim(availableIDs: availableIDs, now: now, mode: mode)
        else { return nil }
        didClaim?()
        if Task.isCancelled {
            try queue.releaseUnstartedClaim(claim)
            return nil
        }
        return claim
    }

    func releaseUnstartedClaim(_ claim: HistoryScanQueue.Claim) throws {
        try queue.releaseUnstartedClaim(claim)
    }

    func finish(_ claim: HistoryScanQueue.Claim, successfulIDs: Set<String>, now: Date) throws {
        try queue.finish(claim, successfulIDs: successfulIDs, now: now)
    }
}

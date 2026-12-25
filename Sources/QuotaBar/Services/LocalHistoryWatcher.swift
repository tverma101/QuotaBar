import CoreServices
import Foundation

/// Watches a provider's saved history recursively without walking it on every quota tick.
@MainActor
final class LocalHistoryWatcher {
    static let museDidChange = Notification.Name("QuotaBar.MuseHistoryDidChange")
    static let capyDidChange = Notification.Name("QuotaBar.CapyHistoryDidChange")

    struct Sources {
        let roots: [URL]
        let configurationFiles: [URL]
        let excludedRoot: URL?
        var isHistoryFile: @Sendable (String) -> Bool = { $0.hasSuffix("/session.jsonl") }

        func containsConfiguration(at path: String, directoryChanged: Bool) -> Bool {
            configurationFiles.contains { file in
                file.path == path || (directoryChanged && Self.contains(path, file.path))
            }
        }

        func containsSession(at path: String, directoryChanged: Bool) -> Bool {
            guard excludedRoot.map({ !Self.contains($0.path, path) }) ?? true,
                  directoryChanged || isHistoryFile(path) else { return false }
            return roots.contains { root in
                guard Self.contains(root.path, path) else { return false }
                let relativePath = path.dropFirst(root.path.count)
                return !relativePath.split(separator: "/").contains { MuseUsageScanner.holdsNoSessions(String($0)) }
            }
        }

        private static func contains(_ root: String, _ path: String) -> Bool {
            path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
        }
    }

    private let notification: Notification.Name
    private let sources: () -> Sources
    private let center: NotificationCenter
    private let isVisible: () -> Bool
    private let minimumInterval: Duration
    private let hiddenInterval: Duration
    private let eventLatency: TimeInterval
    private var watched: Sources?
    private var stream: FSEventStreamRef?
    private var wake: Task<Void, Never>?
    private var lastWake: ContinuousClock.Instant?
    private var enabled = false
    /// Test hook: number of FSEvents batches that contained a watched change.
    private(set) var observedChangeBatchCountForTesting = 0

    init(
        notification: Notification.Name = museDidChange,
        sources: @escaping () -> Sources = { MuseLocalHistory().watchSources },
        center: NotificationCenter = .default,
        isVisible: @escaping () -> Bool = { true },
        minimumInterval: Duration = .seconds(60),
        hiddenInterval: Duration = .seconds(15 * 60),
        eventLatency: TimeInterval = 0.5
    ) {
        self.notification = notification
        self.sources = sources
        self.center = center
        self.isVisible = isVisible
        self.minimumInterval = minimumInterval
        self.hiddenInterval = hiddenInterval
        self.eventLatency = eventLatency
    }

    isolated deinit {
        wake?.cancel()
        stopStream()
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        if enabled {
            startStream()
            // Catch up with sessions that were written while QuotaBar was closed.
            scheduleWake()
        } else {
            wake?.cancel()
            wake = nil
            lastWake = nil
            stopStream()
        }
    }

    private func startStream() {
        stopStream()
        let configured = sources()
        watched = configured
        let configParents = configured.configurationFiles.map { $0.deletingLastPathComponent() }
        let parents = Set((configured.roots + configParents)
            .map(Self.existingDirectory)).sorted()
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        guard let stream = FSEventStreamCreate(
            nil, { _, context, count, paths, flags, _ in
                guard let context else { return }
                let watcher = Unmanaged<LocalHistoryWatcher>.fromOpaque(context).takeUnretainedValue()
                let items = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
                guard let paths = items as? [String] else { return }
                let masks = Array(UnsafeBufferPointer(start: flags, count: count))
                MainActor.assumeIsolated { watcher.receive(paths, masks: masks) }
            }, &context, parents as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            eventLatency, FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
            )
        ) else {
            AppLog.warn(.refresh, "Could not create a history watcher")
            return
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        if !FSEventStreamStart(stream) {
            AppLog.warn(.refresh, "Could not start a history watcher")
            stopStream()
        }
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func receive(_ paths: [String], masks: [FSEventStreamEventFlags]) {
        guard enabled, let watched else { return }
        var reset = false
        var changed = false
        for (path, mask) in zip(paths, masks) {
            let structure = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed)
            let directoryChanged = mask & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 && mask & structure != 0
            if watched.containsConfiguration(at: path, directoryChanged: directoryChanged)
                || mask & UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                reset = true
                changed = true
            } else {
                changed = changed || watched.containsSession(at: path, directoryChanged: directoryChanged)
            }
        }
        if reset {
            // Re-arm after returning from the callback, so the old stream is no longer delivering.
            Task { @MainActor [weak self] in
                guard let self, self.enabled else { return }
                self.startStream()
            }
        }
        if changed {
            observedChangeBatchCountForTesting += 1
            scheduleWake()
        }
    }

    /// A running agent writes its session file every second, so each wake is a full history fold.
    /// Fold at the short interval only while the result is on screen. A fold waiting behind a closed
    /// panel checks for visibility that often, so an opened panel catches up without waiting it out.
    private func scheduleWake() {
        guard wake == nil else { return }
        wake = Task { @MainActor [weak self] in
            while let next = self?.nextCheck() {
                try? await Task.sleep(until: next, clock: .continuous)
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled, let self, self.enabled else { return }
            self.wake = nil
            self.lastWake = .now
            self.center.post(name: notification, object: nil)
        }
    }

    /// When to look again, or `nil` when the fold is due.
    private func nextCheck() -> ContinuousClock.Instant? {
        guard let lastWake else { return nil }
        let due = lastWake + (isVisible() ? minimumInterval : hiddenInterval)
        let now = ContinuousClock.now
        return now < due ? min(due, now + minimumInterval) : nil
    }

    private static func existingDirectory(for url: URL) -> String {
        var candidate = url
        var directory: ObjCBool = false
        while !FileManager.default.fileExists(atPath: candidate.path, isDirectory: &directory) || !directory.boolValue {
            let parent = candidate.deletingLastPathComponent()
            if parent == candidate { break }
            candidate = parent
        }
        return candidate.path
    }
}

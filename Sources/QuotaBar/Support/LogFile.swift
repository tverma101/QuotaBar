import Foundation
import os

/// Resolves the log file URL and owns a serial `FileHandle` appender with single-archive
/// rotation. `@unchecked Sendable` because state is either guarded by an internal `NSLock`
/// (synchronous sinks) or owned by the serial utility queue (the production sink), so it can be
/// written to from any isolation (the `Sendable` provider structs, the `@MainActor` UI, etc.) —
/// the `nonisolated`-static-`Logger` precedent in `LocalUsageServer`, plus the lock for the handle.
/// The production sink buffers and writes on that queue so disk I/O never stalls its callers; the
/// buffer lock is never held across file operations.
///
/// Rotation matches the Tauri cap (`.max_file_size(10_000_000)`): when a write would exceed 10 MB the
/// current file becomes `QuotaBar.1.log` and a fresh `QuotaBar.log` opens — bounding disk to ~20 MB
/// while keeping one archive of recent history for user-submitted reports (a deliberate, minor
/// improvement over Tauri's KeepOne, which discards all history). On launch an already-oversize file is
/// rotated once before the first write. If opening/rotating fails the sink fails loudly to `os.Logger`
/// at error and disables itself for the session — never crashes, never silently spins.
final class LogFile: @unchecked Sendable {
    /// The shared production sink. Other code logs through `AppLog`, which writes here. Resolves
    /// `~/Library/Logs/QuotaBar/QuotaBar.log` via `FileManager`, never hardcoded from `$HOME`; the
    /// `Logs/QuotaBar` subfolder is a literal (not bundle-id-keyed), so the dev and release builds
    /// agree on the same file — acceptable since they are separate builds.
    static let shared = LogFile(
        directory: defaultDirectory(), fileName: "QuotaBar.log", asynchronous: true
    )

    /// The advertised log path (logged at startup, copied/revealed from Settings). Derived from the
    /// shared sink so the path shown to the user always equals where logs are actually written.
    static let url: URL = shared.fileURL

    static let defaultMaxBytes = 10_000_000

    /// Where this sink actually writes. Exposed (read-only) so `url` can derive the advertised path
    /// from the single source of truth rather than recomputing it.
    let fileURL: URL
    private let archiveURL: URL
    private let directory: URL
    private let maxBytes: Int
    private let maxPendingBytes: Int
    private static let maxPendingLines = 4_096
    private let fallbackLogger = Logger(subsystem: "QuotaBar", category: "logfile")

    private let lock = NSLock()
    /// Serial queue for the production sink. `nil` keeps writes synchronous (tests and explicit
    /// one-shot sinks).
    private let writeQueue: DispatchQueue?
    private let didWriteBatch: (@Sendable () -> Void)?
    private var handle: FileHandle?
    private var size = 0
    private var disabled = false
    private var opened = false
    /// Lines buffered by the asynchronous sink until its serial queue drains them. A burst that
    /// arrives while a drain is pending becomes one stat and one write instead of one per line.
    private var pendingLines: [String] = []
    private var pendingBytes = 0
    private var droppedLines = 0
    private var drainScheduled = false

    /// - Parameters:
    ///   - directory: the folder the log file lives in (created on open if missing).
    ///   - fileName: the log file name (the archive appends `.1` before the extension).
    ///   - maxBytes: rotation cap; defaults to the 10 MB Tauri cap.
    ///   - asynchronous: queue writes and rotation on a serial utility queue so a slow disk never
    ///     blocks the caller. Call `flush()` before the process exits.
    ///   - maxPendingBytes: maximum UTF-8 bytes buffered before a drain (including newlines).
    ///   - asynchronousQueue: optional serial queue seam for deterministic tests.
    ///   - didWriteBatch: optional writer-queue callback for deterministic test interleavings.
    init(
        directory: URL,
        fileName: String,
        maxBytes: Int = defaultMaxBytes,
        asynchronous: Bool = false,
        maxPendingBytes: Int = 1_048_576,
        asynchronousQueue: DispatchQueue? = nil,
        didWriteBatch: (@Sendable () -> Void)? = nil
    ) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(fileName)
        self.maxBytes = maxBytes
        self.maxPendingBytes = max(1, maxPendingBytes)
        self.didWriteBatch = didWriteBatch
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let archiveName = ext.isEmpty ? "\(base).1" : "\(base).1.\(ext)"
        self.archiveURL = directory.appendingPathComponent(archiveName)
        self.writeQueue = asynchronous
            ? (asynchronousQueue ?? DispatchQueue(label: "com.quotabar.logfile", qos: .utility))
            : nil
    }

    /// Environment override for the log directory, e.g. to capture a run's logs somewhere convenient.
    /// Wins over every other rule below.
    static let directoryEnvironmentKey = "QUOTABAR_LOG_DIR"

    /// Where a *shipped* app writes: `~/Library/Logs/QuotaBar`. Split out from `defaultDirectory()` so
    /// the production location stays assertable from tests without tests having to resolve to it.
    static func productionDirectory() -> URL {
        // `.first` with a fallback rather than `[0]`: the lookup effectively always resolves on stock
        // macOS, but a force-index would crash the app at launch (this runs during `bootstrap()`) if it
        // ever returned empty in an unusual container. A non-ideal-but-valid directory keeps the app alive.
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return library.appendingPathComponent("Logs/QuotaBar", isDirectory: true)
    }

    /// True when this process is a test bundle. `swift test` resolves `.userDomainMask` to the *real*
    /// home directory, so without this the suite appends to the user's actual production log.
    ///
    /// Detection has to be indirect, and each candidate was verified against a real `swift test` run:
    /// - `Bundle.main` is the xctest **runner** binary (`.../Xcode.app/.../usr/bin`), not the test
    ///   bundle, so `Bundle.main.bundlePath.hasSuffix(".xctest")` is always false.
    /// - Modern XCTest does not set `XCTestConfigurationFilePath`; it is nil under `swift test`.
    /// - `XCTestCase` being loadable is what actually holds, for both XCTest classes and swift-testing
    ///   suites. Cheap, so it is checked before the bundle scan, which is the expensive fallback.
    static var isRunningUnderTest: Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return true }
        if NSClassFromString("XCTestCase") != nil { return true }
        return Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
    }

    static func defaultDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment[directoryEnvironmentKey],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        // A test run must not write to `~/Library/Logs/QuotaBar`.
        //
        // `LogFile.shared` is a lazily-initialised `static let`, so the first log line a test emits
        // would otherwise open the real production file and append to it for the rest of the run. That
        // log is not private scratch space: the app advertises this exact path at startup and in
        // Settings, and users are told to send it with bug reports. So `swift test` used to interleave
        // fixtures ("migrated settings to schema v1", fake providers like `stub`/`devin`, and even a
        // `QuotaBarTests.SettingsMigratorTests...` error description) into the file a maintainer reads
        // when diagnosing a real report — and push it through the same 10 MB rotation budget.
        //
        // Per-uid subdirectory so concurrent test processes on one machine cannot collide, and so
        // parallel runs do not write through each other's handles.
        if isRunningUnderTest {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("QuotaBarTests-\(getuid())/Logs", isDirectory: true)
        }
        return productionDirectory()
    }

    /// Create the directory and file, seed the in-memory size from disk, and perform the launch-time
    /// trim (rotate once if an already-oversize file is left over from a long-dead session). Idempotent.
    /// An asynchronous sink queues the open behind the same serial queue as its appends.
    func open() {
        if let writeQueue {
            writeQueue.async { [self] in openOnOwner() }
        } else {
            lock.lock()
            defer { lock.unlock() }
            openOnOwner()
        }
    }

    /// Opens the file once. The caller owns the file state: it holds `lock` in synchronous mode,
    /// or runs on `writeQueue` in asynchronous mode.
    private func openOnOwner() {
        guard !opened else { return }
        opened = true
        do {
            try openLocked()
        } catch {
            failLocked("open failed: \(error.localizedDescription)")
        }
    }

    /// Append one already-formatted line (a newline is added). Rotates first if the line would push the
    /// file past the cap. No-op once the sink is disabled. An asynchronous sink buffers the line and
    /// drains the buffer on its serial queue in order, so a burst becomes one write when it fits.
    func append(_ line: String) {
        guard let writeQueue else {
            appendLocked(line)
            return
        }
        let lineBytes = line.utf8.count
        lock.lock()
        // Keep the file log bounded even when a disk write stalls. AppLog already sends the
        // same message to os.Logger; report any file-only omissions instead of blocking callers.
        if pendingLines.count < Self.maxPendingLines, lineBytes < maxPendingBytes - pendingBytes {
            pendingLines.append(line)
            pendingBytes += lineBytes + 1
        } else if droppedLines < Int.max {
            droppedLines += 1
        }
        let shouldSchedule = !drainScheduled
        if shouldSchedule {
            drainScheduled = true
            // Enqueue while holding the lock so `flush()` cannot pass a line whose append returned.
            writeQueue.async { [self] in drainPending() }
        }
        lock.unlock()
    }

    /// Waits for all accepted lines before this call (and possibly concurrent arrivals). Enqueue
    /// a finite snapshot on the writer while holding the same lock used to admit appends. A busy
    /// producer cannot keep a normal drain in front of this marker forever.
    func flush() {
        guard let writeQueue else { return }
        let done = DispatchSemaphore(value: 0)
        lock.lock()
        writeQueue.async { [self] in
            writePendingSnapshot()
            done.signal()
        }
        lock.unlock()
        done.wait()
    }

    /// One bounded batch per queue turn. If more lines arrive during a write, enqueue the next
    /// batch at the tail so a waiting flush marker can run first.
    private func drainPending() {
        writePendingSnapshot()
        lock.lock()
        if pendingLines.isEmpty && droppedLines == 0 {
            drainScheduled = false
        } else {
            writeQueue?.async { [self] in drainPending() }
        }
        lock.unlock()
    }

    /// Runs only on the writer queue. At most one detached batch and one pending batch coexist.
    /// Keep the lock away from all disk writes; a flush marker also uses this one-shot operation.
    private func writePendingSnapshot() {
        lock.lock()
        var lines = pendingLines
        let dropped = droppedLines
        pendingLines.removeAll(keepingCapacity: true)
        pendingBytes = 0
        droppedLines = 0
        lock.unlock()
        if dropped > 0 {
            let message = "File log buffer full: omitted log lines: \(dropped); see the unified log."
            fallbackLogger.warning("\(message, privacy: .public)")
            lines.append("\(OpenUsageISO8601.string(from: Date())) [WARN] [logfile] \(message)")
        }
        appendBatchLocked(lines)
        if !lines.isEmpty { didWriteBatch?() }
    }

    private func appendLocked(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        appendLineLocked(line)
    }

    /// Writes a buffered burst. When the whole burst fits under the cap it takes one stat and one
    /// append write. A burst that crosses the cap falls back to the single-line path, so rotation
    /// points and archive contents stay identical to one-at-a-time appends.
    private func appendBatchLocked(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        guard !disabled else { return }
        guard ensureOpenLocked() else { return }
        guard let liveHandle = handle else { return }

        // The app and `quotabar-cli` share this file. Re-read the real size before deciding to
        // rotate: another process's appends are invisible to this handle's cached `size`.
        size = Self.fileSize(descriptor: liveHandle.fileDescriptor) ?? size
        let payloadBytes = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        guard size + payloadBytes <= maxBytes else {
            for line in lines { appendLineLocked(line) }
            return
        }
        var data = Data()
        data.reserveCapacity(payloadBytes)
        for line in lines {
            data.append(contentsOf: line.utf8)
            data.append(0x0A)
        }
        guard let writer = handle else { return }
        do {
            try writer.write(contentsOf: data)
            size += data.count
        } catch {
            failLocked("write failed: \(error.localizedDescription)")
        }
    }

    /// Opens the file on first use when needed. Returns false when the sink cannot write.
    private func ensureOpenLocked() -> Bool {
        if !opened { openOnOwner() }
        return !disabled
    }

    /// One line of the synchronous path and the overflow fallback of a batch.
    private func appendLineLocked(_ line: String) {
        guard !disabled else { return }
        guard ensureOpenLocked() else { return }
        guard let liveHandle = handle else { return }

        // Re-read the real size before deciding to rotate: another process's appends are invisible
        // to this handle's cached `size`.
        size = Self.fileSize(descriptor: liveHandle.fileDescriptor) ?? size
        let data = Data("\(line)\n".utf8)
        if size + data.count > maxBytes {
            do {
                try rotateLocked()
            } catch {
                failLocked("rotate failed: \(error.localizedDescription)")
                return
            }
        }
        // Re-fetch after a possible rotation, which swaps the handle out.
        guard let writer = handle else { return }
        do {
            // The descriptor is O_APPEND, so this write lands at the shared file end even when the
            // other process appended since our last write. A plain FileHandle opened for writing
            // keeps a private offset and overwrote the other process's lines (corrupting the log).
            try writer.write(contentsOf: data)
            // The next append re-stats before its rotation check; another process's writes do not
            // need a second stat here. Track our own bytes to keep the cached size current.
            size += data.count
        } catch {
            failLocked("write failed: \(error.localizedDescription)")
        }
    }

    private static func fileSize(descriptor: Int32) -> Int? {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size >= 0 else { return nil }
        return Int(info.st_size)
    }

    // MARK: - File-state internals
    //
    // In synchronous mode (`writeQueue == nil`) callers hold `lock` around these methods. In
    // asynchronous mode they run only on `writeQueue` (open, drain, rotate), so `lock` guards only
    // the pending line buffer and drain flag.

    private func openLocked() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        // O_APPEND is the cross-process contract: both processes write to the shared end of the
        // same file instead of at offsets captured when each opened it.
        let descriptor = Darwin.open(
            fileURL.path,
            O_WRONLY | O_APPEND | O_CLOEXEC,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        self.handle = handle
        self.size = Self.fileSize(descriptor: descriptor) ?? 0
        // Launch-time trim: a leftover oversize file is rotated once before the first write.
        if self.size > maxBytes {
            try rotateLocked()
        }
    }

    private func rotateLocked() throws {
        try handle?.close()
        handle = nil
        if FileManager.default.fileExists(atPath: archiveURL.path) {
            try FileManager.default.removeItem(at: archiveURL)
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.moveItem(at: fileURL, to: archiveURL)
        }
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let descriptor = Darwin.open(
            fileURL.path,
            O_WRONLY | O_APPEND | O_CLOEXEC,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        size = 0
    }

    private func failLocked(_ message: String) {
        fallbackLogger.error("File log sink disabled: \(message, privacy: .public)")
        try? handle?.close()
        handle = nil
        disabled = true
    }
}

import Darwin
import Foundation

/// Disk mirror of the in-memory per-database derived turn cache, validated against the
/// database's WAL revision before use. A fresh process — the scan-worker child, or this app
/// after a memory-pressure unload — reloads derived turns from the record instead of
/// re-running sqlite3 and re-parsing every receipt's metrics JSON. When a source changes,
/// the in-SQLite fingerprint, the projection, and individual receipt fingerprints can still
/// match. Pricing applies at fold time.
enum FreebuffDesktopTurnPersistence {
    static let schema = 4
    /// Refuse to cache pathological histories that would dominate the log-scan-cache directory.
    static let maximumRecordBytes = 64 * 1_024 * 1_024
    private static let mutationLock = NSLock()
    struct Record: Codable {
        var schema: Int
        var revision: [FreebuffDesktopUsageScanner.Revision]
        var rows: [FreebuffDesktopUsageScanner.DerivedTurn]
        var unreadableRows: Int
        var projection: Data
        var receipts: [Data]
        /// The in-SQLite accounting fingerprint these rows were derived from, when a probe ran.
        /// A later probe with the same value proves the rows still describe the database.
        var sqlFingerprint: String? = nil
    }

    static func fileURL(path: String, directory: URL) -> URL {
        directory
            .appendingPathComponent("freebuff-desktop-turns", isDirectory: true)
            .appendingPathComponent("\(JSONLScanCachePaths.stableFingerprint(path)).json")
    }

    /// A stale record is only a candidate for reuse. The scanner requires an exact source revision
    /// or content fingerprint before taking its rows.
    static func read(path: String, directory: URL) -> Record? {
        autoreleasepool {
            guard let data = try? Data(contentsOf: fileURL(path: path, directory: directory), options: .mappedIfSafe),
                  data.count <= maximumRecordBytes,
                  let record = try? JSONDecoder().decode(Record.self, from: data),
                  record.schema == schema,
                  record.receipts.count == record.rows.count
            else { return nil }
            return record
        }
    }

    static func write(_ record: Record, path: String, directory: URL) {
        mutationLock.withLock {
            let url = fileURL(path: path, directory: directory)
            do {
                let data = try JSONEncoder().encode(record)
                guard data.count <= maximumRecordBytes else { return }
                let directory = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                // The kernel lock orders app/CLI writers on the same file, mirroring the other
                // log-scan-cache records; the write itself is atomic so readers never see a
                // half-written record.
                let descriptor = Darwin.open(directory.appendingPathComponent(".freebuff-desktop-turns.lock").path,
                                             O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
                guard descriptor >= 0 else { return }
                defer { Darwin.close(descriptor) }
                guard flock(descriptor, LOCK_EX) == 0 else { return }
                defer { flock(descriptor, LOCK_UN) }
                try data.write(to: url, options: .atomic)
            } catch {
                // The in-memory cache still holds (or re-derives) the rows; a failed disk mirror
                // only costs the next process a SQLite re-read. Log it so persistent failures
                // are visible rather than silently disabling the warm start.
                AppLog.warn(
                    LogTag.plugin("freebuff"),
                    "freebuff desktop turn cache write failed for \(JSONLScanCachePaths.stableFingerprint(path)): \(error.localizedDescription)"
                )
            }
        }
    }
}

import Foundation

/// Stores a completed fold input or result across one-shot workers. Each caller verifies
/// the source revision after reading. Atomic replacement lets readers see one complete
/// record even when the app and worker write at the same time.
struct CompletedUsageCache<Record: Codable & Sendable>: Sendable {
    private let url: URL
    private let diagnosticKey: String
    private let maximumBytes = 16 * 1_024 * 1_024

    init(directory: URL, namespace: String, identity: String) {
        let name = "\(namespace)-\(JSONLScanCachePaths.stableFingerprint(identity))"
        url = directory.appendingPathComponent("completed-usage", isDirectory: true)
            .appendingPathComponent("\(name).plist")
        diagnosticKey = "completed-usage.\(name)"
    }

    func read() -> Record? {
        guard !Task.isCancelled else { return nil }
        return JSONLAccountingWorkPacer.shared.perform {
            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                guard data.count <= maximumBytes else { return nil }
                let record = try PropertyListDecoder().decode(Record.self, from: data)
                DiagnosticGate.clearFailure(diagnosticKey + ".read")
                return record
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return nil
            } catch {
                DiagnosticGate.logOnce(for: diagnosticKey + ".read") {
                    AppLog.warn(.cache, "could not read completed usage cache: \(error.localizedDescription)")
                }
                return nil
            }
        }
    }

    func write(_ record: Record) {
        guard !Task.isCancelled else { return }
        JSONLAccountingWorkPacer.shared.perform {
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let data = try encoder.encode(record)
                guard data.count <= maximumBytes, !Task.isCancelled else { return }
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try data.write(to: url, options: .atomic)
                DiagnosticGate.clearFailure(diagnosticKey + ".write")
                DiagnosticGate.clearFailure(diagnosticKey + ".read")
            } catch {
                DiagnosticGate.logOnce(for: diagnosticKey + ".write") {
                    AppLog.warn(.cache, "could not write completed usage cache: \(error.localizedDescription)")
                }
            }
        }
    }
}

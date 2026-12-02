import CryptoKit
import Darwin
import Foundation

enum FreebuffDesktopAccountingCache {
    // Bump the namespace when the accounting projection, deduplication, or pricing logic changes.
    static let namespace = "freebuff-desktop-fold-v1"

    struct Source: Codable, Equatable, Sendable {
        var path: String
        var revisions: [FreebuffDesktopUsageScanner.Revision]

        var hasDatabase: Bool { revisions.first?.path == path }

        init(path: String) throws {
            self.path = path
            revisions = try [path, path + "-wal"].compactMap { try .read(path: $0) }
        }
    }

    struct Inputs: Codable, Equatable, Sendable {
        var hostedReceipts: Data
        var pricingToken: String
        var catalog: [String: FreebuffModelCatalog.Entry]
        var calendar: Calendar
    }

    struct Fold: Codable, Sendable {
        var sources: [Source]
        var projections: [Data]
        var inputs: Inputs
        var computedAt: Date
        var nextFutureTimestamp: Date?
        var result: FreebuffDesktopUsageScanner.Scan

        func applies(to inputs: Inputs, now: Date) -> Bool {
            self.inputs == inputs && now >= computedAt && (nextFutureTimestamp.map { now < $0 } ?? true)
        }
    }

    static func receipt(id: String, timestamp: String, metrics: String, selectedModel: String, runStatus: String) -> Data {
        var hash = SHA256()
        for field in [id, timestamp, metrics, selectedModel, runStatus] {
            // Frame fields by byte length so delimiters in model names or JSON cannot alias.
            var size = UInt64(field.utf8.count).littleEndian
            withUnsafeBytes(of: &size) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(field.utf8))
        }
        return Data(hash.finalize())
    }

    static func hostedReceipts(_ receipts: [FreebuffUsageReceipt]) -> Data {
        var hash = SHA256()
        for row in receipts {
            hash.update(data: receipt(id: row.id, timestamp: String(row.timestampMs), metrics: row.metricsJSON,
                                      selectedModel: row.model ?? "", runStatus: row.runStatus ?? ""))
        }
        return Data(hash.finalize())
    }

    static func projection(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
}

extension FreebuffDesktopUsageScanner {
    struct Revision: Codable, Equatable, Sendable {
        var path: String
        var device: Int32
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64

        static func read(path: String) throws -> Self? {
            var info = stat()
            guard fstatat(AT_FDCWD, path, &info, 0) == 0 else {
                let code = errno
                if code == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            return Self(path: path, device: info.st_dev, inode: info.st_ino, size: info.st_size,
                        modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                        modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                        changedSeconds: Int64(info.st_ctimespec.tv_sec),
                        changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
        }
    }
}

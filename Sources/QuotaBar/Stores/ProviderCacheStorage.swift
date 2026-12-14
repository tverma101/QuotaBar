import Foundation

/// The app and its helper share an atomic file behind the snapshot lock. The old preference is
/// read when the file is absent so existing installations can keep their previously saved data.
struct ProviderCacheStorage {
    let defaults: UserDefaults
    let key: String
    let file: URL?

    static func snapshotFile(for domain: String) -> URL? {
        file(for: domain, named: "provider-snapshots")
    }

    static func file(for domain: String, named name: String) -> URL? {
        guard !domain.isEmpty,
              domain.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return support.appendingPathComponent("QuotaBar", isDirectory: true)
            .appendingPathComponent("\(name)-\(domain).json")
    }

    func read() throws -> Data? {
        if let file {
            do {
                return try Data(contentsOf: file, options: .mappedIfSafe)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // No file has been written for this domain yet. Keep the original preference.
            }
        }
        return defaults.data(forKey: key)
    }

    func write(_ data: Data) throws {
        if let file {
            try data.write(to: file, options: .atomic)
        } else {
            defaults.set(data, forKey: key)
        }
    }
}

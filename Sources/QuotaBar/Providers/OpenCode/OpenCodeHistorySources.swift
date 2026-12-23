import Foundation

/// Extra OpenCode `providerID`s shared by the app and CLI for spend/history tracking.
/// Stored separately from Go cap meters, which stay strictly `opencode-go`-only.
public struct OpenCodeHistorySources: Sendable {
    private struct Configuration: Codable {
        var version = 1
        let providers: [String]
    }

    let file: URL
    private static let limit = 65_536
    private static let maxProviderLength = 128
    private static let builtInProviders: Set<String> = ["opencode-go", "opencode"]

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    init(home: URL) {
        file = home.appendingPathComponent(".quotabar/opencode-history.json")
    }

    public func providers() throws -> [String] {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.limit + 1) ?? Data()
        guard data.count <= Self.limit,
              let settings = try? JSONDecoder().decode(Configuration.self, from: data),
              settings.version == 1
        else { throw ConfigurationError.invalidFile }
        return try Self.normalize(settings.providers)
    }

    public func setProviders(_ values: [String]) throws {
        let providers = try Self.normalize(values)
        let data = try JSONEncoder().encode(Configuration(providers: providers))
        guard data.count < Self.limit else { throw ConfigurationError.invalidFile }
        try LocalTextFileAccessor().writeText(file.path, String(decoding: data, as: UTF8.self) + "\n")
    }

    public static func isValidProviderID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard let first = bytes.first, bytes.count <= maxProviderLength else { return false }
        let isAlphaNum: (UInt8) -> Bool = {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
        }
        guard isAlphaNum(first) else { return false }
        return bytes.dropFirst().allSatisfy {
            isAlphaNum($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x3A || $0 == 0x2F || $0 == 0x2D
        }
    }

    private static func normalize(_ values: [String]) throws -> [String] {
        var unique = Set<String>()
        for value in values {
            guard isValidProviderID(value) else { throw ConfigurationError.invalidProvider }
            if !builtInProviders.contains(value) {
                unique.insert(value)
            }
        }
        return unique.sorted()
    }

    private enum ConfigurationError: LocalizedError {
        case invalidProvider, invalidFile

        var errorDescription: String? {
            switch self {
            case .invalidProvider:
                "Enter a valid OpenCode provider ID (letters, digits, '.', '_', ':', '/', or '-')."
            case .invalidFile:
                "Invalid OpenCode history settings. Use 'quotabar scan opencode-providers set' to reset them."
            }
        }
    }
}

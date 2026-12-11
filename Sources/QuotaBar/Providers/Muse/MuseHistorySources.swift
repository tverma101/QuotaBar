import Foundation

/// Additional native Muse Code session folders shared by the app and the CLI.
public struct MuseHistorySources: Sendable {
    private struct Configuration: Codable {
        var version = 1
        let directories: [String]
    }

    let file: URL
    private static let limit = 65_536

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    init(home: URL) {
        file = home.appendingPathComponent(".quotabar/muse-history.json")
    }

    public func directories() throws -> [String] {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.limit + 1) ?? Data()
        guard data.count <= Self.limit,
              let settings = try? JSONDecoder().decode(Configuration.self, from: data),
              settings.version == 1, settings.directories.allSatisfy(Self.isAbsolutePath)
        else { throw ConfigurationError.invalidFile }
        return settings.directories
    }

    public func setDirectories(_ paths: [String]) throws {
        let directories = try Set(paths.map { path in
            let expanded = (path as NSString).expandingTildeInPath
            guard Self.isAbsolutePath(expanded) else { throw ConfigurationError.invalidDirectory }
            let directory = URL(fileURLWithPath: expanded, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
            guard Self.isAbsolutePath(directory.path),
                  (try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { throw ConfigurationError.invalidDirectory }
            return directory.path
        }).sorted()
        let data = try JSONEncoder().encode(Configuration(directories: directories))
        guard data.count < Self.limit else { throw ConfigurationError.invalidFile }
        try LocalTextFileAccessor().writeText(file.path, String(decoding: data, as: UTF8.self) + "\n")
    }

    private static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    private enum ConfigurationError: LocalizedError {
        case invalidDirectory, invalidFile

        var errorDescription: String? {
            switch self {
            case .invalidDirectory: "Enter an absolute path to an existing Muse Code sessions folder."
            case .invalidFile: "Invalid Muse Code history settings. Use 'quotabar scan muse-folders set' to reset them."
            }
        }
    }
}

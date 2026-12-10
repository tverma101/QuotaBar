import Foundation

/// User-selected local history only. The setting is shared by the app and its scan workers.
public struct ClaudeHistorySources: Sendable {
    private struct Configuration: Codable {
        var version = 1
        var directories: [String]
        var accountByDirectory: [String: String]?
    }

    private let file: URL
    private static let limit = 65_536

    public init() {
        self.init(file: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".quotabar/claude-history.json"))
    }

    init(file: URL) {
        self.file = file
    }

    public func directories() throws -> [String] {
        try load()?.directories ?? []
    }

    func registeredDirectories() throws -> [(directory: String, identity: String?)] {
        guard let configuration = try load() else { return [] }
        return configuration.directories.map { ($0, configuration.accountByDirectory?[$0]) }
    }

    private func load() throws -> Configuration? {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.limit + 1) ?? Data()
        guard data.count <= Self.limit,
              let configuration = try? JSONDecoder().decode(Configuration.self, from: data),
              configuration.version == 1,
              configuration.directories.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") })
        else { throw ConfigurationError.invalidFile }
        return configuration
    }

    public func setDirectories(_ paths: [String]) throws {
        var accountByDirectory: [String: String] = [:]
        for path in paths {
            let expanded = (path as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), !expanded.contains("\0") else {
                throw ConfigurationError.invalidDirectory
            }
            let supplied = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            let root = (supplied.lastPathComponent == "projects"
                ? supplied.deletingLastPathComponent() : supplied).resolvingSymlinksInPath()
            let projects = root.appendingPathComponent("projects", isDirectory: true)
            guard (try? projects.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { throw ConfigurationError.invalidDirectory }
            guard case let .resolved(key, _, _) = DefaultAccountObserver().observeClaudeHistory(at: root.path),
                  key.contains("|") else { throw ConfigurationError.missingAccount }
            accountByDirectory[root.path] = key
        }
        let data = try JSONEncoder().encode(Configuration(
            directories: accountByDirectory.keys.sorted(), accountByDirectory: accountByDirectory
        ))
        guard data.count < Self.limit else { throw ConfigurationError.invalidFile }
        try LocalTextFileAccessor().writeText(file.path, String(decoding: data, as: UTF8.self) + "\n")
    }

    private enum ConfigurationError: LocalizedError {
        case invalidFile, invalidDirectory, missingAccount

        var errorDescription: String? {
            switch self {
            case .invalidFile: "Invalid Claude history folder configuration."
            case .invalidDirectory: "Enter an absolute path to a Claude projects folder or its configuration directory."
            case .missingAccount: "The folder needs Claude account and organization metadata in .claude.json."
            }
        }
    }
}

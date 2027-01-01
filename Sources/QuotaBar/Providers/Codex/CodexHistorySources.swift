import Foundation

/// Named, local Codex-compatible transcripts shared by the app and CLI. These sources contribute
/// tokens, optional dollar estimates, and measured timing without reading subscription credentials.
public struct CodexHistorySources: Sendable {
    public enum CostMode: String, Codable, Sendable {
        case estimates
        case disabled = "none"
    }

    public struct Source: Codable, Equatable, Sendable {
        var version = 1
        public let id: String
        public let name: String
        public let homes: [String]
        public var cost: CostMode = .estimates

        public var providerID: String {
            ProviderAccountID.make(family: "codex", identityKey: "local-history:\(id)")
        }
    }

    let directory: URL
    private static let limit = 65_536

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    init(home: URL) {
        directory = home.appendingPathComponent(".quotabar/codex-history", isDirectory: true)
    }

    public func sources() throws -> [Source] { try ids().map { try read($0) } }

    public func homes() throws -> [String] {
        try Array(Set(sources().flatMap(\.homes))).sorted()
    }

    /// Repeating set keeps the stable identity. Omitted fields retain their saved values.
    @discardableResult
    public func set(
        id: String, name: String? = nil, homes: [String]? = nil, cost: CostMode? = nil
    ) throws -> Source {
        try Self.validateID(id)
        let existing = try ids().contains(id) ? read(id) : nil
        let label = name ?? existing?.name ?? id
        let paths: [String]
        if let homes {
            paths = try Array(Set(homes.map { path in
                let expanded = (path as NSString).expandingTildeInPath
                guard Self.isAbsolutePath(expanded) else { throw Failure.invalidHome }
                let url = URL(fileURLWithPath: expanded, isDirectory: true)
                    .resolvingSymlinksInPath().standardizedFileURL
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                else { throw Failure.invalidHome }
                return url.path
            })).sorted()
        } else {
            paths = existing?.homes ?? []
        }
        let source = Source(id: id, name: label, homes: paths, cost: cost ?? existing?.cost ?? .estimates)
        try Self.validate(source)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(source)
        guard data.count <= Self.limit else { throw Failure.invalidFile(id) }
        try LocalTextFileAccessor().writeText(url(id).path, String(decoding: data, as: UTF8.self) + "\n")
        return source
    }

    public func remove(id: String) throws {
        try Self.validateID(id)
        guard try ids().contains(id) else { throw Failure.notFound(id) }
        try FileManager.default.removeItem(at: url(id))
    }

    /// A broken file stays addressable so the card shows an error and keeps saved history.
    func catalogSources() -> [(source: Source, error: String?)] {
        do {
            return try ids().map { id in
                do { return (try read(id), nil) }
                catch {
                    AppLog.error(.config, "Codex history source \(id): \(error.localizedDescription)")
                    return (Source(id: id, name: id, homes: []), error.localizedDescription)
                }
            }
        } catch {
            AppLog.error(.config, "Codex history sources: \(error.localizedDescription)")
            return [(Source(id: "configuration-error", name: "History Sources", homes: []), error.localizedDescription)]
        }
    }

    public static func notifyRunningApp() {
        // This reloads local history watchers and Token Speed along with the provider catalog.
        ProviderCardStore.notifyRunningApp()
    }

    private func ids() throws -> [String] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return try names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map { name in
            let id = String(name.dropLast(5))
            try Self.validateID(id)
            return id
        }.sorted()
    }

    private func read(_ id: String) throws -> Source {
        let handle = try FileHandle(forReadingFrom: url(id))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.limit + 1) ?? Data()
        guard data.count <= Self.limit,
              let source = try? JSONDecoder().decode(Source.self, from: data), source.id == id
        else { throw Failure.invalidFile(id) }
        try Self.validate(source)
        return source
    }

    private func url(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }

    private static func validateID(_ id: String) throws {
        guard (1...64).contains(id.utf8.count), id.first?.isASCII == true,
              id.first?.isLetter == true,
              id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
        else { throw Failure.invalidID }
    }

    private static func validate(_ source: Source) throws {
        try validateID(source.id)
        guard source.version == 1, !source.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              source.name.utf8.count <= 128,
              !source.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !source.homes.isEmpty, source.homes.count <= 64,
              source.homes.allSatisfy(isAbsolutePath)
        else { throw Failure.invalidFile(source.id) }
    }

    private static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private enum Failure: LocalizedError {
        case invalidID, invalidHome, invalidFile(String), notFound(String)

        var errorDescription: String? {
            switch self {
            case .invalidID: "Use a lowercase source ID starting with a letter, followed by letters, digits, or hyphens (up to 64 characters)."
            case .invalidHome: "Enter an absolute or ~-relative path to an existing Codex home containing sessions or archived_sessions."
            case .invalidFile(let id): "Invalid Codex history source '\(id)'. Use 'quotabar provider history remove \(id)' and 'set' to replace it. A source needs a name and at least one absolute home path."
            case .notFound(let id): "Unknown history source '\(id)'. Use 'quotabar provider history list'."
            }
        }
    }
}

extension CodexHistorySources.Source {
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        homes = try values.decode([String].self, forKey: .homes)
        cost = try values.decodeIfPresent(CodexHistorySources.CostMode.self, forKey: .cost) ?? .estimates
    }
}

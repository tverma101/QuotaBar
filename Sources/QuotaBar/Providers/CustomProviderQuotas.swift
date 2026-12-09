import Foundation

/// Local quota recipes use an existing provider's auth and mapper. They only describe GET requests
/// on the adapter's pinned origin, and contain no executable code or login credentials.
public struct CustomProviderQuotas: Sendable {
    enum Adapter: String, CaseIterable, Sendable {
        case freebuff
    }

    struct Recipe: Codable, Sendable {
        struct Endpoint: Codable, Sendable {
            var path: String
            var headers: [String: String]?
            var timeZoneHeader: String?

            func validate() throws {
                let segments = path.split(separator: "/", omittingEmptySubsequences: false)
                let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
                guard segments.first?.isEmpty == true, segments.count > 1,
                      segments.dropFirst().allSatisfy({
                          !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
                      }) else { throw ConfigurationError.invalidRecipe }

                let names = Array((headers ?? [:]).keys) + [timeZoneHeader].compactMap { $0 }
                let normalized = names.map { $0.lowercased() }
                let headerCharacters = allowed.subtracting(CharacterSet(charactersIn: "._"))
                guard Set(normalized).count == names.count,
                      normalized.allSatisfy({ $0.hasPrefix("x-") && $0.count <= 80 &&
                          $0.unicodeScalars.allSatisfy(headerCharacters.contains) }),
                      (headers ?? [:]).values.allSatisfy({ $0.utf8.count <= 256 &&
                          $0.utf8.allSatisfy { (32...126).contains($0) } })
                else { throw ConfigurationError.invalidRecipe }
            }
        }

        var version: Int
        var session: Endpoint
        var history: Endpoint?

        static func decode(_ data: Data) throws -> Self {
            let recipe: Self
            do { recipe = try JSONDecoder().decode(Self.self, from: data) }
            catch { throw ConfigurationError.invalidRecipe }
            guard recipe.version == 1 else { throw ConfigurationError.invalidRecipe }
            try recipe.session.validate()
            try recipe.history?.validate()
            return recipe
        }
    }

    enum ConfigurationError: LocalizedError, Equatable {
        case unsupportedProvider
        case invalidRecipe

        var errorDescription: String? {
            switch self {
            case .unsupportedProvider:
                return "This provider does not have a custom quota adapter."
            case .invalidRecipe:
                return "Invalid custom quota configuration. Use a version 1 recipe with local paths and X- headers."
            }
        }
    }

    let directory: URL
    private static let maxRecipeBytes = 16_384

    public init() {
        self.init(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".quotabar/provider-quotas", isDirectory: true))
    }

    init(directory: URL) {
        self.directory = directory
    }

    public func set(provider: String, source: URL) throws {
        let adapter = try adapter(for: provider)
        let recipe = try Recipe.decode(Self.read(source))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(recipe)
        guard encoded.count < Self.maxRecipeBytes else { throw ConfigurationError.invalidRecipe }
        let text = String(decoding: encoded, as: UTF8.self)
        try LocalTextFileAccessor().writeText(url(for: adapter).path, text + "\n")
    }

    public func list() throws -> [String] {
        try Adapter.allCases.compactMap { try load($0) == nil ? nil : $0.rawValue }
    }

    public func remove(provider: String) throws {
        let destination = url(for: try adapter(for: provider))
        do { try FileManager.default.removeItem(at: destination) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    func load(_ adapter: Adapter) throws -> Recipe? {
        let data: Data
        do { data = try Self.read(url(for: adapter)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        return try Recipe.decode(data)
    }

    func hasRecipe(_ adapter: Adapter) -> Bool {
        FileManager.default.fileExists(atPath: url(for: adapter).path)
    }

    private func adapter(for id: String) throws -> Adapter {
        guard let adapter = Adapter(rawValue: id) else { throw ConfigurationError.unsupportedProvider }
        return adapter
    }

    private func url(for adapter: Adapter) -> URL {
        directory.appendingPathComponent(adapter.rawValue).appendingPathExtension("json")
    }

    private static func read(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxRecipeBytes + 1) ?? Data()
        guard data.count <= maxRecipeBytes else { throw ConfigurationError.invalidRecipe }
        return data
    }
}

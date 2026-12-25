import Foundation

/// Saved provider card recipes: one JSON file per card, read when the app builds its provider list.
public struct ProviderCardStore: Sendable {
    /// Posted by the CLI after a change so a running app rebuilds its provider list.
    static let changedNotification = Notification.Name("com.quotabar.providerCards.changed")

    let directory: URL
    let files: any TextFileAccessing
    private static let maxRecipeBytes = 65_536

    public init() {
        self.init(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".quotabar/provider-cards", isDirectory: true))
    }

    init(directory: URL, files: any TextFileAccessing = LocalTextFileAccessor()) {
        self.directory = directory
        self.files = files
    }

    /// Validates the file and saves a copy. Adding the same ID again replaces the card.
    public func add(_ source: URL) throws -> String {
        let recipe = try ProviderCardRecipe.decode(Self.read(source))
        try save(recipe)
        return recipe.id
    }

    func save(_ recipe: ProviderCardRecipe) throws {
        try recipe.validate()
        try files.writeText(url(recipe.id).path, Self.json(recipe) + "\n")
    }

    func recipe(_ id: String) throws -> ProviderCardRecipe {
        guard ids().contains(id) else { throw ProviderCardError.notFound(id) }
        return try .decode(Self.read(url(id)))
    }

    static func json(_ recipe: ProviderCardRecipe) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(recipe), as: UTF8.self)
    }

    /// Removes the card and its saved API key.
    public func remove(_ id: String) throws {
        guard ids().contains(id) else { throw ProviderCardError.notFound(id) }
        // A damaged recipe no longer says which host its key belongs to, so clear every key for the ID.
        let keys = directory.appendingPathComponent("keys", isDirectory: true)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: keys.path)) ?? []
        where name.hasPrefix("\(id)@") {
            try files.remove(keys.appendingPathComponent(name).path)
        }
        try files.remove(url(id).path)
    }

    public func ids() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .map { String($0.dropLast(5)) }
            .sorted()
    }

    /// Every usable card. One damaged file is logged and skipped so it cannot hide the others.
    func recipes() -> [ProviderCardRecipe] {
        ids().compactMap { id in
            do {
                let recipe = try ProviderCardRecipe.decode(Self.read(url(id)))
                guard recipe.id == id else {
                    throw ProviderCardError.invalidRecipe("its ID does not match its file name")
                }
                return recipe
            } catch {
                AppLog.error(.config, "skipping provider card \(id): \(error.localizedDescription)")
                return nil
            }
        }
    }

    /// The host is part of the file name, so a card edited to use another host never sends it the old key.
    func keyStore(for recipe: ProviderCardRecipe) -> UserAPIKeyStore {
        UserAPIKeyStore(
            configPaths: [directory.appendingPathComponent("keys/\(recipe.id)@\(recipe.host).json").path],
            environmentNames: [],
            files: files,
            environment: ProcessEnvironmentReader(),
            makeError: { failure in
                switch failure {
                case .missingKey: ProviderCardError.missingKey(recipe.name)
                case .saveFailed: ProviderCardError.keySaveFailed
                case .deleteFailed: ProviderCardError.keyDeleteFailed
                }
            }
        )
    }

    public static func notifyRunningApp() {
        DistributedNotificationCenter.default().postNotificationName(
            changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func url(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }

    static func read(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxRecipeBytes + 1) ?? Data()
        guard data.count <= maxRecipeBytes else { throw ProviderCardError.invalidRecipe("the file is larger than 64 KB") }
        return data
    }
}

import Foundation

/// Local workspace library. User-authored names and account IDs never enter profile exports.
@MainActor
struct SavedLayouts {
    struct Entry: Codable, Identifiable {
        let id: UUID
        let name: String
        let layout: CustomizationDocument
    }

    struct Library: Codable {
        var entries: [Entry] = []
        var previous: CustomizationDocument?
    }

    static let limit = 8
    private static let key = "quotabar.savedLayouts.v1"
    private let stores: CustomizationStores

    init(stores: CustomizationStores) { self.stores = stores }

    func load() throws -> Library {
        guard let data = stores.defaults.data(forKey: Self.key) else { return Library() }
        return try JSONDecoder().decode(Library.self, from: data)
    }

    func save(name: String) throws -> Library {
        var library = try load()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 48 else { throw failure("Use a name from 1 to 48 characters.") }
        guard !library.entries.contains(where: {
            $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
        }) else { throw failure("A saved layout already uses that name.") }
        guard library.entries.count < Self.limit else { throw failure("Keep up to eight saved layouts.") }
        let snapshot = try PortableLayoutProfile.localSnapshot(from: stores)
        library.entries.append(Entry(id: UUID(), name: name, layout: snapshot))
        try persist(library)
        return library
    }

    func remove(_ id: UUID) throws -> Library {
        var library = try load()
        library.entries.removeAll { $0.id == id }
        try persist(library)
        return library
    }

    func preview(_ id: UUID?) throws -> PortableLayoutProfile.Preview {
        try PortableLayoutProfile.previewLocal(layout(id, in: load()), for: stores)
    }

    /// Persist the recovery point before applying. Recovering also preserves the layout being replaced.
    func apply(_ id: UUID?, reviewed: PortableLayoutProfile.Preview) throws -> Library {
        var library = try load()
        let current = try PortableLayoutProfile.previewLocal(layout(id, in: library), for: stores)
        guard current.document == reviewed.document, current.skipped == reviewed.skipped else {
            throw failure("Available choices changed. Review this layout again.")
        }
        guard current.canApply else { throw missing }
        let original = library
        library.previous = try PortableLayoutProfile.localSnapshot(from: stores)
        try persist(library)
        do {
            _ = try current.document.apply(to: stores)
        } catch {
            try persist(original)
            throw error
        }
        return library
    }

    private func layout(_ id: UUID?, in library: Library) throws -> CustomizationDocument {
        let document = if let id { library.entries.first { $0.id == id }?.layout } else { library.previous }
        guard let document else { throw missing }
        return document
    }

    private var missing: CustomizationDocument.Failure { failure("That saved layout is unavailable.") }
    private func failure(_ message: String) -> CustomizationDocument.Failure { .init(message) }

    private func persist(_ library: Library) throws {
        stores.defaults.set(try JSONEncoder().encode(library), forKey: Self.key)
    }
}

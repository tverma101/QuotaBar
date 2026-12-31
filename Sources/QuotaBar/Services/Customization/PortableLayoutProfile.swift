import Foundation

/// The shareable subset of the CLI layout format. The manifest is also read by Windows.
@MainActor
enum PortableLayoutProfile {
    typealias Document = CustomizationDocument
    typealias Failure = ProviderCustomizationCLI.Failure

    static let maximumBytes = 256 * 1024

    struct Preview {
        let document: Document
        let skipped: Int
        var settings: Int { document.settings?.count ?? 0 }
        var providers: Int { document.providers?.count ?? 0 }
        var metrics: Int { document.providers?.reduce(0) { $0 + $1.metrics.count } ?? 0 }
        var canApply: Bool { settings + providers > 0 || document.windowsDefaultSpendPeriods == true }
    }

    private struct Catalog: Decodable {
        let settings: Set<String>
        let providers: [String: [String: String]]

        static func load() throws -> Self {
            guard let url = Bundle.openUsageResources.url(forResource: "portable_layout", withExtension: "json") else {
                throw Failure("QuotaBar’s profile catalog is unavailable.")
            }
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        }
    }

    static func read(_ url: URL) throws -> Document {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw Failure("Choose a local JSON profile.") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw Failure("Choose a profile under 256 KB.") }
        return try Document.read(data)
    }

    static func export(from stores: CustomizationStores) throws -> Data {
        let catalog = try Catalog.load()
        let providerIDs = stores.layout.orderedProviderIDs()
        let byPortableID = providerMap(catalog: catalog, ids: providerIDs)
        let byLocalID = Dictionary(uniqueKeysWithValues: byPortableID.map { ($0.value, $0.key) })
        var document = snapshot(stores, catalog: catalog)
        document.providers = document.providers?.compactMap { provider in
            guard let base = byLocalID[provider.id], let supported = catalog.providers[base] else { return nil }
            let metrics = provider.metrics.compactMap { metric -> Document.MetricLayout? in
                let prefix = provider.id + "."
                guard metric.id.hasPrefix(prefix) else { return nil }
                let suffix = String(metric.id.dropFirst(prefix.count))
                guard supported[suffix] != nil else { return nil }
                return .init(
                    id: base + "." + suffix,
                    visible: metric.visible,
                    onDemand: metric.onDemand,
                    pinned: metric.pinned,
                    onDemandOnEnable: metric.onDemandOnEnable == true ? true : nil,
                    explicitlyEnabled: metric.explicitlyEnabled == true ? true : nil
                )
            }
            return .init(id: base, enabled: provider.enabled, menuBarVisible: provider.menuBarVisible,
                         metrics: metrics)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(document)
    }

    /// Device-local snapshots keep the registered provider IDs, including custom cards.
    static func localSnapshot(from stores: CustomizationStores) throws -> Document {
        snapshot(stores, catalog: try Catalog.load())
    }

    private static func snapshot(_ stores: CustomizationStores, catalog: Catalog) -> Document {
        var document = Document(stores)
        document.settings = document.settings?.filter { catalog.settings.contains($0.key) }
        document.menuBarUsageShown = nil
        document.allCodexAccountsHidden = nil
        document.providers = document.providers?.map { provider in
            .init(id: provider.id, enabled: provider.enabled, menuBarVisible: provider.menuBarVisible,
                  metrics: provider.metrics.map { row in
                      var row = row
                      row.title = nil
                      return row
                  })
        }
        return document
    }

    static func previewLocal(_ incoming: Document, for stores: CustomizationStores) throws -> Preview {
        guard incoming.schema == Document.version else { throw Failure("This saved layout uses an unsupported format.") }
        let catalog = try Catalog.load()
        var document = incoming
        document.menuBarUsageShown = nil
        document.allCodexAccountsHidden = nil
        document.settings = incoming.settings?.filter { catalog.settings.contains($0.key) }
        var skipped = (incoming.settings?.count ?? 0) - (document.settings?.count ?? 0)
        document.providers = incoming.providers?.compactMap { provider in
            guard stores.registry.provider(id: provider.id) != nil else {
                skipped += 1 + provider.metrics.count
                return nil
            }
            let supported = Set(stores.registry.descriptors(for: provider.id).map(\.id))
            let metrics = provider.metrics.filter { supported.contains($0.id) }
            skipped += provider.metrics.count - metrics.count
            return .init(id: provider.id, enabled: provider.enabled, menuBarVisible: provider.menuBarVisible,
                         metrics: metrics)
        }
        _ = try document.apply(to: stores, checkingOnly: true)
        return Preview(document: document, skipped: skipped)
    }

    static func preview(_ incoming: Document, for stores: CustomizationStores) throws -> Preview {
        guard incoming.schema == Document.version else { throw Failure("Choose a QuotaBar layout profile.") }
        let catalog = try Catalog.load()
        let local = providerMap(catalog: catalog, ids: stores.layout.orderedProviderIDs())
        var document = incoming
        document.settings = incoming.settings?.filter { catalog.settings.contains($0.key) }
        var skipped = (incoming.settings?.count ?? 0) - (document.settings?.count ?? 0)
        // Global OS integration and legacy privacy choices stay on the receiving device.
        if incoming.menuBarUsageShown != nil { skipped += 1 }
        if incoming.allCodexAccountsHidden != nil { skipped += 1 }
        document.menuBarUsageShown = nil
        document.allCodexAccountsHidden = nil
        var providers: [Document.ProviderLayout] = []
        var seenProviders = Set<String>()
        for provider in incoming.providers ?? [] {
            guard seenProviders.insert(provider.id).inserted,
                  Set(provider.metrics.map(\.id)).count == provider.metrics.count else {
                throw Failure("The profile lists a provider or metric twice.")
            }
            guard let id = local[provider.id], let supported = catalog.providers[provider.id] else {
                skipped += 1 + provider.metrics.count
                continue
            }
            let descriptors = Dictionary(uniqueKeysWithValues: stores.registry.descriptors(for: id).map { ($0.id, $0) })
            let prefix = provider.id + "."
            var metrics: [Document.MetricLayout] = []
            for metric in provider.metrics {
                let suffix = String(metric.id.dropFirst(prefix.count))
                let localID = id + "." + suffix
                guard metric.id.hasPrefix(prefix), supported[suffix] != nil,
                      let descriptor = descriptors[localID] else {
                    skipped += 1
                    continue
                }
                if metric.pinned && !descriptor.pinnable { skipped += 1 }
                metrics.append(.init(
                    id: localID,
                    visible: metric.visible,
                    onDemand: metric.onDemand,
                    pinned: metric.pinned && descriptor.pinnable,
                    onDemandOnEnable: metric.onDemandOnEnable,
                    explicitlyEnabled: metric.explicitlyEnabled
                ))
            }
            providers.append(.init(id: id, enabled: provider.enabled, menuBarVisible: provider.menuBarVisible,
                                   metrics: metrics))
        }
        document.providers = providers
        _ = try document.apply(to: stores, checkingOnly: true)
        return Preview(document: document, skipped: skipped)
    }

    private static func providerMap(catalog: Catalog, ids: [String]) -> [String: String] {
        var matching: [String: String] = [:]
        for base in catalog.providers.keys {
            if ids.contains(base) {
                matching[base] = base
            } else if base == "claude" || base == "codex" {
                let accounts = ids.filter { ProviderAccountID.family(of: $0) == base }
                if accounts.count == 1 { matching[base] = accounts[0] }
            }
        }
        return matching
    }
}

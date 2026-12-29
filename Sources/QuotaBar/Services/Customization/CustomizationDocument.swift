import Foundation

/// A saved layout. It holds provider IDs, metric IDs and preferences only: no account names,
/// sign-ins, API keys or usage. Account IDs are one-way hashes (`codex@1a2b3c4d`).
struct CustomizationDocument: Codable, Equatable {
    typealias Failure = ProviderCustomizationCLI.Failure

    struct ProviderLayout: Codable, Equatable {
        let id: String
        let enabled: Bool
        let menuBarVisible: Bool
        let metrics: [MetricLayout]
    }

    struct MetricLayout: Codable, Equatable {
        let id: String
        /// The on-screen name when exported, to make the file readable. Ignored on import. Left out for
        /// a row that belongs to one account, because its name contains the account's.
        var title: String?
        let visible: Bool
        let onDemand: Bool
        let pinned: Bool
    }

    static let version = "quotabar.layout.v1"
    var schema: String
    var settings: [String: String]?
    var menuBarUsageShown: Bool?
    var allCodexAccountsHidden: Bool?
    /// In display order.
    var providers: [ProviderLayout]?

    /// Reads a layout file and names the exact spot when something is missing or has the wrong type.
    static func read(_ data: Data) throws -> Self {
        do {
            return try JSONDecoder().decode(Self.self, from: data)
        } catch let error as DecodingError {
            let (problem, path): (String, [any CodingKey]) = switch error {
            case .keyNotFound(let key, let context): ("is missing", context.codingPath + [key])
            case .typeMismatch(_, let context), .valueNotFound(_, let context): ("has the wrong kind of value", context.codingPath)
            case .dataCorrupted(let context): ("isn't valid JSON", context.codingPath)
            @unknown default: ("can't be read", [])
            }
            let place = path.map { $0.intValue.map { "item \($0 + 1)" } ?? $0.stringValue }.joined(separator: " → ")
            throw Failure("Nothing was changed. \(place.isEmpty ? "The file" : place) \(problem).")
        }
    }

    @MainActor
    init(_ stores: CustomizationStores) {
        let layout = stores.layout
        let placed = Set(layout.placed.map(\.descriptorID))
        schema = Self.version
        settings = Dictionary(uniqueKeysWithValues: CustomizationSetting.all(stores).filter(\.portable).map { ($0.name, $0.read()) })
        menuBarUsageShown = layout.showsMenuBarUsage
        allCodexAccountsHidden = layout.suppressCodexMenuBar
        providers = layout.orderedProviderIDs().map { id in
            ProviderLayout(
                id: id, enabled: stores.enablement.isEnabled(id), menuBarVisible: layout.isMenuBarProviderVisible(for: id),
                metrics: layout.displayedMetrics(for: id).map { metric in
                    MetricLayout(id: metric.id, title: Self.isAccountMetric(metric.id) ? nil : stores.names.title(of: metric),
                                 visible: placed.contains(metric.id), onDemand: layout.expandedMetricIDs.contains(metric.id), pinned: layout.isPinned(metric.id))
                }
            )
        }
    }

    /// OpenCode gives each saved key its own rows: `opencode.session.account.<hash>`.
    private static func isAccountMetric(_ id: String) -> Bool { id.hasPrefix("opencode.") && id.contains(".account.") }

    // MARK: - Import

    /// Checks the whole file before any changes. Validation alone reports the same skipped entries.
    @MainActor
    func apply(to stores: CustomizationStores, checkingOnly: Bool = false) throws -> [String] {
        let changes: [() throws -> Void]
        let (known, missing): ([ProviderLayout], [String])
        do {
            guard schema == Self.version else { throw Failure("This isn't a QuotaBar layout file.") }
            let settings = CustomizationSetting.all(stores)
            changes = try (self.settings ?? [:]).sorted { $0.key < $1.key }.map { name, value in
                let setting = try CustomizationSetting.find(name, in: settings)
                guard setting.portable else { throw Failure("\(setting.title) can't be imported. Use 'quotabar settings set'.") }
                return try setting.prepare(value)
            }
            (known, missing) = try checkedProviders(stores)
        } catch {
            throw Failure("Nothing was changed. \(error.localizedDescription)")
        }

        let notes: [String] = missing.isEmpty ? [] : ["Skipped accounts that aren't on this Mac: \(missing.joined(separator: ", "))."]
        guard !checkingOnly else { return notes }
        for change in changes { try change() }
        let layout = stores.layout
        if let menuBarUsageShown { layout.showsMenuBarUsage = menuBarUsageShown }
        if let allCodexAccountsHidden { layout.setSuppressCodexMenuBar(allCodexAccountsHidden) }
        layout.recordingUndoStep {
            let listed = known.map(\.id)
            layout.applyProviderOrder(listed + layout.orderedProviderIDs().filter { !listed.contains($0) })
            for provider in known { Self.arrange(provider, in: layout) }
        }
        for provider in known { layout.setMenuBarProviderVisible(provider.menuBarVisible, for: provider.id) }
        // Last, because turning a provider on can rebuild the provider list.
        for provider in known where stores.enablement.isEnabled(provider.id) != provider.enabled {
            stores.enablement.setEnabled(provider.enabled, for: provider.id)
        }
        return notes
    }

    @MainActor
    private func checkedProviders(_ stores: CustomizationStores) throws -> ([ProviderLayout], [String]) {
        var known: [ProviderLayout] = []
        var missing: [String] = []
        var seen = Set<String>()
        for provider in providers ?? [] {
            guard seen.insert(provider.id).inserted else { throw Failure("\(provider.id) is listed twice.") }
            guard stores.registry.provider(id: provider.id) != nil else {
                // An account signed in elsewhere is expected; any other unknown ID is a mistake.
                let family = ProviderAccountID.family(of: provider.id)
                guard ProviderAccountID.families.contains(family) else {
                    throw Failure("Unknown provider \"\(provider.id)\". " + CustomizationNames.hint(
                        for: provider.id, among: stores.registry.providers.map(\.id), list: "quotabar customize list"
                    ))
                }
                missing.append(provider.id)
                continue
            }
            let owned = stores.registry.descriptors(for: provider.id)
            var metrics: [MetricLayout] = []
            for metric in provider.metrics {
                guard seen.insert(metric.id).inserted else { throw Failure("\(metric.id) is listed twice.") }
                guard let descriptor = owned.first(where: { $0.id == metric.id }) else {
                    if Self.isAccountMetric(metric.id) {
                        missing.append(metric.id)
                        continue
                    }
                    throw Failure("\(provider.id) has no metric \"\(metric.id)\". " + CustomizationNames.hint(
                        for: metric.id, among: owned.map(\.id), list: "quotabar customize show \(provider.id)"
                    ))
                }
                guard !metric.pinned || descriptor.pinnable else { throw Failure("\(metric.id) can't be pinned.") }
                metrics.append(metric)
            }
            let listed = Set(metrics.map(\.id))
            let keptPins = stores.layout.pinnedMetrics(for: provider.id).count { !listed.contains($0.id) }
            guard metrics.count(where: \.pinned) + keptPins <= LayoutStore.maxPinsPerProvider else {
                throw Failure("\(provider.id) can pin up to \(LayoutStore.maxPinsPerProvider) metrics.")
            }
            known.append(.init(id: provider.id, enabled: provider.enabled, menuBarVisible: provider.menuBarVisible, metrics: metrics))
        }
        return (known, missing)
    }

    @MainActor
    private static func arrange(_ provider: ProviderLayout, in layout: LayoutStore) {
        for metric in provider.metrics where layout.isMetricEnabled(metric.id) != metric.visible {
            layout.setMetricEnabled(metric.id, metric.visible)
        }
        // After showing metrics, because a newly shown one can start out On Demand.
        layout.arrangeMetrics(alwaysVisible: provider.metrics.filter { !$0.onDemand }.map(\.id),
                              onDemand: provider.metrics.filter(\.onDemand).map(\.id), in: provider.id)
        // Unpin first so the new pins fit under the limit.
        for metric in provider.metrics where !metric.pinned { layout.setPinned(false, for: metric.id) }
        for metric in provider.metrics where metric.pinned { layout.setPinned(true, for: metric.id) }
    }
}

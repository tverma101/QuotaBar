import Foundation

/// A saved layout. It holds provider IDs, metric IDs and preferences only: no account names,
/// sign-ins, API keys or usage. Account IDs are one-way hashes (`codex@1a2b3c4d`).
struct CustomizationDocument: Codable, Equatable, Sendable {
    typealias Failure = ProviderCustomizationCLI.Failure

    struct ProviderLayout: Codable, Equatable, Sendable {
        let id: String
        let enabled: Bool
        let menuBarVisible: Bool
        let metrics: [MetricLayout]
    }

    struct MetricLayout: Codable, Equatable, Sendable {
        let id: String
        /// The on-screen name when exported, to make the file readable. Ignored on import. Left out for
        /// a row that belongs to one account, because its name contains the account's.
        var title: String?
        let visible: Bool
        let onDemand: Bool
        let pinned: Bool
        /// Optional for layouts exported before these choices were recorded.
        var onDemandOnEnable: Bool?
        var explicitlyEnabled: Bool?
    }

    static let version = "quotabar.layout.v1"
    var schema: String
    var settings: [String: String]?
    var windowsDefaultSpendPeriods: Bool?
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
                    let visible = placed.contains(metric.id)
                    let onDemand = layout.expandedMetricIDs.contains(metric.id)
                    return MetricLayout(
                        id: metric.id, title: Self.isAccountMetric(metric.id) ? nil : stores.names.title(of: metric),
                        visible: visible, onDemand: onDemand, pinned: layout.isPinned(metric.id),
                        onDemandOnEnable: !visible && !onDemand && layout.defaultExpandedOnEnableIDs.contains(metric.id),
                        explicitlyEnabled: visible && layout.explicitlyEnabledMetricIDs.contains(metric.id)
                    )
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
        var changes: [() throws -> Void] = []
        var notes: [String] = []
        let known: [ProviderLayout]
        do {
            guard schema == Self.version else { throw Failure("This isn't a QuotaBar layout file.") }
            let settings = CustomizationSetting.all(stores)
            var seen = Set<String>()
            for (name, value) in (self.settings ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard [name, value].allSatisfy(ProviderCustomizationCLI.Request.isShortArgument) else {
                    throw Failure("Setting names and values must be single lines of 1 to 512 bytes.")
                }
                let setting = try CustomizationSetting.find(name, in: settings)
                guard seen.insert(setting.name).inserted else { throw Failure("\(setting.title) is listed twice.") }
                switch setting.profilePolicy {
                case .portable:
                    let change = try setting.prepare(value)
                    if setting.read() != value { changes.append(change) }
                case .localOnly: throw Failure("\(setting.title) can't be imported. Use 'quotabar settings set'.")
                case .previouslyPortable: notes.append("Kept this Mac's \(setting.title) setting.")
                }
            }
            if windowsDefaultSpendPeriods == true {
                let explicitPeriodKeys: Set<String> = ["first-period", "middle-period", "last-period"]
                guard seen.isDisjoint(with: explicitPeriodKeys) else {
                    throw Failure("windowsDefaultSpendPeriods cannot be combined with explicit spend periods.")
                }
                let defaults = SpendPeriodSettings()
                if stores.dataStore.spendPeriods != defaults {
                    changes.append { stores.dataStore.spendPeriods = defaults }
                }
            }
            let (providers, missing) = try checkedProviders(stores)
            known = providers
            if !missing.isEmpty {
                notes.append("Skipped accounts that aren't on this Mac: \(missing.joined(separator: ", ")).")
            }
        } catch {
            throw Failure("Nothing was changed. \(error.localizedDescription)")
        }

        guard !checkingOnly else { return notes }
        let layout = stores.layout
        let enablementChanges = known.filter { stores.enablement.isEnabled($0.id) != $0.enabled }
        let layoutWouldChange =
            (menuBarUsageShown != nil && menuBarUsageShown != layout.showsMenuBarUsage)
            || (allCodexAccountsHidden != nil && allCodexAccountsHidden != layout.suppressCodexMenuBar)
            || known.contains { layout.isMenuBarProviderVisible(for: $0.id) != $0.menuBarVisible }
            || Self.wouldArrangeChange(known, in: layout)
        // Record the pre-import backup BEFORE any mutation runs (crash-safe & throw-safe), while
        // still skipping disk writes on idempotent re-imports that change nothing.
        if !changes.isEmpty || !enablementChanges.isEmpty || layoutWouldChange {
            layout.recordBackupSnapshot(reason: .preImport)
        }
        for change in changes { try change() }
        layout.recordingUndoStep {
            if let menuBarUsageShown { layout.showsMenuBarUsage = menuBarUsageShown }
            if let allCodexAccountsHidden { layout.setSuppressCodexMenuBar(allCodexAccountsHidden) }
            Self.arrange(known, in: layout)
            for provider in known { layout.setMenuBarProviderVisible(provider.menuBarVisible, for: provider.id) }
        }
        // Last, because turning a provider on can rebuild the provider list.
        for provider in enablementChanges {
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
            guard ProviderCustomizationCLI.Request.isShortArgument(provider.id) else {
                throw Failure("Provider IDs must be single lines of 1 to 512 bytes.")
            }
            guard seen.insert(provider.id).inserted else { throw Failure("\(provider.id) is listed twice.") }
            for metric in provider.metrics {
                guard ProviderCustomizationCLI.Request.isShortArgument(metric.id) else {
                    throw Failure("Metric IDs must be single lines of 1 to 512 bytes.")
                }
                guard seen.insert(metric.id).inserted else { throw Failure("\(metric.id) is listed twice.") }
                guard metric.explicitlyEnabled != true || metric.visible else {
                    throw Failure("\(metric.id) cannot be explicitly enabled while hidden.")
                }
                guard metric.onDemandOnEnable != true || (!metric.visible && !metric.onDemand) else {
                    throw Failure("\(metric.id) cannot wait to move On Demand when it is already visible or On Demand.")
                }
            }
            guard stores.registry.provider(id: provider.id) != nil else {
                // An account signed in elsewhere is expected; any other unknown ID is a mistake.
                let family = ProviderAccountID.family(of: provider.id)
                guard ProviderAccountID.families.contains(family),
                      provider.id == family || provider.id.wholeMatch(of: /[^@]+@[0-9a-f]{8}/) != nil else {
                    throw Failure("Unknown provider \"\(provider.id)\". " + CustomizationNames.hint(
                        for: provider.id, among: stores.registry.providers.map(\.id), list: "quotabar customize list"
                    ))
                }
                missing.append(provider.id)
                continue
            }
            var metrics: [MetricLayout] = []
            for metric in provider.metrics {
                guard let descriptor = stores.registry.descriptor(id: metric.id), descriptor.providerID == provider.id else {
                    if provider.id == "opencode", Self.isAccountMetric(metric.id),
                       stores.registry.descriptor(id: metric.id) == nil {
                        missing.append(metric.id)
                        continue
                    }
                    throw Failure("\(provider.id) has no metric \"\(metric.id)\". " + CustomizationNames.hint(
                        for: metric.id, among: stores.registry.descriptors(for: provider.id).map(\.id),
                        list: "quotabar customize show \(provider.id)"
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
    private static func wouldArrangeChange(_ providers: [ProviderLayout], in layout: LayoutStore) -> Bool {
        guard !providers.isEmpty else { return false }
        let edit = makeArrangeEdit(providers, in: layout)
        return layout.wouldChangeLayoutEdit(edit)
    }

    @MainActor
    private static func arrange(_ providers: [ProviderLayout], in layout: LayoutStore) {
        guard !providers.isEmpty else { return }
        layout.applyLayoutEdit(makeArrangeEdit(providers, in: layout))
    }

    @MainActor
    private static func makeArrangeEdit(
        _ providers: [ProviderLayout],
        in layout: LayoutStore
    ) -> (inout LayoutSnapshot) -> Void {
        let previousOrder = layout.orderedProviderIDs()
        let listedProviders = Set(providers.map(\.id))
        let providerOrder = providers.map(\.id) + previousOrder.filter { !listedProviders.contains($0) }
        let metrics = providers.flatMap(\.metrics)
        let visibleBefore = Set(layout.placed.map(\.descriptorID))
        let removedIDs = Set(metrics.lazy.filter { !$0.visible }.map(\.id))
        return { next in
            if providerOrder != previousOrder { next.providerOrder = providerOrder }
            next.placed.removeAll { removedIDs.contains($0.descriptorID) }
            for metric in metrics {
                let id = metric.id
                if metric.visible, !visibleBefore.contains(id) { next.placed.append(PlacedWidget(descriptorID: id)) }
                if metric.pinned { next.pinnedMetricIDs.insert(id) } else { next.pinnedMetricIDs.remove(id) }
                if metric.onDemand { next.expandedMetricIDs.insert(id) } else { next.expandedMetricIDs.remove(id) }

                let explicit = metric.explicitlyEnabled ?? (!visibleBefore.contains(id) || next.explicitlyEnabledMetricIDs.contains(id))
                if metric.visible && explicit { next.explicitlyEnabledMetricIDs.insert(id) }
                else { next.explicitlyEnabledMetricIDs.remove(id) }

                let queued = metric.onDemandOnEnable ?? next.defaultExpandedOnEnableIDs.contains(id)
                if !metric.visible && !metric.onDemand && queued { next.defaultExpandedOnEnableIDs.insert(id) }
                else { next.defaultExpandedOnEnableIDs.remove(id) }
            }
            for provider in providers where !provider.metrics.isEmpty {
                let listed = Set(provider.metrics.map(\.id))
                let current = layout.displayedMetrics(for: provider.id).map(\.id)
                let omitted = current.filter { !listed.contains($0) }
                let order = provider.metrics.filter { !$0.onDemand }.map(\.id)
                    + omitted.filter { !next.expandedMetricIDs.contains($0) }
                    + provider.metrics.filter(\.onDemand).map(\.id)
                    + omitted.filter(next.expandedMetricIDs.contains)
                if order != current { next.metricOrderByProvider[provider.id] = order }
            }
        }
    }
}

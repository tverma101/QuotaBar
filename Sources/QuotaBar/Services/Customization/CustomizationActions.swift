import Foundation

extension ProviderCustomizationCLI {
    @MainActor
    static func apply(_ request: Request, to stores: CustomizationStores) throws -> Response {
        let layout = stores.layout
        if layout.isCoalescedEditOpen, ["metric", "move", "reset", "undo", "import"].contains(request.action) {
            throw Failure("Finish the drag in QuotaBar, then retry this layout command.")
        }
        let names = stores.names
        let arguments = request.arguments
        var response = Response(menuBarUsageShown: layout.showsMenuBarUsage,
                                allCodexAccountsHidden: layout.suppressCodexMenuBar)

        switch request.action {
        case "list":
            response.providers = describe(stores.registry.providers.map(\.id), in: stores, metrics: false)
        case "history":
            return try history(arguments, in: stores.dataStore)
        case "settings":
            return try settings(arguments, in: stores)
        case "export":
            return Response(document: CustomizationDocument(stores))
        case "check-import":
            guard let document = request.document else { throw Failure("Provide a layout file.") }
            return Response(layoutValid: true, notes: try document.apply(to: stores, checkingOnly: true))
        case "import":
            guard let document = request.document else { throw Failure("Provide a layout file.") }
            response.notes = try document.apply(to: stores)
            response.providers = describe(stores.registry.providers.map(\.id), in: stores, metrics: false)
        case "undo":
            guard layout.undo() else { throw Failure("Nothing to undo. Undo covers layout changes since QuotaBar opened.") }
            response.providers = describe(stores.registry.providers.map(\.id), in: stores, metrics: false)
        case "menu-bar" where arguments[0] == "all":
            layout.showsMenuBarUsage = arguments[1] == "show"
        case "menu-bar" where arguments[0] == "codex-family":
            layout.setSuppressCodexMenuBar(arguments[1] == "hide")
        case "metric":
            let changed = try setMetrics(arguments, in: stores)
            response.providers = describe(changed.map(\.providerID), in: stores)
            if arguments.count == 3 { response.notes = siblingNote(arguments[0], stores) }
        case "move":
            guard let move = Move(arguments) else { throw Failure("Use 'quotabar customize --help' for available commands.") }
            response.providers = try apply(move, in: stores)
            if move.metric != nil { response.notes = siblingNote(move.provider, stores) }
        default:
            let ids = try names.providers(arguments[0]).map(\.id)
            switch request.action {
            case "show": break
            case "enable", "disable": ids.forEach { stores.enablement.setEnabled(request.action == "enable", for: $0) }
            case "reset": ids.forEach(layout.resetProvider)
            case "menu-bar":
                ids.forEach { layout.setMenuBarProviderVisible(arguments[1] == "show", for: $0) }
                if arguments[1] == "show", layout.suppressCodexMenuBar, ids.contains(where: { ProviderAccountID.family(of: $0) == "codex" }) {
                    response.notes = ["All Codex accounts are still hidden. Run 'quotabar customize menu-bar codex-family show'."]
                }
            default: throw Failure("Unknown customization command.")
            }
            response.providers = describe(ids, in: stores)
            if request.action != "show" { response.notes = (response.notes ?? []) + (siblingNote(arguments[0], stores) ?? []) }
        }
        response.menuBarUsageShown = layout.showsMenuBarUsage
        response.allCodexAccountsHidden = layout.suppressCodexMenuBar
        if response.notes?.isEmpty == true { response.notes = nil }
        return response
    }

    /// `claude` can be both one account's ID and the family's name. The ID wins, so say what was left out.
    @MainActor
    private static func siblingNote(_ text: String, _ stores: CustomizationStores) -> [String]? {
        guard let ids = try? stores.names.providers(text).map(\.id), let id = ids.first, ids.count == 1,
              CustomizationNames.key(text) == id, ProviderAccountID.families.contains(id),
              stores.registry.providers.contains(where: { $0.id != id && ProviderAccountID.family(of: $0.id) == id })
        else { return nil }
        return ["\"\(id)\" is one account's ID, so only that account changed. Use \"\(id)-family\" for all of them."]
    }

    @MainActor
    private static func setMetrics(_ arguments: [String], in stores: CustomizationStores) throws -> [WidgetDescriptor] {
        let layout = stores.layout
        let action = arguments[arguments.count - 1]
        let metrics = arguments.count == 2
            ? [try stores.names.metric(arguments[0])]
            : try stores.names.metrics(arguments[1], in: stores.names.providers(arguments[0]))
        if action == "pin" {
            // Check every account first so a full one doesn't leave the change half made.
            for metric in metrics {
                let name = stores.registry.provider(id: metric.providerID)?.displayName ?? metric.providerID
                guard metric.pinnable else { throw Failure("\(stores.names.title(of: metric)) can't be pinned.") }
                guard layout.canPin(metric.id) else {
                    throw Failure("\(name): \(layout.pinDenialReason(metric.id) ?? "Pin limit reached"). Unpin one first.")
                }
            }
        }
        layout.recordingUndoStep {
            for metric in metrics {
                switch action {
                case "show", "hide": layout.setMetricEnabled(metric.id, action == "show")
                case "pin", "unpin": layout.setPinned(action == "pin", for: metric.id)
                default: placeMetric(metric, onDemand: action == "on-demand", in: layout)
                }
            }
        }
        return metrics
    }

    @MainActor
    private static func placeMetric(_ metric: WidgetDescriptor, onDemand: Bool, in layout: LayoutStore) {
        guard layout.expandedMetricIDs.contains(metric.id) != onDemand
                || layout.defaultExpandedOnEnableIDs.contains(metric.id) else { return }
        let divider = "\(metric.providerID)::expanded-divider"
        var order = layout.metricOrderWithDivider(for: metric.providerID, dividerID: divider).filter { $0 != metric.id }
        guard let index = order.firstIndex(of: divider) else { return }
        order.insert(metric.id, at: onDemand ? index + 1 : index)
        layout.applyMetricDividerOrder(order, dragged: metric.id, dividerID: divider, in: metric.providerID)
    }

    @MainActor
    private static func apply(_ move: Move, in stores: CustomizationStores) throws -> [ProviderState] {
        let layout = stores.layout
        let providers = try stores.names.providers(move.provider)
        func placement(_ resolve: (String) throws -> [String]) throws -> LayoutStore.Placement {
            switch move.place {
            case .first: .first
            case .last: .last
            case .before(let other): .before(Set(try resolve(other)))
            case .after(let other): .after(Set(try resolve(other)))
            }
        }
        guard let metric = move.metric else {
            let place = try placement { try stores.names.providers($0).map(\.id) }
            guard let order = layout.providerOrder(moving: Set(providers.map(\.id)), to: place) else {
                throw Failure("A provider can't move next to itself.")
            }
            layout.applyProviderOrder(order)
            return describe(stores.registry.providers.map(\.id), in: stores, metrics: false)
        }
        let moves = try stores.names.metrics(metric, in: providers).map { metric in
            let owner = providers.filter { $0.id == metric.providerID }
            let place = try placement { try stores.names.metrics($0, in: owner).map(\.id) }
            if [.before([metric.id]), .after([metric.id])].contains(place) { throw Failure("A metric can't move next to itself.") }
            return (metric, place)
        }
        layout.recordingUndoStep {
            for (metric, place) in moves { layout.moveMetric(metric.id, to: place, in: metric.providerID) }
        }
        return describe(moves.map(\.0.providerID), in: stores)
    }

    @MainActor
    private static func settings(_ arguments: [String], in stores: CustomizationStores) throws -> Response {
        var settings = CustomizationSetting.all(stores)
        if arguments[0] != "list" {
            let setting = try CustomizationSetting.find(arguments[1], in: settings)
            if arguments[0] == "set" { try setting.prepare(arguments[2])() }
            settings = [setting]
        }
        return Response(settings: settings.map {
            Response.SettingState(name: $0.name, title: $0.title, value: $0.read(), options: $0.options)
        })
    }

    @MainActor
    private static func history(_ arguments: [String], in dataStore: WidgetDataStore) throws -> Response {
        if let text = arguments.first {
            for id in try CustomizationNames.retainedHistoryIDs(text, in: dataStore.retainedHistory) {
                dataStore.setRetainedHistoryIncluded(arguments[1] == "include", for: id)
            }
        }
        return Response(retainedHistory: dataStore.retainedHistory.map { history in
            let days = history.usage.series.daily.map(\.date)
            return Response.HistoryState(
                id: history.id, name: history.provider.displayName,
                included: !dataStore.excludedRetainedHistoryIDs.contains(history.id),
                days: days.count, firstDay: days.min(), lastDay: days.max(),
                totalTokens: history.usage.series.daily.reduce(0) { ProviderParse.addingSaturating($0, $1.totalTokens) }
            )
        })
    }

    /// The named providers in display order.
    @MainActor
    private static func describe(_ ids: [String], in stores: CustomizationStores, metrics: Bool = true) -> [ProviderState] {
        let layout = stores.layout
        let wanted = Set(ids)
        let placed = Set(layout.placed.map(\.descriptorID))
        return layout.orderedProviderIDs().filter(wanted.contains).compactMap { id in
            stores.registry.provider(id: id).map { provider in
                ProviderState(
                    id: id, name: provider.displayName, enabled: stores.enablement.isEnabled(id),
                    menuBarVisible: layout.isMenuBarProviderVisible(for: id),
                    metrics: metrics ? layout.displayedMetrics(for: id).map { metric in
                        MetricState(id: metric.id, title: stores.names.title(of: metric), visible: placed.contains(metric.id),
                                    onDemand: layout.expandedMetricIDs.contains(metric.id),
                                    pinned: layout.isPinned(metric.id), pinnable: metric.pinnable)
                    } : nil
                )
            }
        }
    }
}

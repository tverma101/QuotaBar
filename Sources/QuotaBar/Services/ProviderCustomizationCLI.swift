import Darwin
import Foundation

/// The running app owns both settings stores. CLI requests use a private per-call directory;
/// the notification only identifies that directory and wakes the app.
public enum ProviderCustomizationCLI {
    public static let help = """
    Usage: quotabar customize list
           quotabar customize show <provider-id>
           quotabar customize enable <provider-id>
           quotabar customize disable <provider-id>
           quotabar customize menu-bar <provider-id|all|codex-family> <show|hide>
           quotabar customize history
           quotabar customize history <provider-id> <include|exclude>
           quotabar customize metric <metric-id> <show|hide|always|on-demand|pin|unpin>

    Open QuotaBar before running these commands. Use the IDs returned by list and show.
    """

    struct Request: Codable, Equatable {
        let action: String
        var id: String?
        var value: String?

        static func parse(_ arguments: [String]) throws -> Self {
            let action = arguments.first ?? "list"
            let id = arguments.dropFirst().first
            let value = arguments.dropFirst(2).first
            switch (action, arguments.count) {
            case ("list", 0...1): break
            case ("show", 2), ("enable", 2), ("disable", 2): break
            case ("menu-bar", 3) where ["show", "hide"].contains(value ?? ""): break
            case ("history", 1): break
            case ("history", 3) where ["include", "exclude"].contains(value ?? ""): break
            case ("metric", 3) where ["show", "hide", "always", "on-demand", "pin", "unpin"].contains(value ?? ""): break
            default: throw Failure("Use 'quotabar customize --help' for available commands.")
            }
            if let id, id.isEmpty || id.utf8.count > 512 || id.contains(where: \.isNewline) {
                throw Failure("Provide one provider or metric ID from the list.")
            }
            return Self(action: action, id: id, value: value)
        }
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct ProviderState: Codable {
        let id: String
        let name: String
        let enabled: Bool
        let menuBarVisible: Bool
        let metrics: [MetricState]?
    }

    struct MetricState: Codable {
        let id: String
        let title: String
        let visible: Bool
        let onDemand: Bool
        let pinned: Bool
        let pinnable: Bool
    }

    struct Response: Codable {
        struct HistoryState: Codable {
            let id: String
            let included: Bool
            let days: Int
            let totalTokens: Int
        }

        static let version = "quotabar.customize.v1"
        var schema = Self.version
        var providers: [ProviderState] = []
        var retainedHistory: [HistoryState]?
        var menuBarUsageShown: Bool?
        var allCodexAccountsHidden: Bool?
        var error: String?
    }

    private static let signal = Notification.Name("com.quotabar.customize")

    public static func run(_ arguments: [String], bundleIdentifier: String) async throws -> Data {
        let request = try Request.parse(arguments)
        let id = UUID()
        let directory = requestDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try JSONEncoder().encode(request).write(to: directory.appendingPathComponent("request.json"), options: .atomic)
        DistributedNotificationCenter.default().postNotificationName(
            signal, object: bundleIdentifier, userInfo: ["id": id.uuidString], deliverImmediately: true
        )
        let deadline = ContinuousClock.now + .seconds(5)
        let reply = directory.appendingPathComponent("response.json")
        repeat {
            do {
                let data = try Data(contentsOf: reply)
                let response = try JSONDecoder().decode(Response.self, from: data)
                guard response.schema == Response.version else { throw Failure("Unsupported customization response.") }
                if let error = response.error { throw Failure(error) }
                return data
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                try await Task.sleep(for: .milliseconds(40))
            }
        } while ContinuousClock.now < deadline
        throw Failure("QuotaBar did not respond. Make sure the latest QuotaBar is open, then try again.")
    }

    @MainActor
    static func observe(
        bundleIdentifier: String,
        apply: @escaping @MainActor @Sendable (Request) throws -> Response
    ) -> any NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(forName: signal, object: bundleIdentifier, queue: .main) { note in
            guard let text = note.userInfo?["id"] as? String, let id = UUID(uuidString: text) else { return }
            MainActor.assumeIsolated { respond(id, apply: apply) }
        }
    }

    private static func requestDirectory(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("quotabar-customize-\(id.uuidString)", isDirectory: true)
    }

    @MainActor
    private static func respond(_ id: UUID, apply: (Request) throws -> Response) {
        let directory = requestDirectory(id)
        let files = FileManager.default
        guard let attrs = try? files.attributesOfItem(atPath: directory.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { return }
        let path = directory.appendingPathComponent("request.json")
        guard let handle = try? FileHandle(forReadingFrom: path) else { return }
        defer { try? handle.close() }
        let response: Response
        do {
            guard let data = try handle.read(upToCount: 4097), data.count <= 4096 else {
                throw Failure("Invalid customization request.")
            }
            let request = try JSONDecoder().decode(Request.self, from: data)
            let valid = try Request.parse([request.action, request.id, request.value].compactMap { $0 })
            guard valid == request else { throw Failure("Invalid customization request.") }
            response = try apply(request)
        } catch {
            response = Response(error: error.localizedDescription)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(response).write(to: directory.appendingPathComponent("response.json"), options: .atomic)
        } catch {
            AppLog.warn(.config, "Could not return the CLI customization response")
        }
    }

    @MainActor
    static func applyForCLI(
        _ request: Request, registry: WidgetRegistry, layout: LayoutStore,
        enablement: ProviderEnablementStore, dataStore: WidgetDataStore
    ) throws -> Response {
        if request.action == "history" {
            if let id = request.id {
                guard dataStore.retainedHistory.contains(where: { $0.id == id }) else {
                    throw Failure("No retained history for that provider ID. Run 'quotabar customize history'.")
                }
                dataStore.setRetainedHistoryIncluded(request.value == "include", for: id)
            }
            let rows = dataStore.retainedHistory.map { history in
                Response.HistoryState(
                    id: history.id, included: !dataStore.excludedRetainedHistoryIDs.contains(history.id),
                    days: history.usage.series.daily.count,
                    totalTokens: history.usage.series.daily.reduce(0) {
                        ProviderParse.addingSaturating($0, $1.totalTokens)
                    }
                )
            }
            return Response(retainedHistory: rows)
        }
        let providers = try apply(request, registry: registry, layout: layout, enablement: enablement)
        return Response(providers: providers, menuBarUsageShown: layout.showsMenuBarUsage,
                        allCodexAccountsHidden: layout.suppressCodexMenuBar)
    }

    @MainActor
    static func apply(_ request: Request, registry: WidgetRegistry, layout: LayoutStore,
                      enablement: ProviderEnablementStore) throws -> [ProviderState] {
        func describe(_ provider: Provider, includeMetrics: Bool) -> ProviderState {
            let placed = Set(layout.placed.map(\.descriptorID))
            let metrics = includeMetrics ? layout.metricOrder(for: provider.id).compactMap { id -> MetricState? in
                guard let descriptor = registry.descriptor(id: id) else { return nil }
                return MetricState(id: id, title: descriptor.title, visible: placed.contains(id),
                                   onDemand: layout.expandedMetricIDs.contains(id), pinned: layout.isPinned(id),
                                   pinnable: descriptor.pinnable)
            } : nil
            return ProviderState(id: provider.id, name: provider.displayName, enabled: enablement.isEnabled(provider.id),
                                 menuBarVisible: layout.isMenuBarProviderVisible(for: provider.id), metrics: metrics)
        }

        if request.action == "list" {
            return registry.orderedProviderIDs(savedOrder: layout.providerOrder).compactMap {
                registry.provider(id: $0).map { describe($0, includeMetrics: false) }
            }
        }
        if request.action == "menu-bar", request.id == "all" || request.id == "codex-family" {
            if request.id == "all" {
                layout.showsMenuBarUsage = request.value == "show"
            } else {
                layout.setSuppressCodexMenuBar(request.value == "hide")
            }
            return []
        }
        if request.action == "metric" {
            guard let id = request.id, let metric = registry.descriptor(id: id),
                  let provider = registry.provider(id: metric.providerID) else { throw Failure("Unknown metric ID.") }
            switch request.value {
            case "show": layout.setMetricEnabled(id, true)
            case "hide":
                if let denial = layout.metricHideDenial(id) { throw Failure(denial) }
                layout.setMetricEnabled(id, false)
            case "pin":
                guard metric.pinnable else { throw Failure("This metric cannot be pinned.") }
                guard layout.canPin(id) else { throw Failure(layout.pinDenialReason(id) ?? "Pin limit reached.") }
                layout.setPinned(true, for: id)
            case "unpin": layout.setPinned(false, for: id)
            case "always", "on-demand":
                let divider = "\(provider.id)::expanded-divider"
                var order = layout.metricOrderWithDivider(for: provider.id, dividerID: divider)
                let onDemand = request.value == "on-demand"
                if layout.expandedMetricIDs.contains(id) != onDemand || layout.defaultExpandedOnEnableIDs.contains(id) {
                    order.removeAll { $0 == id }
                    guard let dividerIndex = order.firstIndex(of: divider) else { throw Failure("Unknown metric placement.") }
                    order.insert(id, at: onDemand ? dividerIndex + 1 : dividerIndex)
                    guard layout.applyMetricDividerOrder(order, dragged: id, dividerID: divider, in: provider.id) else {
                        throw Failure("Keep at least one enabled metric Always Visible.")
                    }
                }
            default: throw Failure("Unknown metric action.")
            }
            return [describe(provider, includeMetrics: true)]
        }

        guard let id = request.id, let provider = registry.provider(id: id) else { throw Failure("Unknown provider ID. Run 'quotabar customize list'.") }
        switch request.action {
        case "show": break
        case "enable", "disable": enablement.setEnabled(request.action == "enable", for: id)
        case "menu-bar": layout.setMenuBarProviderVisible(request.value == "show", for: id)
        default: throw Failure("Unknown provider action.")
        }
        return [describe(provider, includeMetrics: true)]
    }
}

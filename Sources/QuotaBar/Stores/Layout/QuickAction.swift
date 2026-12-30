import Foundation

/// Navigation only. This list deliberately has no mutation, reset, or external actions.
struct QuickAction: Identifiable {
    enum Target: Hashable {
        case screen(PopoverScreen)
        case settings(SettingsPage)
        case provider(String)
        case savedLayouts
    }

    let title: String
    let detail: String
    let icon: String
    let id: Target
    var shortcut: String?
    var keywords = ""

    @MainActor
    static func actions(providers: [(id: String, name: String)], maskNames: Bool, enabled: (String) -> Bool) -> [Self] {
        var list: [Self] = [
            .init(title: "Usage History", detail: "Report", icon: "clock.arrow.circlepath", id: .screen(.history),
                  shortcut: "⌘2", keywords: "spend cost tokens models dates chart"),
            .init(title: "Token Speed", detail: "Report", icon: "gauge.with.dots.needle.50percent", id: .screen(.generationSpeed),
                  shortcut: "⌘3", keywords: "tps tok/s latency response time performance"),
            .init(title: "Customize", detail: "Providers", icon: "slider.horizontal.3", id: .screen(.customize),
                  keywords: "order arrange widgets accounts"),
            .init(title: "Saved Layouts", detail: "Settings", icon: "rectangle.stack", id: .savedLayouts,
                  keywords: "save restore profile preset snapshot rollback undo"),
            .init(title: "Dashboard", detail: "Home", icon: "house", id: .screen(.dashboard), shortcut: "⌘1",
                  keywords: "overview usage"),
            .init(title: "Settings", detail: "Preferences", icon: "gearshape", id: .screen(.settings), shortcut: "⌘,"),
        ]
        for page in SettingsPage.allCases {
            let keywords = switch page {
            case .general: "launch startup hotkey refresh language"
            case .appearance: "color colour light dark glass density font theme"
            case .menuBarMetrics: "menu bar pins icon tray"
            case .usageAndSpend: "tokens cost spend currency periods reports"
            case .notifications: "alerts threshold reset"
            case .privacyAndSync: "hide names save history retention"
            case .tools: "diagnostics api portable import export"
            }
            list.append(.init(title: page.rawValue, detail: "Settings", icon: "gearshape", id: .settings(page), keywords: keywords))
        }
        // Use the same masked names and ordinals as History. IDs and hidden names
        // must not be findable by typing part of an account address.
        for item in HistorySourceScope.choices(providers, hideAccountNames: maskNames) {
            guard case .source(let id) = item.scope else { continue }
            list.append(.init(title: item.label, detail: enabled(id) ? "Customize" : "Customize · Off",
                              icon: "slider.horizontal.3", id: .provider(id), keywords: "provider metrics widget pin"))
        }
        return list
    }

    static func matches(_ actions: [Self], query: String) -> [Self] {
        func normalize(_ value: String) -> String {
            value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        }
        let text = normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !text.isEmpty else { return actions }
        let terms = text.split(whereSeparator: \.isWhitespace)
        let ranked = actions.compactMap { action -> (Int, Self)? in
            let title = normalize(action.title)
            let extras = normalize(action.detail + " " + action.keywords)
            var score = title == text ? 100 : 0
            for term in terms {
                if title.hasPrefix(term) { score += 8 }
                else if title.contains(term) { score += 4 }
                else if extras.contains(term) { score += 1 }
                else { return nil }
            }
            return (score, action)
        }
        return ranked.sorted { $0.0 > $1.0 }.map(\.1)
    }
}

extension LayoutStore {
    func openQuickAction(_ action: QuickAction.Target) {
        showsQuickActions = false
        isProviderReorderMode = false
        switch action {
        case .screen(let target):
            screen = target
            if target == .customize { customizeProviderID = nil }
            if target == .settings { settingsPage = nil }
        case .settings(let page):
            screen = .settings
            settingsPage = page
        case .savedLayouts:
            screen = .settings
            settingsPage = .tools
        case .provider(let id):
            guard provider(id: id) != nil else { return }
            screen = .customize
            customizeProviderID = id
        }
    }
}

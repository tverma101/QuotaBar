import Foundation

extension ProviderCustomizationCLI.Response {
    /// The `--table` view: the same answer as the JSON, laid out for reading.
    var table: String {
        if layoutValid == true { return "Layout is valid. Nothing was changed." }
        if let settings {
            return Self.columns([["SETTING", "VALUE", "OPTIONS"]]
                + settings.map { [$0.name, $0.value, $0.options.joined(separator: " | ")] })
        }
        if let retainedHistory {
            return Self.columns([["PROVIDER", "INCLUDED", "DAYS", "FIRST DAY", "LAST DAY", "TOKENS", "ID"]]
                + retainedHistory.map { [$0.name ?? $0.id, Self.yes($0.included), "\($0.days)", $0.firstDay ?? "",
                                          $0.lastDay ?? "", "\($0.totalTokens)", $0.id] })
        }
        let details = providers.compactMap { provider in
            provider.metrics.map { metrics in
                "\(provider.name) (\(provider.id)): \(provider.enabled ? "on" : "off"), "
                    + "\(provider.menuBarVisible ? "shown in" : "hidden from") the menu bar\n"
                    + Self.columns([["METRIC", "SHOWN", "PLACE", "PINNED", "ID"]] + metrics.map {
                        [$0.title, Self.yes($0.visible), $0.onDemand ? "on-demand" : "always", Self.yes($0.pinned), $0.id]
                    })
            }
        }
        if !details.isEmpty { return details.joined(separator: "\n\n") }
        if providers.isEmpty {
            return Self.columns([["MENU BAR USAGE", "ALL CODEX ACCOUNTS"],
                                 [menuBarUsageShown == true ? "shown" : "hidden",
                                  allCodexAccountsHidden == true ? "hidden" : "shown"]])
        }
        return Self.columns([["PROVIDER", "ON", "MENU BAR", "ID"]]
            + providers.map { [$0.name, Self.yes($0.enabled), Self.yes($0.menuBarVisible), $0.id] })
    }

    private static func yes(_ value: Bool) -> String { value ? "yes" : "no" }

    private static func columns(_ rows: [[String]]) -> String {
        let widths = rows[0].indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }
}

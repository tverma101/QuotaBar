import AppKit
import SwiftUI

/// The Usage footer’s Options menu holds sharing and app commands. The top bar handles navigation.
struct HeaderView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(PopoverTransparencyStore.self) private var transparency
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(CodexAccountPool.settingKey) private var combinesCodexAccounts = true
    /// The current screen. The footer is fixed chrome keyed off `layout.screen` (it no longer slides
    /// per-page), so this control shows only when that's `.dashboard` and swaps in place on a switch.
    let screen: PopoverScreen

    /// Control height, so the capsule matches the footer's other chrome.
    private static let controlHeight: CGFloat = 28

    var body: some View {
        leadingControl
    }

    /// On the dashboard, the Options menu button on one glass capsule.
    @ViewBuilder
    private var leadingControl: some View {
        if screen == .dashboard {
            optionsButton
                .fixedSize()
                .panelControlSurface(
                    in: Capsule(),
                    reinforced: transparency.effectiveStyle.needsChromeLegibilityBacking
                )
        }
    }

    /// The Options pull-down: label plus its own chevron glyph. `.menuStyle(.button)` +
    /// `.buttonStyle(.plain)` strip the menu chrome so `interactiveGlass` owns the surface;
    /// `.menuIndicator(.hidden)` drops the built-in arrow in favor of our styled chevron.
    private var optionsButton: some View {
        Menu {
            menuItems
        } label: {
            HStack(spacing: 5) {
                Text("Options")
                    .font(.system(size: 13, weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
            }
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(height: Self.controlHeight)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    @ViewBuilder
    private var menuItems: some View {
        Button {
            MenuHostSafeNavigation.afterMenuDismiss { layout.showsQuickActions = true }
        } label: {
            Label("Quick Actions    ⌘K", systemImage: "magnifyingglass")
        }
        shareScreenshotMenu

        Divider()

        Button {
            // About activates the app (`NSApp.activate`) — same Menu-host race class as screen switches.
            MenuHostSafeNavigation.afterMenuDismiss {
                AboutPanel.present()
            }
        } label: {
            Label("About QuotaBar", systemImage: "info.circle")
        }
        Button(role: .destructive) { NSApplication.shared.terminate(nil) } label: {
            Label("Quit QuotaBar", systemImage: "power")
        }
        .keyboardShortcut("q") // ⌘Q — unowned elsewhere, so safe to register on the item.
    }

    /// The footer's "Share Screenshot" submenu: one entry per provider card currently showing on the
    /// dashboard, so a screenshot is reachable without right-clicking a card. Pooled Codex accounts
    /// and folded Claude history-only sources share their host entry, matching the cards on screen.
    @ViewBuilder
    private var shareScreenshotMenu: some View {
        let cards = shareCards
        Menu {
            if cards.isEmpty {
                Button("No Metrics to Share") {}
                    .disabled(true)
            } else {
                ForEach(cards) { card in
                    Button {
                        shareCard(card)
                    } label: {
                        AccountNameText(text: card.displayProvider.displayName, font: .system(size: 13), interactiveReveal: false)
                    }
                }
            }
        } label: {
            Label("Share Screenshot", systemImage: "square.and.arrow.up")
        }
    }

    /// The cards the dashboard is showing right now, after pooling combined Codex accounts and
    /// folding Claude history-only sources into their host.
    private var shareCards: [ProviderUsageVisibility.DashboardCard] {
        ProviderUsageVisibility.dashboardCards(
            from: layout.displayGroups,
            combinesCodexAccounts: combinesCodexAccounts,
            isProviderEnabled: layout.isProviderEnabled,
            isClaudeHistoryOnly: { dataStore.isClaudeHistoryOnly(providerID: $0) },
            hasVisibleHistoryRow: { group in
                group.hasVisibleRow { widget in
                    guard let descriptor = layout.descriptor(for: widget) else { return false }
                    return descriptor.isSpendTile || descriptor.historyResource != nil
                }
            }
        )
    }

    /// Renders the provider's branded share card and copies the PNG to the clipboard — the same action as
    /// the dashboard's per-provider right-click "Share Screenshot".
    private func shareCard(_ card: ProviderUsageVisibility.DashboardCard) {
        let host = dataStore.dashboardSnapshot(for: card.group.id).value
        let history: ProviderSnapshot? = if !card.codexPoolIDs.isEmpty {
            dataStore.combinedDashboardHistorySnapshot(
                for: .codex, host: host, additionalProviderIDs: Array(card.codexPoolIDs.dropFirst())
            )
        } else {
            dataStore.combinedDashboardHistorySnapshot(
                for: .claude, host: host, additionalProviderIDs: card.additionalClaudeHistoryIDs
            )
        }
        ShareCardRenderer.share(
            group: card.group,
            dataStore: dataStore,
            layout: layout,
            appearance: colorScheme,
            history: history,
            displayProvider: card.displayProvider,
            planOverride: card.codexPoolIDs.isEmpty ? nil : .some(nil)
        )
    }
}

import AppKit
import SwiftUI

/// The Usage footer’s Options menu holds sharing and app commands. The top bar handles navigation.
struct HeaderView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(PopoverTransparencyStore.self) private var transparency
    @Environment(\.colorScheme) private var colorScheme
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

    /// The footer's "Share Screenshot" submenu: one entry per provider currently showing on the
    /// dashboard, so a screenshot is reachable without right-clicking a card. With
    /// `showsDisabledProviderUsage` on that includes turned-off providers which still have a
    /// last-known snapshot to render. Each entry runs the same render path as the per-provider
    /// right-click "Share Screenshot": a branded PNG of that provider's card copied to the clipboard. The
    /// menu renders in its own `NSMenu`-backed window, so firing an item doesn't close the popover the way
    /// a navigation toggle would — the share card reads the same live stores the dashboard does.
    @ViewBuilder
    private var shareScreenshotMenu: some View {
        let groups = shareGroups
        Menu {
            if groups.isEmpty {
                Button("No Metrics to Share") {}
                    .disabled(true)
            } else {
                ForEach(groups) { group in
                    Button {
                        shareCard(group)
                    } label: {
                        AccountNameText(text: group.provider.displayName, font: .system(size: 13), interactiveReveal: false)
                    }
                }
            }
        } label: {
            Label("Share Screenshot", systemImage: "square.and.arrow.up")
        }
    }

    /// The groups the dashboard is showing right now: enabled providers, plus turned-off providers
    /// with a last-known snapshot while `showsDisabledProviderUsage` is on.
    private var shareGroups: [ProviderGroup] {
        ProviderUsageVisibility.dashboardGroups(
            layout.displayGroups,
            showsDisabledProviderUsage: layout.showsDisabledProviderUsage,
            excludedSavedUsageIDs: dataStore.excludedRetainedHistoryIDs,
            isProviderEnabled: layout.isProviderEnabled,
            hasSnapshot: { dataStore.snapshots[$0] != nil }
        )
    }

    /// Renders the provider's branded share card and copies the PNG to the clipboard — the same action as
    /// the dashboard's per-provider right-click "Share Screenshot". The appearance comes from the
    /// popover's own `colorScheme`: the footer lives in the popover panel, whose appearance is
    /// `AppearanceSetting.current` (explicit for Light/Dark, the menu bar for System), so the export
    /// matches the card on screen instead of guessing from `NSApp.effectiveAppearance`.
    private func shareCard(_ group: ProviderGroup) {
        ShareCardRenderer.share(
            group: group,
            dataStore: dataStore,
            layout: layout,
            appearance: colorScheme
        )
    }
}

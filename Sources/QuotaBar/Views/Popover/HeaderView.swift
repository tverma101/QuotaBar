import AppKit
import SwiftUI

/// The dashboard footer’s Options menu. Its face follows the panel style and uses system
/// glass when the translucent treatment is active. The menu’s window stays within the popover’s
/// outside-click policy while it is open.
struct HeaderView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(PopoverTransparencyStore.self) private var transparency
    @Environment(\.colorScheme) private var colorScheme
    /// The current screen. The footer is fixed chrome keyed off `layout.screen` (it no longer slides
    /// per-page), so this control shows only when that's `.dashboard` and swaps in place on a switch.
    let screen: PopoverScreen

    /// Control height, so it matches the footer's other chrome.
    private static let controlHeight: CGFloat = 28

    var body: some View {
        leadingControl
    }

    /// On the dashboard, the Options menu uses the active panel treatment.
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
    /// `.buttonStyle(.plain)` strip the menu chrome so `panelControlSurface` owns the surface;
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

    /// The menu's items, mirroring their in-popover entry points. Customize leads, then Settings.
    /// Customize and Settings carry their key equivalents so the menu shows the shortcuts: when
    /// the menu is open the items handle them; when it's closed the `PopoverKeyReader` monitor
    /// handles (and consumes) them first, so the equivalents can't double-fire. Same split as the Quit
    /// ⌘Q item below.
    @ViewBuilder
    private var menuItems: some View {
        Button { toggle(.customize) } label: {
            Label("Customize", systemImage: "slider.horizontal.3")
        }
        .keyboardShortcut(.return, modifiers: [])

        Button { toggle(.history) } label: {
            Label("Usage History", systemImage: "clock.arrow.circlepath")
        }

        Button { toggle(.generationSpeed) } label: {
            Label("Token Speed", systemImage: "speedometer")
        }

        Button { toggle(.settings) } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .keyboardShortcut(",")

        Divider()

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
    /// dashboard (`displayGroups` — enabled providers with at least one visible metric), so a screenshot
    /// is reachable without right-clicking a card. Each entry runs the same render path as the per-provider
    /// right-click "Share Screenshot": a branded PNG of that provider's card copied to the clipboard. The
    /// menu renders in its own `NSMenu`-backed window, so firing an item doesn't close the popover the way
    /// a navigation toggle would — the share card reads the same live stores the dashboard does.
    @ViewBuilder
    private var shareScreenshotMenu: some View {
        let groups = layout.displayGroups
        Menu {
            if groups.isEmpty {
                // No provider is showing anything to screenshot — grey the item out instead of offering
                // an empty submenu.
                Button("No Enabled Providers") {}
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

    private func toggle(_ screen: PopoverScreen) {
        // Capture the destination now, then defer applying it. Options exists only on `.dashboard`;
        // flipping `layout.screen` here would unmount this Menu mid-NSMenu dismiss and blank/freeze
        // the panel. Share Screenshot stays on dashboard, so it needs no deferral.
        let target = MenuHostSafeNavigation.toggledScreen(current: layout.screen, requested: screen)
        MenuHostSafeNavigation.afterMenuDismiss {
            withAnimation(Motion.modeSwitch) {
                layout.screen = target
            }
        }
    }
}

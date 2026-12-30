import SwiftUI

/// A page has a stable identity during a slide. Its content depends on the page
/// and its stores, never on the pager's animation progress or measured height.
/// Keeping those values out of this view lets SwiftUI reuse the provider rows
/// when the first measurements arrive and when the window changes size.
struct DashboardPage: View {
    static let reorderSpace = "popoverReorderSpace"
    static let topBarHeight: CGFloat = 44
    static let horizontalPadding: CGFloat = 14
    private static let bottomGap: CGFloat = 12

    let screen: PopoverScreen
    let heightCoordinator: PanelHeightCoordinator
    @Binding var reorderLift: ReorderLift?

    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout

    var body: some View {
        scrollBody
            .environment(\.panelMeasurement, PanelMeasurement(coordinator: heightCoordinator, screen: screen))
            .softTopScrollEdge()
            .softBottomScrollEdge()
    }

    @ViewBuilder
    private var scrollBody: some View {
        switch screen {
        case .dashboard:
            DashboardContentView(
                container: container,
                layout: layout,
                reorderSpaceName: Self.reorderSpace,
                horizontalPadding: Self.horizontalPadding,
                bottomGap: Self.bottomGap,
                reorderLift: $reorderLift,
                onScrollingChanged: heightCoordinator.updateScrollActivity
            )
        case .customize:
            CustomizeView(reorderSpaceName: Self.reorderSpace, reorderLift: $reorderLift)
        case .history:
            HistoryDashboardView()
        case .generationSpeed:
            GenerationSpeedDashboardView()
        case .settings:
            SettingsScreen()
        }
    }
}

extension PanelHeightCoordinator {
    /// A close mid-scroll must reset the same state as a normal scroll end.
    func updateScrollActivity(_ scrolling: Bool) {
        setDashboardScrolling(scrolling)
        HoverTooltips.setScrolling(scrolling)
        HoverPopoverState.setScrolling(scrolling)
    }
}

/// Keep a single set of navigation controls across screen transitions.
struct DashboardChrome: ViewModifier {
    let heightCoordinator: PanelHeightCoordinator
    @Binding var isPresentingResetAllConfirm: Bool
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore

    func body(content: Content) -> some View {
        content
            .pinnedTopBar(spacing: 0) {
                PopoverTopBar(
                    layout: layout,
                    height: DashboardPage.topBarHeight,
                    horizontalPadding: DashboardPage.horizontalPadding,
                    onResetAll: {
                        container.reseedEnabledProviders()
                        layout.resetToDefault()
                    },
                    isPresentingResetAllConfirm: $isPresentingResetAllConfirm
                )
            }
            .pinnedFooter(spacing: 0) {
                if layout.screen.showsFooter {
                    PopoverFooter(
                        screen: layout.screen,
                        layout: layout,
                        dataStore: dataStore,
                        horizontalPadding: DashboardPage.horizontalPadding,
                        onHeightChange: { destination, height in
                            heightCoordinator.setFooter(height, for: destination)
                        }
                    )
                    // Equal-height footers still need one measurement for each destination.
                    .id(layout.screen)
                }
            }
    }
}

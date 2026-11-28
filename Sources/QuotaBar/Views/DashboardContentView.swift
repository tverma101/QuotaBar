import SwiftUI

/// The dashboard-only scrolling content. Screen switching, panel sizing, fixed bars, keyboard handling,
/// and close/reset behavior stay with `DashboardView`.
struct DashboardContentView: View {
    let container: AppContainer
    let layout: LayoutStore
    let reorderSpaceName: String
    let horizontalPadding: CGFloat
    let bottomGap: CGFloat
    let onScrollingChanged: (Bool) -> Void

    @Binding var reorderLift: ReorderLift?

    @Environment(PopoverTransparencyStore.self) private var transparency
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(TotalSpendSetting.key) private var showTotalSpend = true

    var body: some View {
        let groups = layout.displayGroups
        PopoverScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // The one-time first-run hint sits above the provider sections (and above the
                // empty-state line, which a fresh install can hit while nothing has data yet).
                if container.onboarding.isCustomizeHintPending {
                    CustomizeHintCard()
                        .padding(.bottom, density.sectionSpacing)
                        .transition(.scale(scale: 0.95).combined(with: .opacity))
                }
                widgetContent(groups: groups)
            }
            .animation(Motion.spring, value: container.onboarding.isCustomizeHintPending)
            .padding(.horizontal, horizontalPadding)
            .padding(.top, density.contentTopPadding)
            .padding(.bottom, bottomGap)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($scrollPosition)
        .onScrollPhaseChange { _, phase in onScrollingChanged(phase.isScrolling) }
        .onDisappear { onScrollingChanged(false) }
        .onChange(of: transparency.popoverShown) { _, shown in
            if !shown { scrollPosition.scrollTo(edge: .top) }
        }
    }

    @ViewBuilder
    private func widgetContent(groups: [ProviderGroup]) -> some View {
        // The cross-provider Total Spend ring stays visible whenever the user allows it and an enabled
        // provider can track spend, even before fresh data arrives or when every metric row is hidden.
        if showTotalSpend, layout.hasSpendCapableProvider {
            TotalSpendCard()
                .padding(.bottom, density.sectionSpacing)
        }
        if groups.isEmpty {
            Text("Turn on Customize to choose what to show.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 16)
        } else {
            WidgetGroupedListView(
                groups: groups,
                reorderSpaceName: reorderSpaceName,
                reorderLift: $reorderLift
            )
            .environment(container.enablement)
        }
    }
}

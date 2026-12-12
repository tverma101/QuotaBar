import SwiftUI

/// The dashboard-only scrolling content. Screen switching, panel sizing, fixed bars, keyboard handling,
/// and close/reset behavior stay with `DashboardView`.
struct DashboardContentView: View {
    let container: AppContainer
    let layout: LayoutStore
    let reorderSpaceName: String
    let horizontalPadding: CGFloat
    let bottomGap: CGFloat

    @Binding var reorderLift: ReorderLift?
    /// Reports the scroll view's phase so the panel height coordinator holds the dashboard's window
    /// target steady mid-scroll instead of resizing under the gesture.
    let onScrollingChanged: (Bool) -> Void

    @Environment(PopoverTransparencyStore.self) private var transparency
    @State private var scrollPosition = ScrollPosition(edge: .top)
    /// Whether the dashboard is mid-scroll (finger on the trackpad or momentum). Held in an observable
    /// object read only by `PausesHitTestingWhileScrolling`, so a scroll starting or ending re-renders
    /// that one modifier instead of re-running this body and every provider card under it.
    @State private var scrollActivity = DashboardScrollActivity()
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
            // Rows slide under a still pointer while scrolling, so SwiftUI re-hit-tests every
            // hover region (tooltips, hover popovers, row highlights) on each frame — about a fifth of
            // main-thread time in a profiled scroll. Nothing in the content can be hovered or clicked
            // intentionally mid-scroll, so take it out of hit testing until the scroll settles.
            // An active reorder drag keeps its hit testing.
            .modifier(PausesHitTestingWhileScrolling(activity: scrollActivity, keepsHitTesting: reorderLift != nil))
        }
        .scrollPosition($scrollPosition)
        .onScrollPhaseChange { _, phase in
            if scrollActivity.isScrolling != phase.isScrolling { scrollActivity.isScrolling = phase.isScrolling }
            onScrollingChanged(phase.isScrolling)
        }
        .onDisappear {
            scrollActivity.isScrolling = false
            onScrollingChanged(false)
        }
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
            Text("Turn on a provider in Customize to see its usage.")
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

@MainActor
@Observable
final class DashboardScrollActivity {
    var isScrolling = false
}

/// Takes the dashboard content out of hit testing while it scrolls. Only this modifier observes the
/// scroll state, so toggling it never re-evaluates the content it wraps.
private struct PausesHitTestingWhileScrolling: ViewModifier {
    let activity: DashboardScrollActivity
    let keepsHitTesting: Bool

    func body(content: Content) -> some View {
        content.allowsHitTesting(!activity.isScrolling || keepsHitTesting)
    }
}

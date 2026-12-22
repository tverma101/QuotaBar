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

    /// Whether the dashboard is mid-scroll (finger on the trackpad or momentum). Held in an observable
    /// object read only by `PausesHitTestingWhileScrolling`, so a scroll starting or ending re-renders
    /// that one modifier instead of re-running this body and every provider card under it.
    @State private var scrollActivity = DashboardScrollActivity()
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(TotalSpendSetting.key) private var showTotalSpend = true

    var body: some View {
        let groups = displayedGroups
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
            .modifier(PausesHitTestingWhileScrolling(activity: scrollActivity, reorderLift: $reorderLift))
        }
        // The scroll view writes its position through the binding on every scroll update. Owning
        // that binding here would invalidate this body — and with it every mounted provider card —
        // each frame, so `DashboardScrollBehavior` owns it instead and passes the content through.
        .modifier(DashboardScrollBehavior(activity: scrollActivity, onScrollingChanged: onScrollingChanged))
    }

    /// Dashboard provider groups: every enabled provider, plus turned-off providers that still have a
    /// last-known snapshot while `showsDisabledProviderUsage` is on. A provider that never refreshed is
    /// left out even though it has placed metrics, so the dashboard doesn't fill with empty cards.
    private var displayedGroups: [ProviderGroup] {
        ProviderUsageVisibility.dashboardGroups(
            layout.displayGroups,
            showsDisabledProviderUsage: layout.showsDisabledProviderUsage,
            isProviderEnabled: layout.isProviderEnabled,
            hasSnapshot: { container.dataStore.snapshots[$0] != nil }
        )
    }

    /// The Total Spend card needs a provider to aggregate: an enabled spend-capable provider, or a
    /// dormant/removed one that actually has saved history (so the card never appears empty).
    private var showsTotalSpendCard: Bool {
        guard showTotalSpend else { return false }
        if layout.hasSpendCapableProvider { return true }
        return !ProviderUsageVisibility.dormantSpendProviders(
            turnedOff: layout.dormantSpendCapableProviders,
            retained: container.dataStore.includedRetainedHistory.map(\.provider),
            showsDisabledProviderUsage: layout.showsDisabledProviderUsage,
            hasSavedHistory: { ProviderUsageVisibility.hasSavedDailyUsage(container.dataStore.snapshots[$0]?.usageHistory) }
        ).isEmpty
    }

    @ViewBuilder
    private func widgetContent(groups: [ProviderGroup]) -> some View {
        if showsTotalSpendCard {
            TotalSpendCard()
                .padding(.bottom, density.sectionSpacing)
        }
        if groups.isEmpty {
            let anyProviderEnabled = layout.orderedProviderIDs().contains { layout.isProviderEnabled($0) }
            VStack(spacing: density.headerToCardSpacing) {
                Text(anyProviderEnabled
                    ? "No metrics to show."
                    : "No providers are turned on.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Open Customize") {
                    withAnimation(Motion.modeSwitch) { layout.screen = .customize }
                }
                .panelButtonStyle()
                .controlSize(.small)
                .accessibilityHint(anyProviderEnabled ? "Choose metrics to show" : "Choose providers to turn on")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, density.sectionSpacing)
            .padding(.horizontal, 12)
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
/// scroll state and the reorder lift, so toggling either never re-evaluates the content it wraps.
private struct PausesHitTestingWhileScrolling: ViewModifier {
    let activity: DashboardScrollActivity
    @Binding var reorderLift: ReorderLift?

    func body(content: Content) -> some View {
        content.allowsHitTesting(!activity.isScrolling || reorderLift != nil)
    }
}

/// Owns the dashboard scroll view's position binding and phase reporting, applied around
/// `PopoverScrollView`. The scroll view writes the binding as the position changes, so the binding
/// lives here rather than on `DashboardContentView`: a write re-evaluates only this modifier, which
/// passes its content through unchanged, instead of this body and every provider card under it.
/// Internal (not private) so tests can pin the confinement.
struct DashboardScrollBehavior: ViewModifier {
    let activity: DashboardScrollActivity
    let onScrollingChanged: (Bool) -> Void

    @State private var scrollPosition = ScrollPosition(edge: .top)
    @Environment(PopoverTransparencyStore.self) private var transparency

    func body(content: Content) -> some View {
        content
            .scrollPosition($scrollPosition)
            .onScrollPhaseChange { _, phase in
                if activity.isScrolling != phase.isScrolling { activity.isScrolling = phase.isScrolling }
                onScrollingChanged(phase.isScrolling)
            }
            .onDisappear {
                activity.isScrolling = false
                onScrollingChanged(false)
            }
            .onChange(of: transparency.popoverShown) { _, shown in
                if !shown { scrollPosition.scrollTo(edge: .top) }
            }
    }
}

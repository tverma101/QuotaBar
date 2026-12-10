import CoreGraphics
import Observation

/// The popover's auto-fit height *computation*, split out of `DashboardView`: per-screen measured
/// pieces summed into each screen's ideal window height (the morph target), clamped to the panel's
/// allowed range. The view keeps the animation itself — `animatedHeight`, the screen-switch slide, and
/// the `withAnimation` spring — so this holds only the deterministic measurement/target logic (which is
/// now unit-testable), not the timing-sensitive animation clock.
///
/// Held as `@State` by the view; `@Observable` so the published `targets` drive the view's morph
/// `onChange`. The raw measurements are internal — written from the view's geometry callbacks via
/// the setters and republished into `targets` only when the clamped value actually changes.
@MainActor
@Observable
final class PanelHeightCoordinator {
    /// The raw measured ideal per screen (top bar + footer + scroll content). Updated on every
    /// measurement — including the lazy stack's refining estimates mid-scroll — but observation-
    /// ignored, so those raw writes can't invalidate the view. What the view observes is `targets`.
    @ObservationIgnored private(set) var measuredIdeal: [PopoverScreen: CGFloat] = [:]

    /// The clamped morph targets the view actually observes. Republished only when the clamped value
    /// changes and — for the dashboard — not while the user is scrolling, so momentum-time estimate
    /// refinements don't fight the scroll gesture with window resizes.
    private var targets: [PopoverScreen: CGFloat] = [:]
    @ObservationIgnored private var dashboardScrolling = false

    @ObservationIgnored private var measuredScrollContent: [PopoverScreen: CGFloat] = [:]
    @ObservationIgnored private var measuredFooter: [PopoverScreen: CGFloat] = [:]
    @ObservationIgnored private let topBarHeight: CGFloat

    init(topBarHeight: CGFloat) {
        self.topBarHeight = topBarHeight
    }

    /// Record a screen's measured scroll-content height (from the view's geometry action) and recompose
    /// its ideal.
    func setScrollContent(_ height: CGFloat, for screen: PopoverScreen) {
        guard measuredScrollContent[screen] != height else { return }
        measuredScrollContent[screen] = height
        recomposeIdeal(for: screen)
    }

    /// Record a screen's measured footer height (Dashboard and Settings have different content) and
    /// recompose.
    func setFooter(_ height: CGFloat, for screen: PopoverScreen) {
        guard measuredFooter[screen] != height else { return }
        measuredFooter[screen] = height
        recomposeIdeal(for: screen)
    }

    /// Sum a screen's measured parts into its ideal window height. Every screen pins the fixed top bar
    /// (the dashboard's tab bar or a back/title bar) at `topBarHeight`. A zero/absent scroll content leaves the ideal unset (not yet
    /// measured), so the view keeps the size the controller opened at until a real measurement lands.
    private func recomposeIdeal(for screen: PopoverScreen) {
        guard let content = measuredScrollContent[screen], content > 0 else { return }
        let footer = measuredFooter[screen] ?? 0
        let ideal = topBarHeight + footer + content
        if measuredIdeal[screen] != ideal { measuredIdeal[screen] = ideal }
        // No early return even when the ideal is unchanged: the clamp hook can move between reads,
        // so the published target must be recomposed from every measurement pass.
        refreshTarget(for: screen)
    }

    /// While the dashboard is mid-scroll, hold its published target steady; the latest measurement
    /// is still recorded in `measuredIdeal` and publishes when the scroll ends.
    func setDashboardScrolling(_ scrolling: Bool) {
        guard dashboardScrolling != scrolling else { return }
        dashboardScrolling = scrolling
        if !scrolling { refreshTarget(for: .dashboard) }
    }

    /// Republish a screen's clamped target from its latest measurement. Skipped for the dashboard
    /// while scrolling — lazy-stack estimates refine as rows mount, and driving the window from them
    /// mid-momentum would resize the panel under the user's gesture.
    func refreshTarget(for screen: PopoverScreen) {
        guard screen != .dashboard || !dashboardScrolling else { return }
        let target = measuredIdeal[screen].map(clamped)
        if targets[screen] != target { targets[screen] = target }
    }

    /// The clamped target height for a screen, or `nil` until it's been measured.
    func target(for screen: PopoverScreen) -> CGFloat? { targets[screen] }

    /// Clamp an ideal to the panel's [min, screen-max] via the shared hook (identity when unset).
    private func clamped(_ ideal: CGFloat) -> CGFloat {
        MenuBarPopover.clampHeight?(ideal) ?? ideal
    }
}

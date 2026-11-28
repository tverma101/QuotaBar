import CoreGraphics
import Observation

/// The popover's auto-fit height *computation*, split out of `DashboardView`: per-screen measured
/// pieces summed into each screen's ideal window height (the morph target), clamped to the panel's
/// allowed range. The view keeps the animation itself — `animatedHeight`, the screen-switch slide, and
/// the `withAnimation` spring — so this holds only the deterministic measurement/target logic (which is
/// now unit-testable), not the timing-sensitive animation clock.
///
/// Scroll geometry refines the raw estimates. Only changes to the clamped targets can invalidate
/// the dashboard root, and a dashboard scroll holds its target until the scroll ends.
@MainActor
@Observable
final class PanelHeightCoordinator {
    private var targets: [PopoverScreen: CGFloat] = [:]
    @ObservationIgnored private var isDashboardScrolling = false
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
        refreshTarget(for: screen)
    }

    /// Record a screen's measured footer height (Dashboard and Settings have different content) and
    /// recompose.
    func setFooter(_ height: CGFloat, for screen: PopoverScreen) {
        guard measuredFooter[screen] != height else { return }
        measuredFooter[screen] = height
        refreshTarget(for: screen)
    }

    func setDashboardScrolling(_ isScrolling: Bool) {
        guard isDashboardScrolling != isScrolling else { return }
        isDashboardScrolling = isScrolling
        if !isScrolling { refreshTarget(for: .dashboard) }
    }

    /// Sum a screen's measured parts into its ideal window height. The dashboard shows no top bar; other
    /// screens pin it to `topBarHeight`. A zero/absent scroll content leaves the ideal unset (not yet
    /// measured), so the view keeps the size the controller opened at until a real measurement lands.
    func refreshTarget(for screen: PopoverScreen) {
        guard let content = measuredScrollContent[screen], content > 0 else { return }
        guard screen != .dashboard || !isDashboardScrolling else { return }
        let topBar: CGFloat = screen == .dashboard ? 0 : topBarHeight
        let footer = measuredFooter[screen] ?? 0
        let target = clamped(topBar + footer + content)
        guard targets[screen] != target else { return }
        targets[screen] = target
    }

    /// The clamped target height for a screen, or `nil` until it's been measured.
    func target(for screen: PopoverScreen) -> CGFloat? {
        targets[screen]
    }

    /// Clamp an ideal to the panel's [min, screen-max] via the shared hook (identity when unset).
    private func clamped(_ ideal: CGFloat) -> CGFloat {
        MenuBarPopover.clampHeight?(ideal) ?? ideal
    }
}

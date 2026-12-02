import AppKit

/// Owns the menu-bar panel's placement and content-driven height changes. The status-item controller
/// still owns panel creation and show/hide; this type owns only the height boundary between SwiftUI and
/// AppKit.
@MainActor
final class PanelHeightController {
    static let panelWidth: CGFloat = 320
    static let defaultHeight: CGFloat = 800

    private let panel: MenuBarPanel
    private let currentScreen: () -> PopoverScreen
    private let defaults: UserDefaults
    private let isPanelVisible: (MenuBarPanel) -> Bool

    /// Test seam: resolves the visible frame the panel may occupy for a given anchor rect.
    ///
    /// Production leaves this `nil` and the controller reads `NSScreen`. `NSScreen` is not fabricable in a
    /// unit test, and a headless CI runner has no usable display, so `testColdOpenSettingsUsesSettingsRememberedHeight`
    /// was really asserting against whatever screen the runner happened to have: it expected the
    /// remembered 700 pt and got 572 pt on GitHub's runners, purely from the display clamp. Injecting the
    /// visible frame keeps production behaviour byte-for-byte identical while making the test
    /// deterministic.
    private let visibleFrameProvider: ((NSRect) -> NSRect?)?

    private var anchorScreen: NSScreen?
    private var anchorVisibleFrame: NSRect?
    private var anchorTopLeft: NSPoint?
    private var morphSettleTask: Task<Void, Never>?
    private(set) var isMorphing = false

    init(
        panel: MenuBarPanel,
        defaults: UserDefaults = .standard,
        isPanelVisible: @escaping (MenuBarPanel) -> Bool = { $0.isVisible },
        currentScreen: @escaping () -> PopoverScreen,
        visibleFrameProvider: ((NSRect) -> NSRect?)? = nil
    ) {
        self.panel = panel
        self.defaults = defaults
        self.isPanelVisible = isPanelVisible
        self.currentScreen = currentScreen
        self.visibleFrameProvider = visibleFrameProvider
    }

    /// Installs the two narrow callbacks SwiftUI uses: apply one animated frame and clamp a target to
    /// the available display height.
    func installBridge() {
        MenuBarPopover.applyHeight = { [weak self] height in
            self?.applyMorphHeight(height)
        }
        MenuBarPopover.clampHeight = { [weak self] rawHeight in
            self?.clampedHeight(rawHeight) ?? rawHeight
        }
    }

    /// Clears the previous session, captures the display, and opens at the remembered guess. This must
    /// happen before SwiftUI sees the popover as shown, because that signal immediately asks the clamp
    /// hook for this display's real maximum height.
    func prepareForOpening(below buttonRect: NSRect) {
        morphSettleTask?.cancel()
        isMorphing = false
        PanelHeightBridge.invalidate()

        let screen = NSScreen.screens.first { $0.frame.intersects(buttonRect) } ?? NSScreen.main
        anchorScreen = screen
        let visibleFrame = visibleFrameProvider?(buttonRect) ?? screen?.visibleFrame
        anchorVisibleFrame = visibleFrame
        let topLeft = PanelGeometry.clampedTopLeft(
            below: buttonRect,
            width: Self.panelWidth,
            visibleFrame: visibleFrame
        )
        anchorTopLeft = topLeft

        let remembered = loadHeight(for: currentScreen()) ?? Self.defaultHeight
        let height = clampedHeight(remembered)
        panel.setFrame(
            PanelGeometry.frame(topLeft: topLeft, width: Self.panelWidth, height: height),
            display: false
        )
        panel.invalidateShadow()
    }

    /// Saves before the caller changes screens or orders the panel out.
    func saveBeforeClosing() {
        guard isPanelVisible(panel) else { return }
        saveHeight(panel.frame.height, for: currentScreen())
    }

    /// Clears all opening-session state after the panel is ordered out.
    func finishClosing() {
        anchorTopLeft = nil
        anchorScreen = nil
        anchorVisibleFrame = nil
        morphSettleTask?.cancel()
        isMorphing = false
        PanelHeightBridge.invalidate()
    }

    private func applyMorphHeight(_ rawHeight: CGFloat) {
        guard rawHeight > 1, isPanelVisible(panel) else { return }
        guard let anchorTopLeft else {
            AppLog.error(.statusItem, "Morph height while visible but no anchor; frame not applied")
            return
        }
        let height = clampedHeight(rawHeight)
        guard abs(panel.frame.height - height) > 1 else { return }
        panel.setFrame(
            PanelGeometry.frame(topLeft: anchorTopLeft, width: Self.panelWidth, height: height),
            display: false
        )
        isMorphing = true
        scheduleMorphSettle()
    }

    private func scheduleMorphSettle() {
        morphSettleTask?.cancel()
        morphSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.isPanelVisible(self.panel) else { return }
            self.isMorphing = false
            // Rebuilding the shadow for every interpolated frame competes with the page animation.
            // Refresh it once after the window reaches its final shape instead.
            self.panel.invalidateShadow()
            self.saveHeight(self.panel.frame.height, for: self.currentScreen())
        }
    }

    private func clampedHeight(_ rawHeight: CGFloat) -> CGFloat {
        PanelGeometry.clampedHeight(rawHeight, maximum: maximumHeight())
    }

    private func maximumHeight() -> CGFloat {
        guard let anchorTopLeft,
              let visibleFrame = anchorVisibleFrame ?? (anchorScreen ?? NSScreen.main)?.visibleFrame
        else {
            return Self.defaultHeight
        }
        return PanelGeometry.maximumHeight(topLeft: anchorTopLeft, visibleFrame: visibleFrame)
    }

    private func loadHeight(for screen: PopoverScreen) -> CGFloat? {
        let value = defaults.double(forKey: Self.heightDefaultsKey(for: screen))
        return value > 0 ? CGFloat(value) : nil
    }

    private func saveHeight(_ height: CGFloat, for screen: PopoverScreen) {
        defaults.set(Double(height), forKey: Self.heightDefaultsKey(for: screen))
    }

    /// Per-screen remembered height keys. Close must `saveBeforeClosing` while the closing screen is
    /// still current, then `resetForPopoverClose`, so reopen's `prepareForOpening` loads **dashboard**
    /// height — never a stranded Customize/Settings morph height.
    static func heightDefaultsKey(for screen: PopoverScreen) -> String {
        switch screen {
        case .dashboard: "openusage.panel.height.dashboard"
        case .history: "openusage.panel.height.history"
        case .generationSpeed: "quotabar.panel.height.generationSpeed"
        case .customize: "openusage.panel.height.customize"
        case .settings: "openusage.panel.height.settings"
        }
    }
}

/// Pure panel geometry, kept separate so display clamping can be tested without opening a window.
enum PanelGeometry {
    static let topGap: CGFloat = 4
    static let screenMargin: CGFloat = 8
    static let minimumHeight: CGFloat = 200

    static func clampedTopLeft(below buttonRect: NSRect, width: CGFloat, visibleFrame: NSRect?) -> NSPoint {
        var x = buttonRect.minX
        if let visibleFrame {
            x = min(
                max(x, visibleFrame.minX + screenMargin),
                visibleFrame.maxX - width - screenMargin
            )
        }
        return NSPoint(x: x, y: buttonRect.minY - topGap)
    }

    static func maximumHeight(topLeft: NSPoint, visibleFrame: NSRect) -> CGFloat {
        let roomBelowAnchor = topLeft.y - visibleFrame.minY - screenMargin
        let aestheticCap = floor(visibleFrame.height * 0.85)
        return max(1, min(roomBelowAnchor, aestheticCap))
    }

    static func clampedHeight(_ rawHeight: CGFloat, maximum: CGFloat) -> CGFloat {
        min(max(rawHeight, minimumHeight), maximum)
    }

    static func frame(topLeft: NSPoint, width: CGFloat, height: CGFloat) -> NSRect {
        NSRect(
            origin: NSPoint(x: topLeft.x, y: topLeft.y - height),
            size: NSSize(width: width, height: height)
        )
    }
}

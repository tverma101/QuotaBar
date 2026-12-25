import AppKit
import Observation

/// Single source of truth for the persisted Increase Transparency preference and live macOS
/// accessibility requirements. SwiftUI and the AppKit panel use the same resolved style.
@MainActor
@Observable
final class PopoverTransparencyStore {
    static let key = "increaseTransparency"

    /// The persisted preference (default off). Stored here rather than as a view-local `@AppStorage` so
    /// the AppKit panel honors exactly the value the Settings toggle writes. The no-op guard avoids a
    /// redundant defaults write (and the firehose `UserDefaults.didChangeNotification` it would emit).
    var increaseTransparency: Bool {
        didSet {
            guard increaseTransparency != oldValue else { return }
            defaults.set(increaseTransparency, forKey: Self.key)
        }
    }

    /// The panel's on-screen state, set at the controller's show/hide chokepoints. Runtime-only:
    /// visibility gates periodic countdowns and resets hover state without relying on occlusion.
    private(set) var popoverShown = false

    /// Live system accessibility flags. Read from `NSWorkspace` and refreshed on the change notification.
    private(set) var reduceTransparency: Bool
    private(set) var increaseContrast: Bool

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var accessibilityObservation: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        reduceTransparency: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
        increaseContrast: Bool = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    ) {
        self.defaults = defaults
        self.increaseTransparency = defaults.bool(forKey: Self.key)
        // The flags default to the live `NSWorkspace` values (production) but are injectable so tests can
        // pin them and exercise the accessibility clamp deterministically, independent of the test host.
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        startObservingAccessibility()
    }

    deinit { accessibilityObservation?.cancel() }

    /// Restores only the persisted transparency preference (Settings' Reset All path).
    func resetToDefaults() {
        increaseTransparency = false
    }

    /// Flips the on-screen flag from `StatusItemController`'s show/hide chokepoints. Guards on change so a
    /// redundant set doesn't churn observers. Orthogonal to `effectiveStyle` (it never enters `resolve`),
    /// so toggling it never triggers the AppKit backdrop crossfade.
    func setPopoverShown(_ shown: Bool) {
        guard shown != popoverShown else { return }
        popoverShown = shown
    }

    /// The resolved level both the panel and the SwiftUI surface render.
    var effectiveStyle: PopoverTransparencyStyle {
        PopoverTransparencyStyle.resolve(
            increaseTransparency: increaseTransparency,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
    }

    /// SwiftUI surface treatment derived from the resolved style.
    var surfaceTreatment: PopoverSurfaceTreatment { effectiveStyle.surfaceTreatment }

    /// True when the user turned the proper toggle on but a system accessibility setting is overriding it
    /// — so Settings can show a friendly "paused" note instead of silently doing nothing.
    var isPaused: Bool {
        increaseTransparency && (reduceTransparency || increaseContrast)
    }

    /// Accessibility display options post to `NSWorkspace`'s OWN notification center (never `.default`).
    /// The notification carries no payload, so we ignore it and re-read the flags on the main actor —
    /// which also sidesteps the non-`Sendable` `Notification` under Swift 6 strict concurrency.
    private func startObservingAccessibility() {
        let center = NSWorkspace.shared.notificationCenter
        let name = NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        accessibilityObservation = Task { [weak self] in
            for await _ in center.notifications(named: name) {
                self?.refreshAccessibilityFlags()
            }
        }
    }

    private func refreshAccessibilityFlags() {
        let workspace = NSWorkspace.shared
        reduceTransparency = workspace.accessibilityDisplayShouldReduceTransparency
        increaseContrast = workspace.accessibilityDisplayShouldIncreaseContrast
    }
}

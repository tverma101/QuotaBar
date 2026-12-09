import SwiftUI

/// How each group (a provider's metrics, a Settings section) sits on the popover panel. Offset is the
/// default; the rest are alternatives in Settings → Appearance. Increase Transparency overrides all of
/// them with frosted cards, so text stays legible over the desktop.
enum PanelStyleSetting: String, Hashable, Sendable, CaseIterable {
    /// Square ink outline with a hard offset shadow.
    case offset
    /// Square hairline outline, no fill.
    case outlined
    /// A solid ink rule over each group; rows sit on the panel.
    case ruled
    /// Rows straight on the panel; groups split by space only.
    case flat
    /// Borderless soft fill with large rounded corners.
    case soft

    static let key = "panelStyle"
    static let fallback = PanelStyleSetting.offset

    var label: String {
        switch self {
        case .offset: "Offset"
        case .outlined: "Outlined"
        case .ruled: "Ruled"
        case .flat: "Flat"
        case .soft: "Soft"
        }
    }

    /// Whether a group's rows reach out to the panel margin (no box for them to sit inside), so the
    /// group headers drop their inset to line up with them.
    var isOpen: Bool { self == .flat || self == .ruled }

    /// The saved style, for AppKit surfaces that can't observe `@AppStorage`.
    static func current(in defaults: UserDefaults = .standard) -> PanelStyleSetting {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? fallback
    }

    var trayNSColor: NSColor { .adaptive(light: trayHex.light, dark: trayHex.dark) }
    var trayColor: Color { Color(nsColor: trayNSColor) }

    /// The panel backdrop behind the groups: the warm tray for Flat, a white / near-black page for the
    /// boxed and ruled styles so their lines read crisply.
    var trayHex: (light: UInt32, dark: UInt32) {
        self == .flat ? (0xF6F6F4, 0x0C0C0E) : (0xFFFFFF, 0x0A0E0C)
    }
}

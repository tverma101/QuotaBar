import AppKit

/// The color of the hard drop shadow under Offset-style groups and controls (Settings → Appearance).
enum OffsetShadowColorSetting: String, Hashable, Sendable, CaseIterable {
    case lime
    /// White in Dark mode, black in Light mode — a plain shadow that always contrasts with the page.
    case mono
    case cobalt
    case violet
    case mint
    case amber

    static let key = "offsetShadowColor"
    static let fallback = OffsetShadowColorSetting.lime

    var label: String {
        switch self {
        case .lime: "Lime"
        case .mono: "Mono"
        case .cobalt: "Cobalt"
        case .violet: "Violet"
        case .mint: "Mint"
        case .amber: "Amber"
        }
    }

    /// Light- and dark-mode values (0xRRGGBB).
    var hex: (light: UInt32, dark: UInt32) {
        switch self {
        case .lime: (0xC6F135, 0xB4DC2C)
        case .mono: (0x0A0E0C, 0xEFF3F0)
        case .cobalt: (0x2F6FFF, 0x4F86FF)
        case .violet: (0xA45BFF, 0xB077FF)
        case .mint: (0x17D69E, 0x17D69E)
        case .amber: (0xFFC81F, 0xF2BC14)
        }
    }

    var nsColor: NSColor { .adaptive(light: hex.light, dark: hex.dark) }
}

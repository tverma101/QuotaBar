import CoreGraphics

/// Readable popover surfaces. The window remains fully opaque; optional translucency uses the
/// system backdrop rather than dimming the text, and accessibility requirements take precedence.
enum PopoverTransparencyStyle: Equatable, Sendable {
    case opaque
    case increased

    var surfaceTreatment: PopoverSurfaceTreatment {
        self == .increased ? .translucent : .opaque
    }

    var windowAlpha: CGFloat { 1 }
    var wantsShadow: Bool { true }

    /// Glass controls need adaptive material backing when the desktop shows through.
    var needsChromeLegibilityBacking: Bool { self == .increased }

    static func resolve(
        increaseTransparency: Bool,
        reduceTransparency: Bool,
        increaseContrast: Bool
    ) -> PopoverTransparencyStyle {
        if reduceTransparency || increaseContrast { return .opaque }
        return increaseTransparency ? .increased : .opaque
    }
}

import SwiftUI
import AppKit

/// Central palette + surface styles for the redesigned popover. Surfaces stay adaptive (light/dark).
///
/// The look: a near-black (dark) or white / warm off-white (light) panel, groups framed by the chosen
/// panel style (`PanelStyleSetting`: Offset, Outlined, Ruled, Flat, Soft), small monospaced uppercase
/// labels for structure, large numbers for the values people open the popover to read, and line meters. Usage colors keep their meaning — the
/// pace verdict stays on the system blue/yellow/red so it tracks accessibility settings.
///
/// By default the popover is a solid, opaque panel; opt-in Increase Transparency makes it
/// translucent. Liquid Glass stays reserved for the chrome (top bar, footer),
/// never the data cards.
enum Theme {
    /// Hierarchical secondary tint for the provider marks.
    static let iconGray = AnyShapeStyle(.secondary)

    /// Meter fill for a severity band — the macOS system palette (the battery-style traffic light),
    /// never hand-tuned hexes, so the bars track light/dark and accessibility settings like every
    /// other system meter. Full strength: on the opaque surface there's no glass to temper against.
    static func meterFill(_ severity: WidgetData.MeterSeverity) -> AnyShapeStyle {
        AnyShapeStyle(meterColor(severity))
    }

    private static func meterColor(_ severity: WidgetData.MeterSeverity) -> Color {
        switch severity {
        case .normal: return Color(nsColor: .systemBlue)
        case .warning: return Color(nsColor: .systemYellow)
        case .critical: return Color(nsColor: .systemRed)
        }
    }

    /// Inline notice/alert tint (refresh warning triangle, pin-limit notice, settings errors) — the
    /// system orange at full strength, matching the meter fills.
    static let notice = AnyShapeStyle(Color(nsColor: .systemOrange))

    /// Inline success tint (the "screenshot copied to clipboard" confirmation) — the system green at
    /// full strength, the positive counterpart to `notice`'s orange.
    static let positive = AnyShapeStyle(Color(nsColor: .systemGreen))

    // Analysis ink: neutral near-black / off-white, distinct from health/severity and provider identity.
    static var activityInk: Color { Color(nsColor: activityNSColor) }
    static let activityNSColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 0.910, green: 0.906, blue: 0.894, alpha: 1)
        }
        return NSColor(srgbRed: 0.086, green: 0.082, blue: 0.075, alpha: 1)
    }

    static var activityMark: Color { Color(nsColor: activityMarkNSColor) }
    private static let activityMarkNSColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 0.039, green: 0.518, blue: 1.0, alpha: 1)
        }
        return NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1)
    }

    static let activityControlTint = Color.accentColor

    // MARK: - Surfaces

    /// The popover's opaque backdrop ("tray") behind the cards. Exposed as an `NSColor` so the panel's
    /// AppKit backdrop (`StatusItemController`) and the SwiftUI surface (`DashboardView.PopoverSurface`)
    /// are one color. The footer's glass bar samples this opaque tray, so it reads as chrome over solid
    /// content, never a hole to the desktop.
    /// Follows the saved panel style (`PanelStyleSetting.trayHex`), resolved at draw time.
    static let trayNSColor = NSColor(name: nil) { appearance in
        let hex = PanelStyleSetting.current().trayHex
        return NSColor(rgb: appearance.isDark ? hex.dark : hex.light)
    }
    static var traySurface: Color { Color(nsColor: trayNSColor) }

    /// The raised card on top of the tray: white on the warm light page, a lifted charcoal in dark.
    static let cardNSColor = NSColor.adaptive(light: 0xFFFFFF, dark: 0x161619)

    /// The hairline that fences every card, chip, and segmented control off the surface under it.
    static let hairline = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.08)
    })

    /// Unfilled block-meter cells and other inactive fills (chip backgrounds, empty chart columns).
    static let meterTrack = Color(nsColor: NSColor.adaptive(light: 0xE8E8E4, dark: 0x27272C))

    /// A recessed fill one step off the card — selected segment, chips, secondary buttons.
    static let insetFill = Color(nsColor: NSColor.adaptive(light: 0xF1F1EE, dark: 0x1F1F23))

    /// Small structural label: monospaced, uppercase, tracked out. Section names, units, captions.
    static func microFont(size: CGFloat = 9.5) -> Font {
        .system(size: size, weight: .semibold, design: .monospaced)
    }

    /// Secondary numeric text (reset countdowns, token counts, dollar figures in lists).
    static func monoFont(size: CGFloat) -> Font {
        .system(size: size, weight: .medium, design: .monospaced)
    }

    /// The opaque card fill (see `cardNSColor`); a lifted drag preview stays solid while it floats.
    static let cardFill = AnyShapeStyle(Color(nsColor: cardNSColor))

    /// The single corner radius for every metric/settings card surface and its lifted twin, so the
    /// floating drag preview always matches the live card's shape.
    static let cardCornerRadius: CGFloat = 14

    /// Stroke width for `hairline` rules between rows and around chips.
    static let hairlineWidth: CGFloat = 1

    /// How far an open group (Flat / Ruled panel style) reaches past the panel's content margin, so its
    /// rows (which keep the card row insets) line up with the group headers instead of sitting indented.
    static let flatGroupOutdent: CGFloat = 12

    /// Provider-name / section-title type: a touch larger than the rows, semibold.
    static func sectionTitleFont(size: CGFloat) -> Font {
        .system(size: size, weight: .semibold)
    }

    /// The rounded rectangle shared by every card surface (live and lifted), so the shape is defined once.
    static var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
    }
}

extension View {
    /// The group surface for provider/settings groups. On the opaque panel it follows the saved panel
    /// style (`PanelStyleSurface`); under Increase Transparency it becomes a frosted card so text stays
    /// legible over the desktop.
    func cardSurface() -> some View {
        modifier(CardSurfaceModifier(isLifted: false))
    }

    /// Clips interior content (such as recessed editor blocks) to match the active card surface
    /// without clipping off square borders or Offset drop shadows. Apply *before* `cardSurface()`.
    func clipToCardSurface() -> some View {
        modifier(CardContentClipModifier())
    }

    /// A single-row lifted preview surface (drag previews): always a solid card with a hairline edge,
    /// since it floats over other content.
    func liftedRowSurface() -> some View {
        modifier(CardSurfaceModifier(isLifted: true))
    }

    /// The horizontal inset for a caption header above a group. Open styles (Flat, Ruled) line their rows
    /// up with the panel margin, so the header needs none; boxed groups' rows sit inside the box, so the
    /// header steps in to match.
    func groupHeaderInset() -> some View {
        modifier(GroupHeaderInsetModifier())
    }

    /// The redesign's structural label: monospaced, uppercase, tracked out, secondary.
    func microLabel(size: CGFloat = 9.5) -> some View {
        font(Theme.microFont(size: size))
            .tracking(0.9)
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
    }

    /// The trailing on/off switch styling shared by every settings + Customize row toggle: no inline
    /// label (the row's leading text is the label), the native switch style, small control size.
    func settingsSwitchStyle() -> some View {
        labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(Theme.activityControlTint)
    }
}

/// Backs `cardSurface` and `liftedRowSurface`. On the opaque panel a live group takes the saved panel
/// style while a lifted drag preview keeps the solid card with a hairline edge. Under the translucent treatment (Increase Transparency) both use a
/// frosted wash so the behind-window vibrancy backdrop shows through.
private struct CardSurfaceModifier: ViewModifier {
    let isLifted: Bool
    @Environment(\.popoverSurfaceTreatment) private var treatment
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback

    func body(content: Content) -> some View {
        if treatment == .opaque, !isLifted {
            content.modifier(PanelStyleSurface(style: style))
        } else {
            card(content)
        }
    }

    private func card(_ content: Content) -> some View {
        content.background {
            switch treatment {
            case .opaque:
                Theme.cardShape
                    .fill(Theme.cardFill)
                    .overlay { Theme.cardShape.strokeBorder(Theme.hairline, lineWidth: 1) }
            case .translucent:
                // The AppKit backdrop already applies the system blur. A stable translucent surface here
                // keeps text legible without stacking another live material pass under every card.
                Theme.cardShape
                    .fill(Theme.traySurface.opacity(0.55))
                    .overlay { Theme.cardShape.fill(.fill.quaternary) }
                    .overlay { Theme.cardShape.strokeBorder(Theme.hairline, lineWidth: 1) }
            }
        }
    }
}

private struct CardContentClipModifier: ViewModifier {
    @Environment(\.popoverSurfaceTreatment) private var treatment
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback

    func body(content: Content) -> some View {
        if treatment == .translucent {
            content.clipShape(Theme.cardShape)
        } else if style == .soft {
            content.clipShape(RoundedRectangle(cornerRadius: PanelStyleTokens.softCornerRadius, style: .continuous))
        } else {
            content.clipShape(Rectangle())
        }
    }
}

private struct GroupHeaderInsetModifier: ViewModifier {
    @Environment(\.popoverSurfaceTreatment) private var treatment
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback

    func body(content: Content) -> some View {
        content.padding(.horizontal, treatment == .opaque && style.isOpen ? 0 : 8)
    }
}

extension NSAppearance {
    /// Whether this appearance resolves to a dark variant (Dark Aqua or its high-contrast twin).
    var isDark: Bool {
        bestMatch(from: [.darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua])
            .map { $0 == .darkAqua || $0 == .accessibilityHighContrastDarkAqua } ?? false
    }
}

extension NSColor {
    /// A dynamic color from two 0xRRGGBB values, resolved per appearance like the system colors.
    static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            NSColor(rgb: appearance.isDark ? dark : light)
        }
    }

    convenience init(rgb: UInt32) {
        self.init(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

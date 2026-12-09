import SwiftUI

/// Colors specific to the panel styles (see `PanelStyleSetting`).
enum PanelStyleTokens {
    /// The outline for Outlined groups: a green-grey a step stronger than `Theme.hairline`.
    static let lineStrong = Color(nsColor: .adaptive(light: 0xC5D1CA, dark: 0x34403A))
    /// The ink for Ruled rules and Offset frames.
    static let ink = Color(nsColor: .adaptive(light: 0x0A0E0C, dark: 0xEFF3F0))
    /// How far the Offset shadow sits down and to the right.
    static let offsetDistance: CGFloat = 5
    /// Soft groups: a fill one step off the white page.
    static let softFill = Color(nsColor: .adaptive(light: 0xF3F3F1, dark: 0x17181B))
    static let softCornerRadius: CGFloat = 20
}

extension PanelStyleSetting {
    /// Offset, Outlined, and Ruled are square-cornered; Flat and Soft keep rounded shapes.
    var isSquare: Bool { self == .offset || self == .outlined || self == .ruled }

    /// The shape for containers and controls (inset panels, segmented controls, buttons) in this style:
    /// square for Offset, Outlined, and Ruled, with increased rounding for Soft.
    func shape(cornerRadius: CGFloat) -> PanelShape {
        PanelShape(cornerRadius: isSquare ? 0 : (self == .soft ? cornerRadius * 1.5 : cornerRadius))
    }

    /// The edge color for controls and bar rules: ink for Offset and Ruled, the strong line for
    /// Outlined, the quiet hairline otherwise.
    var controlLine: Color {
        switch self {
        case .offset, .ruled: PanelStyleTokens.ink
        case .outlined: PanelStyleTokens.lineStrong
        case .flat, .soft: Theme.hairline
        }
    }
}

/// The surface of a group in the opaque panel.
struct PanelStyleSurface: ViewModifier {
    let style: PanelStyleSetting
    @AppStorage(OffsetShadowColorSetting.key) private var shadowColor = OffsetShadowColorSetting.fallback

    func body(content: Content) -> some View {
        switch style {
        case .flat:
            content.padding(.horizontal, -Theme.flatGroupOutdent)
        case .ruled:
            // The rule spans the panel's content width; the rows still reach out to meet the margin.
            content
                .padding(.top, 6)
                .padding(.horizontal, -Theme.flatGroupOutdent)
                .overlay(alignment: .top) {
                    Rectangle().fill(PanelStyleTokens.ink).frame(height: 1)
                }
        case .outlined:
            content.overlay { Rectangle().strokeBorder(PanelStyleTokens.lineStrong, lineWidth: 1) }
        case .offset:
            // The shadow hangs off the frame's trailing and bottom edges; the trailing inset keeps it
            // inside the panel margin.
            content
                .background {
                    Rectangle().fill(style.trayColor)
                        .overlay { Rectangle().strokeBorder(PanelStyleTokens.ink, lineWidth: 1) }
                        .background(
                            Color(nsColor: shadowColor.nsColor)
                                .offset(x: PanelStyleTokens.offsetDistance, y: PanelStyleTokens.offsetDistance)
                        )
                }
                .padding(.trailing, PanelStyleTokens.offsetDistance)
                .padding(.bottom, PanelStyleTokens.offsetDistance)
        case .soft:
            content.background {
                RoundedRectangle(cornerRadius: PanelStyleTokens.softCornerRadius, style: .continuous)
                    .fill(PanelStyleTokens.softFill)
            }
        }
    }
}

/// A rounded rectangle whose radius comes from the panel style (0 for the square styles). Insettable,
/// so it works with `strokeBorder`. A radius past half the height clamps to a capsule.
struct PanelShape: InsettableShape {
    var cornerRadius: CGFloat
    var insetAmount: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let inset = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let maxRadius = max(0, min(inset.width, inset.height) / 2)
        let radius = min(max(0, cornerRadius - insetAmount), maxRadius)
        if radius == 0 { return Rectangle().path(in: inset) }
        if radius == maxRadius { return Capsule(style: .circular).path(in: inset) }
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: inset)
    }

    func inset(by amount: CGFloat) -> PanelShape {
        var shape = self
        shape.insetAmount += amount
        return shape
    }
}

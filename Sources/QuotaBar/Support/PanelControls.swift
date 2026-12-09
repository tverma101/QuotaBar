import SwiftUI

// Chrome and controls that follow the saved panel style (`PanelStyleSetting`). Every opaque style
// draws solid bars with a rule on the content side. The square styles (Offset, Outlined, Ruled) use
// square bordered controls — Offset adds a small hard shadow that the control presses into — while
// Flat and Soft use filled capsules. Only the translucent treatment (Increase Transparency) keeps the
// system Liquid Glass.

extension View {
    /// A push button in the panel style. Replaces `glassButtonStyle` for popover buttons.
    func panelButtonStyle(prominent: Bool = false) -> some View {
        modifier(PanelButtonStyleModifier(prominent: prominent))
    }

    /// The surface behind a custom control (a menu label, a segmented track) in the panel style.
    /// `fallbackShape` is the shape used under glass (the translucent treatment).
    func panelControlSurface<S: InsettableShape>(in fallbackShape: S, reinforced: Bool = false) -> some View {
        modifier(PanelControlSurfaceModifier(fallbackShape: fallbackShape, reinforced: reinforced))
    }

    /// The top bar or footer background in the panel style; `edge` is the bar's position, so its rule
    /// is drawn on the side that faces the content.
    func panelBar(edge: VerticalEdge) -> some View {
        modifier(PanelBarModifier(edge: edge))
    }
}

/// The bordered face shared by panel buttons and custom controls: square for the square styles,
/// a capsule for Flat and Soft.
struct PanelControlFace: View {
    let style: PanelStyleSetting
    var prominent = false
    var isPressed = false
    @AppStorage(OffsetShadowColorSetting.key) private var shadowColor = OffsetShadowColorSetting.fallback

    static let shadowDistance: CGFloat = 2

    var body: some View {
        let shadow = style == .offset && !isPressed ? Self.shadowDistance : 0
        let shape = style.shape(cornerRadius: 999)
        shape
            .fill(prominent ? AnyShapeStyle(PanelStyleTokens.ink) : restingFill)
            .overlay {
                if style.isSquare {
                    shape.strokeBorder(prominent ? PanelStyleTokens.ink : style.controlLine, lineWidth: 1)
                }
            }
            .background {
                if style == .offset {
                    Color(nsColor: shadowColor.nsColor).offset(x: shadow, y: shadow)
                }
            }
            .opacity(!style.isSquare && isPressed ? 0.7 : 1)
    }

    private var restingFill: AnyShapeStyle {
        if style.isSquare { return AnyShapeStyle(isPressed ? Theme.insetFill : style.trayColor) }
        return AnyShapeStyle(style == .soft ? PanelStyleTokens.softFill : Theme.insetFill)
    }
}

private struct PanelButtonStyleModifier: ViewModifier {
    let prominent: Bool
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback
    @Environment(\.popoverSurfaceTreatment) private var treatment

    func body(content: Content) -> some View {
        if treatment == .opaque {
            content.buttonStyle(PanelButtonStyle(style: style, prominent: prominent))
        } else {
            content.glassButtonStyle(prominent: prominent)
        }
    }
}

/// Bordered panel button (square, or a capsule for Flat / Soft). Padding follows the control size, so `.large` icon buttons come out as
/// square tiles and `.regular` / `.small` text buttons as compact bars.
private struct PanelButtonStyle: ButtonStyle {
    let style: PanelStyleSetting
    let prominent: Bool
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let sink = style == .offset && pressed ? PanelControlFace.shadowDistance : 0
        configuration.label
            .font(.system(size: controlSize == .small || controlSize == .mini ? 11 : 12.5, weight: .semibold))
            .foregroundStyle(prominent ? AnyShapeStyle(style.trayColor) : AnyShapeStyle(.primary))
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background { PanelControlFace(style: style, prominent: prominent, isPressed: pressed) }
            .contentShape(style.shape(cornerRadius: 999))
            .offset(x: sink, y: sink)
            .padding(.trailing, style == .offset ? PanelControlFace.shadowDistance : 0)
            .padding(.bottom, style == .offset ? PanelControlFace.shadowDistance : 0)
            .opacity(isEnabled ? 1 : 0.45)
    }

    private var horizontalPadding: CGFloat {
        let capsuleExtra: CGFloat = style.isSquare ? 0 : 2
        switch controlSize {
        case .mini: return 5 + capsuleExtra
        case .small: return 8 + capsuleExtra
        case .large, .extraLarge: return 6
        default: return 12 + capsuleExtra
        }
    }

    private var verticalPadding: CGFloat {
        switch controlSize {
        case .mini: 2
        case .small: 3
        case .large, .extraLarge: 6
        default: 5
        }
    }
}

private struct PanelControlSurfaceModifier<S: InsettableShape>: ViewModifier {
    let fallbackShape: S
    let reinforced: Bool
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback
    @Environment(\.popoverSurfaceTreatment) private var treatment

    func body(content: Content) -> some View {
        if treatment == .opaque {
            content
                .background { PanelControlFace(style: style) }
                .padding(.trailing, style == .offset ? PanelControlFace.shadowDistance : 0)
                .padding(.bottom, style == .offset ? PanelControlFace.shadowDistance : 0)
        } else {
            content.interactiveGlass(in: fallbackShape, reinforced: reinforced)
        }
    }
}

private struct PanelBarModifier: ViewModifier {
    let edge: VerticalEdge
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback
    @Environment(\.popoverSurfaceTreatment) private var treatment

    func body(content: Content) -> some View {
        if treatment == .opaque {
            content
                .background(style.trayColor)
                .overlay(alignment: edge == .top ? .bottom : .top) {
                    Rectangle().fill(style.controlLine).frame(height: 1)
                }
        } else {
            content.barGlass()
        }
    }
}

import SwiftUI
import AppKit

/// Shared adaptive colors and panel surfaces.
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

    static let hairline = Color.primary.opacity(0.16)
    static let insetFill = Color.primary.opacity(0.06)
    static let cardCornerRadius: CGFloat = 12
    static let flatGroupOutdent: CGFloat = 12
}

extension View {
    func cardSurface(clipsContent: Bool = false) -> some View {
        modifier(CardSurfaceModifier(isLifted: false, clipsContent: clipsContent))
    }

    func liftedRowSurface() -> some View {
        modifier(CardSurfaceModifier(isLifted: true, clipsContent: false))
    }

    func groupHeaderInset() -> some View {
        modifier(GroupHeaderInsetModifier())
    }

    func settingsSwitchStyle() -> some View {
        labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}

private struct CardSurfaceModifier: ViewModifier {
    let isLifted: Bool
    let clipsContent: Bool
    @Environment(\.popoverSurfaceTreatment) private var treatment
    @AppStorage(PanelStyleSetting.key) private var style = PanelStyleSetting.fallback

    func body(content: Content) -> some View {
        if treatment == .opaque, !isLifted {
            if clipsContent, !style.isOpen {
                content
                    .clipShape(style.shape(cornerRadius: Theme.cardCornerRadius))
                    .modifier(PanelStyleSurface(style: style))
            } else {
                content.modifier(PanelStyleSurface(style: style))
            }
        } else {
            let shape = RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous)
            content
                .clipShape(shape)
                .background {
                    shape.fill(style.trayColor.opacity(isLifted ? 1 : 0.55))
                        .overlay { shape.fill(.fill.quaternary) }
                }
                .overlay {
                    if isLifted {
                        shape.strokeBorder(.separator, lineWidth: 0.5)
                    }
                }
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

extension NSColor {
    static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let scheme = appearance.bestMatch(from: [.aqua, .darkAqua])
            let hex = scheme == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}

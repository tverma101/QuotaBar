import SwiftUI

/// The dashboard meter: a hairline track, a filled line up to the current level, and a knob at the
/// level itself. The fill and knob take the severity color (or the party gradient); the even-pace
/// tick is a short quiet mark on the track. Without data only the empty track shows — no knob, so a
/// missing reading never looks like a zero.
///
/// The knob's center travels between its own radius and `width - radius`, so it never pokes past the
/// meter's edges at 0% or 100%. The fill runs to the knob's center.
struct LineMeter: View {
    let fraction: Double
    let hasData: Bool
    let fill: AnyShapeStyle
    var tick: Double?
    /// Knob diameter, which is also the meter's height.
    let knobSize: CGFloat

    static let lineHeight: CGFloat = 2
    private static let tickWidth: CGFloat = 2
    /// Card-colored halo around the knob, so the knob separates cleanly from the track and a nearby tick.
    private static let knobHalo: CGFloat = 2.5

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let level = Self.position(of: fraction, width: width, knobSize: knobSize)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Theme.meterTrack)
                    .frame(height: Self.lineHeight)
                if hasData {
                    Capsule()
                        .fill(fill)
                        .frame(width: max(level, Self.lineHeight), height: Self.lineHeight)
                }
                if let tick {
                    Capsule()
                        .fill(.secondary)
                        .frame(width: Self.tickWidth, height: knobSize * 0.8)
                        .offset(x: Self.position(of: tick, width: width, knobSize: knobSize) - Self.tickWidth / 2)
                }
                if hasData {
                    Circle()
                        .fill(fill)
                        .frame(width: knobSize, height: knobSize)
                        .background {
                            Circle()
                                .fill(Color(nsColor: Theme.cardNSColor))
                                .padding(-Self.knobHalo)
                        }
                        .offset(x: level - knobSize / 2)
                }
            }
            .frame(width: width, height: knobSize, alignment: .leading)
        }
        .frame(height: knobSize)
    }

    /// Horizontal center for a 0…1 reading: inset by the knob's radius at both ends.
    static func position(of fraction: Double, width: CGFloat, knobSize: CGFloat) -> CGFloat {
        let clamped = min(max(fraction.isFinite ? fraction : 0, 0), 1)
        let radius = knobSize / 2
        return radius + CGFloat(clamped) * max(width - knobSize, 0)
    }
}

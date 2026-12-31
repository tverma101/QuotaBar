import SwiftUI

/// The period's usage over time in the focused metric: hours for a single day, days otherwise. Pointing at
/// a bar singles it out: its time shows above the bars and both its amounts replace the range below.
struct SpendTrendChart: View {
    let trend: SpendTrend
    let metric: TotalSpendMetric
    let density: DensitySetting

    /// Where the pointer rests across the bars, 0–1. A fraction still fits when a refresh or a new period
    /// changes the number of bars under a resting pointer.
    @State private var pointer: Double?
    @State private var width: CGFloat = 0
    @Environment(\.popoverIsVisible) private var popoverIsVisible

    var body: some View {
        let points = trend.points
        let shown = metric == .cost ? points.map(\.asCostPoint) : points
        let peak = shown.filter { $0.value > 0 }.max { $0.value < $1.value }
        let pointed = pointer.flatMap(trend.index(at:))
        VStack(spacing: 4) {
            bars(shown, peak: peak?.value ?? 1, pointed: pointed)
            HStack(spacing: 4) {
                Text(pointed.map { TotalSpendTrend.amount(points[$0], in: metric) } ?? trend.startLabel)
                Spacer(minLength: 0)
                Text(pointed.map { TotalSpendTrend.amount(points[$0], in: metric.other) } ?? trend.endLabel)
                    .foregroundStyle(.secondary)
            }
            .modifier(CaptionLine(isPointed: pointed != nil))
        }
        // Above the bars, in the room the taller figures leave, so the card never moves.
        .overlay(alignment: .topLeading) {
            if let pointed {
                Text(points[pointed].label)
                    .modifier(CaptionLine(isPointed: true))
                    .offset(y: -14)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active(let location) = phase, width > 0 {
                pointer = location.x / width
            } else {
                pointer = nil
            }
        }
        .onDisappear { pointer = nil }
        .onChange(of: popoverIsVisible) { _, shown in if !shown { pointer = nil } }
        // The minimum leaves room for the widest total ("≥$999.99") in the 320-point panel.
        .frame(minWidth: 80, maxWidth: 116)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(metric.title) from \(trend.startLabel) to \(trend.endLabel), peak \(peak.map { "\($0.readout) on \($0.label)" } ?? "none")")
    }

    private struct CaptionLine: ViewModifier {
        let isPointed: Bool

        func body(content: Content) -> some View {
            content
                .font(Theme.monoFont(size: 9))
                .foregroundStyle(isPointed ? .primary : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private func bars(_ shown: [MetricChartPoint], peak: Double, pointed: Int?) -> some View {
        let height: CGFloat = density == .compact ? 32 : 38
        return HStack(alignment: .bottom, spacing: 1) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, point in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(Theme.activityMark)
                    .opacity(opacity(index, pointed: pointed))
                    .frame(height: point.value > 0
                        ? max(height * 0.06, height * point.value / max(peak, .leastNonzeroMagnitude)) : 1)
            }
        }
        .frame(height: height, alignment: .bottom)
    }

    private func opacity(_ index: Int, pointed: Int?) -> Double {
        if let pointed { return index == pointed ? 1 : 0.35 }
        return index < trend.elapsed ? 1 : 0.35
    }
}

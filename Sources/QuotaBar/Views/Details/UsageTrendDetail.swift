import SwiftUI

/// The detail-on-demand popover for a Usage Trend row: a larger, readable bar chart with the peak (or
/// the hovered day) called out, the window's date range, and the source note. Hovering a bar highlights
/// it and swaps the readout to that exact day — the same detail-on-demand the original app shows.
struct UsageTrendDetail: View {
    let title: String
    let points: [MetricChartPoint]
    let note: String?
    /// Reports whether the cursor is inside the popover, so the trigger can keep it open while the user
    /// moves from the inline row into the chart, and close it once they leave both.
    var onHoverChange: (Bool) -> Void

    @State private var activeIndex: Int?
    @State private var selectedDay: String?

    private static let chartHeight: CGFloat = 76
    private static let width: CGFloat = 240

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            chart
            axis
            if let note, !note.isEmpty {
                PopoverSourceNote(text: note)
            }
        }
        .padding(12)
        .frame(width: Self.width)
        // A refresh can replace `points` while the popover is open; drop the selection so the highlight
        // and readout never point at a day that shifted out from under the cursor.
        .onChange(of: points) {
            activeIndex = nil
            if let selectedDay, !points.contains(where: { $0.label == selectedDay }) {
                self.selectedDay = nil
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active: onHoverChange(true)
            case .ended: onHoverChange(false); activeIndex = nil
            }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                chartTitle.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                chartReadout.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 3) {
                chartTitle
                chartReadout
            }
        }
    }

    private var chartTitle: some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
    }

    private var chartReadout: some View {
        Text(readout).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
    }

    private var chart: some View {
        let maxValue = max(Double.leastNormalMagnitude, points.map(\.value).max() ?? 0)
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(points.indices, id: \.self) { index in
                let point = points[index]
                Button {
                    selectedDay = selectedDay == point.label ? nil : point.label
                } label: {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.chartHeight)
                        .overlay(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(Theme.activityMark)
                                .frame(height: barHeight(point.value, max: maxValue))
                                .opacity(highlightedIndex == nil || highlightedIndex == index ? 1 : 0.35)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(point.label), \(point.readout)")
                .accessibilityAddTraits(selectedDay == point.label ? .isSelected : [])
                .onContinuousHover { phase in
                    if case .active = phase { activeIndex = index }
                }
            }
        }
        .frame(height: Self.chartHeight)
        .onContinuousHover { phase in if case .ended = phase { activeIndex = nil } }
        .animation(.easeOut(duration: 0.12), value: highlightedIndex)
    }

    private var highlightedIndex: Int? {
        activeIndex ?? selectedDay.flatMap { day in points.firstIndex { $0.label == day } }
    }

    private var axis: some View {
        HStack {
            Text(points.first?.label ?? "")
            Spacer()
            Text(points.last?.label ?? "")
        }
        .font(.system(size: 10))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private var peakIndex: Int? { points.indices.max { points[$0].value < points[$1].value } }

    /// Read the hovered or selected day first; otherwise show the peak.
    private var readout: String {
        if let highlightedIndex, points.indices.contains(highlightedIndex) {
            return "\(points[highlightedIndex].label) · \(points[highlightedIndex].readout)"
        }
        if let peakIndex { return "peak \(points[peakIndex].readout)" }
        return ""
    }

    private func barHeight(_ value: Double, max maxValue: Double) -> CGFloat {
        guard value > 0 else { return 2 }
        return max(Self.chartHeight * 0.06, Self.chartHeight * min(1, value / maxValue))
    }
}

// The hover-reveal coordinator lives in `HoverPopoverState` (shared with the model-breakdown popover).

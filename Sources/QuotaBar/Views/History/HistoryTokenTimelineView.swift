import Charts
import SwiftUI

struct HistoryTokenTimelineView: View {
    let report: HistoryReport
    let density: DensitySetting
    let calendar: Calendar

    @State private var range = HistoryTimelineRange.all

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            PeriodSegmentedControl(periods: HistoryTimelineRange.allCases, selection: $range) { $0.rawValue }
            HistoryTokenPlot(timeline: HistoryTokenTimeline(series: report.tokenSeries, through: report.generatedAt,
                                                             range: range, calendar: calendar),
                             density: density, calendar: calendar)
                .id(range)
        }
    }
}

private struct HistoryTokenPlot: View {
    let timeline: HistoryTokenTimeline
    let density: DensitySetting
    let calendar: Calendar

    @State private var hoveredDate: Date?
    @State private var selectedDate: Date?

    var body: some View {
        if timeline.providers.isEmpty {
            Text("No Recorded Tokens in This Period")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 118)
        } else {
            let palette = TotalSpendPalette.palette(for: timeline.providers.map(\.id))
            let active = activeBucket(in: timeline)
            VStack(alignment: .leading, spacing: 9) {
                chart(timeline, palette: palette, active: active)
                if let active { readout(timeline, palette: palette, bucket: active) }
            }
        }
    }

    private func activeBucket(in timeline: HistoryTokenTimeline) -> HistoryTokenTimeline.Bucket? {
        guard let date = hoveredDate ?? selectedDate else { return timeline.buckets.last }
        return timeline.buckets.min { abs($0.end.timeIntervalSince(date)) < abs($1.end.timeIntervalSince(date)) }
    }

    private func chart(_ timeline: HistoryTokenTimeline, palette: [String: Color],
                       active: HistoryTokenTimeline.Bucket?) -> some View {
        let first = timeline.buckets.first?.end ?? Date()
        let last = timeline.buckets.last?.end ?? first
        let end = max(last, calendar.date(byAdding: .day, value: 1, to: first) ?? first)
        let ticks = timeline.buckets.count > 3 ? [first, timeline.buckets[timeline.buckets.count / 2].end, last]
            : timeline.buckets.map(\.end)
        let peak = timeline.buckets.flatMap { $0.tokensByProvider.values }.max() ?? 0
        return Chart {
            ForEach(timeline.providers) { provider in
                let color = palette[provider.id] ?? Theme.activityMark
                ForEach(timeline.buckets) { bucket in
                    let value = bucket.tokensByProvider[provider.id, default: 0]
                    AreaMark(x: .value("Date", bucket.end), yStart: .value("Zero", 0), yEnd: .value("Tokens", value),
                             series: .value("Provider", provider.id))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(color.opacity(0.10))
                        .accessibilityHidden(true)
                    LineMark(x: .value("Date", bucket.end), y: .value("Tokens", value),
                             series: .value("Provider", provider.id))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: 1.4, lineCap: .round))
                        .accessibilityLabel(provider.name)
                        .accessibilityValue(HistoryFormat.tokens(value, saturated: value == Int.max))
                }
            }
            if let active {
                RuleMark(x: .value("Selected Date", active.end))
                    .foregroundStyle(.secondary.opacity(0.35))
                    .lineStyle(.init(lineWidth: 1, dash: [2, 3]))
                    .accessibilityHidden(true)
                ForEach(timeline.providers) { provider in
                    if let count = active.tokensByProvider[provider.id] {
                        PointMark(x: .value("Date", active.end), y: .value("Tokens", count))
                            .foregroundStyle(palette[provider.id] ?? Theme.activityMark)
                            .symbolSize(19)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .chartXScale(domain: first...end)
        .chartYScale(domain: 0...max(1, Double(peak) * 1.07))
        .chartXAxis {
            AxisMarks(values: ticks) { value in
                if let date = value.as(Date.self) {
                    let align: UnitPoint = date == first ? .topLeading : date == last ? .topTrailing : .top
                    AxisValueLabel(anchor: align) { Text(date.formatted(dayStyle)).font(.system(size: 9)) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.7)).foregroundStyle(.secondary.opacity(0.22))
                if let count = value.as(Double.self) {
                    AxisValueLabel { Text(count.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))))
                        .font(.system(size: 9)).monospacedDigit() }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let frame = proxy.plotFrame {
                    let plot = geometry[frame]
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point): hoveredDate = proxy.value(atX: point.x - plot.minX)
                            case .ended: hoveredDate = nil
                            }
                        }
                        .onTapGesture { point in selectedDate = proxy.value(atX: point.x - plot.minX) }
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(height: 132)
        .accessibilityLabel(timeline.isWeekly ? "Weekly Tokens by Provider" : "Daily Tokens by Provider")
        .accessibilityAdjustableAction { direction in
            guard let active, let index = timeline.buckets.firstIndex(where: { $0.id == active.id }) else { return }
            switch direction {
            case .increment: selectedDate = timeline.buckets[min(index + 1, timeline.buckets.count - 1)].end
            case .decrement: selectedDate = timeline.buckets[max(index - 1, 0)].end
            @unknown default: break
            }
        }
    }

    private var dayStyle: Date.FormatStyle {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return style
    }

    private func readout(_ timeline: HistoryTokenTimeline, palette: [String: Color],
                         bucket: HistoryTokenTimeline.Bucket) -> some View {
        let date = bucket.date.formatted(dayStyle)
        let end = bucket.end.formatted(dayStyle)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(date == end ? date : "\(date)–\(end)").fontWeight(.semibold)
                Spacer()
                Text(timeline.isWeekly ? "Weekly Tokens" : "Daily Tokens").foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), alignment: .leading)], spacing: 5) {
                ForEach(timeline.providers) { provider in
                    let count = bucket.tokensByProvider[provider.id, default: 0]
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(palette[provider.id] ?? Theme.activityMark)
                            .frame(width: 6, height: 6).accessibilityHidden(true)
                        Text(provider.name).lineLimit(1).foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        Text(HistoryFormat.compact(count)).monospacedDigit().fixedSize()
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .font(.system(size: density.supportingPointSize - 1))
    }
}

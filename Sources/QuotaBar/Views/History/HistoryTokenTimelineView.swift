import Charts
import SwiftUI

/// The top of the Usage History screen, built like the dashboard's Total Spend card: a mono metric
/// menu (Cost / Tokens) with an info mark and a copy button, then the dashboard's own figure, share
/// bar, and ranked legend (`TotalSpendHeroContent`) over the selected range — or over one clicked
/// (pinned) chart column. The accessory slot holds the range switch, a stacked-column chart, and a
/// one-line caption. Pointing at a column only highlights it and reads its totals in the caption, so
/// moving the mouse across the chart never reshuffles the figure, bar, and legend.
struct HistoryTokenTimelineView: View {
    let report: HistoryReport
    let density: DensitySetting
    let calendar: Calendar
    let timelines: [HistoryTimelineRange: HistoryTokenTimeline]

    @Environment(LayoutStore.self) private var layout
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reduceAnimations) private var reduceAnimations
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    @State private var range = HistoryTimelineRange.all
    @State private var metric: HistoryTimelineMetric
    @State private var hoveredBucketID: Date?
    @State private var pinnedBucketID: Date?

    init(report: HistoryReport, density: DensitySetting, calendar: Calendar,
         timelines: [HistoryTimelineRange: HistoryTokenTimeline] = [:],
         metric: HistoryTimelineMetric = .tokens) {
        self.report = report
        self.density = density
        self.calendar = calendar
        self.timelines = timelines
        _metric = State(initialValue: metric)
    }

    private var motionEnabled: Bool { !reduceAnimations && !systemReduceMotion }

    var body: some View {
        let timeline = timelines[range] ?? HistoryTokenTimeline(
            series: report.tokenSeries, through: report.generatedAt, range: range, calendar: calendar
        )
        let rangeProjection = timeline.projection(metric: metric)
        // One palette over the range's ranked providers, shared by the chart and the hero's bar
        // and legend so a provider's color is identical everywhere in the card.
        let palette = TotalSpendPalette.palette(for: rangeProjection.slices.map(\.id))
        let pinned = bucket(pinnedBucketID, in: timeline)
        let hovered = bucket(hoveredBucketID, in: timeline)
        let shown = timeline.projection(for: pinned, metric: metric)
        VStack(alignment: .leading, spacing: 10) {
            header(projection: shown, span: spanTitle(timeline, bucket: pinned))
            if rangeProjection.isEmpty {
                rangePicker
                Text(metric.spendMetric.emptyMessage)
                    .font(.system(size: density.supportingPointSize))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                TotalSpendHeroContent(projection: shown, allowsAccountDisclosure: false,
                                      paletteOverride: palette) {
                    VStack(alignment: .leading, spacing: 8) {
                        rangePicker
                        chart(timeline, order: rangeProjection.slices.map(\.id), palette: palette,
                              pinned: pinned, hovered: hovered)
                        caption(timeline, pinned: pinned, hovered: hovered)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .cardSurface()
        .animation(motionEnabled ? Motion.spring : nil, value: range)
        .animation(motionEnabled ? Motion.spring : nil, value: metric)
        .animation(motionEnabled ? Motion.spring : nil, value: pinnedBucketID)
        .onChange(of: range) { clearSelection() }
        .onChange(of: metric) { clearSelection() }
        // A refresh keeps a pin whose column still exists. Weekly boundaries can move, and a pin keyed
        // to a boundary that's gone is dropped so it can't resurface when they realign.
        .onChange(of: timeline.buckets.first?.date) { reconcileSelection(in: timeline) }
        .onChange(of: timeline.buckets.last?.date) { reconcileSelection(in: timeline) }
    }

    private func reconcileSelection(in timeline: HistoryTokenTimeline) {
        hoveredBucketID = nil
        if let pin = pinnedBucketID, !timeline.buckets.contains(where: { $0.id == pin }) {
            pinnedBucketID = nil
        }
    }

    private func clearSelection() {
        pinnedBucketID = nil
        hoveredBucketID = nil
    }

    private func bucket(_ id: Date?, in timeline: HistoryTokenTimeline) -> HistoryTokenTimeline.Bucket? {
        guard let id else { return nil }
        return timeline.buckets.first { $0.id == id }
    }

    /// The caption's name for what's on screen: one column's day or week, or the whole range —
    /// All Time reads "Since Jun 2026", the first month with recorded usage.
    private func spanTitle(_ timeline: HistoryTokenTimeline, bucket: HistoryTokenTimeline.Bucket?) -> String {
        if let bucket { return bucket.label(calendar: calendar, isWeekly: timeline.isWeekly) }
        if range == .all, let since = report.lifetimeSinceLabel { return "Since \(since)" }
        return range.captionTitle
    }

    private var rangePicker: some View {
        PeriodSegmentedControl(periods: HistoryTimelineRange.allCases, selection: $range) { $0.rawValue }
    }

    // MARK: - Header

    /// The dashboard card's top row: the metric menu as a mono label and the info mark on the left,
    /// the copy control on the right.
    private func header(projection: TotalSpendProjection, span: String) -> some View {
        HStack(spacing: 6) {
            metricMenu
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .hoverTooltip { infoTooltip }
            Spacer(minLength: 6)
            CopyFeedbackButton(accessibilityLabel: "Copy \(metric.title) Screenshot") {
                ShareCardRenderer.shareHistoryTimeline(projection: projection, title: metric.title, span: span,
                                                       appearance: colorScheme, layout: layout)
            }
        }
    }

    private var metricMenu: some View {
        Menu {
            ForEach(HistoryTimelineMetric.allCases) { option in
                Button {
                    // The menu is NSMenu-hosted; change state only after it dismisses.
                    MenuHostSafeNavigation.afterMenuDismiss { metric = option }
                } label: {
                    if option == metric {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(metric.title)
                    .microLabel()
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 14)
                    .contentShape(Rectangle())
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Usage History Metric")
        .accessibilityValue(metric.title)
        .accessibilityAddTraits(.isHeader)
    }

    /// Names the providers whose retained history feeds the card, then how to read its figures.
    private var infoTooltip: String {
        let names = report.tokenSeries.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let note = switch metric {
        case .tokens: "Saturated token totals are lower bounds."
        case .cost: "Dollar totals are estimates where a provider records no cost; known subtotals are shown when cost data is incomplete."
        }
        return "Includes retained local history from \(names.formatted(.list(type: .and))). \(note)"
    }

    // MARK: - Chart

    private func chart(_ timeline: HistoryTokenTimeline, order: [String], palette: [String: Color],
                       pinned: HistoryTokenTimeline.Bucket?, hovered: HistoryTokenTimeline.Bucket?) -> some View {
        let first = timeline.buckets.first!
        let last = timeline.buckets.last!
        let firstStart = timeline.columnStart(of: first, calendar: calendar)
        let lastEnd = timeline.columnEnd(of: last, calendar: calendar)
        let pad = lastEnd.timeIntervalSince(firstStart) * 0.01
        let domain = firstStart.addingTimeInterval(-pad)...lastEnd.addingTimeInterval(pad)
        let middle = timeline.buckets[timeline.buckets.count / 2]
        // The oldest tick sits at the oldest column's left edge but names its first real day.
        let tickLabels: [Date: String] = timeline.buckets.count > 3
            ? [firstStart: HistoryTokenTimeline.dayLabel(first.date, calendar: calendar),
               timeline.columnStart(of: middle, calendar: calendar): HistoryTokenTimeline.dayLabel(middle.date, calendar: calendar),
               lastEnd: HistoryTokenTimeline.dayLabel(last.end, calendar: calendar)]
            : Dictionary(uniqueKeysWithValues: timeline.buckets.map {
                (timeline.columnStart(of: $0, calendar: calendar), HistoryTokenTimeline.dayLabel($0.date, calendar: calendar))
            })
        let ticks = tickLabels.keys.sorted()
        let peak = timeline.buckets.map { bucket in order.reduce(0.0) { $0 + bucket.amount(of: $1, metric: metric) } }.max() ?? 0
        // Stacked-column segments built in plain Swift, drawn as rectangles with explicit edges: each
        // column spans its bucket (small inset gap) and providers stack from zero in range-ranked
        // order. BarMark's automatic width collapses to hairlines once eight providers stack at every
        // bucket, so edge-explicit rectangles keep one readable column per bucket at every density.
        struct Segment: Identifiable {
            var id: String { "\(providerID)|\(bucketID.timeIntervalSinceReferenceDate)" }
            let providerID: String
            let bucketID: Date
            let xStart: Date
            let xEnd: Date
            let yStart: Double
            let yEnd: Double
            let color: Color
            let isActive: Bool
        }
        let segments: [Segment] = timeline.buckets.flatMap { bucket in
            let start = timeline.columnStart(of: bucket, calendar: calendar)
            let end = timeline.columnEnd(of: bucket, calendar: calendar)
            let inset = end.timeIntervalSince(start) * 0.07
            let isActive = pinned == nil || bucket.id == pinned?.id
            var cumulative = 0.0
            return order.compactMap { providerID -> Segment? in
                let value = bucket.amount(of: providerID, metric: metric)
                guard value > 0 else { return nil }
                defer { cumulative += value }
                return Segment(providerID: providerID, bucketID: bucket.id,
                               xStart: start.addingTimeInterval(inset), xEnd: end.addingTimeInterval(-inset),
                               yStart: cumulative, yEnd: cumulative + value,
                               color: palette[providerID] ?? TotalSpendPalette.color(for: providerID),
                               isActive: isActive)
            }
        }
        let cornerRadius: CGFloat = timeline.isWeekly ? 2 : 1
        let yMax = max(metric == .cost ? 0.01 : 1, peak * 1.08)
        let plot = Chart {
            // A quiet band behind the column under the pointer — the only thing hovering changes on
            // the chart, so sweeping across it never flickers the other columns.
            if let hovered {
                RectangleMark(xStart: .value("Start", timeline.columnStart(of: hovered, calendar: calendar)),
                              xEnd: .value("End", timeline.columnEnd(of: hovered, calendar: calendar)),
                              yStart: .value("From", 0.0), yEnd: .value("To", yMax))
                    .cornerRadius(3)
                    .foregroundStyle(Color.primary.opacity(0.08))
                    .accessibilityHidden(true)
            }
            ForEach(segments) { segment in
                RectangleMark(xStart: .value("Start", segment.xStart), xEnd: .value("End", segment.xEnd),
                              yStart: .value("From", segment.yStart), yEnd: .value("To", segment.yEnd))
                    .cornerRadius(cornerRadius)
                    .foregroundStyle(segment.color)
                    .opacity(segment.isActive ? 1 : 0.35)
                    .accessibilityHidden(true)
            }
        }
        let scaled = plot
            .chartXScale(domain: domain)
            .chartYScale(domain: 0...yMax)
        let withXAxis = scaled.chartXAxis {
            AxisMarks(values: ticks) { value in
                if let date = value.as(Date.self), let label = tickLabels[date] {
                    let align: UnitPoint = date == firstStart ? .topLeading : date == lastEnd ? .topTrailing : .top
                    AxisValueLabel(anchor: align) {
                        Text(label).font(.system(size: 9))
                    }
                }
            }
        }
        let withYAxis = withXAxis.chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(.secondary.opacity(0.18))
                if let amount = value.as(Double.self) {
                    AxisValueLabel {
                        Text(axisLabel(amount)).font(.system(size: 9)).monospacedDigit()
                    }
                }
            }
        }
        return withYAxis.chartOverlay { proxy in
            GeometryReader { geometry in
                if let frame = proxy.plotFrame {
                    let plot = geometry[frame]
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                if let date: Date = proxy.value(atX: point.x - plot.minX) {
                                    let id = timeline.bucket(at: date, calendar: calendar)?.id
                                    if id != hoveredBucketID { hoveredBucketID = id }
                                }
                            case .ended:
                                hoveredBucketID = nil
                            }
                        }
                        .onTapGesture { point in
                            if let date: Date = proxy.value(atX: point.x - plot.minX),
                               let bucket = timeline.bucket(at: date, calendar: calendar) {
                                pinnedBucketID = pinnedBucketID == bucket.id ? nil : bucket.id
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(height: 104)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(timeline, pinned: pinned))
        .accessibilityAdjustableAction { direction in
            guard !timeline.buckets.isEmpty else { return }
            var current = timeline.buckets.count - 1
            if let pinned, let index = timeline.buckets.firstIndex(where: { $0.id == pinned.id }) {
                current = index
            }
            hoveredBucketID = nil
            switch direction {
            case .increment: pinnedBucketID = timeline.buckets[min(current + 1, timeline.buckets.count - 1)].id
            case .decrement: pinnedBucketID = timeline.buckets[max(current - 1, 0)].id
            @unknown default: break
            }
        }
    }

    private func axisLabel(_ amount: Double) -> String {
        switch metric {
        case .tokens: HistoryFormat.compact(amount)
        case .cost: MetricFormatter.number(amount, kind: .dollars, style: .tray)
        }
    }

    private func accessibilityText(_ timeline: HistoryTokenTimeline, pinned: HistoryTokenTimeline.Bucket?) -> String {
        let span = pinned ?? timeline.total
        return "\(spanTitle(timeline, bucket: pinned)): " + figureText(span, metric: metric)
    }

    // MARK: - Caption

    /// The shown span's name and the other metric's figure for it — cost under the Tokens view,
    /// tokens under the Cost view. A column under the pointer is read out here instead (its name,
    /// then both figures), leaving the card's figure and legend on the range or the pinned column.
    private func caption(_ timeline: HistoryTokenTimeline, pinned: HistoryTokenTimeline.Bucket?,
                         hovered: HistoryTokenTimeline.Bucket?) -> some View {
        let other: HistoryTimelineMetric = metric == .tokens ? .cost : .tokens
        let readout: (title: String, detail: String?)
        if let hovered, hovered.id != pinned?.id {
            let figures = [metric, other]
                .filter { $0 == .tokens || !hovered.costByProvider.isEmpty }
                .map { figureText(hovered, metric: $0) }
            readout = (spanTitle(timeline, bucket: hovered), figures.joined(separator: " · "))
        } else {
            let span = pinned ?? timeline.total
            let showsOther = other == .tokens || !span.costByProvider.isEmpty
            readout = (spanTitle(timeline, bucket: pinned), showsOther ? figureText(span, metric: other) : nil)
        }
        return HStack(spacing: 6) {
            Text(readout.title)
                .fontWeight(.semibold)
            Spacer(minLength: 8)
            if let detail = readout.detail {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .lineLimit(1)
        .font(.system(size: density.supportingPointSize - 1))
    }

    /// One span's total under a metric: "≥189.1B tokens", or "$8.7K Est." / "≥$1.2K".
    private func figureText(_ span: HistoryTokenTimeline.Bucket, metric: HistoryTimelineMetric) -> String {
        switch metric {
        case .tokens:
            let total = span.tokenTotal
            return HistoryFormat.tokens(total.value, saturated: total.isLowerBound)
        case .cost:
            guard !span.costByProvider.isEmpty else { return "\u{2014}" }
            let amount = HistoryFormat.cost(span.totalCost, isPartial: span.hasIncompleteCost)
            return span.hasEstimatedCost ? "\(amount) Est." : amount
        }
    }
}

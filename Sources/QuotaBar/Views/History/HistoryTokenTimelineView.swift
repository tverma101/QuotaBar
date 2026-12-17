import Charts
import SwiftUI

/// The caption's name for what's on screen: one column's day or week, or the whole range —
/// All Time reads "Since Jun 2026", the first month with recorded usage.
private enum HistoryTimelineSpanTitle {
    static func title(timeline: HistoryTokenTimeline, bucket: HistoryTokenTimeline.Bucket?,
                      range: HistoryTimelineRange, lifetimeSinceLabel: String?, calendar: Calendar) -> String {
        if let bucket { return bucket.label(calendar: calendar, isWeekly: timeline.isWeekly) }
        if range == .all, let lifetimeSinceLabel { return "Since \(lifetimeSinceLabel)" }
        return range.captionTitle
    }
}

/// The top of the Usage History screen, built like the dashboard's Total Spend card: a mono metric
/// menu (Cost / Tokens) with an info mark and a copy button, then the dashboard's own figure, share
/// bar, and ranked legend (`TotalSpendHeroContent`) over the selected range — or over one clicked
/// (pinned) chart column. The accessory slot holds the range switch, a stacked-column chart, and a
/// one-line caption. Pointing at a column only highlights it and reads its totals in the caption, so
/// moving the mouse across the chart never reshuffles the figure, bar, and legend. The timeline fold
/// lives in `HistoryTimelineDerivedCache` and the hover state in `HistoryTimelineChartSection`, so
/// a hover neither refolds the timeline nor rebuilds this card.
struct HistoryTokenTimelineView: View {
    let report: HistoryReport
    let density: DensitySetting
    let calendar: Calendar

    @Environment(LayoutStore.self) private var layout
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reduceAnimations) private var reduceAnimations
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    @State private var range = HistoryTimelineRange.all
    @State private var metric: HistoryTimelineMetric
    @State private var pinnedBucketID: Date?
    /// Folds the timeline and its per-metric projection/chart once per (series, day, range,
    /// calendar, metric); hover and pin renders reuse it instead of refolding on every mouse move.
    @State private var derivedCache = HistoryTimelineDerivedCache()

    init(report: HistoryReport, density: DensitySetting, calendar: Calendar,
         metric: HistoryTimelineMetric = .tokens) {
        self.report = report
        self.density = density
        self.calendar = calendar
        _metric = State(initialValue: metric)
    }

    private var motionEnabled: Bool { !reduceAnimations && !systemReduceMotion }

    var body: some View {
        let derived = derivedCache.derived(series: report.tokenSeries, through: report.generatedAt,
                                           range: range, metric: metric, calendar: calendar)
        let timeline = derived.timeline
        let pinned = bucket(pinnedBucketID, in: timeline)
        // With nothing pinned the shown projection is the range projection folded into `derived`
        // above — computed once, not again per render.
        let shown = pinned.map { timeline.projection(for: $0, metric: metric) } ?? derived.rangeProjection
        VStack(alignment: .leading, spacing: 10) {
            header(projection: shown, span: spanTitle(timeline, bucket: pinned))
            if derived.rangeProjection.isEmpty {
                rangePicker
                Text(metric.spendMetric.emptyMessage)
                    .font(.system(size: density.supportingPointSize))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                TotalSpendHeroContent(projection: shown, allowsAccountDisclosure: false,
                                      paletteOverride: derived.palette) {
                    VStack(alignment: .leading, spacing: 8) {
                        rangePicker
                        HistoryTimelineChartSection(
                            derived: derived, calendar: calendar, metric: metric, range: range,
                            generation: report.generatedAt,
                            lifetimeSinceLabel: report.lifetimeSinceLabel, density: density,
                            pinnedBucket: pinned, pinnedBucketID: $pinnedBucketID)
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
        // to a boundary that's gone is dropped so it can't resurface when they realign. The hover
        // clears itself in the chart section on the same generation change; the timeline lookup here
        // is the cache's, so revalidating the pin costs no extra fold.
        .onChange(of: report.generatedAt) {
            let fresh = derivedCache.timeline(series: report.tokenSeries, through: report.generatedAt,
                                              range: range, calendar: calendar)
            if let pin = pinnedBucketID, !fresh.buckets.contains(where: { $0.id == pin }) {
                pinnedBucketID = nil
            }
        }
    }

    private func clearSelection() {
        pinnedBucketID = nil
    }

    private func bucket(_ id: Date?, in timeline: HistoryTokenTimeline) -> HistoryTokenTimeline.Bucket? {
        guard let id else { return nil }
        return timeline.buckets.first { $0.id == id }
    }

    private func spanTitle(_ timeline: HistoryTokenTimeline, bucket: HistoryTokenTimeline.Bucket?) -> String {
        HistoryTimelineSpanTitle.title(timeline: timeline, bucket: bucket, range: range,
                                       lifetimeSinceLabel: report.lifetimeSinceLabel, calendar: calendar)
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
                // Hover tooltips never reach VoiceOver or keyboard users; carry the same note
                // as the label/value pair the Token Speed card uses for its info mark.
                .accessibilityLabel("About Usage History")
                .accessibilityValue(infoTooltip)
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
}

/// The stacked-column chart and its one-line caption. Owns the hover state, so sweeping the pointer
/// rebuilds only this section — the hover band and the caption readout — against the parent's
/// already-folded timeline and chart model. The pin itself stays with the parent (it drives the
/// card's figure, bar, and legend); tapping or the adjustable action writes it through the binding.
private struct HistoryTimelineChartSection: View {
    let derived: HistoryTimelineDerived
    let calendar: Calendar
    let metric: HistoryTimelineMetric
    let range: HistoryTimelineRange
    /// Report generation the hover belongs to. A refresh (new generation), a range switch, or a
    /// metric switch clears the hover, matching the parent's selection clearing.
    let generation: Date
    let lifetimeSinceLabel: String?
    let density: DensitySetting
    let pinnedBucket: HistoryTokenTimeline.Bucket?
    @Binding var pinnedBucketID: Date?

    @State private var hoveredBucketID: Date?

    private var timeline: HistoryTokenTimeline { derived.timeline }

    private var hovered: HistoryTokenTimeline.Bucket? {
        guard let hoveredBucketID else { return nil }
        return timeline.buckets.first { $0.id == hoveredBucketID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            chart()
            caption()
        }
        .onChange(of: generation) { hoveredBucketID = nil }
        .onChange(of: range) { hoveredBucketID = nil }
        .onChange(of: metric) { hoveredBucketID = nil }
    }

    private func spanTitle(bucket: HistoryTokenTimeline.Bucket?) -> String {
        HistoryTimelineSpanTitle.title(timeline: timeline, bucket: bucket, range: range,
                                       lifetimeSinceLabel: lifetimeSinceLabel, calendar: calendar)
    }

    // MARK: - Chart

    private func chart() -> some View {
        let model = derived.chartModel
        let plot = Chart {
            // A quiet band behind the column under the pointer — the only thing hovering changes on
            // the chart, so sweeping across it never flickers the other columns.
            if let hovered {
                RectangleMark(xStart: .value("Start", timeline.columnStart(of: hovered, calendar: calendar)),
                              xEnd: .value("End", timeline.columnEnd(of: hovered, calendar: calendar)),
                              yStart: .value("From", 0.0), yEnd: .value("To", model.yMax))
                    .cornerRadius(3)
                    .foregroundStyle(Color.primary.opacity(0.08))
                    .accessibilityHidden(true)
            }
            ForEach(model.segments) { segment in
                RectangleMark(xStart: .value("Start", segment.xStart), xEnd: .value("End", segment.xEnd),
                              yStart: .value("From", segment.yStart), yEnd: .value("To", segment.yEnd))
                    .cornerRadius(model.cornerRadius)
                    .foregroundStyle(segment.color)
                    .opacity(pinnedBucketID == nil || segment.bucketID == pinnedBucketID ? 1 : 0.35)
                    .accessibilityHidden(true)
            }
        }
        let scaled = plot
            .chartXScale(domain: model.domain)
            .chartYScale(domain: 0...model.yMax)
        let withXAxis = scaled.chartXAxis {
            AxisMarks(values: model.ticks) { value in
                if let date = value.as(Date.self), let label = model.tickLabels[date] {
                    let align: UnitPoint = date == model.ticks.first ? .topLeading : date == model.ticks.last ? .topTrailing : .top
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
        .accessibilityLabel(accessibilityText())
        .focusable()
        .onKeyPress(.leftArrow) {
            moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            moveSelection(by: 1)
            return .handled
        }
        .onKeyPress(.end) {
            selectLatestBucket()
            return .handled
        }
        .onKeyPress(.delete) {
            clearPinnedBucket()
            return .handled
        }
        .accessibilityHint("Adjust to choose a date. Clear Date Selection returns to the full range.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: moveSelection(by: 1)
            case .decrement: moveSelection(by: -1)
            @unknown default: break
            }
        }
        .accessibilityAction(named: Text("Select Latest Date")) { selectLatestBucket() }
        .accessibilityAction(named: Text("Clear Date Selection")) { clearPinnedBucket() }
    }

    private func moveSelection(by direction: Int) {
        hoveredBucketID = nil
        pinnedBucketID = timeline.selectionBucketID(from: pinnedBucketID, direction: direction)
    }

    private func selectLatestBucket() {
        hoveredBucketID = nil
        pinnedBucketID = timeline.buckets.last?.id
    }

    private func clearPinnedBucket() {
        hoveredBucketID = nil
        pinnedBucketID = nil
    }

    private func axisLabel(_ amount: Double) -> String {
        switch metric {
        case .tokens: HistoryFormat.compact(amount)
        case .cost: MetricFormatter.number(amount, kind: .dollars, style: .tray)
        }
    }

    private func accessibilityText() -> String {
        let span = pinnedBucket ?? timeline.total
        return "\(spanTitle(bucket: pinnedBucket)): " + figureText(span, metric: metric)
    }

    // MARK: - Caption

    /// The shown span's name and the other metric's figure for it — cost under the Tokens view,
    /// tokens under the Cost view. A column under the pointer is read out here instead (its name,
    /// then both figures), leaving the card's figure and legend on the range or the pinned column.
    private func caption() -> some View {
        let other: HistoryTimelineMetric = metric == .tokens ? .cost : .tokens
        let readout: (title: String, detail: String?)
        if let hovered, hovered.id != pinnedBucket?.id {
            let figures = [metric, other]
                .filter { $0 == .tokens || !hovered.costByProvider.isEmpty }
                .map { figureText(hovered, metric: $0) }
            readout = (spanTitle(bucket: hovered), figures.joined(separator: " · "))
        } else {
            let span = pinnedBucket ?? timeline.total
            let showsOther = other == .tokens || !span.costByProvider.isEmpty
            readout = (spanTitle(bucket: pinnedBucket), showsOther ? figureText(span, metric: other) : nil)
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

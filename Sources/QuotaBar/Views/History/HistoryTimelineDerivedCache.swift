import Foundation
import SwiftUI

/// One stacked-column segment of the History chart, built in plain Swift and drawn as a rectangle
/// with explicit edges. Opacity (dimmed unless selected) is a render-time derivation from the
/// pinned bucket, so it is not stored here.
struct HistoryTimelineChartSegment: Identifiable {
    var id: String { "\(providerID)|\(bucketID.timeIntervalSinceReferenceDate)" }
    let providerID: String
    let bucketID: Date
    let xStart: Date
    let xEnd: Date
    let yStart: Double
    let yEnd: Double
    var color: Color
}

/// Everything the History chart draws for one folded timeline under one metric: scale domain,
/// axis ticks, and the stacked segments. Folded once per (series, day, range, calendar, metric)
/// and carried across hover/pin renders, which never refold it.
struct HistoryTimelineChartModel {
    let domain: ClosedRange<Date>
    let yMax: Double
    let cornerRadius: CGFloat
    let ticks: [Date]
    let tickLabels: [Date: String]
    let segments: [HistoryTimelineChartSegment]

    /// Pass one vectorized plot to Charts. The unpinned case shares the cached
    /// array, including when the pointer moves between columns.
    func segments(highlighting bucket: Date?) -> [HistoryTimelineChartSegment] {
        guard let bucket else { return segments }
        return segments.map { segment in
            var result = segment
            if segment.bucketID != bucket { result.color = segment.color.opacity(0.35) }
            return result
        }
    }

    static func make(timeline: HistoryTokenTimeline, order: [String], palette: [String: Color],
                     metric: TotalSpendMetric, calendar: Calendar) -> HistoryTimelineChartModel {
        guard let first = timeline.buckets.first, let last = timeline.buckets.last else {
            // The timeline always seeds at least today's bucket; keep the empty case defined anyway.
            let day = timeline.total.date
            return HistoryTimelineChartModel(
                domain: day...day, yMax: metric == .cost ? 0.01 : 1, cornerRadius: 1,
                ticks: [], tickLabels: [:], segments: [])
        }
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
        let peak = timeline.buckets.map { bucket in order.reduce(0.0) { $0 + bucket.amount(of: $1, metric: metric) } }.max() ?? 0
        // Stacked-column segments built in plain Swift, drawn as rectangles with explicit edges: each
        // column spans its bucket (small inset gap) and providers stack from zero in range-ranked
        // order. BarMark's automatic width collapses to hairlines once eight providers stack at every
        // bucket, so edge-explicit rectangles keep one readable column per bucket at every density.
        let segments: [HistoryTimelineChartSegment] = timeline.buckets.flatMap { bucket in
            let start = timeline.columnStart(of: bucket, calendar: calendar)
            let end = timeline.columnEnd(of: bucket, calendar: calendar)
            let inset = end.timeIntervalSince(start) * 0.07
            var cumulative = 0.0
            return order.compactMap { providerID -> HistoryTimelineChartSegment? in
                let value = bucket.amount(of: providerID, metric: metric)
                guard value > 0 else { return nil }
                defer { cumulative += value }
                return HistoryTimelineChartSegment(
                    providerID: providerID, bucketID: bucket.id,
                    xStart: start.addingTimeInterval(inset), xEnd: end.addingTimeInterval(-inset),
                    yStart: cumulative, yEnd: cumulative + value,
                    color: palette[providerID] ?? TotalSpendPalette.color(for: providerID))
            }
        }
        return HistoryTimelineChartModel(
            domain: domain,
            yMax: max(metric == .cost ? 0.01 : 1, peak * 1.08),
            cornerRadius: timeline.isWeekly ? 2 : 1,
            ticks: tickLabels.keys.sorted(),
            tickLabels: tickLabels,
            segments: segments)
    }
}

/// The stable derived bundle for the History token card: the folded timeline, the range projection
/// under the selected metric (computed once, not once per render), its shared palette/order, and
/// the chart model built from them.
struct HistoryTimelineDerived {
    let timeline: HistoryTokenTimeline
    let rangePair: TotalSpendPair
    let palette: [String: Color]
    let order: [String]
    let chartModel: HistoryTimelineChartModel

    var rangeProjection: TotalSpendProjection { rangePair.focused }
}

/// Reuses the folded timeline (and per-metric projection/chart) while its inputs stay the same, so
/// a hover or pin render — which changes neither series, day, range, calendar, nor metric — never
/// refolds the timeline. Follows `TotalSpendAggregationCache`: an `@State` reference box mutated
/// during `body` without publishing, so the cache hit itself schedules no update.
final class HistoryTimelineDerivedCache {
    /// Timeline folds performed. Read by tests to prove hover/pin renders reuse the fold.
    private(set) var foldCount = 0
    /// Per-metric projection/chart builds performed.
    private(set) var derivedCount = 0

    // One slot per range: toggling All Time ↔ 30 Days used to refold the whole timeline on every
    // switch (the single slot was overwritten by the other range), even though the previous
    // range's inputs were unchanged. Bounded by the three `HistoryTimelineRange` cases; a slot
    // whose key no longer matches (new day, changed series, new calendar) is replaced on access.
    private var timelines: [HistoryTimelineRange: TimelineEntry] = [:]
    private var metricEntries: [MetricEntryKey: MetricEntry] = [:]

    func timeline(series: [HistoryTokenSeries], through: Date, range: HistoryTimelineRange,
                  calendar: Calendar) -> HistoryTokenTimeline {
        resolveTimeline(series: series, through: through, range: range, calendar: calendar).timeline
    }

    func derived(series: [HistoryTokenSeries], through: Date, range: HistoryTimelineRange,
                 metric: TotalSpendMetric, calendar: Calendar) -> HistoryTimelineDerived {
        let resolved = resolveTimeline(series: series, through: through, range: range, calendar: calendar)
        let entryKey = MetricEntryKey(range: range, metric: metric)
        if let entry = metricEntries[entryKey], entry.timelineKey == resolved.key {
            return HistoryTimelineDerived(timeline: resolved.timeline, rangePair: entry.rangePair,
                                          palette: entry.palette, order: entry.order, chartModel: entry.chartModel)
        }
        derivedCount += 1
        let rangePair = resolved.timeline.pair(focusing: metric)
        let order = rangePair.focused.slices.map(\.id)
        // One palette for the chart and the hero's bar and legend, so a provider's color is identical
        // everywhere in the card. Sorted, not ranked, so swapping focus doesn't reassign colors.
        let palette = TotalSpendPalette.palette(for: rangePair.rows.map(\.id).sorted())
        let chartModel = HistoryTimelineChartModel.make(timeline: resolved.timeline, order: order,
                                                        palette: palette, metric: metric, calendar: calendar)
        metricEntries[entryKey] = MetricEntry(timelineKey: resolved.key, rangePair: rangePair,
                                            palette: palette, order: order, chartModel: chartModel)
        return HistoryTimelineDerived(timeline: resolved.timeline, rangePair: rangePair,
                                      palette: palette, order: order, chartModel: chartModel)
    }

    private func resolveTimeline(series: [HistoryTokenSeries], through: Date, range: HistoryTimelineRange,
                                 calendar: Calendar) -> (key: TimelineKey, timeline: HistoryTokenTimeline) {
        // The fold windows against the start of `through`'s day, so the key carries that day — a
        // same-series refresh later the same day reuses the fold, and the next day's does not.
        let key = TimelineKey(series: series, day: calendar.startOfDay(for: through),
                              range: range, calendar: calendar)
        if let entry = timelines[range], entry.key == key {
            return (key, entry.timeline)
        }
        foldCount += 1
        let timeline = HistoryTokenTimeline(series: series, through: through, range: range, calendar: calendar)
        timelines[range] = TimelineEntry(key: key, timeline: timeline)
        return (key, timeline)
    }

    private struct TimelineKey: Equatable {
        let series: [HistoryTokenSeries]
        let day: Date
        let range: HistoryTimelineRange
        let calendar: Calendar
    }

    private struct TimelineEntry {
        let key: TimelineKey
        let timeline: HistoryTokenTimeline
    }

    private struct MetricEntryKey: Hashable {
        let range: HistoryTimelineRange
        let metric: TotalSpendMetric
    }

    private struct MetricEntry {
        let timelineKey: TimelineKey
        let rangePair: TotalSpendPair
        let palette: [String: Color]
        let order: [String]
        let chartModel: HistoryTimelineChartModel
    }
}

import SwiftUI

/// The Usage History report: a lifetime headline, Today / 7 Days period totals (plus 30 Days on the
/// Recent tab, and the activity atlas on All Time), selectable daily and provider details, and
/// one card per provider. Dollar figures distinguish provider-recorded costs from API-rate estimates.
struct HistoryDashboardContent: View {
    let report: HistoryReport
    var calendar: Calendar = .current
    private enum ActivityView: String, CaseIterable { case timeline = "Timeline", calendar = "Calendar" }
    @State private var activityView = ActivityView.timeline
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            if report.isEmpty {
                emptyState
            } else {
                lifetimeCard
                if report.showsAPIEstimateCard {
                    estimateCard(report)
                }
                if report.range == .allTime {
                    activityCard
                    periodCard
                } else {
                    periodCard
                    if report.sections.isEmpty {
                        Text("Select All Time to See Older Usage")
                            .font(.system(size: density.supportingPointSize))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(12)
                            .cardSurface()
                    } else {
                        trendCard
                    }
                }
                ForEach(report.sections) { section in
                    HistoryProviderCard(
                        section: section,
                        periodCost: report.range == .allTime ? report.lifetime.cost : report.last30.cost,
                        density: density,
                        range: report.range
                    )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.tertiary)
            Text("No Local Usage")
                .font(.system(size: density.headerPointSize, weight: .semibold))
            Text("Usage appears after your tools log activity while QuotaBar is running.")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .cardSurface()
    }

    private var activityCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("Token Activity")
                    .font(.system(size: density.supportingPointSize, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 2)
                PeriodSegmentedControl(periods: ActivityView.allCases, selection: $activityView,
                                       accessibilityTitle: "Activity View") { $0.rawValue }
                    .frame(width: 140)
            }
            switch activityView {
            case .timeline: HistoryTokenTimelineView(report: report, density: density, calendar: calendar)
            case .calendar: HistoryActivityAtlas(days: report.days, density: density, calendar: calendar, embedded: true)
            }
        }
        .padding(12)
        .cardSurface()
    }

    // MARK: - Lifetime

    private var lifetimeCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(report.range == .allTime ? "Lifetime Tokens" : "Lifetime")
                    .microLabel()
                Spacer(minLength: 8)
                if let since = report.lifetimeSinceLabel {
                    Text("Since \(since)")
                        .font(.system(size: density.supportingPointSize - 1))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(report.range == .allTime ? lifetimeTokens : lifetimeCost)
                    .font(.system(size: density.headerPointSize + 10, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.activityInk)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 8)
                Text(report.range == .allTime ? lifetimeCost : lifetimeTokens)
                    .font(.system(size: density.supportingPointSize))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
        .accessibilityElement(children: .combine)
    }

    private var lifetimeTokens: String {
        HistoryFormat.tokens(report.lifetime.tokens, saturated: report.lifetime.tokenCountSaturated)
    }

    private var lifetimeCost: String {
        let amount = HistoryFormat.cost(report.lifetime.cost, isPartial: report.lifetime.hasIncompleteCost)
        return report.lifetime.cost != nil && report.lifetimeCostIsEstimated ? "\(amount) Est." : amount
    }

    /// The "if it were all API" what-if total across the same recorded span as the lifetime hero —
    /// the reveal feature's payoff: once discovery prices a codename, this total restates with real
    /// rates. Shown only when it differs from the hero's displayed total (`showsAPIEstimateCard`):
    /// when the two figures coincide — subscription logs with no per-message cost — the row would
    /// duplicate the hero while reading as a different fact.
    private func estimateCard(_ report: HistoryReport) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text("At Public API Rates (Est.)")
                .font(.system(size: density.supportingPointSize, weight: .medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(report.apiEstimateTotal.map { MetricFormatter.number($0, kind: .dollars, style: .row) } ?? "\u{2014}")
                .font(.system(size: density.headerPointSize, weight: .semibold))
                .foregroundStyle(.primary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .cardSurface()
    }

    // MARK: - Periods

    private var periodCard: some View {
        HStack(alignment: .top, spacing: 0) {
            periodColumn("Today", total: report.today)
            Divider().padding(.vertical, 10)
            periodColumn("7 Days", total: report.last7)
            if report.range == .recent {
                Divider().padding(.vertical, 10)
                periodColumn("30 Days", total: report.last30)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .cardSurface()
    }

    private func periodColumn(_ title: String, total: HistoryPeriodTotal) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: density.supportingPointSize - 1, weight: .medium))
                .foregroundStyle(.secondary)
            Text(HistoryFormat.cost(total.cost, isPartial: total.hasIncompleteCost))
                .font(.system(size: density.headerPointSize, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(HistoryFormat.tokens(total.tokens, saturated: total.tokenCountSaturated))
                .font(.system(size: density.supportingPointSize - 2))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Trend

    /// One bar per day, oldest on the left, today on the right.
    private var trendCard: some View {
        let days = Array(report.days.reversed())
        let peakDay = days.max { $0.tokens < $1.tokens }
        let peak = peakDay?.tokens ?? 0
        let average = days.isEmpty ? 0 : days.reduce(0) { ProviderParse.addingSaturating($0, $1.tokens) } / days.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Daily Tokens")
                    .font(.system(size: density.supportingPointSize, weight: .semibold))
                Spacer(minLength: 8)
                if let first = days.first, let last = days.last {
                    Text("\(first.label) – \(last.label)")
                        .font(.system(size: density.supportingPointSize - 2))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(days) { day in
                    Capsule()
                        .fill(day.tokens > 0 ? AnyShapeStyle(Theme.activityMark) : AnyShapeStyle(.quaternary))
                        .opacity(day.id == days.last?.id || day.tokens == 0 ? 1 : 0.72)
                        .frame(height: Self.barHeight(tokens: day.tokens, peak: peak))
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("\(day.label): \(HistoryFormat.tokens(day.tokens, saturated: day.tokenCountSaturated))")
                }
            }
            .frame(height: Self.chartHeight)
            if peak > 0, let peakDay {
                HStack {
                    Text("Avg \(HistoryFormat.compact(average)) a day")
                    Spacer(minLength: 8)
                    Text("Peak \(HistoryFormat.compact(peak)) on \(peakDay.label)")
                }
                .font(.system(size: density.supportingPointSize - 2))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            }
        }
        .padding(14)
        .cardSurface()
    }

    private static let chartHeight: CGFloat = 40

    private static func barHeight(tokens: Int, peak: Int) -> CGFloat {
        guard peak > 0 else { return 2 }
        return tokens > 0 ? max(3, chartHeight * CGFloat(tokens) / CGFloat(peak)) : 2
    }
}

enum HistoryFormat {
    /// API-equivalent dollars; "≥" marks a subtotal that could not be priced completely.
    static func cost(_ cost: Double?, isPartial: Bool) -> String {
        guard let cost else { return "\u{2014}" }
        let value = MetricFormatter.number(cost, kind: .dollars, style: .row)
        return isPartial ? "≥\(value)" : value
    }

    static func tokens(_ count: Int, saturated: Bool) -> String {
        MetricFormatter.string(for: MetricValue(
            number: Double(count),
            kind: .count,
            label: "tokens",
            tokenCountSaturated: saturated
        ), style: .row)
    }

    /// "386M", "1.2B" for captions that already say what they count.
    static func compact(_ count: Int) -> String {
        count.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }
}

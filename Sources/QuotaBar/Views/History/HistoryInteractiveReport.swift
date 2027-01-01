import SwiftUI

/// A selected model reprojects the entire chart. A selected chart column
/// changes only the detail cards. Hover never reaches these queries.
struct HistoryInteractiveReport: View {
    let report: HistoryReport
    let density: DensitySetting
    let calendar: Calendar
    var scrollToTop: (() -> Void)?

    @State private var period: HistoryReportPeriod?
    @State private var model: HistoryModelSelection?
    @AppStorage(ModelNameSetting.key) private var modelNameData = Data()
    @State private var editingModel = false
    @State private var filtered: HistorySelectionResult?
    @State private var derivedCache = HistoryTimelineDerivedCache()

    var body: some View {
        let request = HistorySelectionRequest(report: report, model: model?.filter)
        let current = filtered?.request == request ? filtered?.report : nil
        let loadingModel = model != nil && current == nil
        modelButton
        HistoryTokenTimelineView(report: current ?? report, density: density, calendar: calendar,
                                 derivedCache: derivedCache) {
            period = $0
        }
        // Keep the timeline's selected range and pin while the index resolves
        // the model. Its previous figures belong to a different selection.
        .opacity(loadingModel ? 0 : 1)
        .allowsHitTesting(!loadingModel)
        .accessibilityHidden(loadingModel)
        .overlay { if loadingModel { HistorySelectionProgress() } }
        .task(id: request) { await refreshModel(request) }
        if !loadingModel {
            HistoryPeriodCards(report: current ?? report, density: density, calendar: calendar, period: period,
                               derivedCache: derivedCache, onModel: modelAction)
        }
    }

    @ViewBuilder
    private var modelButton: some View {
        if let model {
            let filter = model.filter
            let label = ModelNameSetting.read(modelNameData, source: filter.family)[filter.slug] ?? model.automaticName
            HStack(spacing: 8) {
                Button {
                    self.model = nil
                    filtered = nil
                    editingModel = false
                } label: {
                    HStack(spacing: 8) {
                        Text("Model").foregroundStyle(.secondary)
                        Text(label).fontWeight(.semibold).lineLimit(2).truncationMode(.middle)
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Clear Model Filter: \(label)")
                Spacer(minLength: 4)
                Button { editingModel.toggle() } label: {
                    Image(systemName: "pencil").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .accessibilityLabel("Edit Model Name")
            }
            .buttonStyle(.plain)
            .font(.system(size: density.supportingPointSize))
            if editingModel {
                ModelNameEditor(source: filter.family, model: filter.slug, automaticName: model.automaticName) {
                    editingModel = false
                }
            }
        }
    }

    private var modelAction: ((HistoryModelSelection) -> Void)? {
        guard model == nil, report.detailIndex != nil else { return nil }
        return { selection in selectModel(selection) }
    }

    private func refreshModel(_ request: HistorySelectionRequest) async {
        guard let model = request.model, let index = report.detailIndex, filtered?.request != request,
              let result = await index.prepare(model: model, now: report.generatedAt, calendar: calendar),
              !Task.isCancelled else { return }
        if result.isEmpty {
            self.model = nil
            filtered = nil
            editingModel = false
        } else {
            filtered = HistorySelectionResult(request: request, report: result)
        }
    }

    private func selectModel(_ selection: HistoryModelSelection) {
        model = selection
        scrollToTop?()
    }
}

private struct HistoryPeriodCards: View {
    let report: HistoryReport
    let density: DensitySetting
    let calendar: Calendar
    let period: HistoryReportPeriod?
    let derivedCache: HistoryTimelineDerivedCache
    let onModel: ((HistoryModelSelection) -> Void)?

    @AppStorage(HistoryTimelineRange.key) private var range = HistoryTimelineRange.all
    @AppStorage(TotalSpendSetting.metricKey) private var metric = TotalSpendSetting.metricFallback
    @State private var filtered: HistorySelectionResult?

    var body: some View {
        let request = HistorySelectionRequest(report: report, period: period)
        Group {
            if period == nil || report.detailIndex == nil {
                cards(report)
            } else if let filtered, filtered.request == request {
                cards(filtered.report)
            } else {
                HistorySelectionProgress()
            }
        }
        .task(id: request) {
            guard let period, let index = report.detailIndex, filtered?.request != request,
                  let result = await index.prepare(period: period, now: report.generatedAt, calendar: calendar),
                  !Task.isCancelled else { return }
            filtered = HistorySelectionResult(request: request, report: result)
        }
    }

    /// `shown` holds the picked days' amounts; the trends always cover the whole range.
    private func cards(_ shown: HistoryReport) -> some View {
        let timeline = derivedCache.timeline(series: report.tokenSeries, through: report.generatedAt,
                                             range: range, calendar: calendar)
        return HistoryProviderCards(
            report: shown, density: density, periodTitle: period?.title,
            trend: {
                HistoryCardTrend(timeline: timeline, providerID: $0, focus: metric, selected: period?.column,
                                 calendar: calendar)
            },
            onModel: onModel
        )
    }
}

private struct HistorySelectionRequest: Equatable {
    let source: UUID?
    let period: HistoryReportPeriod?
    let model: HistoryModelFilter?

    init(report: HistoryReport, period: HistoryReportPeriod? = nil, model: HistoryModelFilter? = nil) {
        source = report.detailIndex?.revision
        self.period = period
        self.model = model
    }
}

private struct HistorySelectionResult {
    let request: HistorySelectionRequest
    let report: HistoryReport
}

private struct HistorySelectionProgress: View {
    var body: some View {
        ProgressView().controlSize(.small)
            .accessibilityLabel("Loading Usage Details")
            .frame(maxWidth: .infinity, minHeight: 48)
    }
}

struct HistoryProviderCards: View {
    let report: HistoryReport
    let density: DensitySetting
    var periodTitle: String?
    var trend: ((String) -> HistoryCardTrend?)?
    var onModel: ((HistoryModelSelection) -> Void)?

    var body: some View {
        let total = report.range == .allTime ? report.lifetime : report.last30
        let groups = HistorySectionGroup.groups(for: report)
        // The chart and the first provider should not have to wait for every
        // model row in the report to mount, especially when switching ranges.
        LazyVStack(spacing: density.sectionSpacing) {
            ForEach(groups) { group in
                HistoryProviderCard(
                    section: group.section, accounts: group.accounts, periodCost: total.cost, density: density,
                    range: report.range, periodCostIsIncomplete: total.hasIncompleteCost, periodTitle: periodTitle,
                    trend: trend?(group.id), onModel: onModel
                )
            }
            if groups.contains(where: \.section.hasIncompleteCost) {
                Text("≥ means some usage couldn’t be priced.")
                    .font(.system(size: density.supportingPointSize - 2))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

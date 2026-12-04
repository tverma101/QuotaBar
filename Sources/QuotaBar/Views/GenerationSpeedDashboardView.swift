import SwiftUI

struct GenerationSpeedDashboardView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage("quotabar.tps.period") private var period = GenerationSpeedPeriod.today
    @State private var report: GenerationSpeedReport?
    @State private var scanID = 0
    @State private var isLoading = true
    @State private var didFail = false

    var body: some View {
        PopoverScrollView {
            VStack(alignment: .leading, spacing: 10) {
                PeriodSegmentedControl(periods: GenerationSpeedPeriod.allCases, selection: $period) {
                    $0.rawValue
                }

                GenerationSpeedResults(report: report, period: period, isLoading: isLoading)

                if didFail || report?.customUnavailable == true {
                    Text(didFail
                        ? (report == nil ? "Couldn’t read local timing." : "Refresh failed. Showing the previous results.")
                        : "Couldn’t read custom provider timing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text(isLoading ? "Reading Local Timing…" : "Recorded Output Speed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        scanID += 1
                    } label: {
                        Label("Refresh TPS", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(isLoading)
                }
                .padding(.horizontal, 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: ScanTrigger(isActive: layout.screen == .generationSpeed, id: scanID)) {
            if layout.screen == .generationSpeed { await reload() }
        }
    }

    private struct ScanTrigger: Hashable {
        var isActive: Bool
        var id: Int
    }

    private func reload() async {
        isLoading = true
        defer {
            if !Task.isCancelled { isLoading = false }
        }
        do {
            let updated = try await GenerationSpeedScanner(codexHomes: container.codexAccounts.registeredHomes).scan()
            try Task.checkCancellation()
            for source in GenerationSpeedSource.allCases where updated[source].issue == .unavailable {
                AppLog.error(.refresh, "\(source.rawValue) TPS timing could not be read completely")
            }
            report = updated
            didFail = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            AppLog.error(.refresh, "Could not read local TPS: \(error)")
            didFail = true
        }
    }
}

struct GenerationSpeedResults: View {
    let report: GenerationSpeedReport?
    let period: GenerationSpeedPeriod
    var isLoading = false

    private enum Expansion {
        case automatic
        case collapsed
        case provider(GenerationSpeedReport.Section.ID)
    }

    @State private var expansion = Expansion.automatic

    var body: some View {
        let sections = GenerationSpeedReport.sections(for: report)
        let expanded = expandedSection(in: sections)
        VStack(spacing: 0) {
            ForEach(sections) { section in
                if section.id != .standard(.claude) {
                    Divider().padding(.leading, 40)
                }

                let reading = section.reading
                let hasModels = reading?.hasModels(for: period) == true
                let isExpanded = expanded == section.id && hasModels
                providerRow(section, hasModels: hasModels, isExpanded: isExpanded)
                if isExpanded, let reading {
                    modelRows(reading.models(for: period))
                        .transition(.opacity)
                }
            }
        }
        .cardSurface()
        .animation(.easeOut(duration: 0.16), value: period)
    }

    private func expandedSection(in sections: [GenerationSpeedReport.Section]) -> GenerationSpeedReport.Section.ID? {
        switch expansion {
        case .collapsed:
            nil
        case .provider(let id):
            id
        case .automatic:
            sections.first { $0.reading?.hasAttributedModels(for: period) == true }?.id
                ?? sections.first { $0.reading?.hasModels(for: period) == true }?.id
        }
    }

    @ViewBuilder
    private func providerRow(
        _ section: GenerationSpeedReport.Section,
        hasModels: Bool,
        isExpanded: Bool
    ) -> some View {
        let reading = section.reading
        let totals = reading?.totals(for: period)
        let content = HStack(spacing: 8) {
            providerIcon(section.id)
                .frame(width: 17, height: 17)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(section.title).lineLimit(1)
                    .font(.system(size: 12, weight: .semibold))
                Text(status(reading, samples: totals?.samples ?? 0))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            rateValue(totals?.rate, headline: true)
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 8)
                .opacity(hasModels ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 13)
        .frame(height: 46)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)

        if hasModels {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expansion = isExpanded ? .collapsed : .provider(section.id)
                }
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityHint(isExpanded ? "Hides model speeds" : "Shows model speeds")
        } else {
            content
        }
    }

    private func modelRows(_ models: [GenerationSpeedReading.Model]) -> some View {
        VStack(spacing: 0) {
            ForEach(models) { model in
                Divider().opacity(0.5)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.name)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Text(model.isRequested
                             ? "\(responseCount(model.totals.samples)) · Requested Model"
                             : responseCount(model.totals.samples))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 2)
                    rateValue(model.totals.rate, headline: false)
                }
                .padding(.vertical, 7)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.leading, 40)
        .padding(.trailing, 29)
    }

    @ViewBuilder
    private func rateValue(_ rate: Double?, headline: Bool) -> some View {
        if let rate {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                rateLabel(rate)
                    .font(.system(size: headline ? 19 : 13, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("tok/s")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        } else {
            Text("—")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func providerIcon(_ id: GenerationSpeedReport.Section.ID) -> some View {
        switch id {
        case .standard(.zcode), .custom:
            Image(systemName: "terminal")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.iconGray)
        case .standard(let source):
            ProviderIcon(source: .providerMark(source.rawValue.lowercased()), inset: 0.04)
        }
    }

    private func rateLabel(_ rate: Double) -> Text {
        if rate < 0.1 { return Text("<0.1") }
        return Text(rate, format: .number.precision(.fractionLength(1)))
    }

    private func responseCount(_ samples: Int) -> String {
        samples == 1 ? "1 Response" : "\(samples) Responses"
    }

    private func status(_ reading: GenerationSpeedReading?, samples: Int) -> String {
        switch reading?.issue {
        case .unsupported: "Timing Unavailable"
        case .unavailable: samples == 0 ? "Couldn’t Read Timing" : "\(samples) Timed · Partial"
        case nil:
            if samples > 0 { responseCount(samples) }
            else if reading == nil { isLoading ? "" : "Timing Unavailable" }
            else { "No Timed Responses" }
        }
    }
}

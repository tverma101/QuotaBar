import SwiftUI

struct GenerationSpeedDashboardView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage("quotabar.tps.period") private var period = GenerationSpeedPeriod.today
    @AppStorage(GenerationSpeedStore.visitedKey) private var visited = false
    @State private var scanID = 0
    /// The refresh request already answered; a newer `scanID` forces a scan past the kept report.
    @State private var answeredScanID = 0
    private let store = GenerationSpeedStore.shared

    private var report: GenerationSpeedReport? { store.report }
    private var didFail: Bool { store.didFail }
    /// Before the first report arrives, an empty screen is still loading.
    private var isLoading: Bool { store.isLoading || (store.report == nil && !store.didFail) }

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
            guard layout.screen == .generationSpeed else { return }
            visited = true
            let homes = container.codexAccounts.registeredHomes
            let force = scanID != answeredScanID
            answeredScanID = scanID
            await store.load(force: force) {
                try await GenerationSpeedScanner(codexHomes: homes, includePoints: true).scan()
            }
        }
    }

    /// Reads Token Speed in the background when the popover opens, for people who have used it, so
    /// switching to the screen shows a ready report. The store skips this while its report is fresh.
    static func readAhead(codexHomes: [String]) {
        GenerationSpeedStore.shared.readAhead {
            try await GenerationSpeedScanner(codexHomes: codexHomes, includePoints: true).scan()
        }
    }

    private struct ScanTrigger: Hashable {
        var isActive: Bool
        var id: Int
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
                let hasDetails = reading?.hasModels(for: period) == true ||
                    (reading?.points?.isEmpty == false && (reading?.totals(for: period).samples ?? 0) > 0)
                let isExpanded = expanded == section.id && hasDetails
                providerRow(section, hasDetails: hasDetails, isExpanded: isExpanded)
                if isExpanded, let reading {
                    let analytics = GenerationSpeedAnalytics(reading: reading, period: period, now: report?.scannedAt ?? Date())
                    speedDetails(analytics)
                    modelRows(analytics.models)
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
        hasDetails: Bool,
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
                if let streaming = reading?.streaming(for: period) {
                    // Freebuff times whole calls, prompt reading included; this separates it out.
                    Text("Writing ≈\(Int(streaming.tokensPerSecond.rounded())) tok/s (Est.)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            rateValue(totals?.rate, headline: true)
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 8)
                .opacity(hasDetails ? 1 : 0)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 6)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)

        if hasDetails {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expansion = isExpanded ? .collapsed : .provider(section.id)
                }
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityHint(isExpanded ? "Hides speed details" : "Shows speed details")
        } else {
            content
        }
    }

    private func speedDetails(_ analytics: GenerationSpeedAnalytics) -> some View {
        let maxRate = analytics.trend.compactMap(\.rate).max() ?? 0
        return VStack(alignment: .leading, spacing: 5) {
            if let distribution = analytics.distribution {
                let median = distribution.median.formatted(.number.precision(.fractionLength(1)))
                let p90 = distribution.p90.formatted(.number.precision(.fractionLength(1)))
                Text("Median \(median) · P90 \(p90) tok/s")
                    .accessibilityLabel("Median \(median) tokens per second, 90th percentile \(p90) tokens per second")
            }
            if let change = analytics.change {
                Text("\(change, format: .percent.precision(.fractionLength(0))) From Prior Period")
            }
            if maxRate > 0 {
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(analytics.trend) { slot in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(slot.rate == nil ? Color.secondary.opacity(0.2) : Color.accentColor)
                            .frame(height: max(2, CGFloat((slot.rate ?? 0) / maxRate) * 19))
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel(slot.id.formatted())
                            .accessibilityValue(slot.rate.map { "\($0.formatted(.number.precision(.fractionLength(1)))) tok/s" } ?? "No Timed Responses")
                    }
                }
                .frame(height: 20, alignment: .bottom)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Response Speed Trend")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.leading, 40)
        .padding(.trailing, 29)
        .padding(.bottom, 5)
    }

    private func modelRows(_ models: [GenerationSpeedAnalytics.Model]) -> some View {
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
                        if let distribution = model.distribution {
                            Text("Median \(distribution.median, format: .number.precision(.fractionLength(1))) tok/s")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 2)
                    rateValue(model.rate, headline: false)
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
        case .standard(.zcode), .standard(.pi), .custom:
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

import SwiftUI

/// The Token Speed screen: output tokens per second from the timing local tools already record.
/// ← and → step the period (handled by the popover's key monitor); ⌘R rescans from the top bar.
struct GenerationSpeedDashboardView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage(GenerationSpeedPeriod.storageKey) private var period = GenerationSpeedPeriod.today
    @State private var highlighted: GenerationSpeedReport.Section.ID?
    @State private var handledRefreshRequest = 0
    private let store = GenerationSpeedStore.shared

    var body: some View {
        ScrollViewReader { proxy in
            PopoverScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    PeriodSegmentedControl(periods: GenerationSpeedPeriod.allCases, selection: $period) {
                        $0.rawValue
                    }

                    GenerationSpeedResults(
                        report: store.report,
                        period: period,
                        isLoading: store.isLoading,
                        highlighted: highlighted,
                        onSelect: { focus($0, proxy: proxy) }
                    )

                    if store.didFail || store.report?.customUnavailable == true {
                        Text(store.didFail
                            ? (store.report == nil ? "Couldn’t read local timing." : "Refresh failed. Showing the previous results.")
                            : "Couldn’t read custom provider timing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.easeOut(duration: 0.16), value: period)
            }
            .task(id: ScanTrigger(isActive: layout.screen == .generationSpeed, request: store.refreshRequest)) {
                guard layout.screen == .generationSpeed else { return }
                UserDefaults.standard.set(true, forKey: GenerationSpeedStore.visitedKey)
                let force = store.refreshRequest != handledRefreshRequest
                handledRefreshRequest = store.refreshRequest
                let homes = container.codexAccounts.registeredHomes
                await store.load(force: force) {
                    try await GenerationSpeedScanner(codexHomes: homes).scan()
                }
                if let section = store.focusedSection, !Task.isCancelled { focus(section, proxy: proxy) }
            }
            .onChange(of: store.focusedSection) { _, section in
                if let section, store.report != nil { focus(section, proxy: proxy) }
            }
        }
    }

    /// Reads Token Speed in the background when the popover opens, for people who have used it, so
    /// switching to the screen shows a ready report. The store skips this while its report is fresh.
    static func readAhead(codexHomes: [String], defaults: UserDefaults = .standard) {
        GenerationSpeedStore.shared.readAhead(defaults: defaults) {
            try await GenerationSpeedScanner(codexHomes: codexHomes).scan()
        }
    }

    private struct ScanTrigger: Hashable {
        var isActive: Bool
        var request: Int
    }

    /// Scrolls a source's card into view and outlines it briefly.
    private func focus(_ section: GenerationSpeedReport.Section.ID, proxy: ScrollViewProxy) {
        store.focusedSection = nil
        withAnimation(Motion.spring) {
            proxy.scrollTo(section, anchor: .top)
            highlighted = section
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if highlighted == section { highlighted = nil }
        }
    }
}

struct GenerationSpeedResults: View {
    let report: GenerationSpeedReport?
    let period: GenerationSpeedPeriod
    var isLoading = false
    var highlighted: GenerationSpeedReport.Section.ID?
    var onSelect: (GenerationSpeedReport.Section.ID) -> Void = { _ in }
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    private struct Entry: Identifiable {
        let section: GenerationSpeedReport.Section
        let analytics: GenerationSpeedAnalytics?
        var id: GenerationSpeedReport.Section.ID { section.id }
    }

    var body: some View {
        let now = report?.scannedAt ?? Date()
        let entries = GenerationSpeedReport.sections(for: report).map { section in
            Entry(section: section, analytics: section.reading.map {
                GenerationSpeedAnalytics(reading: $0, period: period, now: now)
            })
        }
        let active = entries.filter { $0.analytics?.hasResponses == true }
        let quiet = entries.filter { $0.analytics?.hasResponses != true }
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            if report == nil {
                placeholder
            } else if active.isEmpty {
                emptyState
            } else if active.filter({ $0.analytics?.rate != nil }).count > 1 {
                GenerationSpeedComparisonCard(
                    rows: active.compactMap { entry in entry.analytics?.rate.map { (entry.section, $0) } },
                    density: density,
                    onSelect: onSelect
                )
            }
            ForEach(active) { entry in
                if let analytics = entry.analytics {
                    GenerationSpeedProviderCard(
                        section: entry.section,
                        analytics: analytics,
                        period: period,
                        isHighlighted: highlighted == entry.id,
                        density: density
                    )
                    .id(entry.id)
                }
            }
            if report != nil, !quiet.isEmpty {
                quietSources(quiet)
            }
            if !active.isEmpty {
                Text("Output tokens per second, weighted by response length. Each tool times responses differently, so compare models within a tool. Not a benchmark.")
                    .font(.system(size: density.supportingPointSize - 1))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    private var placeholder: some View {
        HStack(spacing: 8) {
            if isLoading { MotionAwareProgressView(controlSize: .small) }
            Text(isLoading ? "Reading Local Timing…" : "Timing Unavailable")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .cardSurface()
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "speedometer")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.tertiary)
            Text("No Timed Responses")
                .font(.system(size: density.headerPointSize, weight: .semibold))
            Text("Responses from Claude Code, Codex, Antigravity, Freebuff, OpenCode, Pi, or ZCode appear here once they finish in this period.")
                .font(.system(size: density.supportingPointSize))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 14)
        .cardSurface()
    }

    /// Sources with nothing timed in this period, each with why.
    private func quietSources(_ entries: [Entry]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(entries) { entry in
                HStack(spacing: 8) {
                    GenerationSpeedSourceIcon(section: entry.section)
                        .frame(width: 14, height: 14)
                        .opacity(0.7)
                    Text(entry.section.title)
                        .font(.system(size: density.supportingPointSize))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(status(entry.section.reading))
                        .font(.system(size: density.supportingPointSize - 1))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    private func status(_ reading: GenerationSpeedReading?) -> String {
        switch reading?.issue {
        case .unsupported: "Timing Unavailable"
        case .unavailable: "Couldn’t Read Timing"
        case nil: reading?.week.samples ?? 0 > 0 ? "None This Period" : "No Timed Responses"
        }
    }
}

/// Every source with a rate on one scale, fastest first. Tapping a row jumps to that source's card.
private struct GenerationSpeedComparisonCard: View {
    let rows: [(GenerationSpeedReport.Section, Double)]
    let density: DensitySetting
    let onSelect: (GenerationSpeedReport.Section.ID) -> Void

    var body: some View {
        let ranked = rows.sorted { $0.1 > $1.1 }
        let peak = ranked.first?.1 ?? 0
        VStack(alignment: .leading, spacing: 8) {
            Text("At a Glance")
                .microLabel()
                .accessibilityAddTraits(.isHeader)
            ForEach(ranked, id: \.0.id) { section, rate in
                Button { onSelect(section.id) } label: {
                    HStack(spacing: 8) {
                        GenerationSpeedSourceIcon(section: section)
                            .frame(width: 14, height: 14)
                        Text(section.title)
                            .font(.system(size: density.supportingPointSize))
                            .lineLimit(1)
                            .frame(width: 78, alignment: .leading)
                        GeometryReader { proxy in
                            Capsule().fill(.quaternary)
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(Theme.activityMark)
                                        .frame(width: max(4, proxy.size.width * rate / max(peak, 1)))
                                }
                        }
                        .frame(height: 6)
                        Text(GenerationSpeedFormat.rate(rate))
                            .font(.system(size: density.supportingPointSize, weight: .semibold))
                            .monospacedDigit()
                            .frame(minWidth: 70, alignment: .trailing)
                        Image(systemName: "chevron.forward")
                            .font(.system(size: density.supportingPointSize - 3, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(section.title), \(GenerationSpeedFormat.rate(rate))")
                .accessibilityHint("Shows \(section.title) details")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }
}

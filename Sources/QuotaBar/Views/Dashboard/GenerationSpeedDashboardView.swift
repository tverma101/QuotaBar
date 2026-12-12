import SwiftUI

/// The Token Speed screen: output tokens per second from the timing local tools already record.
/// ← and → step the period (handled by the popover's key monitor); ⌘R rescans local timing.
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
                    HStack(spacing: 8) {
                        PeriodSegmentedControl(periods: GenerationSpeedPeriod.allCases, selection: $period) {
                            $0.rawValue
                        }
                        GenerationSpeedRefreshButton()
                    }

                    GenerationSpeedResults(
                        report: store.report,
                        period: period,
                        isLoading: store.isLoading,
                        highlighted: highlighted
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
                    try await GenerationSpeedScanner(codexHomes: homes, includePoints: true).scan()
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
            try await GenerationSpeedScanner(codexHomes: codexHomes, includePoints: true).scan()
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
                Text("Rates use timed output tokens. Compare models that use the same timing source.")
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
            Text("Responses from Claude Code, Codex, Antigravity, Freebuff, Muse Code, OpenCode, Pi, or ZCode appear here once they finish in this period.")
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
        VStack(alignment: .leading, spacing: 9) {
            ForEach(entries) { entry in
                HStack(spacing: 8) {
                    GenerationSpeedSourceIcon(section: entry.section)
                        .frame(width: 14, height: 14)
                    Text(entry.section.title)
                        .font(.system(size: density.supportingPointSize + 0.5, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(status(entry.section.reading))
                        .font(.system(size: density.supportingPointSize - 0.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, 12)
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

/// Rescans Token Speed's timing history (⌘R), showing progress in place of the glyph.
private struct GenerationSpeedRefreshButton: View {
    private let store = GenerationSpeedStore.shared

    var body: some View {
        Button {
            store.requestRefresh()
        } label: {
            ZStack {
                if store.isLoading {
                    MotionAwareProgressView(controlSize: .mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
        .panelButtonStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .keyboardShortcut("r", modifiers: .command)
        .disabled(store.isLoading)
        .accessibilityLabel(store.isLoading ? "Reading Local Timing" : "Refresh Token Speed")
    }
}

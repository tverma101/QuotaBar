import SwiftUI

/// The Token Speed screen: output tokens per second from the timing local tools already record.
/// ← and → step the period (handled by the popover's key monitor); ⌘R rescans local timing.
struct GenerationSpeedDashboardView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage(GenerationSpeedPeriodSettings.slotKey) private var slotRaw = 0
    @AppStorage(GenerationSpeedPeriodSettings.key) private var settingsData = Data()
    @State private var highlighted: GenerationSpeedReport.Section.ID?
    @State private var editingSlot: GenerationSpeedPeriodSlot?
    private let store = GenerationSpeedStore.shared

    private var slot: GenerationSpeedPeriodSlot {
        GenerationSpeedPeriodSlot(rawValue: slotRaw) ?? .first
    }

    private var settings: GenerationSpeedPeriodSettings {
        (try? JSONDecoder().decode(GenerationSpeedPeriodSettings.self, from: settingsData))
            ?? GenerationSpeedPeriodSettings()
    }

    var body: some View {
        let orderedIDs = layout.presentedProviderIDs()
        let enabledIDs = Set(orderedIDs.filter { layout.isProviderEnabled($0) })
        let providers = orderedIDs.compactMap { layout.registry.provider(id: $0) }
        let enabledSources = Self.enabledSources(for: enabledIDs)
        let settings = self.settings
        let selection = settings[slot]
        let historyDays = settings.historyDays
        let sections = GenerationSpeedReport.visibleSections(
            for: store.report,
            providers: providers,
            enabledProviderIDs: enabledIDs
        )
        ScrollViewReader { proxy in
            PopoverScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        PeriodSegmentedControl(
                            periods: GenerationSpeedPeriodSlot.allCases,
                            selection: Binding(
                                get: { slot },
                                set: { slotRaw = $0.rawValue }
                            ),
                            onEdit: { editingSlot = $0 }
                        ) {
                            settings[$0].shortTitle
                        }
                        .popover(item: $editingSlot, arrowEdge: .top) { held in
                            PeriodPresetPopover(
                                selection: Binding(
                                    get: { self.settings[held] },
                                    set: { updated in
                                        var all = self.settings
                                        all[held] = updated
                                        settingsData = all.data()
                                    }
                                ),
                                dayRange: 1...GenerationSpeedPeriodSettings.maxDays
                            )
                        }
                        GenerationSpeedRefreshButton()
                    }

                    GenerationSpeedResults(
                        report: store.report,
                        selection: selection,
                        sections: sections,
                        analyticsCache: store.analyticsCache,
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
                .animation(.easeOut(duration: 0.16), value: selection)
            }
            .task(id: ScanTrigger(
                isActive: layout.screen == .generationSpeed,
                request: store.refreshRequest,
                sources: enabledSources,
                historyDays: historyDays
            )) {
                guard layout.screen == .generationSpeed else { return }
                GenerationSpeedPeriodSettings.migrateLegacySlot()
                UserDefaults.standard.set(true, forKey: GenerationSpeedStore.visitedKey)
                let homes = container.codexAccounts.registeredHomes
                let required = Set(enabledSources)
                await store.load(force: false, requiredSources: required, requiredDays: historyDays) {
                    try await GenerationSpeedScanner(
                        codexHomes: homes,
                        enabledSources: enabledSources,
                        historyDays: historyDays,
                        includePoints: true
                    ).scan()
                }
                guard let report = store.report, store.focusedProviderID != nil, !Task.isCancelled else { return }
                let loadedSections = GenerationSpeedReport.visibleSections(
                    for: report, providers: providers, enabledProviderIDs: enabledIDs
                )
                // Let SwiftUI commit newly-loaded LazyVStack cards before scrolling to one below the fold.
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled else { return }
                focus(in: loadedSections, proxy: proxy, selection: selection)
            }
            .onChange(of: store.focusedProviderID) { _, _ in
                guard store.report != nil else { return }
                focus(in: sections, proxy: proxy, selection: selection)
            }
        }
    }

    /// Reads Token Speed in the background when the popover opens, for people who have used it, so
    /// switching to the screen shows a ready report. The store skips this while its report is fresh.
    static func readAhead(
        codexHomes: [String],
        enabledProviderIDs: Set<String>,
        defaults: UserDefaults = .standard
    ) {
        let sources = enabledSources(for: enabledProviderIDs)
        let historyDays = GenerationSpeedPeriodSettings.load(defaults).historyDays
        GenerationSpeedStore.shared.readAhead(
            defaults: defaults,
            requiredSources: Set(sources),
            requiredDays: historyDays
        ) {
            try await GenerationSpeedScanner(
                codexHomes: codexHomes,
                enabledSources: sources,
                historyDays: historyDays,
                includePoints: true,
                inBackground: true
            ).scan()
        }
    }

    /// Returns the source keys to scan for enabled providers, plus `pi` only when its local
    /// session directory exists on disk.
    static func enabledSources(
        for enabledProviderIDs: Set<String>,
        environment: EnvironmentReading = QuotaBarEnvironmentReader(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        let piDir = PiPaths.sessionsDirectory(environment: environment, homeDirectory: homeDirectory)
        var isDir: ObjCBool = false
        let includePi = FileManager.default.fileExists(atPath: piDir.path, isDirectory: &isDir) && isDir.boolValue
        return GenerationSpeedReport.enabledSourceKeys(for: enabledProviderIDs, includePi: includePi)
    }

    private struct ScanTrigger: Hashable {
        var isActive: Bool
        var request: Int
        var sources: [String]
        var historyDays: Int
    }

    /// Prefer the provider's section with timing in the selected period when it also has a quiet section.
    private func focus(
        in sections: [GenerationSpeedReport.Section],
        proxy: ScrollViewProxy,
        selection: SpendPeriodSettings.Selection
    ) {
        guard let providerID = store.focusedProviderID else { return }
        let matches = sections.filter { $0.dashboardProviderID == providerID }
        let timedSection = matches.first {
            guard let reading = $0.reading else { return false }
            return selection.hasSamples(in: reading, now: store.report?.scannedAt ?? Date())
        }
        guard let section = (timedSection ?? matches.first)?.id else { return }
        store.focusedProviderID = nil
        withAnimation(Motion.spring) {
            if timedSection == nil {
                proxy.scrollTo(GenerationSpeedResults.otherProvidersID, anchor: .top)
            } else {
                proxy.scrollTo(section, anchor: .top)
            }
            highlighted = section
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if highlighted == section { highlighted = nil }
        }
    }
}

struct GenerationSpeedResults: View {
    static let otherProvidersID = "token-speed-other-providers"

    private struct TimedSection: Identifiable {
        let section: GenerationSpeedReport.Section
        let reading: GenerationSpeedReading
        var id: GenerationSpeedReport.Section.ID { section.id }
    }

    let report: GenerationSpeedReport?
    let selection: SpendPeriodSettings.Selection
    var sections: [GenerationSpeedReport.Section]?
    var analyticsCache = GenerationSpeedAnalyticsCache()
    var isLoading = false
    var highlighted: GenerationSpeedReport.Section.ID?
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @State private var showsOtherProviders = false

    var body: some View {
        let now = report?.scannedAt ?? Date()
        let resolvedSections = sections ?? GenerationSpeedReport.sections(for: report)
        let active = resolvedSections.compactMap { section -> TimedSection? in
            guard let reading = section.reading, selection.hasSamples(in: reading, now: now) else { return nil }
            return TimedSection(section: section, reading: reading)
        }
        let activeIDs = Set(active.map(\.id))
        let quiet = resolvedSections.filter { !activeIDs.contains($0.id) }
        LazyVStack(alignment: .leading, spacing: density.sectionSpacing) {
            if report == nil {
                placeholder
            } else if active.isEmpty {
                emptyState(for: resolvedSections)
            }
            ForEach(active) { timed in
                GenerationSpeedTimedCard(
                    section: timed.section,
                    reading: timed.reading,
                    selection: selection,
                    now: now,
                    analyticsCache: analyticsCache,
                    isHighlighted: highlighted == timed.id,
                    density: density
                )
                .id(timed.id)
            }
            if report != nil, !quiet.isEmpty {
                quietSources(quiet)
                    .id(Self.otherProvidersID)
            }
        }
        .onChange(of: highlighted, initial: true) { _, id in
            if let id, quiet.contains(where: { $0.id == id }) {
                showsOtherProviders = true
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

    private func emptyState(for sections: [GenerationSpeedReport.Section]) -> some View {
        let description = sections.isEmpty
            ? "Timed responses from local tools appear here once they finish in this period."
            : "Timed responses from your enabled providers appear here once they finish in this period."
        return VStack(spacing: 6) {
            Image(systemName: "speedometer")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.tertiary)
            Text("No Timed Responses")
                .font(.system(size: density.headerPointSize, weight: .semibold))
            Text(description)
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
    private func quietSources(_ sections: [GenerationSpeedReport.Section]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                showsOtherProviders.toggle()
            } label: {
                HStack {
                    Text("Other Providers")
                        .font(.system(size: density.supportingPointSize, weight: .medium))
                    Spacer()
                    Image(systemName: showsOtherProviders ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showsOtherProviders ? "Hide Other Providers" : "Show Other Providers")

            if showsOtherProviders {
                ForEach(sections) { section in
                    HStack(spacing: 8) {
                        GenerationSpeedSourceIcon(section: section)
                            .frame(width: 14, height: 14)
                        Text(section.title)
                            .font(.system(size: density.supportingPointSize + 0.5, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(status(section))
                            .font(.system(size: density.supportingPointSize - 0.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .id(section.id)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ section: GenerationSpeedReport.Section) -> String {
        if case .provider = section.id { return "Receipts Required" }
        return switch section.reading?.issue {
        case .unsupported: "Timing Unavailable"
        case .unavailable: "Couldn’t Read Timing"
        case nil: section.reading?.hasAnySamples == true ? "None This Period" : "No Timed Responses"
        }
    }
}

/// Keep the model and curve analysis inside the lazy card's body.
private struct GenerationSpeedTimedCard: View {
    let section: GenerationSpeedReport.Section
    let reading: GenerationSpeedReading
    let selection: SpendPeriodSettings.Selection
    let now: Date
    let analyticsCache: GenerationSpeedAnalyticsCache
    let isHighlighted: Bool
    let density: DensitySetting

    var body: some View {
        GenerationSpeedProviderCard(
            section: section,
            analytics: analyticsCache.analytics(for: section.id, reading: reading, selection: selection, now: now),
            selection: selection,
            isHighlighted: isHighlighted,
            density: density
        )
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

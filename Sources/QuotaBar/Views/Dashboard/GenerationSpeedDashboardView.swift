import SwiftUI

/// The Token Speed screen: output tokens per second from the timing local tools already record.
/// ← and → step the period (handled by the popover's key monitor); ⌘R rescans local timing.
struct GenerationSpeedDashboardView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @AppStorage(GenerationSpeedPeriodSettings.slotKey) private var slotRaw = 0
    @AppStorage(GenerationSpeedPeriodSettings.key) private var settingsData = Data()
    @State private var highlighted: GenerationSpeedReport.Section.ID?
    @State private var handledRefreshRequest = 0
    @State private var editingSlot: GenerationSpeedPeriodSlot?
    @State private var analyticsCache = AnalyticsCache()
    private let store = GenerationSpeedStore.shared

    private var slot: GenerationSpeedPeriodSlot {
        GenerationSpeedPeriodSlot(rawValue: slotRaw) ?? .first
    }

    private var settings: GenerationSpeedPeriodSettings {
        (try? JSONDecoder().decode(GenerationSpeedPeriodSettings.self, from: settingsData))
            ?? GenerationSpeedPeriodSettings()
    }

    private var selection: SpendPeriodSettings.Selection { settings[slot] }

    var body: some View {
        let orderedIDs = layout.orderedProviderIDs()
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
        let analyticsByID = cachedAnalytics(for: sections, report: store.report, selection: selection)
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
                            onHold: { editingSlot = $0 }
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
                        analyticsByID: analyticsByID,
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
                let force = store.refreshRequest != handledRefreshRequest
                handledRefreshRequest = store.refreshRequest
                let homes = container.codexAccounts.registeredHomes
                let required = Set(enabledSources)
                await store.load(force: force, requiredSources: required, requiredDays: historyDays) {
                    try await GenerationSpeedScanner(
                        codexHomes: homes,
                        enabledSources: enabledSources,
                        historyDays: historyDays,
                        includePoints: true
                    ).scan()
                }
                guard let report = store.report, !Task.isCancelled else { return }
                let loadedSections = GenerationSpeedReport.visibleSections(
                    for: report, providers: providers, enabledProviderIDs: enabledIDs
                )
                focus(in: loadedSections, proxy: proxy, selection: selection)
            }
            .onChange(of: store.focusedProviderID) { _, _ in
                focus(in: sections, proxy: proxy, selection: selection)
            }
            .onChange(of: AnalyticsCacheKey(
                scannedAt: store.report?.scannedAt,
                selection: selection,
                sectionIDs: sections.map(\.id)
            ), initial: true) { _, key in
                analyticsCache.update(key: key, sections: sections, now: store.report?.scannedAt ?? Date())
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

    private func cachedAnalytics(
        for sections: [GenerationSpeedReport.Section],
        report: GenerationSpeedReport?,
        selection: SpendPeriodSettings.Selection
    ) -> [GenerationSpeedReport.Section.ID: GenerationSpeedAnalytics] {
        let key = AnalyticsCacheKey(
            scannedAt: report?.scannedAt,
            selection: selection,
            sectionIDs: sections.map(\.id)
        )
        if analyticsCache.key == key { return analyticsCache.values }
        return AnalyticsCache.compute(sections: sections, selection: selection, now: report?.scannedAt ?? Date())
    }

    private struct AnalyticsCacheKey: Equatable {
        var scannedAt: Date?
        var selection: SpendPeriodSettings.Selection
        var sectionIDs: [GenerationSpeedReport.Section.ID]
    }

    private struct AnalyticsCache {
        var key: AnalyticsCacheKey?
        var values: [GenerationSpeedReport.Section.ID: GenerationSpeedAnalytics] = [:]

        mutating func update(key: AnalyticsCacheKey, sections: [GenerationSpeedReport.Section], now: Date) {
            guard self.key != key else { return }
            self.key = key
            values = Self.compute(sections: sections, selection: key.selection, now: now)
        }

        static func compute(
            sections: [GenerationSpeedReport.Section],
            selection: SpendPeriodSettings.Selection,
            now: Date
        ) -> [GenerationSpeedReport.Section.ID: GenerationSpeedAnalytics] {
            var map: [GenerationSpeedReport.Section.ID: GenerationSpeedAnalytics] = [:]
            map.reserveCapacity(sections.count)
            for section in sections {
                if let reading = section.reading {
                    map[section.id] = GenerationSpeedAnalytics(reading: reading, selection: selection, now: now)
                }
            }
            return map
        }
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
        guard let section = (matches.first {
            guard let reading = $0.reading else { return false }
            return selection.hasSamples(in: reading, now: store.report?.scannedAt ?? Date())
        } ?? matches.first)?.id else { return }
        store.focusedProviderID = nil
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
    let selection: SpendPeriodSettings.Selection
    var sections: [GenerationSpeedReport.Section]?
    var analyticsByID: [GenerationSpeedReport.Section.ID: GenerationSpeedAnalytics]?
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
        let resolvedSections = sections ?? GenerationSpeedReport.sections(for: report)
        let entries = resolvedSections.map { section in
            Entry(
                section: section,
                analytics: analyticsByID?[section.id] ?? section.reading.map {
                    GenerationSpeedAnalytics(reading: $0, selection: selection, now: now)
                }
            )
        }
        let active = entries.filter { $0.analytics?.hasResponses == true }
        let quiet = entries.filter { $0.analytics?.hasResponses != true }
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            if report == nil {
                placeholder
            } else if active.isEmpty {
                emptyState(for: resolvedSections)
            }
            ForEach(active) { entry in
                if let analytics = entry.analytics {
                    GenerationSpeedProviderCard(
                        section: entry.section,
                        analytics: analytics,
                        selection: selection,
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
                Text("Rates use timed output tokens. Speeds marked incl. wait count waiting too, so they read lower.")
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
                    Text(status(entry.section))
                        .font(.system(size: density.supportingPointSize - 0.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                .id(entry.id)
            }
        }
        .padding(.horizontal, WidgetRowView.horizontalInset)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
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

import SwiftUI

/// The dashboard display: one inset group per provider (System Settings style). A provider's icon + name
/// sits above a rounded container holding its metric rows, so heterogeneous metric sets read as belonging
/// to their provider. Rows are the shared `WidgetRowView`, fed by the same `WidgetDataStore` the menu bar
/// uses.
///
/// Reordering works here directly (no Customize needed): drag any metric row to reorder it within its
/// provider, or drag a provider's header line to reorder whole providers. Customize stays the discoverable,
/// obvious place to do the same plus toggle metrics on/off. Both surfaces use the same local gesture/geometry
/// helper so they work inside the menu-bar popover without a system drag/drop session.
struct WidgetGroupedListView: View {
    let groups: [ProviderGroup]
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?

    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @State private var frameStore = ReorderFrameStore()
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(CodexAccountPool.settingKey) private var combinesCodexAccounts = true

    var body: some View {
        // Names for every discovered provider — including sibling cards the filter below hides —
        // so pooled account legends can label accounts whose own sections never render.
        let displayNames = Dictionary(groups.map { ($0.provider.id, $0.provider.displayName) },
                                      uniquingKeysWith: { first, _ in first })
        // Pool only enabled Codex cards: a turned-off account's frozen meters must not render as
        // live pooled accounts. It keeps its own standalone section instead.
        let codexPool = CodexAccountPool.poolIDs(
            in: groups.filter { layout.isProviderEnabled($0.provider.id) }.map(\.provider.id),
            enabled: combinesCodexAccounts
        )
        let pooledSiblingIDs = Set(codexPool.dropFirst())
        let claudeGroups = groups.filter { ProviderAccountID.family(of: $0.id) == "claude" }
        let claudeHost = ProviderUsageVisibility.claudeCombinedHistoryHost(
            claudeGroups: claudeGroups,
            isProviderEnabled: layout.isProviderEnabled,
            isHistoryOnly: { dataStore.isClaudeHistoryOnly(providerID: $0) },
            hasVisibleHistoryRow: { group in
                group.hasVisibleRow { widget in
                    guard let descriptor = layout.descriptor(for: widget) else { return false }
                    return descriptor.isSpendTile || descriptor.historyResource != nil
                }
            }
        )
        let host = claudeHost.host
        let extraHistoryIDs = claudeHost.extraHistoryIDs
        LazyVStack(alignment: .leading, spacing: density.sectionSpacing) {
            ForEach(groups.filter { !pooledSiblingIDs.contains($0.id) && !extraHistoryIDs.contains($0.id) }) { group in
                ProviderSectionView(
                    group: group,
                    providerDisplayNames: displayNames,
                    codexPoolIDs: group.provider.id == codexPool.first ? codexPool : [],
                    additionalClaudeHistoryIDs: group.id == host?.id ? extraHistoryIDs : [],
                    reorderSpaceName: reorderSpaceName,
                    reorderLift: $reorderLift,
                    frameStore: frameStore
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .reorderContent(in: reorderSpaceName, frameStore: frameStore)
        .animation(Motion.spring, value: groups.map(\.provider.id))
    }
}

/// One provider's dashboard section: the icon + name header over the rounded metric card. Kept as
/// its own view because it owns two pieces of fast-flipping pointer state — the section hover that
/// reveals the header's copy button, and the id of the metric row being dragged. When that state
/// lived on the whole list, every hover crossing re-evaluated every provider's rows; scoped here it
/// invalidates only this one section.
struct ProviderSectionView: View {
    @Environment(ProviderEnablementStore.self) private var enablement
    @Environment(LayoutStore.self) var layout
    @Environment(WidgetDataStore.self) var dataStore
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    let group: ProviderGroup
    var providerDisplayNames: [String: String] = [:]
    var codexPoolIDs: [String] = []
    var additionalClaudeHistoryIDs: [String] = []
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var activeMetricID: String?
    @State private var isPoolExpanded = true
    @State private var isProviderQuotaPoolExpanded = true

    var body: some View {
        // Resolve first, then decide. The old path asked `hasVisibleRow(keeping:)` and then resolved
        // the same rows again, so the first visible row could build `WidgetData` three times during
        // the panel's initial mount. One resolution now drives both the visibility decision and the
        // rendered card.
        //
        // Snapshot and spinner come from the provider's own projection slot, requested only now that
        // SwiftUI has mounted this lazy section — so the backend load happens as the card nears view,
        // and another provider's snapshot or refresh-state change never reaches this section's rows.
        let providerID = group.provider.id
        let isProviderOn = layout.isProviderEnabled(providerID)
        let projection = dataStore.dashboardSnapshot(for: providerID)
        let snapshot = projection.value
        let pooledCodex = codexPoolIDs.isEmpty ? [] : CodexAccountPool.accounts(
            poolIDs: codexPoolIDs, displayNames: providerDisplayNames, dataStore: dataStore,
            isMetricEnabled: layout.isMetricEnabled)
        // Codex sign-in state is live-only. A turned-off card kept visible by Show Turned-Off
        // Providers must not nag to re-authenticate or claim a live error from its frozen snapshot.
        let codexLiveError = isProviderOn && ProviderAccountID.family(of: providerID) == "codex"
            ? dataStore.codexLiveQuotaError(for: providerID)
            : nil
        let isStandaloneCodex = codexPoolIDs.isEmpty && ProviderAccountID.family(of: providerID) == "codex"
        let codexRequiresBrowser = isProviderOn && isStandaloneCodex
            && codexLiveError == nil && CodexReloginRunner.needsSignIn(snapshot)
        let codexHome = isProviderOn && isStandaloneCodex ? dataStore.codexReloginHome(for: providerID) : nil
        let codexHasActivity = codexHome.map { CodexReloginRunner.shared.hasActivity(home: $0) } ?? false
        let codexNotice = codexLiveError ?? snapshot?.warning
            ?? (isProviderOn ? (codexHasActivity ? "Checking the Codex sign-in." : "Sign in to restore Codex limits.") : "")
        let needsCodexSignIn = isProviderOn && isStandaloneCodex
            && (codexRequiresBrowser || codexLiveError != nil || snapshot?.warning != nil || codexHasActivity)
        let combinedHistory = combinedDashboardHistory(host: snapshot)
        let refreshing = projection.isRefreshing
        let staleness = dataStore.stalenessHint(from: snapshot)
        #if QUOTABAR_LOCAL_PROVIDERS
        let accountQuotas = snapshot?.accountQuotas ?? []
        #else
        let accountQuotas: [ProviderAccountQuota] = []
        #endif
        let accountWindows = accountQuotas.isEmpty ? [] : dataStore.accountQuotaWindows(for: providerID)
        let resolved = resolveRows(
            in: projection, isPoolingCodex: !pooledCodex.isEmpty,
            pooledMeterLabels: Set(accountWindows.map(\.meterLabel)), history: combinedHistory
        )
        let requestsKeychainAccess = isProviderOn && providerID == "cursor" && dataStore.grokBuildNeedsKeychainAccess
        let showSection = ProviderSectionVisibility.shouldRender(
            hasVisibleMetric: resolved.hasVisibleRow || !pooledCodex.isEmpty || needsCodexSignIn || !accountQuotas.isEmpty,
            hasPlan: snapshot?.plan != nil,
            isRefreshing: refreshing,
            hasStaleness: staleness != nil,
            hasRecoveryAction: requestsKeychainAccess
        )
        if showSection {
            // A pooled card covers several accounts, so one account's plan would mislabel it.
            sectionBody(resolved, plan: codexPoolIDs.isEmpty ? snapshot?.plan : nil, refreshing: refreshing, staleness: staleness,
                        pooledCodex: pooledCodex, needsCodexSignIn: needsCodexSignIn, codexRequiresBrowser: codexRequiresBrowser, codexNotice: codexNotice,
                        accountQuotas: accountQuotas, accountWindows: accountWindows,
                        requestsKeychainAccess: requestsKeychainAccess)
        }
    }

    private func sectionBody(
        _ resolved: ResolvedCard,
        plan: String?,
        refreshing: Bool,
        staleness: StalenessHint?,
        pooledCodex: [PooledAccountQuota],
        needsCodexSignIn: Bool,
        codexRequiresBrowser: Bool,
        codexNotice: String,
        accountQuotas: [ProviderAccountQuota],
        accountWindows: [ProviderAccountQuotaWindow],
        requestsKeychainAccess: Bool
    ) -> some View {
        // The header sits inside the card, so the card renders even when only the header shows.
        ProviderSectionSurface(providerID: group.provider.id) {
            card(
                cardRows: resolved.hasVisibleRow ? resolved.cardRows : [],
                condensedIDs: resolved.condensedIDs,
                providerID: group.provider.id,
                isExpanded: layout.isProviderExpanded(group.provider.id),
                pooledCodex: pooledCodex,
                needsCodexSignIn: needsCodexSignIn,
                codexRequiresBrowser: codexRequiresBrowser,
                codexNotice: codexNotice,
                accountQuotas: accountQuotas,
                accountWindows: accountWindows,
                requestsKeychainAccess: requestsKeychainAccess,
                refreshing: refreshing
            ) {
                ProviderSectionHoverReader { hovered in
                    header(plan: plan, refreshing: refreshing, staleness: staleness, cardIsHovered: hovered)
                }
            }
        }
    }

    /// The pooled codex host speaks for the whole family, not the one account its card was
    /// discovered as — a header reading "Codex — C1" over rows covering every sign-in would
    /// mislabel whose spend and trend those are.
    private var headerProvider: Provider {
        if !codexPoolIDs.isEmpty {
            return Provider(id: group.provider.id, displayName: "Codex",
                            icon: group.provider.icon, links: group.provider.links)
        }
        return group.provider
    }

    private func header(plan: String?, refreshing: Bool, staleness: StalenessHint?, cardIsHovered: Bool) -> some View {
        let isProviderOn = layout.isProviderEnabled(group.provider.id)
        return ProviderSectionHeader(
            provider: headerProvider,
            plan: plan,
            // A turned-off provider kept on screen by Show Turned-Off Providers must read as off:
            // its rows are last-known values that will not refresh on their own.
            statusLabel: !isProviderOn
                ? "Off"
                : (dataStore.isClaudeHistoryOnly(providerID: group.id) ? "History Only" : nil),
            refreshing: refreshing,
            staleness: staleness,
            cardIsHovered: cardIsHovered,
            onCopyScreenshot: { shareCard() }
        )
        // The header sits inside the card, on the rows' content edges.
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in
            guard layout.screen == .dashboard else { return }
            withAnimation(Motion.modeSwitch) { layout.showProviderReorder() }
        })
        .contextMenu {
            if layout.isProviderEnabled(group.provider.id) {
                // Hides the whole provider section (the Customize provider list brings it back). Mirrors
                // the per-metric "Hide" but one level up, so the verb order reads the same on a header as a row.
                Button {
                    enablement.setEnabled(false, for: group.provider.id)
                } label: {
                    AccountNameText(text: "Hide \(group.provider.displayName)", font: .system(size: 13), interactiveReveal: false)
                }
                Divider()
                Button {
                    refreshProvider(group.provider.id)
                } label: {
                    AccountNameText(text: "Refresh \(group.provider.displayName)", font: .system(size: 13), interactiveReveal: false)
                }
            } else {
                // A card kept visible by Show Turned-Off Providers can be turned back on in place.
                Button {
                    enablement.setEnabled(true, for: group.provider.id)
                } label: {
                    AccountNameText(text: "Turn On \(group.provider.displayName)", font: .system(size: 13), interactiveReveal: false)
                }
                Divider()
            }
            Button("Customize…") {
                openCustomize(for: group.provider.id)
            }
            Button("Reorder Providers…") {
                withAnimation(Motion.modeSwitch) { layout.showProviderReorder() }
            }
            if layout.isProviderEnabled(group.provider.id) {
                Button("Token Speed") {
                    GenerationSpeedStore.shared.focus(providerID: group.provider.id)
                    // Context menus are NSMenu-hosted; switch screens after it dismisses.
                    MenuHostSafeNavigation.afterMenuDismiss {
                        withAnimation(Motion.modeSwitch) { layout.screen = .generationSpeed }
                    }
                }
            }
            Divider()
            Button("Share Screenshot") { _ = shareCard() }
        }
    }

    /// Renders the provider's branded share card and copies the PNG to the clipboard. The appearance is
    /// taken from the popover's own `colorScheme` — this view is hosted in the popover panel, whose
    /// appearance is `AppearanceSetting.current` (explicit for Light/Dark, the menu bar for System) — so
    /// the export matches the card on screen instead of guessing from `NSApp.effectiveAppearance`. The
    /// same render path backs the footer's "Share Screenshot" submenu, which reaches it without a
    /// right-click.
    private func shareCard() -> Bool {
        return ShareCardRenderer.share(
            group: group,
            dataStore: dataStore,
            layout: layout,
            appearance: colorScheme,
            history: combinedDashboardHistory(host: dataStore.dashboardSnapshot(for: group.id).value)
        )
    }

    private func combinedDashboardHistory(host: ProviderSnapshot?) -> ProviderSnapshot? {
        if !codexPoolIDs.isEmpty {
            return dataStore.combinedDashboardHistorySnapshot(
                for: .codex, host: host, additionalProviderIDs: Array(codexPoolIDs.dropFirst())
            )
        }
        return dataStore.combinedDashboardHistorySnapshot(
            for: .claude, host: host, additionalProviderIDs: additionalClaudeHistoryIDs
        )
    }

    /// A row's placed widget paired with its resolved descriptor + data, so row assembly happens once
    /// per render and is reused by both the condensing rule and the row. Keyed off the
    /// `PlacedWidget` so `ForEach` identity stays exactly what it was before this was precomputed.
    private struct ResolvedRow: Identifiable {
        let widget: PlacedWidget
        let descriptor: WidgetDescriptor
        let data: WidgetData
        var id: PlacedWidget.ID { widget.id }
    }

    private enum DashboardMetricCardRow: Identifiable {
        case metric(ResolvedRow)
        /// A run of two or more consecutive spend tiles (Today / Yesterday / Last 30 Days), laid out
        /// side by side as one stat strip instead of a stack of one-line rows.
        case spendStrip([ResolvedRow])
        case divider

        var id: String {
            switch self {
            case .metric(let row):
                // The raw descriptor id is unique here — the sentinel ids below can't collide with
                // real "provider.metric" ids — so no "metric:" prefix (or its per-render
                // interpolation) is needed.
                row.descriptor.id
            case .spendStrip(let rows):
                "spend-strip:" + rows.map(\.descriptor.id).joined(separator: ",")
            case .divider:
                "expanded-divider"
            }
        }

        /// Whether this row is a condensed one-liner that tucks under the text row above it.
        func isCondensed(in condensedIDs: Set<String>) -> Bool {
            if case .metric(let row) = self { return condensedIDs.contains(row.descriptor.id) }
            return false
        }

        /// Whether this row is a metric. A card made only of a divider/caret has nothing to show,
        /// which is what an emptied provider used to render.
        var isMetric: Bool {
            switch self {
            case .metric, .spendStrip: return true
            case .divider: return false
            }
        }
    }

    /// Everything a card needs, resolved once per render: the filtered rows, the card-row model, and
    /// the condensing set. `section` and `card` both read this, so the visibility decision that decides
    /// whether a provider renders at all is made from exactly the same rows the card would show.
    private struct ResolvedCard {
        let cardRows: [DashboardMetricCardRow]
        let condensedIDs: Set<String>
        let hasVisibleRow: Bool
    }

    private func resolveRows(
        in projection: DashboardProviderSnapshot, isPoolingCodex: Bool,
        pooledMeterLabels: Set<String>, history: ProviderSnapshot?
    ) -> ResolvedCard {
        // Resolve each row's descriptor once per render; the projection reuses its prepared data
        // while inputs are unchanged, then shares it across visibility, condensing, and the row itself.
        let isExpanded = layout.isProviderExpanded(group.provider.id)
        let rows = ProviderSectionVisibility.resolveMetrics(
            always: group.alwaysShownWidgets,
            onDemand: group.expandedWidgets,
            isExpanded: isExpanded,
            inlineOnDemand: { always in
                ProviderSectionVisibility.isCompactSpendSummary(
                    always: always.map(\.descriptor),
                    onDemand: group.expandedWidgets.compactMap { layout.descriptor(for: $0) }
                )
            },
            resolve: {
                resolvedRow($0, in: projection, suppressPooledQuotaRows: isPoolingCodex,
                            pooledMeterLabels: pooledMeterLabels, history: history)
            }
        )
        // The caret separates Always Visible and On Demand rows, so text-row condensing should not
        // bridge across it. Each side tightens only against rows on the same side of the separator.
        let condensedIDs = visibleCondensedTextRowIDs(
            alwaysRows: rows.always,
            expandedRows: rows.expanded
        )
        return ResolvedCard(
            cardRows: metricCardRows(
                alwaysRows: rows.always,
                expandedRows: rows.expanded,
                showsDisclosure: rows.showsDisclosure
            ),
            condensedIDs: condensedIDs,
            hasVisibleRow: rows.hasVisibleMetric
        )
    }

    /// The card body, split out so `container` can decide whether to render one at all.
    private func card<Header: View>(
        cardRows: [DashboardMetricCardRow],
        condensedIDs: Set<String>,
        providerID: String,
        isExpanded: Bool,
        pooledCodex: [PooledAccountQuota],
        needsCodexSignIn: Bool,
        codexRequiresBrowser: Bool,
        codexNotice: String,
        accountQuotas: [ProviderAccountQuota],
        accountWindows: [ProviderAccountQuotaWindow],
        requestsKeychainAccess: Bool,
        refreshing: Bool,
        @ViewBuilder header: () -> Header
    ) -> some View {
        // Same card builder the lifted preview uses, so the floating chip can't drift from the live card.
        DashboardMetricCard {
            header()
        } rows: {
            if requestsKeychainAccess {
                GrokBuildKeychainAccessRow(refreshing: refreshing) {
                    Task { await dataStore.retryLiveStatus(for: providerID) }
                }
            }
            if needsCodexSignIn {
                CodexSignInRow(providerID: providerID, accountName: group.provider.displayName,
                               notice: codexNotice, requiresBrowser: codexRequiresBrowser)
                    .padding(.horizontal, WidgetRowView.horizontalInset)
                    .padding(.vertical, 6)
            }
            if !pooledCodex.isEmpty {
                PooledAccountQuotaView(accounts: pooledCodex, isExpanded: $isPoolExpanded,
                                       displayMode: dataStore.meterStyle, resetDisplayMode: dataStore.resetDisplayMode)
            }
            if !accountWindows.isEmpty {
                PooledAccountQuotaView(
                    accounts: accountQuotas.map { account in
                        PooledAccountQuota(id: account.id, name: account.name, plan: account.plan, meters: account.meters,
                                           notice: account.notice.map { "\(account.name): \($0)" })
                    },
                    windows: accountWindows, iconID: providerID, isExpanded: $isProviderQuotaPoolExpanded,
                    displayMode: dataStore.meterStyle, resetDisplayMode: dataStore.resetDisplayMode
                )
            } else if !accountQuotas.isEmpty {
                ProviderAccountQuotaView(accounts: accountQuotas, icon: group.provider.icon,
                                         displayMode: dataStore.meterStyle, resetDisplayMode: dataStore.resetDisplayMode)
            }
            // One stable list keeps the drag-owning metric row alive when it crosses the caret boundary.
            // Separate always-shown/expanded loops can tear that source view down before `onEnded` fires,
            // leaving the lift overlay visible until another drag forces a reset.
            ForEach(cardRows) { cardRow in
                Group {
                    switch cardRow {
                    case .metric(let entry):
                        row(entry.descriptor, data: entry.data, in: providerID,
                            condensedTop: condensedIDs.contains(entry.descriptor.id))
                    case .spendStrip(let entries):
                        spendStrip(entries, in: providerID)
                    case .divider:
                        expandToggle(providerID: providerID, isExpanded: isExpanded)
                    }
                }
            }
        }
    }

    /// One resolution per row: a feature/plan-dependent row with nothing to show is noise, so it hides
    /// itself — unless the user turned it on, which `showsRow` treats as intent that outranks the data.
    ///
    /// Deliberately a presentation filter rather than a layout change: Customize still lists the row,
    /// menu-bar pins still render it, and quota alerts still fire off the underlying data. Removing it
    /// from `placed` instead would quietly switch all three off.
    private func resolvedRow(
        _ widget: PlacedWidget, in projection: DashboardProviderSnapshot,
        suppressPooledQuotaRows: Bool, pooledMeterLabels: Set<String>, history: ProviderSnapshot?
    ) -> ResolvedRow? {
        guard let descriptor = layout.descriptor(for: widget) else { return nil }
        if pooledMeterLabels.contains(descriptor.metricLabel) { return nil }
        if suppressPooledQuotaRows, CodexAccountPool.isPooledQuotaRow(descriptor) { return nil }
        let data = dataStore.dashboardData(for: descriptor, in: projection, history: history)
        guard ProviderSectionVisibility.shouldRenderMetricRow(
            providerID: descriptor.providerID,
            descriptorID: descriptor.id,
            hasData: data.hasData,
            // Only Z.ai's rows consume the error category; reading it for every provider would
            // subscribe each row to a store-wide value the helper ignores anyway.
            errorCategory: descriptor.providerID == "zai" ? dataStore.errorCategory(for: descriptor.providerID) : nil,
            explicitlyEnabled: layout.explicitlyEnabledMetricIDs.contains(descriptor.id)
        ), layout.showsRow(descriptor, hasData: data.hasData) else { return nil }
        return ResolvedRow(widget: widget, descriptor: descriptor, data: data)
    }

    private func metricCardRows(
        alwaysRows: [ResolvedRow],
        expandedRows: [ResolvedRow],
        showsDisclosure: Bool
    ) -> [DashboardMetricCardRow] {
        let compactSummary = group.hasExpandedMetrics && !showsDisclosure
        return Self.groupingSpendStrips(alwaysRows, minimumTiles: compactSummary ? 1 : 2)
            + (showsDisclosure ? [.divider] : [])
            + Self.groupingSpendStrips(expandedRows)
    }

    /// Compact summaries use stat cells even with a single spend period. The full dashboard uses
    /// stat cells for runs of at least two spend periods.
    private static func groupingSpendStrips(_ rows: [ResolvedRow], minimumTiles: Int = 2) -> [DashboardMetricCardRow] {
        var result: [DashboardMetricCardRow] = []
        var run: [ResolvedRow] = []
        func flush() {
            if run.count >= minimumTiles {
                result.append(.spendStrip(run))
            } else {
                result.append(contentsOf: run.map(DashboardMetricCardRow.metric))
            }
            run = []
        }
        for row in rows {
            if row.descriptor.isSpendTile {
                run.append(row)
            } else {
                flush()
                result.append(.metric(row))
            }
        }
        flush()
        return result
    }

    /// Spend tiles side by side, three to a line, between hairlines. Each cell keeps its right-click
    /// menu and value popover. Cells are not drag-reorder targets — reordering hit-tests vertically,
    /// and cells in one line share a band — so spend-tile order is set in Customize.
    private func spendStrip(_ entries: [ResolvedRow], in providerID: String) -> some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.flexible(), spacing: 10, alignment: .topLeading),
                count: min(entries.count, 3)
            ),
            alignment: .leading,
            spacing: 12
        ) {
            ForEach(entries) { entry in
                WidgetRowView(
                    data: entry.data,
                    providerID: providerID,
                    onToggleResetDisplay: { dataStore.resetDisplayMode.toggle() },
                    onToggleMeterStyle: { dataStore.meterStyle.toggle() },
                    presentation: .stat,
                    allowsLiveActions: layout.isProviderEnabled(providerID)
                )
                .contentShape(Rectangle())
                .contextMenu { rowMenu(entry.descriptor, providerID: providerID) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .overlay(alignment: .top) { stripRule }
        .padding(.vertical, 4)
    }

    private var stripRule: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 1)
            .padding(.horizontal, 16)
    }

    /// The centered caret at the bottom of a provider card that reveals or hides its On Demand metrics.
    private func expandToggle(providerID: String, isExpanded: Bool) -> some View {
        Button {
            withAnimation(Motion.spring) {
                _ = layout.setProviderExpanded(!isExpanded, for: providerID)
            }
        } label: {
            HStack(spacing: 4) {
                Text(isExpanded ? "Less" : "More")
                    .microLabel(size: 9)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Theme.hairline)
                    .frame(height: 1)
                    .padding(.horizontal, 16)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .reorderFrame(id: expandedDividerID(for: providerID), in: frameStore)
        // Every card carries one of these, so a bare "Show more" never says whose metrics
        // it reveals once the labels are listed out of context.
        .accessibilityLabel(isExpanded
            ? "Show fewer \(headerProvider.displayName) metrics"
            : "Show more \(headerProvider.displayName) metrics")
    }

    private func expandedDividerID(for providerID: String) -> String {
        "\(providerID)::dashboard-expanded-divider"
    }

    private func visibleCondensedTextRowIDs(alwaysRows: [ResolvedRow], expandedRows: [ResolvedRow]) -> Set<String> {
        condensedTextRowIDs(alwaysRows).union(condensedTextRowIDs(expandedRows))
    }

    /// Neighbor-aware rule (shared with the share-card export via `WidgetData.condensedTextRowOffsets`):
    /// IDs of text-only rows sitting directly under another text-only row. Rows can't see their
    /// neighbors, so the list computes the pairs; Compact density pulls these rows up so a run of
    /// one-liners reads as one cluster. Called per segment (always-shown / expanded), so the expand
    /// caret is never crossed.
    private func condensedTextRowIDs(_ rows: [ResolvedRow]) -> Set<String> {
        let offsets = WidgetData.condensedTextRowOffsets(in: rows.map(\.data))
        return Set(offsets.map { rows[$0].descriptor.id })
    }

    private func row(_ descriptor: WidgetDescriptor, data: WidgetData, in providerID: String,
                     condensedTop: Bool) -> some View {
        return WidgetRowView(
            data: data,
            providerID: providerID,
            onToggleResetDisplay: { dataStore.resetDisplayMode.toggle() },
            onToggleMeterStyle: { dataStore.meterStyle.toggle() },
            condensedTop: condensedTop,
            allowsLiveActions: layout.isProviderEnabled(providerID)
        )
            .contentShape(Rectangle())
            .opacity(activeMetricID == descriptor.id ? 0 : 1)
            .highPriorityGesture(metricDragGesture(for: descriptor, data: data, providerID: providerID))
            .contextMenu { rowMenu(descriptor, providerID: providerID) }
            .reorderFrame(id: descriptor.id, in: frameStore)
    }

    /// Desktop-native management for a single metric: hide it, pin/unpin it, refresh its provider, or jump
    /// into Customize — without a trip through Customize first. Hide leads (the most-reached-for verb), then
    /// star, then a divider before the two provider-/app-level actions.
    @ViewBuilder
    private func rowMenu(_ descriptor: WidgetDescriptor, providerID: String) -> some View {
        Button("Hide") {
            layout.setMetricEnabled(descriptor.id, false)
        }
        if descriptor.pinnable {
            // The strip only renders enabled providers, so say up front that a star on a
            // turned-off provider takes effect when it is turned back on.
            let isOn = layout.isProviderEnabled(providerID)
            let isPinned = layout.isPinned(descriptor.id)
            let starTitle = isPinned
                ? (isOn ? "Unstar" : "Unstar (hidden while off)")
                : (isOn ? "Star for menu bar" : "Star for menu bar (shows when on)")
            Button(starTitle) {
                if layout.isPinned(descriptor.id) {
                    layout.setPinned(false, for: descriptor.id)
                } else if layout.canPin(descriptor.id) {
                    layout.setPinned(true, for: descriptor.id)
                } else {
                    layout.notePinDenied(descriptor.id)
                }
            }
        }
        Divider()
        if let provider = layout.provider(id: providerID), layout.isProviderEnabled(providerID) {
            Button {
                refreshProvider(providerID)
            } label: {
                AccountNameText(text: "Refresh \(provider.displayName)", font: .system(size: 13), interactiveReveal: false)
            }
        }
        Button("Customize…") {
            openCustomize(for: providerID)
        }
    }

    private func metricDragGesture(for descriptor: WidgetDescriptor, data: WidgetData, providerID: String) -> some Gesture {
        reorderDragGesture(
            id: descriptor.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeMetricID,
            lift: $reorderLift,
            makeLift: {
                ReorderLift.make(
                    id: descriptor.id,
                    payload: .dashboardMetric(data: data),
                    value: $0,
                    frameStore: frameStore
                )
            },
            orderedIDs: { metricTargetIDs(for: providerID) },
            reorder: { target in
                let current = metricTargetIDs(for: providerID)
                if current.contains(expandedDividerID(for: providerID)) {
                    guard let next = LayoutStore.reordered(current, dragged: descriptor.id, target: target) else {
                        return false
                    }
                    return layout.applyMetricDividerOrder(
                        next,
                        dragged: descriptor.id,
                        dividerID: expandedDividerID(for: providerID),
                        in: providerID
                    )
                }
                return layout.reorderMetric(dragged: descriptor.id, target: target, in: providerID)
            },
            onEditBegan: { layout.beginCoalescedEdit() },
            onEditEnded: { layout.endCoalescedEdit() }
        )
    }

    private func metricTargetIDs(for providerID: String) -> [String] {
        guard let group = layout.displayGroups.first(where: { $0.provider.id == providerID }) else {
            return []
        }
        let alwaysShown = group.alwaysShownWidgets.compactMap { layout.descriptor(for: $0)?.id }
        // The caret is a drop target whenever the expanded section is open, so a metric can be
        // dragged past the caret to tuck it below the fold.
        guard group.hasExpandedMetrics, layout.isProviderExpanded(providerID) else { return alwaysShown }
        let expanded = group.expandedWidgets.compactMap { layout.descriptor(for: $0)?.id }
        return alwaysShown + [expandedDividerID(for: providerID)] + expanded
    }
}

/// The hover-owning surface of one provider section: the card, with the provider header inside it.
/// Kept generic and separate from row resolution so the pointer hover — which flips rapidly as the
/// cursor crosses rows — invalidates only the header that reads it (via `ProviderSectionHoverReader`),
/// never the snapshot-driven row tree.
private struct ProviderSectionSurface<Content: View>: View {
    let providerID: String
    @ViewBuilder let content: Content
    @Environment(\.popoverIsVisible) private var popoverIsVisible
    @State private var isHovered = false

    var body: some View {
        content
            .environment(\.providerSectionIsHovered, isHovered)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            // A panel close mid-hover fires no hover-exit; clear the flag or the copy control would
            // reappear stuck on the next open.
            .onChange(of: popoverIsVisible) { _, shown in if !shown { isHovered = false } }
            .background(DiagnosticProviderAnchor(providerID: providerID))
    }
}

/// Hands the enclosing section's hover flag to just the view that needs it.
private struct ProviderSectionHoverReader<Content: View>: View {
    @Environment(\.providerSectionIsHovered) private var isHovered
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(isHovered)
    }
}

private struct ProviderSectionIsHoveredKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var providerSectionIsHovered: Bool {
        get { self[ProviderSectionIsHoveredKey.self] }
        set { self[ProviderSectionIsHoveredKey.self] = newValue }
    }
}

/// The quiet hairline drawn between rows of a ledger group.
struct RowHairline: View {
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: Theme.hairlineWidth)
            .allowsHitTesting(false)
    }
}

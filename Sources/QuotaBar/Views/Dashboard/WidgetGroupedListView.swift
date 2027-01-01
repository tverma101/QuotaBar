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
        let cards = ProviderUsageVisibility.dashboardCards(
            from: groups,
            combinesCodexAccounts: combinesCodexAccounts,
            isProviderEnabled: layout.isProviderEnabled,
            isClaudeHistoryOnly: { dataStore.isClaudeHistoryOnly(providerID: $0) },
            hasVisibleHistoryRow: { group in
                group.hasVisibleRow { widget in
                    guard let descriptor = layout.descriptor(for: widget) else { return false }
                    return descriptor.isSpendTile || descriptor.historyResource != nil
                }
            }
        )
        LazyVStack(alignment: .leading, spacing: density.sectionSpacing) {
            ForEach(cards) { card in
                ProviderSectionView(
                    group: card.group,
                    providerDisplayNames: displayNames,
                    codexPoolIDs: card.codexPoolIDs,
                    additionalClaudeHistoryIDs: card.additionalClaudeHistoryIDs,
                    reorderSpaceName: reorderSpaceName,
                    reorderLift: $reorderLift,
                    frameStore: frameStore
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .reorderContent(in: reorderSpaceName, frameStore: frameStore)
        .animation(Motion.spring, value: cards.map(\.id))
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
    @AppStorage(CardPeriods.key) private var cardPeriods = CardPeriods()
    @AppStorage(AccountNamePrivacySetting.key) private var maskAccountNames = AccountNamePrivacySetting.defaultValue
    let group: ProviderGroup
    var providerDisplayNames: [String: String] = [:]
    var codexPoolIDs: [String] = []
    var additionalClaudeHistoryIDs: [String] = []
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var activeMetricID: String?
    @State private var isPoolExpanded = true
    /// Whether this card's limit tiles read their reset times instead of their pace lines.
    @State private var showsLimitResets = false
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
        let projection = dataStore.dashboardSnapshot(for: providerID)
        let snapshot = projection.value
        let pooledCodex = codexPoolIDs.isEmpty ? [] : CodexAccountPool.accounts(
            poolIDs: codexPoolIDs, displayNames: providerDisplayNames, dataStore: dataStore,
            isMetricEnabled: layout.isMetricEnabled, maskAccountNames: maskAccountNames)
        let codexLiveError = ProviderAccountID.family(of: providerID) == "codex"
            ? dataStore.codexLiveQuotaError(for: providerID)
            : nil
        let isStandaloneCodex = codexPoolIDs.isEmpty && ProviderAccountID.family(of: providerID) == "codex"
            && !dataStore.isCodexHistoryOnly(providerID: providerID)
        let codexRequiresBrowser = isStandaloneCodex
            && codexLiveError == nil && CodexReloginRunner.needsSignIn(snapshot)
        let codexHome = isStandaloneCodex ? dataStore.codexReloginHome(for: providerID) : nil
        let codexHasActivity = codexHome.map { CodexReloginRunner.shared.hasActivity(home: $0) } ?? false
        let codexNotice = codexLiveError ?? snapshot?.warning
            ?? (codexHasActivity ? "Checking the Codex sign-in." : "Sign in to restore Codex limits.")
        let needsCodexSignIn = isStandaloneCodex
            && (codexRequiresBrowser || codexLiveError != nil || snapshot?.warning != nil || codexHasActivity)
        let combinedHistory = combinedDashboardHistory(host: snapshot)
        let refreshing = projection.isRefreshing
        let staleness = dataStore.stalenessHint(from: snapshot)
        let accountQuotas = snapshot?.accountQuotas ?? []
        let accountWindows = accountQuotas.isEmpty ? [] : dataStore.accountQuotaWindows(for: providerID)
        let requestsKeychainAccess = providerID == "cursor" && dataStore.grokBuildNeedsKeychainAccess
        let resolved = resolveRows(
            in: projection, isPoolingCodex: !pooledCodex.isEmpty,
            pooledMeterLabels: Set(accountWindows.map(\.meterLabel)), history: combinedHistory,
            hasContentAboveFold: !pooledCodex.isEmpty || needsCodexSignIn || !accountQuotas.isEmpty || requestsKeychainAccess
        )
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
                .environment(\.dashboardCardID, providerID)
        }
    }

    private func sectionBody(
        _ resolved: ProviderCardRow.AssembledCard,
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
                tokenLine: resolved.tokenLine,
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

    /// The header's name for VoiceOver labels, without the account while account names are hidden.
    private var spokenProviderName: String {
        let name = headerProvider.displayName
        guard maskAccountNames else { return name }
        return AccountNameText.splitAccountSuffix(name)?.family ?? name
    }

    private func header(plan: String?, refreshing: Bool, staleness: StalenessHint?, cardIsHovered: Bool) -> some View {
        return ProviderSectionHeader(
            provider: headerProvider,
            plan: plan,
            statusLabel: dataStore.isClaudeHistoryOnly(providerID: group.id) ? "History Only" : nil,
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
            Button("Customize…") {
                openCustomize(for: group.provider.id)
            }
            Button("Reorder Providers…") {
                withAnimation(Motion.modeSwitch) { layout.showProviderReorder() }
            }
            Button("Token Speed") {
                GenerationSpeedStore.shared.focus(providerID: group.provider.id)
                // Context menus are NSMenu-hosted; switch screens after it dismisses.
                MenuHostSafeNavigation.afterMenuDismiss {
                    withAnimation(Motion.modeSwitch) { layout.screen = .generationSpeed }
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
            history: combinedDashboardHistory(host: dataStore.dashboardSnapshot(for: group.id).value),
            displayProvider: headerProvider,
            planOverride: codexPoolIDs.isEmpty ? nil : .some(nil)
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

    private func resolveRows(
        in projection: DashboardProviderSnapshot, isPoolingCodex: Bool,
        pooledMeterLabels: Set<String>, history: ProviderSnapshot?,
        hasContentAboveFold: Bool
    ) -> ProviderCardRow.AssembledCard {
        ProviderCardRow.assemble(
            always: group.alwaysShownWidgets,
            onDemand: group.expandedWidgets,
            isExpanded: layout.isProviderExpanded(group.provider.id),
            hasContentAboveFold: hasContentAboveFold,
            descriptor: { layout.descriptor(for: $0) },
            resolve: { widget in
                resolvedRow(widget, in: projection, suppressPooledQuotaRows: isPoolingCodex,
                            pooledMeterLabels: pooledMeterLabels, history: history)
            }
        )
    }

    /// The card body, split out so `container` can decide whether to render one at all.
    private func card<Header: View>(
        tokenLine: ProviderCardRow?,
        cardRows: [ProviderCardRow],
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
            if case .tokens(let spend, let trend) = tokenLine {
                tokenRow(spend: spend, trend: trend, providerID: providerID)
                    .padding(.bottom, cardRows.isEmpty && pooledCodex.isEmpty && accountQuotas.isEmpty ? 6 : 0)
            }
            if !pooledCodex.isEmpty {
                PooledAccountQuotaView(accounts: pooledCodex, isExpanded: $isPoolExpanded,
                                       displayMode: dataStore.meterStyle, resetDisplayMode: dataStore.resetDisplayMode)
            }
            if !accountWindows.isEmpty {
                PooledAccountQuotaView(
                    accounts: accountQuotas.map { account in
                        let noticeName = maskAccountNames ? "Account \(account.id)" : account.name
                        return PooledAccountQuota(id: account.id, name: account.name, plan: account.plan, meters: account.meters,
                                                  notice: account.notice.map { "\(noticeName): \($0)" })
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
            let targetIDs = Self.reorderTargetIDs(
                for: cardRows,
                dividerID: expandedDividerID(for: providerID),
                isExpanded: isExpanded
            )
            ProviderCardLayout(inset: WidgetRowView.horizontalInset, runPadding: density.barRowPadding - 2) {
                ForEach(cardRows) { cardRow in
                    self.cardRow(cardRow, condensedIDs: condensedIDs, providerID: providerID,
                                 isExpanded: isExpanded, targetIDs: targetIDs)
                }
            }
        }
    }

    @ViewBuilder
    private func cardRow(
        _ cardRow: ProviderCardRow, condensedIDs: Set<String>, providerID: String,
        isExpanded: Bool, targetIDs: [String]
    ) -> some View {
        switch cardRow {
        case .tokens(let spend, let trend):
            tokenRow(spend: spend, trend: trend, providerID: providerID)
        case .limit(let entry, let columns):
            LimitTile(data: entry.data,
                      showsReset: showsLimitResets,
                      onToggleReset: { showsLimitResets.toggle() },
                      onToggleMeterStyle: { dataStore.meterStyle.toggle() })
                .modifier(managedMetric(entry, in: providerID, targetIDs: targetIDs))
                .layoutValue(key: ProviderCardLayout.Columns.self, value: columns)
        case .metric(let entry):
            WidgetRowView(
                data: entry.data,
                providerID: providerID,
                onToggleResetDisplay: { dataStore.resetDisplayMode.toggle() },
                onToggleMeterStyle: { dataStore.meterStyle.toggle() },
                condensedTop: condensedIDs.contains(entry.descriptor.id),
                allowsLiveActions: layout.isProviderEnabled(providerID)
            )
            .contentShape(Rectangle())
            .modifier(managedMetric(entry, in: providerID, targetIDs: targetIDs))
        case .divider:
            expandToggle(providerID: providerID, isExpanded: isExpanded)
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
    ) -> ResolvedMetricRow? {
        guard let descriptor = layout.descriptor(for: widget) else { return nil }
        if pooledMeterLabels.contains(descriptor.metricLabel) { return nil }
        if suppressPooledQuotaRows, CodexAccountPool.isPooledQuotaRow(descriptor) { return nil }
        let cardPeriod = CardPeriod(descriptor: descriptor)
        var data = dataStore.dashboardData(for: descriptor, in: projection, history: history, cardPeriod: cardPeriod)
        if let cardPeriod, !data.hasData {
            data.emptyPeriod = dataStore.emptyPeriod(cardPeriod, in: history ?? projection.value)
        }
        guard ProviderSectionVisibility.shouldRenderMetricRow(
            providerID: descriptor.providerID,
            descriptorID: descriptor.id,
            hasData: data.hasData,
            // Only Z.ai's rows consume the error category; reading it for every provider would
            // subscribe each row to a store-wide value the helper ignores anyway.
            errorCategory: descriptor.providerID == "zai" ? dataStore.errorCategory(for: descriptor.providerID) : nil,
            explicitlyEnabled: layout.explicitlyEnabledMetricIDs.contains(descriptor.id)
        ), layout.showsRow(descriptor, hasData: data.hasData) else { return nil }
        return ResolvedMetricRow(widget: widget, descriptor: descriptor, data: data)
    }

    /// The centered caret at the bottom of a provider card that reveals or hides its On Demand metrics.
    private func expandToggle(providerID: String, isExpanded: Bool) -> some View {
        DashboardProviderDisclosure(isExpanded: isExpanded, density: density) {
            withAnimation(Motion.spring) {
                _ = layout.setProviderExpanded(!isExpanded, for: providerID)
            }
        }
        .reorderFrame(id: expandedDividerID(for: providerID), in: frameStore)
        // Every card carries one of these, so a bare "Show more" never says whose metrics
        // it reveals once the labels are listed out of context.
        .accessibilityLabel(isExpanded
            ? "Show fewer \(spokenProviderName) metrics"
            : "Show more \(spokenProviderName) metrics")
    }

    private func expandedDividerID(for providerID: String) -> String {
        "\(providerID)::dashboard-expanded-divider"
    }

    private func tokenRow(spend: [ResolvedMetricRow], trend: ResolvedMetricRow?, providerID: String) -> some View {
        ProviderTokenLine(providerName: spokenProviderName, spend: spend.map(\.tokenLineEntry), trend: trend?.data)
            .padding(.horizontal, WidgetRowView.horizontalInset)
            .padding(.top, 2)
            .padding(.bottom, density.rowInnerSpacing)
            .contentShape(Rectangle())
            .contextMenu { tokenLineMenu(spend: spend, trend: trend, providerID: providerID) }
    }

    /// Dragging to reorder, the right-click menu and the drop frame every single metric carries.
    private func managedMetric(
        _ entry: ResolvedMetricRow, in providerID: String, targetIDs: [String]
    ) -> some ViewModifier {
        ManagedMetric(
            id: entry.descriptor.id,
            isLifted: activeMetricID == entry.descriptor.id,
            frameStore: frameStore,
            drag: metricDragGesture(for: entry.descriptor, data: entry.data,
                                    providerID: providerID, targetIDs: targetIDs),
            menu: rowMenu(entry.descriptor, providerID: providerID)
        )
    }

    /// The token line stands for several metrics, so its menu hides them by name.
    @ViewBuilder
    private func tokenLineMenu(
        spend: [ResolvedMetricRow], trend: ResolvedMetricRow?, providerID: String
    ) -> some View {
        if let period = ProviderTokenLine.lead(in: spend.map(\.tokenLineEntry), period: cardPeriods[providerID])?.period {
            Button("Use \(period.title) on All Cards") {
                withAnimation(Motion.spring) { cardPeriods.setAll(period) }
            }
            Divider()
        }
        ForEach(spend + [trend].compactMap { $0 }) { entry in
            Menu(entry.data.title) { metricActions(entry.descriptor, providerID: providerID) }
        }
        Divider()
        providerActions(providerID)
    }

    /// Desktop-native management for a single metric: hide it, pin/unpin it, refresh its provider, or jump
    /// into Customize — without a trip through Customize first. Hide leads (the most-reached-for verb), then
    /// star, then a divider before the two provider-/app-level actions.
    @ViewBuilder
    private func rowMenu(_ descriptor: WidgetDescriptor, providerID: String) -> some View {
        metricActions(descriptor, providerID: providerID)
        Divider()
        providerActions(providerID)
    }

    @ViewBuilder
    private func metricActions(_ descriptor: WidgetDescriptor, providerID: String) -> some View {
        Button("Hide") {
            layout.setMetricEnabled(descriptor.id, false)
        }
        if descriptor.pinnable {
            let isPinned = layout.isPinned(descriptor.id)
            Button(isPinned ? "Unstar" : "Star for menu bar") {
                if layout.isPinned(descriptor.id) {
                    layout.setPinned(false, for: descriptor.id)
                } else if layout.canPin(descriptor.id) {
                    layout.setPinned(true, for: descriptor.id)
                } else {
                    layout.notePinDenied(descriptor.id)
                }
            }
        }
    }

    @ViewBuilder
    private func providerActions(_ providerID: String) -> some View {
        if let provider = layout.provider(id: providerID) {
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

    private func metricDragGesture(
        for descriptor: WidgetDescriptor, data: WidgetData, providerID: String, targetIDs: [String]
    ) -> some Gesture {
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
            orderedIDs: { targetIDs },
            reorder: { target in
                let dividerID = expandedDividerID(for: providerID)
                if targetIDs.contains(dividerID) {
                    guard let next = LayoutStore.reordered(targetIDs, dragged: descriptor.id, target: target) else {
                        return false
                    }
                    return layout.applyMetricDividerOrder(
                        next,
                        dragged: descriptor.id,
                        dividerID: dividerID,
                        in: providerID
                    )
                }
                return layout.reorderMetric(dragged: descriptor.id, target: target, in: providerID)
            },
            onEditBegan: { layout.beginCoalescedEdit() },
            onEditEnded: { layout.endCoalescedEdit() }
        )
    }

    /// Rendered drag-target IDs in exact visual order. Includes the caret divider only when expanded
    /// and actually rendered on screen, so spend-only On Demand sections or promoted On Demand rows
    /// never fabricate a phantom divider during dashboard drags.
    private static func reorderTargetIDs(
        for cardRows: [ProviderCardRow], dividerID: String, isExpanded: Bool
    ) -> [String] {
        cardRows.compactMap { row in
            switch row {
            case .tokens:
                return nil
            case .limit(let entry, _), .metric(let entry):
                return entry.descriptor.id
            case .divider:
                return isExpanded ? dividerID : nil
            }
        }
    }
}

private struct ManagedMetric<Drag: Gesture, MenuItems: View>: ViewModifier {
    let id: String
    let isLifted: Bool
    let frameStore: ReorderFrameStore
    let drag: Drag
    let menu: MenuItems

    func body(content: Content) -> some View {
        content
            .opacity(isLifted ? 0 : 1)
            .highPriorityGesture(drag)
            .contextMenu { menu }
            .reorderFrame(id: id, in: frameStore)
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

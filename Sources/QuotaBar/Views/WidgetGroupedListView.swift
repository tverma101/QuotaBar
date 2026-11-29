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
    @Environment(LayoutStore.self) private var layout
<<<<<<< HEAD
    let groups: [ProviderGroup]
=======
>>>>>>> t3/complete-rust-port
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?

    @State private var frameStore = ReorderFrameStore()
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
<<<<<<< HEAD
        LazyVStack(alignment: .leading, spacing: density.sectionSpacing) {
=======
        // Provider-section spacing is noticeably wider than the in-card row rhythm (so groups
        // still read as groups); the exact step comes from the density setting.
        //
        // `displayGroups` is memoized on the store (it used to rebuild dictionaries + filters
        // per access); capture it once per body evaluation so the `.animation` identity reads the
        // same array the ForEach does.
        let groups = layout.displayGroups
        return VStack(alignment: .leading, spacing: density.sectionSpacing) {
>>>>>>> t3/complete-rust-port
            ForEach(groups) { group in
                ProviderSectionView(
                    group: group,
                    reorderSpaceName: reorderSpaceName,
                    reorderLift: $reorderLift,
                    frameStore: frameStore
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onPreferenceChange(ReorderFramePreferenceKey.self) { frameStore.frames = $0 }
        .animation(Motion.spring, value: groups.map(\.provider.id))
    }
}

/// One provider's dashboard section: the icon + name header over the rounded metric card. Kept as
/// its own view because it owns two pieces of fast-flipping pointer state — the section hover that
/// reveals the header's copy button, and the id of the metric row being dragged. When that state
/// lived on the whole list, every hover crossing re-evaluated every provider's rows; scoped here it
/// invalidates only this one section.
private struct ProviderSectionView: View {
<<<<<<< HEAD
    @Environment(ProviderEnablementStore.self) private var enablement
=======
    @Environment(AppContainer.self) private var container
>>>>>>> t3/complete-rust-port
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(PopoverTransparencyStore.self) private var transparency: PopoverTransparencyStore?
    @Environment(\.colorScheme) private var colorScheme
    let group: ProviderGroup
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var isCardHovered = false
    @State private var activeMetricID: String?
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        // Resolve first, then decide. The old path asked `hasVisibleRow(keeping:)` and then resolved
        // the same rows again, so the first visible row could build `WidgetData` three times during
        // the panel's initial mount. One resolution now drives both the visibility decision and the
        // rendered card.
        let resolved = resolveRows()
<<<<<<< HEAD
=======
        let headerInfo = dataStore.providerHeaderInfo[group.provider.id]
            ?? dataStore.headerInfo(for: group.provider.id)
>>>>>>> t3/complete-rust-port
        let showSection = ProviderSectionVisibility.shouldRender(
            hasVisibleMetric: resolved.hasVisibleRow,
            hasPlan: headerInfo.plan != nil,
            hasNotice: headerInfo.warningMessage != nil,
            isRefreshing: dataStore.refreshingProviderIDs.contains(group.provider.id),
            hasStaleness: headerInfo.stalenessHint != nil
        )
        Group {
            if showSection {
                sectionBody(resolved)
            }
        }
        // A section that hides mid-hover still owns the flag observer — otherwise a panel close
        // while hidden leaves `isCardHovered` stuck true and the copy control appears unhovered.
        .onChange(of: transparency?.popoverShown) { _, shown in
            if shown == false { isCardHovered = false }
        }
    }

    private func sectionBody(_ resolved: ResolvedCard) -> some View {
        VStack(alignment: .leading, spacing: density.headerToCardSpacing) {
            header
            if resolved.hasVisibleRow {
                card(
                    cardRows: resolved.cardRows,
                    condensedIDs: resolved.condensedIDs,
                    providerID: group.provider.id,
                    isExpanded: layout.isProviderExpanded(group.provider.id)
                )
            }
        }
        .contentShape(Rectangle())
        .onHover { isCardHovered = $0 }
        .background(DiagnosticProviderAnchor(providerID: group.provider.id))
        .reorderFrame(id: group.provider.id, in: .named(reorderSpaceName))
    }

    private var header: some View {
<<<<<<< HEAD
        ProviderSectionHeader(
=======
        let headerInfo = dataStore.providerHeaderInfo[group.provider.id]
            ?? dataStore.headerInfo(for: group.provider.id)
        return ProviderSectionHeader(
>>>>>>> t3/complete-rust-port
            provider: group.provider,
            plan: headerInfo.plan,
            warning: headerInfo.warningMessage,
            refreshing: dataStore.refreshingProviderIDs.contains(group.provider.id),
<<<<<<< HEAD
            staleness: dataStore.stalenessHint(for: group.provider.id),
            cardIsHovered: isCardHovered,
            onCopyScreenshot: { shareCard() },
            onRefresh: dataStore.errorMessage(for: group.provider.id) == nil
=======
            staleness: headerInfo.stalenessHint,
            cardIsHovered: isCardHovered,
            onCopyScreenshot: { shareCard() },
            onRefresh: headerInfo.errorMessage == nil
>>>>>>> t3/complete-rust-port
                ? nil
                : { retryProvider(group.provider.id) }
        )
        // Keep the provider mark and hover-revealed copy control aligned with the card's content edges.
        .padding(.horizontal, 8)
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
        ShareCardRenderer.share(
            group: group,
            dataStore: dataStore,
            layout: layout,
            appearance: colorScheme
        )
    }

    /// A row's placed widget paired with its resolved descriptor + data, so each `dataStore.data(for:)`
    /// is computed once per render and reused by both the condensing rule and the row. Keyed off the
    /// `PlacedWidget` so `ForEach` identity stays exactly what it was before this was precomputed.
    private struct ResolvedRow: Identifiable {
        let widget: PlacedWidget
        let descriptor: WidgetDescriptor
        let data: WidgetData
        var id: PlacedWidget.ID { widget.id }
    }

    private enum DashboardMetricCardRow: Identifiable {
        case metric(ResolvedRow)
        case divider
        /// #596: the provider's quick-link buttons (Status / Console / Dashboard ...), pinned at the
        /// bottom of the collapsible expanded section. They collapse with the caret — part of the
        /// expander, not always-visible chrome.
        case links([ProviderLink])

        var id: String {
            switch self {
            case .metric(let row):
                // The raw descriptor id is unique here — the sentinel ids below can't collide with
                // real "provider.metric" ids — so no "metric:" prefix (or its per-render
                // interpolation) is needed.
                row.descriptor.id
            case .divider:
                "expanded-divider"
            case .links:
                "provider-links"
            }
        }

        /// Whether this row is a metric. A card made only of a divider/caret and links has nothing to
        /// show, which is what an emptied provider used to render.
        var isMetric: Bool {
            if case .metric = self { return true }
            return false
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

    private func resolveRows() -> ResolvedCard {
        // Resolve each row's descriptor + data exactly once per render, then reuse it for the
        // visibility decision, the neighbor-aware condensing rule, and the row itself.
        let isExpanded = layout.isProviderExpanded(group.provider.id)
        let rows = ProviderSectionVisibility.resolveMetrics(
            always: group.alwaysShownWidgets,
            onDemand: group.expandedWidgets,
            isExpanded: isExpanded,
            resolve: resolvedRow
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
                hasExpandedMetrics: group.hasExpandedMetrics,
                isExpanded: isExpanded,
                links: group.provider.visibleLinks
            ),
            condensedIDs: condensedIDs,
            hasVisibleRow: rows.hasVisibleMetric
        )
    }

    /// The card body, split out so `container` can decide whether to render one at all.
    private func card(
        cardRows: [DashboardMetricCardRow],
        condensedIDs: Set<String>,
        providerID: String,
        isExpanded: Bool
    ) -> some View {
        // Same card builder the lifted preview uses, so the floating chip can't drift from the live card.
        DashboardMetricCard {
            // One stable list keeps the drag-owning metric row alive when it crosses the caret boundary.
            // Separate always-shown/expanded loops can tear that source view down before `onEnded` fires,
            // leaving the lift overlay visible until another drag forces a reset.
            ForEach(cardRows) { cardRow in
                switch cardRow {
                case .metric(let entry):
                    row(entry.descriptor, data: entry.data, in: providerID,
                        condensedTop: condensedIDs.contains(entry.descriptor.id))
                case .links(let links):
                    ProviderLinksView(links: links)
                case .divider:
                    expandToggle(providerID: providerID, isExpanded: isExpanded)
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
<<<<<<< HEAD
    private func resolvedRow(_ widget: PlacedWidget) -> ResolvedRow? {
        guard let descriptor = layout.descriptor(for: widget) else { return nil }
        let data = dataStore.data(for: descriptor)
        guard ProviderSectionVisibility.shouldRenderMetricRow(
            providerID: descriptor.providerID,
            descriptorID: descriptor.id,
            hasData: data.hasData,
            errorCategory: dataStore.errorCategory(for: descriptor.providerID),
            explicitlyEnabled: layout.explicitlyEnabledMetricIDs.contains(descriptor.id)
        ), layout.showsRow(descriptor, hasData: data.hasData) else { return nil }
        return ResolvedRow(widget: widget, descriptor: descriptor, data: data)
=======
    private func resolvedRows(_ widgets: [PlacedWidget]) -> [ResolvedRow] {
        widgets.compactMap { widget -> ResolvedRow? in
            guard let descriptor = layout.descriptor(for: widget) else { return nil }
            let data = dataStore.widgetDataByDescriptorID[descriptor.id] ?? dataStore.data(for: descriptor)
            if !ProviderSectionVisibility.shouldRenderMetricRow(
                providerID: descriptor.providerID,
                descriptorID: descriptor.id,
                hasData: data.hasData,
                errorCategory: dataStore.errorCategory(for: descriptor.providerID),
                explicitlyEnabled: layout.explicitlyEnabledMetricIDs.contains(descriptor.id)
            ) {
                return nil
            }
            guard layout.showsRow(descriptor, hasData: data.hasData) else { return nil }
            return ResolvedRow(
                widget: widget,
                descriptor: descriptor,
                data: data
            )
        }
>>>>>>> t3/complete-rust-port
    }

    private func metricCardRows(
        alwaysRows: [ResolvedRow],
        expandedRows: [ResolvedRow],
        hasExpandedMetrics: Bool,
        isExpanded: Bool,
        links: [ProviderLink]
    ) -> [DashboardMetricCardRow] {
        // #596: provider quick-link buttons live INSIDE the collapsible expanded section, pinned at its
        // bottom, so collapsing the caret hides them along with the expanded metrics — they're part of
        // the expander, not always-visible chrome. The caret shows for any provider with expanded
        // content (metrics OR links), so a links-only provider still gets a caret to reveal its buttons.
        let hasLinks = !links.isEmpty
        let hasExpandedContent = hasExpandedMetrics || hasLinks
        return alwaysRows.map(DashboardMetricCardRow.metric)
            + (hasExpandedContent ? [.divider] : [])
            + (isExpanded && !expandedRows.isEmpty ? expandedRows.map(DashboardMetricCardRow.metric) : [])
            + (isExpanded && hasLinks ? [.links(links)] : [])
    }

    /// The centered caret at the bottom of a provider card that reveals or hides its On Demand metrics
    /// and quick links. Rendered whenever the provider has either kind of expanded content.
    private func expandToggle(providerID: String, isExpanded: Bool) -> some View {
        Button {
            withAnimation(Motion.spring) {
                _ = layout.setProviderExpanded(!isExpanded, for: providerID)
            }
        } label: {
            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14, height: 14)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .reorderFrame(
            id: expandedDividerID(for: providerID),
            in: .named(reorderSpaceName)
        )
        .accessibilityLabel(isExpanded ? "Show less" : "Show more")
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
            condensedTop: condensedTop
        )
            .contentShape(Rectangle())
            .opacity(activeMetricID == descriptor.id ? 0 : 1)
            .highPriorityGesture(metricDragGesture(for: descriptor, providerID: providerID))
            .contextMenu { rowMenu(descriptor, providerID: providerID) }
            .reorderFrame(id: descriptor.id, in: .named(reorderSpaceName))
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
            Button(layout.isPinned(descriptor.id) ? "Unstar" : "Star for menu bar") {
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

    /// From the dashboard, jump straight into this provider's Customize metrics (L2), not the provider list.
    private func openCustomize(for providerID: String) {
        // Context menus host on the dashboard tree. Leaving for Customize synchronously would tear
        // that host down while NSMenu is still dismissing — same Menu-host race as Options ▸ Customize.
        MenuHostSafeNavigation.afterMenuDismiss {
            withAnimation(Motion.modeSwitch) {
                layout.customizeProviderID = providerID
                layout.isEditing = true
            }
        }
    }

    private func refreshProvider(_ providerID: String) {
        Task {
            await withManualRefresh {
                await withThrottledFullAccounting {
                    await dataStore.refresh(providerID: providerID, force: true)
                }
            }
        }
    }

    /// A visible error-button retry is aimed at restoring the provider's live status. Publish that
    /// result as soon as auth/API work finishes, then fold local token history in a separate task so
    /// the error action isn't held open by accounting work.
    private func retryProvider(_ providerID: String) {
        Task {
            let attempt = await withManualRefresh {
                let manualActionID = ProviderRefreshContext.manualActionID
                let interactionGate = ProviderRefreshContext.credentialInteractionGate
                let outcome = await withThrottledPanelMeters {
                    await dataStore.refresh(providerID: providerID, force: true)
                }
                return (outcome, manualActionID, interactionGate)
            }
            guard attempt.0 == .refreshed || attempt.0 == .failed else { return }

            Task { @MainActor in
                _ = await dataStore.refreshProviderHistoryAfterRetry(
                    providerID: providerID,
                    manualActionID: attempt.1,
                    credentialInteractionGate: attempt.2
                )
            }
        }
    }

    private func metricDragGesture(for descriptor: WidgetDescriptor, providerID: String) -> some Gesture {
        reorderDragGesture(
            id: descriptor.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeMetricID,
            lift: $reorderLift,
            makeLift: { makeMetricLift(for: descriptor, value: $0) },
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
        // The caret is a drop target whenever the expanded section is open — including a links-only
        // section (buttons but no expanded metrics), so a metric can be dragged past the caret to tuck
        // it below the fold even when only buttons are showing there.
        let hasExpandedContent = group.hasExpandedMetrics || !group.provider.visibleLinks.isEmpty
        guard hasExpandedContent, layout.isProviderExpanded(providerID) else { return alwaysShown }
        let expanded = group.expandedWidgets.compactMap { layout.descriptor(for: $0)?.id }
        return alwaysShown + [expandedDividerID(for: providerID)] + expanded
    }

    private func makeMetricLift(for descriptor: WidgetDescriptor, value: DragGesture.Value) -> ReorderLift? {
        ReorderLift.make(
            id: descriptor.id,
            payload: .dashboardMetric(data: dataStore.widgetDataByDescriptorID[descriptor.id]
                ?? dataStore.data(for: descriptor)),
            value: value,
            frames: frameStore.frames
        )
    }
}

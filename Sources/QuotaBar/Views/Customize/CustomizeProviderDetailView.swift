import SwiftUI

/// The Customize detail for one provider (L2): two distinct cards — **Always Visible** (shown on the
/// dashboard card) and **On Demand** (tucked behind the card's caret). Drag a metric by its grip
/// onto a row in the other card to move it across; an empty card shows a small dashed "Drag metrics
/// here" drop zone that's also the drop target for moving a metric into it. Each metric row is
/// grip · name · star · toggle (drag left, toggle right — same shape as the provider rows). The star
/// is always visible: outline when not starred, filled accent when starred; tapping it pops a
/// transient confirmation pill (and an orange denial pill over the per-provider cap). Providers that
/// need an API key get their own "API Key" section here too.
///
/// The drag gesture lives on the container, not on each row. With a per-row gesture, SwiftUI tears
/// down the dragged row (and its gesture) when it crosses between the two cards' `ForEach`es,
/// dropping the drag mid-gesture. A single container-level gesture stays attached to the persistent
/// section stack, so the drag survives the cross — no force-drop, no stuck overlay. Each row's grip
/// publishes its own frame so the container gesture can tell which row a drag started on.
struct CustomizeProviderDetailView: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    @Environment(LayoutStore.self) private var layout
    @Environment(AppContainer.self) private var container
    let providerID: String
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var activeMetricID: String?
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(AccountNamePrivacySetting.key) private var maskAccountNames = AccountNamePrivacySetting.defaultValue

    var body: some View {
        if let group = layout.customizeDetail(for: providerID) {
            VStack(alignment: .leading, spacing: density.sectionSpacing) {
                providerSection
                menuBarVisibilitySection(providerID: group.provider.id)
                metricSections(group)
                    .simultaneousGesture(metricDragGesture())
                if ProviderAccountID.family(of: providerID) == "codex" {
                    CodexAccountsSection(
                        accounts: container.codexAccounts,
                        registration: container.codexAccountRegistration,
                        autoReset: container.codexAutoReset
                    )
                }
                if let keyProvider = container.apiKeyProviders.first(where: { $0.provider.id == providerID }) {
                    APIKeysSection(provider: keyProvider)
                }
                if let goProvider = container.goKeyProviders.first(where: { $0.provider.id == providerID }) {
                    OpenCodeGoKeysSection(provider: goProvider)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(Motion.spring, value: layout.expandedMetricIDs)
            .onChange(of: providerID) { _, _ in activeMetricID = nil }
        } else {
            SettingsSection("Provider Unavailable") {
                SettingsCaption("This provider or account is no longer registered. Return to Customize to choose another provider.")
                SettingsDivider()
                SettingsActionButton("Back to Customize") {
                    _ = withAnimation(Motion.modeSwitch) { layout.navigateBack() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var providerSection: some View {
        let family = CustomizeAccountFamily.label(for: providerID)
        let accounts = family.map { family in
            layout.customizeProviderRows.filter { CustomizeAccountFamily.label(for: $0.id) == family }
        } ?? []
        let subject = family == "Claude" ? "Source" : "Account"
        return SettingsSection(accounts.count > 1 ? subject : "Provider") {
            if accounts.count > 1 {
                SettingsRow(subject) {
                    Picker(subject, selection: Binding(
                        get: { providerID },
                        set: { layout.customizeProviderID = $0 }
                    )) {
                        ForEach(Array(accounts.enumerated()), id: \.element.id) { index, row in
                            let label = "\(subject) \(index + 1)"
                            let historyOnly = container.dataStore.isClaudeHistoryOnly(providerID: row.id)
                            Text(historyOnly ? "\(label) (History Only)" : maskAccountNames ? label : row.provider.displayName)
                                .tag(row.id)
                        }
                    }
                    .labelsHidden()
                }
                SettingsDivider()
            }
            SettingsToggleRow(accounts.count > 1 ? "Enable This \(subject)" : "Enable Provider", isOn: Binding(
                get: { container.enablement.isEnabled(providerID) },
                set: { container.enablement.setEnabled($0, for: providerID) }
            ))
            if !container.enablement.isEnabled(providerID),
               ProviderUsageVisibility.hasSavedDailyUsage(container.dataStore.snapshots[providerID]?.usageHistory)
                   || container.dataStore.excludedRetainedHistoryIDs.contains(providerID) {
                SettingsDivider()
                SettingsToggleRow("Show Saved Usage", isOn: Binding(
                    get: { !container.dataStore.excludedRetainedHistoryIDs.contains(providerID) },
                    set: { container.dataStore.setTurnedOffUsageIncluded($0, for: providerID) }
                ))
                SettingsCaption("Turn this off to hide this provider’s saved usage from Total Spend and History. Nothing is deleted. Turning the provider back on always shows its live usage.")
                if !layout.showsDisabledProviderUsage {
                    SettingsCaption("Show Turned-Off Providers in Settings → Usage & Spend is off. This preference applies when that setting is on.")
                }
            }
        }
    }

    private func menuBarVisibilitySection(providerID: String) -> some View {
        let isCodex = ProviderAccountID.family(of: providerID) == "codex"
        let isSuppressed = isCodex && layout.suppressCodexMenuBar
        let isVisible = layout.isMenuBarProviderVisible(for: providerID)
        let pinned = layout.pinnedMetrics(for: providerID)
        return SettingsSection("Menu Bar") {
            SettingsToggleRow(isCodex ? "Show This Account’s Stars" : "Show Starred Metrics", isOn: Binding(
                get: { layout.isMenuBarProviderVisible(for: providerID) },
                set: { layout.setMenuBarProviderVisible($0, for: providerID) }
            ))
            .disabled(isSuppressed)
            if !layout.showsMenuBarUsage {
                SettingsCaption("Menu bar usage is turned off in Settings → Menu Bar Metrics. Your visibility and stars are saved.")
            } else if isSuppressed {
                SettingsCaption("All Codex accounts are hidden in Settings → Menu Bar Metrics. This account’s visibility and stars are saved.")
            } else if isVisible && !container.enablement.isEnabled(providerID) {
                SettingsCaption("Enable this provider to show its stars in the menu bar.")
            } else if isVisible && pinned.isEmpty {
                SettingsCaption("Star up to \(LayoutStore.maxPinsPerProvider) metrics below to show them here.")
            } else if isVisible && pinned.count >= LayoutStore.maxPinsPerProvider {
                SettingsCaption("\(pinned.count) of \(LayoutStore.maxPinsPerProvider) stars used. Unstar a metric below to star another.")
            }
            SettingsDivider()
            DisclosureGroup {
                SettingsToggleRow("Snooze at the Usage Threshold", isOn: Binding(
                    get: { container.snooze.isSubscriptionEnabled(providerID) },
                    set: { container.snooze.setSubscriptionEnabled(providerID, enabled: $0) }
                ))
                snoozeActions(providerID: providerID, pinned: pinned)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Snooze Options")
                    if let status = snoozeStatus(providerID: providerID, pinned: pinned), status.isSnoozed {
                        Text(status.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, density.controlRowPadding)
        }
    }

    private func snoozeStatus(providerID: String, pinned: [WidgetDescriptor]) -> SnoozeStatus? {
        container.snooze.statusText(for: providerID, pinnedMetrics: pinned, data: menuBarData)
    }

    private func menuBarData(_ metric: WidgetDescriptor) -> WidgetData {
        container.dataStore.widgetDataByDescriptorID[metric.id] ?? container.dataStore.data(for: metric)
    }

    @ViewBuilder
    private func snoozeActions(providerID: String, pinned: [WidgetDescriptor]) -> some View {
        let snooze = container.snooze
        if let until = snooze.manualSnoozeUntil[providerID], until > Date() {
            SettingsActionButton("End Manual Snooze") {
                snooze.unSnooze(providerID: providerID)
            }
        } else if let resetsAt = snooze.nextReset(pinnedMetrics: pinned, data: menuBarData) {
            SettingsActionButton("Snooze Until Next Reset") {
                snooze.snoozeUntilReset(providerID: providerID, resetsAt: resetsAt)
            }
        }
        if !snooze.isEnabled {
            SettingsCaption("Turn on Snooze Low Usage in Settings → Menu Bar Metrics to snooze automatically.")
        }
    }

    private func metricSections(_ group: ProviderMetrics) -> some View {
        let hasEnabledAlwaysVisible = group.alwaysShownMetrics.contains { layout.isMetricEnabled($0.id) }
        let hasEnabledOnDemand = group.expandedMetrics.contains { layout.isMetricEnabled($0.id) }
        let promotesOnDemand = !hasEnabledAlwaysVisible && hasEnabledOnDemand
        return VStack(alignment: .leading, spacing: density.sectionSpacing) {
            metricSection("Always Visible", metrics: group.alwaysShownMetrics, providerID: group.provider.id)
            metricSection(
                "On Demand",
                metrics: group.expandedMetrics,
                providerID: group.provider.id,
                footerCaption: promotesOnDemand
                    ? "At least one metric stays visible on the dashboard card. Enable an Always Visible metric above to tuck these behind the expand caret."
                    : nil
            )
        }
    }

    // MARK: - Metric sections

    private func metricSection(
        _ title: String,
        metrics: [WidgetDescriptor],
        providerID: String,
        footerCaption: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: density.headerToCardSpacing) {
            Text(title)
                .microLabel()
                .accessibilityAddTraits(.isHeader)
                .groupHeaderInset()
            VStack(spacing: 0) {
                if metrics.isEmpty {
                    emptyDropZone(providerID: providerID)
                } else {
                    ForEach(metrics, id: \.id) { metric in
                        metricRow(metric, in: providerID, alongside: metrics)
                    }
                }
                if let footerCaption {
                    SettingsDivider()
                    SettingsCaption(footerCaption)
                }
            }
            .cardSurface()
        }
    }

    /// A small dashed drop target shown when a section is empty, so there's always somewhere to drop
    /// a metric into. It carries the divider's reorder frame — dropping a metric here moves it into
    /// this section via `applyMetricDividerOrder` (the sentinel sits at the empty section's edge).
    private func emptyDropZone(providerID: String) -> some View {
        let yOutset = max(0, (density.estimatedMetricRowHeight - 30) / 2)
        return panelStyle.shape(cornerRadius: 8)
            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            .foregroundStyle(.tertiary)
            .frame(height: 30)
            .padding(8)
            .overlay(
                Text("Drag metrics here")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            )
            .reorderFrame(id: expandedDividerID(for: providerID), in: frameStore, yOutset: yOutset)
            .accessibilityLabel("Drag metrics here")
    }

    private func metricRow(_ metric: WidgetDescriptor, in providerID: String, alongside metrics: [WidgetDescriptor]) -> some View {
        let isActive = activeMetricID == metric.id
        let title = container.dataStore.spendPeriods.title(for: metric)
        return CustomizeMetricRow(
            title: title,
            // The grip is visual-only and publishes its frame (id "grip:<metric>") so the container
            // gesture can tell which row a drag started on. The drag gesture itself is on the section
            // stack, not the grip — see `metricDragGesture`.
            handle: { grip in
                AnyView(grip.reorderFrame(id: "grip:\(metric.id)", in: frameStore))
            },
            trailing: {
                StarButton(metric: metric, title: title)
                Toggle("Show \(title) on Dashboard", isOn: Binding(
                    get: { layout.isMetricEnabled(metric.id) },
                    set: { layout.setMetricEnabled(metric.id, $0) }
                ))
                .settingsSwitchStyle()
            }
        )
        .contentShape(Rectangle())
        .opacity(isActive ? 0 : 1)
        .reorderFrame(id: metric.id, in: frameStore)
        .contextMenu { metricMoveActions(metric.id, in: providerID, alongside: metrics) }
        .accessibilityActions { metricMoveActions(metric.id, in: providerID, alongside: metrics) }
    }

    @ViewBuilder
    private func metricMoveActions(_ metricID: String, in providerID: String, alongside metrics: [WidgetDescriptor]) -> some View {
        if let index = metrics.firstIndex(where: { $0.id == metricID }) {
            if index > metrics.startIndex {
                Button("Move Up") { layout.reorderMetric(dragged: metricID, target: metrics[index - 1].id, in: providerID) }
            }
            if index < metrics.count - 1 {
                Button("Move Down") { layout.reorderMetric(dragged: metricID, target: metrics[index + 1].id, in: providerID) }
            }
        }
        let isOnDemand = layout.expandedMetricIDs.contains(metricID)
        Button(isOnDemand ? "Move to Always Visible" : "Move to On Demand") {
            guard let group = layout.customizeDetail(for: providerID) else { return }
            let always = group.alwaysShownMetrics.map(\.id).filter { $0 != metricID }
            let onDemand = group.expandedMetrics.map(\.id).filter { $0 != metricID }
            let divider = expandedDividerID(for: providerID)
            let middle = isOnDemand ? [metricID, divider] : [divider, metricID]
            MenuHostSafeNavigation.afterMenuDismiss {
                withAnimation(Motion.spring) {
                    _ = layout.applyMetricDividerOrder(always + middle + onDemand, dragged: metricID,
                                                       dividerID: divider, in: providerID)
                }
            }
        }
    }

    // MARK: - Container drag-reorder

    /// One drag gesture on the section stack (not per-row), so it survives a metric crossing between
    /// the two cards. On start, the grip under the pointer identifies the dragged metric; afterwards
    /// it tracks the pointer, hit-tests row + divider frames, and reorders through
    /// `applyMetricDividerOrder`.
    private func metricDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(reorderSpaceName))
            .onChanged { value in
                if activeMetricID == nil {
                    if let id = metricID(at: frameStore.contentPoint(for: value.startLocation)) {
                        activeMetricID = id
                        if let lift = makeLift(metricID: id, value: value) {
                            reorderLift = lift
                        }
                    }
                }
                guard let id = activeMetricID else { return }
                // A drag is one user action; `applyMetricDividerOrder` below fires once per row crossed.
                // Without this scope each crossing recorded its own undo step.
                layout.beginCoalescedEdit()
                reorderLift?.location = value.location
                let divider = expandedDividerID(for: providerID)
                let ordered = reorderTargetIDs(for: providerID)
                guard let target = reorderTarget(
                    at: frameStore.contentPoint(for: value.location),
                    in: frameStore.frames,
                    excluding: id,
                    orderedIDs: ordered
                ),
                      let next = LayoutStore.reordered(ordered, dragged: id, target: target) else { return }
                withAnimation(Motion.spring) {
                    _ = layout.applyMetricDividerOrder(next, dragged: id, dividerID: divider, in: providerID)
                }
            }
            .onEnded { _ in
                activeMetricID = nil
                reorderLift = nil
                // Close unconditionally: a drag that ended where it started still closes here, and an
                // open scope would swallow every later undo step.
                layout.endCoalescedEdit()
            }
    }

    /// The metric a drag started on, by hit-testing the drag start against the grip frames
    /// ("grip:<metric>" entries in the frame store). Nil when the drag didn't start on a grip.
    private func metricID(at point: CGPoint) -> String? {
        for (key, frame) in frameStore.frames {
            guard key.hasPrefix("grip:"), frame.insetBy(dx: 0, dy: -2).contains(point) else { continue }
            return String(key.dropFirst("grip:".count))
        }
        return nil
    }

    private func reorderTargetIDs(for providerID: String) -> [String] {
        layout.metricOrderWithDivider(for: providerID, dividerID: expandedDividerID(for: providerID))
    }

    private func expandedDividerID(for providerID: String) -> String {
        "\(providerID)::expanded-divider"
    }

    private func makeLift(metricID: String, value: DragGesture.Value) -> ReorderLift? {
        let title = layout.registry.descriptor(id: metricID)
            .map(container.dataStore.spendPeriods.title(for:)) ?? ""
        return ReorderLift.make(
            id: metricID,
            payload: .customizeMetric(title: title),
            value: value,
            frameStore: frameStore
        )
    }
}

/// The star (menu-bar pin) control on a metric row — always visible: an outline star when not
/// starred, a filled accent star when starred. Tapping it pops a transient confirmation pill (green
/// "Starred for menu bar" / "Removed from menu bar"); a denied tap over the per-provider cap shakes
/// the star and pops an orange denial pill. No tooltips.
private struct StarButton: View {
    let metric: WidgetDescriptor
    /// The row's visible name, which can differ from `metric.title` for spend periods.
    let title: String
    @Environment(LayoutStore.self) private var layout
    @State private var shakeTrigger = 0

    var body: some View {
        if metric.pinnable {
            let pinned = layout.isPinned(metric.id)
            Button {
                if layout.canPin(metric.id) {
                    layout.togglePin(metric.id)
                    layout.presentCustomizationNotice(pinned ? "Removed from menu bar" : "Starred for menu bar")
                } else {
                    shakeTrigger += 1
                    layout.presentCustomizationNotice(layout.pinDenialReason(metric.id) ?? "Up to 2 stars per provider", tone: .notice)
                }
            } label: {
                Image(systemName: pinned ? "star.fill" : "star")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
            .accessibilityLabel(pinned ? "Unstar \(title)" : "Star \(title) for Menu Bar")
            .denyShake(trigger: shakeTrigger)
            .animation(Motion.spring, value: pinned)
        }
    }
}

import SwiftUI

/// The Customize provider list (L1): every known provider as a row, in the user's saved order —
/// including disabled ones, so the user can re-enable them or open their detail. Single-provider
/// rows have a switch. Account families show how many are enabled and open to account controls.
/// Enabled providers drag-reorder by the leading grip; tapping a row opens
/// L2 (`layout.customizeProviderID = id`).
struct CustomizeProviderListView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(AppContainer.self) private var container
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var activeProviderID: String?
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(AccountNamePrivacySetting.key) private var maskAccountNames = AccountNamePrivacySetting.defaultValue

    private struct Group: Identifiable {
        let row: ProviderRow
        let family: String?
        let members: [ProviderRow]
        var id: String { row.id }
    }

    private var groups: [Group] {
        let rows = layout.customizeProviderRows
        let grouped = Dictionary(grouping: rows) { CustomizeAccountFamily.label(for: $0.id) ?? $0.id }
        return rows.compactMap { row in
            let family = CustomizeAccountFamily.label(for: row.id)
            let key = family ?? row.id
            guard let members = grouped[key], members.first?.id == row.id else { return nil }
            return Group(row: row, family: family, members: members)
        }
    }

    var body: some View {
        let providerGroups = groups
        let enabled = providerGroups.filter { $0.members.contains(where: \.isEnabled) }
        let available = providerGroups.filter { !$0.members.contains(where: \.isEnabled) }
        VStack(alignment: .leading, spacing: density.sectionSpacing) {
            providerSection("Enabled Providers", groups: enabled)
            if !available.isEmpty {
                setupDiscoverySummary(for: available)
                providerSection("Available Providers", groups: available)
            }
            savedHistorySection
            ProviderHealthSection()
        }
        .animation(Motion.spring, value: providerGroups.map(\.id))
        .animation(Motion.spring, value: container.providerSetupDiscovery.isScanning)
        .animation(Motion.spring, value: container.providerSetupDiscovery.foundProviderIDs)
        .onAppear { container.discoverLocalProviderSetups() }
    }

    @ViewBuilder
    private var savedHistorySection: some View {
        let histories = container.dataStore.removedProviderHistory
        if !histories.isEmpty {
            SettingsSection("Saved History") {
                // Keep the excluded rows here so the user can restore them. Use stable row IDs,
                // and distinguish equally named masked accounts without exposing their suffixes.
                let names = histories.map { history in
                    let name = history.provider.displayName
                    return maskAccountNames ? AccountNameText.splitAccountSuffix(name)?.family ?? name : name
                }
                ForEach(Array(histories.enumerated()), id: \.element.id) { index, history in
                    if index > 0 { SettingsDivider() }
                    let name = names[index]
                    let matching = names.indices.filter { names[$0] == name }
                    let label = matching.count > 1
                        ? "\(name) (\((matching.firstIndex(of: index) ?? 0) + 1))" : name
                    SettingsToggleRow("Include \(label)", isOn: Binding(
                        get: { !container.dataStore.excludedRetainedHistoryIDs.contains(history.id) },
                        set: { container.dataStore.setRetainedHistoryIncluded($0, for: history.id) }
                    ))
                }
                SettingsCaption("Choose whether saved history from removed providers counts in Total Spend and History. Turning a switch off does not delete usage.")
            }
        }
    }

    @ViewBuilder
    private func providerSection(_ title: String, groups: [Group]) -> some View {
        if !groups.isEmpty {
            SettingsSection(title) {
                ForEach(groups) { group in
                    providerRow(group.row, family: group.family, accounts: group.members)
                }
            }
        }
    }

    private func setupDiscoverySummary(for available: [Group]) -> some View {
        let discovery = container.providerSetupDiscovery
        let count = available.count { group in
            group.members.contains { discovery.hasLocalSetup(for: $0.id) }
        }
        let message: String
        if discovery.isScanning {
            message = "Checking this Mac for supported provider setups…"
        } else if !discovery.hasScanned {
            message = "Provider setups are checked locally when this list opens."
        } else if count > 0 {
            message = count == 1 ? "Found one setup below." : "Found \(count) setups below."
        } else {
            message = "No local setups found for available providers."
        }

        return HStack(spacing: 10) {
            Image(systemName: discovery.isScanning ? "magnifyingglass" : "checkmark.circle")
                .foregroundStyle(.secondary)
            Text(message)
                .font(.system(size: density.planBadgePointSize))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Rescan") { container.discoverLocalProviderSetups(rescan: true) }
                .buttonStyle(.plain)
                .font(.system(size: density.planBadgePointSize, weight: .semibold))
                .disabled(discovery.isScanning)
                .accessibilityLabel("Scan for provider setups again")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .cardSurface()
    }

    private func providerRow(_ row: ProviderRow, family: String?, accounts: [ProviderRow]) -> some View {
        let grouped = accounts.count > 1
        let isEnabled = accounts.contains(where: \.isEnabled)
        let provider = grouped && family != nil
            ? Provider(id: row.id, displayName: family ?? row.provider.displayName, icon: row.provider.icon)
            : row.provider
        let enabledCount = accounts.count(where: \.isEnabled)
        let accountSummary = grouped
            ? "\(enabledCount) of \(accounts.count) \(family == "Claude" ? "sources" : "accounts") enabled"
            : nil
        let hasLocalSetup = accounts.contains { container.providerSetupDiscovery.hasLocalSetup(for: $0.id) }
        return ProviderListRow(
            provider: provider,
            isEnabled: isEnabled,
            metricCount: row.metricCount,
            hasLocalSetup: hasLocalSetup,
            accountSummary: accountSummary,
            // Active groups can move together by their grip. Every row can open its details.
            handle: { grip in
                if isEnabled {
                    AnyView(grip.highPriorityGesture(providerDragGesture(
                        for: row, display: provider, accountSummary: accountSummary, hasLocalSetup: hasLocalSetup
                    )))
                } else {
                    grip
                }
            },
            onToggle: { container.enablement.setEnabled($0, for: row.id) },
            onOpen: { withAnimation(Motion.spring) { layout.customizeProviderID = (accounts.first(where: \.isEnabled) ?? row).id } }
        )
        .opacity(activeProviderID == row.id ? 0 : 1)
        .reorderFrame(id: row.id, in: frameStore)
        .contextMenu {
            accountActions(for: accounts, isClaude: family == "Claude")
            providerMoveActions(for: row.id)
        }
        .accessibilityActions {
            accountActions(for: accounts, isClaude: family == "Claude")
            providerMoveActions(for: row.id)
        }
    }

    @ViewBuilder
    private func accountActions(for accounts: [ProviderRow], isClaude: Bool) -> some View {
        if accounts.count > 1 {
            if accounts.contains(where: { !$0.isEnabled }) {
                Button(isClaude ? "Enable All Sources" : "Enable All Accounts") { setEnabled(true, for: accounts) }
            }
            if accounts.contains(where: \.isEnabled) {
                Button(isClaude ? "Disable All Sources" : "Disable All Accounts") { setEnabled(false, for: accounts) }
            }
        }
    }

    private func setEnabled(_ enabled: Bool, for accounts: [ProviderRow]) {
        MenuHostSafeNavigation.afterMenuDismiss {
            for account in accounts {
                container.enablement.setEnabled(enabled, for: account.id)
            }
        }
    }

    @ViewBuilder
    private func providerMoveActions(for providerID: String) -> some View {
        let ordered = groups.filter { $0.members.contains(where: \.isEnabled) }.map(\.id)
        if let index = ordered.firstIndex(of: providerID) {
            if index > ordered.startIndex {
                Button("Move Up") { moveProvider(providerID, to: ordered[index - 1]) }
            }
            if index < ordered.count - 1 {
                Button("Move Down") { moveProvider(providerID, to: ordered[index + 1]) }
            }
        }
    }

    private func moveProvider(_ providerID: String, to target: String) {
        withAnimation(Motion.spring) {
            _ = layout.reorderAnyProvider(dragged: providerID, target: target, bundleKey: CustomizeAccountFamily.label)
        }
    }

    private func providerDragGesture(
        for row: ProviderRow, display: Provider, accountSummary: String?, hasLocalSetup: Bool
    ) -> some Gesture {
        reorderDragGesture(
            id: row.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeProviderID,
            lift: $reorderLift,
            makeLift: { value in
                ReorderLift.make(
                    id: row.id,
                    payload: .customizeProviderRow(
                        provider: display, isEnabled: true, metricCount: row.metricCount,
                        hasLocalSetup: hasLocalSetup, accountSummary: accountSummary
                    ),
                    value: value,
                    frameStore: frameStore
                )
            },
            orderedIDs: {
                groups.filter { $0.members.contains(where: \.isEnabled) }.map(\.id)
            },
            reorder: { target in
                layout.reorderAnyProvider(dragged: row.id, target: target, bundleKey: CustomizeAccountFamily.label)
            },
            onEditBegan: { layout.beginCoalescedEdit() },
            onEditEnded: { layout.endCoalescedEdit() }
        )
    }
}

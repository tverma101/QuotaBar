import SwiftUI

/// The Customize provider list (L1): every known provider as a row, in the user's saved order —
/// including disabled ones (greyed), so the user can re-enable them or open their detail. Each row
/// carries an on/off toggle, a metric-count label, and a chevron into the provider's detail (L2).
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
                setupDiscoverySummary
                providerSection("Available Providers", groups: available)
            }
            ProviderHealthSection()
        }
        .animation(Motion.spring, value: providerGroups.map(\.id))
        .animation(Motion.spring, value: container.providerSetupDiscovery.isScanning)
        .animation(Motion.spring, value: container.providerSetupDiscovery.foundProviderIDs)
        .onAppear { container.discoverLocalProviderSetups() }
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

    private var setupDiscoverySummary: some View {
        let discovery = container.providerSetupDiscovery
        let message: String
        if discovery.isScanning {
            message = "Checking this Mac for supported provider setups…"
        } else if !discovery.hasScanned {
            message = "Provider setups are checked locally when this list opens."
        } else if discovery.foundProviderFamilyCount > 0 {
            let count = discovery.foundProviderFamilyCount
            let noun = count == 1 ? "provider" : "providers"
            message = "Found setups for \(count) \(noun). Choose which to turn on below."
        } else {
            message = "No local setups found. You can still configure any provider below."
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
        let countLabel = grouped ? "\(accounts.count) \(family == "Claude" ? "sources" : "accounts")" : nil
        return ProviderListRow(
            provider: provider,
            isEnabled: isEnabled,
            metricCount: row.metricCount,
            hasLocalSetup: accounts.contains { container.providerSetupDiscovery.hasLocalSetup(for: $0.id) },
            subtitle: countLabel,
            // Active groups can move together by their grip. Every row can open its details.
            handle: { grip in
                if isEnabled {
                    AnyView(grip.highPriorityGesture(providerDragGesture(for: row, display: provider, subtitle: countLabel)))
                } else {
                    grip
                }
            },
            onToggle: { enabled in
                for account in accounts where account.isEnabled != enabled {
                    container.enablement.setEnabled(enabled, for: account.id)
                }
            },
            onOpen: { withAnimation(Motion.spring) { layout.customizeProviderID = (accounts.first(where: \.isEnabled) ?? row).id } }
        )
        .opacity(activeProviderID == row.id ? 0 : 1)
        .reorderFrame(id: row.id, in: frameStore)
        .contextMenu { providerMoveActions(for: row.id) }
        .accessibilityActions { providerMoveActions(for: row.id) }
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

    private func providerDragGesture(for row: ProviderRow, display: Provider, subtitle: String?) -> some Gesture {
        reorderDragGesture(
            id: row.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeProviderID,
            lift: $reorderLift,
            makeLift: { makeProviderLift(for: row, display: display, subtitle: subtitle, value: $0) },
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

    private func makeProviderLift(for row: ProviderRow, display: Provider, subtitle: String?, value: DragGesture.Value) -> ReorderLift? {
        ReorderLift.make(
            id: row.id,
            payload: .customizeProviderRow(
                provider: display,
                isEnabled: true,
                metricCount: row.metricCount,
                hasLocalSetup: container.providerSetupDiscovery.hasLocalSetup(for: row.id),
                subtitle: subtitle
            ),
            value: value,
            frameStore: frameStore
        )
    }
}

import SwiftUI

/// A compact list of every provider, including disabled providers, using the dashboard's saved order.
/// Combined Codex accounts show as one row — the dashboard shows them as one card — and move together.
struct ProviderReorderListView: View {
    @Environment(LayoutStore.self) private var layout
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore
    @State private var activeProviderID: String?
    @AppStorage(AccountNamePrivacySetting.key) private var maskEnabled = AccountNamePrivacySetting.defaultValue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Drag a provider or use the arrow buttons to change its position.")
                .font(.caption).foregroundStyle(.secondary).groupHeaderInset()
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    HStack(spacing: 6) {
                        ProviderOrderRow(provider: row.provider, accountCount: row.accountCount)
                            .contentShape(Rectangle())
                            .highPriorityGesture(dragGesture(for: row))
                        moveButton(row: row, offset: -1)
                        moveButton(row: row, offset: 1)
                    }
                    .padding(.trailing, 10)
                        .opacity(activeProviderID == row.id ? 0 : 1)
                        .reorderFrame(id: row.id, in: frameStore)
                }
            }
            .cardSurface()
        }
        .animation(Motion.spring, value: layout.orderedProviderIDs())
    }

    private func moveButton(row: ProviderOrderEntry, offset: Int) -> some View {
        let ordered = rows.map(\.id)
        let target = ordered.firstIndex(of: row.id).map { $0 + offset }
        let direction = offset < 0 ? "up" : "down"
        return Button {
            guard let target, ordered.indices.contains(target) else { return }
            withAnimation(Motion.spring) {
                _ = layout.reorderAnyProvider(dragged: row.id, target: ordered[target])
            }
        } label: {
            Image(systemName: offset < 0 ? "chevron.up" : "chevron.down")
                .frame(width: 20, height: 22)
        }
        .buttonStyle(.borderless)
        .disabled(target.map { !ordered.indices.contains($0) } ?? true)
        .accessibilityLabel("Move \(AccountNameText.accessibleName(row.provider.displayName, maskEnabled: maskEnabled)) \(direction)")
    }

    /// One row per move unit. A bundle's row is its first member, where the combined card renders.
    private var rows: [ProviderOrderEntry] {
        let providers = Dictionary(layout.customizeProviderRows.map { ($0.id, $0.provider) },
                                   uniquingKeysWith: { first, _ in first })
        return ProviderBundles.units(layout.orderedProviderIDs(), key: layout.providerBundleKey)
            .compactMap { unit in
                guard let host = providers[unit[0]] else { return nil }
                guard unit.count > 1 else { return ProviderOrderEntry(provider: host, accountCount: 1) }
                let family = Provider(id: host.id, displayName: "Codex", icon: host.icon, links: host.links)
                return ProviderOrderEntry(provider: family, accountCount: unit.count)
            }
    }

    private func dragGesture(for row: ProviderOrderEntry) -> some Gesture {
        let provider = row.provider
        return reorderDragGesture(
            id: provider.id, coordinateSpaceName: reorderSpaceName, frameStore: frameStore,
            active: $activeProviderID, lift: $reorderLift,
            makeLift: { ReorderLift.make(id: provider.id,
                                        payload: .providerOrder(provider: provider, accountCount: row.accountCount),
                                        value: $0, frameStore: frameStore) },
            // Hit-test the visible rows only: a bundle's hidden members are never drop targets.
            orderedIDs: { rows.map(\.id) },
            reorder: { layout.reorderAnyProvider(dragged: provider.id, target: $0) },
            onEditBegan: { layout.beginCoalescedEdit() },
            onEditEnded: { layout.endCoalescedEdit() }
        )
    }
}

private struct ProviderOrderEntry: Identifiable {
    let provider: Provider
    let accountCount: Int
    var id: String { provider.id }
}

struct ProviderOrderRow: View {
    let provider: Provider
    /// More than one when the row stands for combined accounts.
    var accountCount = 1
    var body: some View {
        HStack(spacing: 10) {
            ReorderGrip()
            ProviderIcon(source: provider.icon).frame(width: 18, height: 18)
            AccountNameText(text: provider.displayName, lineLimit: 1)
            Spacer(minLength: 0)
            if accountCount > 1 {
                Text("\(accountCount) accounts")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

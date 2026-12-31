import AppKit
import SwiftUI

struct QuickActionsView: View {
    @Environment(LayoutStore.self) private var layout
    @AppStorage(AccountNamePrivacySetting.key) private var maskNames = AccountNamePrivacySetting.defaultValue
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    @State private var query = ""
    @State private var cursor = 0

    private var matches: [QuickAction] {
        let providers = layout.orderedProviderIDs().compactMap { id in
            layout.provider(id: id).map { (id: id, name: $0.displayName) }
        }
        return QuickAction.matches(QuickAction.actions(providers: providers, maskNames: maskNames,
                                                      enabled: layout.isProviderEnabled), query: query)
    }

    var body: some View {
        let results = matches
        let selected = min(cursor, results.count - 1)
        ZStack(alignment: .top) {
            Color.black.opacity(0.4)
                .contentShape(Rectangle())
                .onTapGesture { close() }
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    ActionSearchField(text: $query, selected: selected < 0 ? nil : results[selected].title,
                                      move: { step in
                        if !results.isEmpty { cursor = (selected + step + results.count) % results.count }
                    }, submit: {
                        if selected >= 0 { open(results[selected]) }
                    }, cancel: close)
                    Button(action: close) { Image(systemName: "xmark").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close Quick Actions")
                }
                .padding(12)
                Divider()
                if results.isEmpty {
                    Text("No Matching Actions")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 1) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { index, action in
                                    row(action, selected: index == selected).id(action.id)
                                }
                            }
                            .padding(4)
                        }
                        .frame(height: min(280, CGFloat(results.count * 35 + 7)))
                        .onChange(of: results[selected].id) {
                            proxy.scrollTo(results[selected].id)
                        }
                    }
                }
                Divider()
                HStack {
                    Text("↑ ↓ Move")
                    Spacer()
                    Text("Return Open")
                    Spacer()
                    Text("Esc Close")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .accessibilityHidden(true)
            }
            .cardSurface()
            .padding(.horizontal, 12)
            .padding(.top, 14)
        }
        .onChange(of: query) { cursor = 0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick Actions")
        .accessibilityAddTraits(.isModal)
    }

    private func row(_ action: QuickAction, selected: Bool) -> some View {
        Button { open(action) } label: {
            HStack(spacing: 8) {
                Image(systemName: action.icon).frame(width: 16)
                Text(action.title).fontWeight(selected ? .semibold : .regular).lineLimit(1)
                Spacer(minLength: 4)
                Text(action.shortcut ?? action.detail)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize()
                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 8)
            .frame(height: 34)
            .background(.primary.opacity(selected ? 0.1 : 0), in: panelStyle.shape(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func close() { layout.showsQuickActions = false }
    private func open(_ action: QuickAction) {
        withAnimation(Motion.modeSwitch) { layout.openQuickAction(action.id) }
    }
}

/// The field editor owns arrows and Return while editing in a nonactivating panel.
/// Forward those commands only outside a marked-text composition.
private struct ActionSearchField: NSViewRepresentable {
    @Binding var text: String
    let selected: String?
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "Search reports, providers, settings…"
        field.setAccessibilityLabel("Search Actions")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.owner = self
        if field.stringValue != text, field.currentEditor() == nil { field.stringValue = text }
        field.setAccessibilityHelp(selected.map { "Return opens " + $0 } ?? "No Matching Actions")
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: ActionSearchField
        init(_ owner: ActionSearchField) { self.owner = owner }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { owner.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.insertNewline(_:)): owner.submit()
            case #selector(NSResponder.cancelOperation(_:)): owner.cancel()
            default: return false
            }
            return true
        }
    }
}

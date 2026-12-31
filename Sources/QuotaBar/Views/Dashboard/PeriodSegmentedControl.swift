import SwiftUI

/// Tracks the pointer while held and commits the selection once, on release. Buttons keep the
/// same choices available to keyboard navigation and VoiceOver.
struct PeriodSegmentedControl<Period: Hashable>: View {
    @AppStorage(PanelStyleSetting.key) private var panelStyle = PanelStyleSetting.fallback
    let periods: [Period]
    @Binding var selection: Period
    /// Changes what a segment shows: pressing the selected one, holding any of them, or the context menu.
    var onEdit: ((Period) -> Void)? = nil
    var accessibilityTitle = "Period"
    let title: (Period) -> String

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.reduceAnimations) private var reduceAnimations
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @GestureState private var pointer: CGPoint?
    @State private var pressActive = false
    @State private var didHold = false
    @State private var pendingHold: Task<Void, Never>?

    private let inset: CGFloat = 2
    private let height: CGFloat = 26

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let slot = (size.width - 2 * inset) / CGFloat(periods.count)
            let selectedIndex = periods.firstIndex(of: selection) ?? 0
            let previewIndex = pointer.flatMap { index(at: $0, in: size) } ?? selectedIndex
            let selectedCenter = inset + (CGFloat(visualIndex(for: selectedIndex)) + 0.5) * slot
            let followsPointer = !reduceAnimations && !systemReduceMotion
            let pointerCenter = pointer.flatMap { location in
                index(at: location, in: size) == nil ? nil : location.x
            }
            let previewCenter = inset + (CGFloat(visualIndex(for: previewIndex)) + 0.5) * slot
            let center = followsPointer ? pointerCenter ?? selectedCenter : previewCenter

            ZStack(alignment: .topLeading) {
                // Same neutral track + thumb as the dashboard's Total Spend period switch.
                panelStyle.shape(cornerRadius: 8)
                    .fill(panelStyle.isSquare ? Theme.traySurface : Theme.insetFill)
                    .overlay {
                        if panelStyle.isSquare {
                            panelStyle.shape(cornerRadius: 8).strokeBorder(panelStyle.controlLine, lineWidth: 1)
                        }
                    }
                panelStyle.shape(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.09))
                    .overlay {
                        panelStyle.shape(cornerRadius: 6)
                            .strokeBorder(panelStyle.isSquare ? panelStyle.controlLine : Theme.hairline, lineWidth: 1)
                    }
                    .frame(width: max(0, slot), height: height - 2 * inset)
                    .position(
                        x: min(max(center, inset + slot / 2), size.width - inset - slot / 2),
                        y: height / 2
                    )
                    .animation(
                        followsPointer && pointer == nil ? .interactiveSpring(response: 0.23, dampingFraction: 0.86) : nil,
                        value: center
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                HStack(spacing: 0) {
                    ForEach(periods, id: \.self) { period in
                        let isPreviewed = periods[previewIndex] == period
                        segment(period, isPreviewed: isPreviewed)
                    }
                }
                .padding(.horizontal, inset)
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .updating($pointer) { value, pointer, transaction in
                        transaction.animation = nil
                        pointer = value.location
                    }
                    .onChanged { value in
                        trackHold(value, in: size)
                    }
                    .onEnded { value in
                        defer { endHold() }
                        if !didHold, let index = index(at: value.location, in: size) {
                            // A drag that ends back on the selected segment is a cancelled choice, not a press.
                            let isPress = self.index(at: value.startLocation, in: size) == index
                            choose(periods[index], edits: isPress)
                        }
                    }
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityTitle)
        }
        .frame(height: height)
        .onChange(of: pointer == nil) { _, inactive in
            if inactive { endHold() }
        }
        .onDisappear { endHold() }
    }

    @ViewBuilder
    private func segment(_ period: Period, isPreviewed: Bool) -> some View {
        let button = Button {
            choose(period, edits: true)
        } label: {
            Text(title(period))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isPreviewed ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == period ? .isSelected : [])
        if let onEdit {
            button
                .accessibilityAction(named: Text("Edit Period")) { onEdit(period) }
                .contextMenu {
                    Button("Edit Period…") { onEdit(period) }
                }
        } else {
            button
        }
    }

    private func choose(_ period: Period, edits: Bool) {
        if period != selection {
            selection = period
        } else if edits {
            onEdit?(period)
        }
    }

    private func trackHold(_ gesture: DragGesture.Value, in size: CGSize) {
        guard let onEdit else { return }
        if !pressActive {
            pressActive = true
            didHold = false
            if let index = index(at: gesture.startLocation, in: size) {
                let period = periods[index]
                pendingHold = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .milliseconds(500))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    didHold = true
                    onEdit(period)
                }
            }
        }
        if hypot(gesture.translation.width, gesture.translation.height) > 6 {
            pendingHold?.cancel()
            pendingHold = nil
        }
    }

    private func endHold() {
        pendingHold?.cancel()
        pendingHold = nil
        pressActive = false
    }

    private func visualIndex(for index: Int) -> Int {
        layoutDirection == .rightToLeft ? periods.count - 1 - index : index
    }

    private func index(at point: CGPoint, in size: CGSize) -> Int? {
        guard let index = Self.visualIndex(at: point, in: size, inset: inset, count: periods.count) else {
            return nil
        }
        return visualIndex(for: index)
    }

    static func visualIndex(at point: CGPoint, in size: CGSize, inset: CGFloat, count: Int) -> Int? {
        // A small vertical tolerance keeps a natural drag from dropping out on a 28-point track.
        guard count > 0, size.width > 2 * inset,
              (0...size.width).contains(point.x), (-8...size.height + 8).contains(point.y) else {
            return nil
        }
        let slot = (size.width - 2 * inset) / CGFloat(count)
        return min(max(Int((point.x - inset) / slot), 0), count - 1)
    }
}

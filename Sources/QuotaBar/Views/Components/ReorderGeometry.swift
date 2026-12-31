import SwiftUI

struct ReorderLift {
    enum Payload {
        case providerOrder(provider: Provider, accountCount: Int)
        case dashboardMetric(data: WidgetData)
        case customizeProviderRow(provider: Provider, isEnabled: Bool, metricCount: Int, hasLocalSetup: Bool, accountSummary: String?)
        case customizeMetric(title: String)
    }

    let id: String
    let payload: Payload
    let sourceFrame: CGRect
    let touchOffset: CGPoint
    var location: CGPoint

    /// The one place a lift is built from a drag value. Every reorder site (dashboard/Customize ×
    /// provider/metric) differs only in the `payload`; the frame lookup and touch-offset math are
    /// identical, so they live here once. Returns `nil` when the dragged row has no recorded frame.
    static func make(
        id: String,
        payload: Payload,
        value: DragGesture.Value,
        frameStore: ReorderFrameStore
    ) -> ReorderLift? {
        guard let sourceFrame = frameStore.panelFrame(for: id) else { return nil }
        return ReorderLift(
            id: id,
            payload: payload,
            sourceFrame: sourceFrame,
            touchOffset: CGPoint(
                x: value.startLocation.x - sourceFrame.minX,
                y: value.startLocation.y - sourceFrame.minY
            ),
            location: value.location
        )
    }
}

struct ReorderLiftPreview: View {
    let lift: ReorderLift

    // The previews are deliberately the same views the live screens render (shared row/card
    // builders) so the lifted preview matches the source row.

    var body: some View {
        preview
            .frame(width: lift.sourceFrame.width)
            .scaleEffect(1.025)
            .shadow(color: .black.opacity(0.18), radius: 14, x: 0, y: 8)
            .position(
                x: lift.location.x - lift.touchOffset.x + lift.sourceFrame.width / 2,
                y: lift.location.y - lift.touchOffset.y + lift.sourceFrame.height / 2
            )
            .animation(.none, value: lift.location)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private var preview: some View {
        switch lift.payload {
        case .providerOrder(let provider, let accountCount):
            ProviderOrderRow(provider: provider, accountCount: accountCount).liftedRowSurface()
        case .dashboardMetric(let data):
            dashboardMetricPreview(data)
        case .customizeProviderRow(let provider, let isEnabled, let metricCount, let hasLocalSetup, let accountSummary):
            customizeProviderRowPreview(
                provider: provider,
                isEnabled: isEnabled,
                metricCount: metricCount,
                hasLocalSetup: hasLocalSetup,
                accountSummary: accountSummary
            )
        case .customizeMetric(let title):
            customizeMetricPreview(title)
        }
    }

    @ViewBuilder
    private func dashboardMetricPreview(_ data: WidgetData) -> some View {
        if LimitTile.fits(data) {
            LimitTile(data: data)
                .padding(6)
                .liftedRowSurface()
                .padding(-6)
        } else {
            WidgetRowView(data: data)
                .liftedRowSurface()
        }
    }

    private func customizeProviderRowPreview(
        provider: Provider,
        isEnabled: Bool,
        metricCount: Int,
        hasLocalSetup: Bool,
        accountSummary: String?
    ) -> some View {
        // Same row anatomy as the live L1 (`ProviderListRow`), rendered inert — the lift's shadow +
        // scale read as the floating chip, and the whole preview is non-interactive (`.allowsHitTesting`
        // false in `body`), so the toggle/chevron carry no live action.
        ProviderListRow(
            provider: provider,
            isEnabled: isEnabled,
            metricCount: metricCount,
            hasLocalSetup: hasLocalSetup,
            accountSummary: accountSummary,
            handle: { $0 }
        )
        .liftedRowSurface()
    }

    private func customizeMetricPreview(_ title: String) -> some View {
        CustomizeMetricRow(title: title,
            trailing: {
                CustomizeStarPlaceholder()
                CustomizeSwitchPlaceholder()
            }
        )
        .liftedRowSurface()
    }

}

/// Rows publish frames in scroll-content coordinates. Scrolling or sliding the whole screen only
/// moves its origin in the panel. The store is intentionally unobserved: only gestures read it.
final class ReorderFrameStore {
    var coordinateSpaceName: ObjectIdentifier { ObjectIdentifier(self) }
    private(set) var frames: [String: CGRect] = [:]
    private var owners: [String: UUID] = [:]
    var contentOriginInPanel: CGPoint = .zero

    func update(_ frame: CGRect, for id: String, owner: UUID) {
        owners[id] = owner
        frames[id] = frame
    }

    func removeFrame(for id: String, owner: UUID) {
        guard owners[id] == owner else { return }
        owners[id] = nil
        frames[id] = nil
    }

    func contentPoint(for panelPoint: CGPoint) -> CGPoint {
        CGPoint(x: panelPoint.x - contentOriginInPanel.x, y: panelPoint.y - contentOriginInPanel.y)
    }

    func panelFrame(for id: String) -> CGRect? {
        frames[id]?.offsetBy(dx: contentOriginInPanel.x, dy: contentOriginInPanel.y)
    }
}

extension View {
    func reorderContent(in panelSpaceName: String, frameStore: ReorderFrameStore) -> some View {
        coordinateSpace(name: frameStore.coordinateSpaceName)
            .onGeometryChange(for: CGPoint.self) { proxy in
                proxy.frame(in: .named(panelSpaceName)).origin
            } action: { origin in
                frameStore.contentOriginInPanel = origin
            }
    }

    func reorderFrame(
        id: String,
        in frameStore: ReorderFrameStore,
        yOutset: CGFloat = 0
    ) -> some View {
        modifier(ReorderFrameModifier(id: id, frameStore: frameStore, yOutset: yOutset))
    }
}

private struct ReorderFrameModifier: ViewModifier {
    private final class Registration {
        let owner = UUID()
        var frame: CGRect?
        var isVisible = false
    }

    let id: String
    let frameStore: ReorderFrameStore
    let yOutset: CGFloat
    @State private var registration = Registration()

    func body(content: Content) -> some View {
        let spaceName = frameStore.coordinateSpaceName
        let verticalInset = -yOutset
        return content.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(spaceName)).insetBy(dx: 0, dy: verticalInset)
        } action: { frame in
            registration.frame = frame
            if registration.isVisible {
                frameStore.update(frame, for: id, owner: registration.owner)
            }
        }
        .onAppear {
            registration.isVisible = true
            // A lazy row can reappear with the same content-relative frame.
            if let frame = registration.frame {
                frameStore.update(frame, for: id, owner: registration.owner)
            }
        }
        .onDisappear {
            // An outgoing row can disappear after its replacement has measured the same ID.
            registration.isVisible = false
            frameStore.removeFrame(for: id, owner: registration.owner)
        }
    }
}

/// The shared drag-to-reorder gesture used by both the dashboard list and the Customize screen, for both
/// provider headers and metric rows. The gesture body (lift tracking, target hit-testing, spring + haptic)
/// lives here once; each caller supplies only what differs: the active-row binding, the lift builder, the
/// current ordered ids, and the reorder action.
@MainActor
func reorderDragGesture(
    id: String,
    coordinateSpaceName: String,
    frameStore: ReorderFrameStore,
    active: Binding<String?>,
    lift: Binding<ReorderLift?>,
    makeLift: @escaping (DragGesture.Value) -> ReorderLift?,
    orderedIDs: @escaping () -> [String],
    reorder: @escaping (_ target: String) -> Bool,
    /// Opens/closes a single undo entry spanning the whole drag.
    ///
    /// One continuous drag is one user action, but it fires `reorder` once per row the dragged row
    /// crosses, and each of those was its own undo step — so a four-position drag needed four ⌘Z presses
    /// and the 40-deep stack filled up after about eight gestures. `LayoutStore.beginCoalescedEdit` /
    /// `endCoalescedEdit` collapse the intermediate positions into one entry, and only when something
    /// actually moved.
    onEditBegan: @escaping () -> Void = {},
    onEditEnded: @escaping () -> Void = {}
) -> some Gesture {
    DragGesture(minimumDistance: 4, coordinateSpace: .named(coordinateSpaceName))
        .onChanged { value in
            // The first update of a gesture opens the scope; later ones join the same one.
            if active.wrappedValue != id {
                onEditBegan()
            }
            active.wrappedValue = id
            if lift.wrappedValue?.id != id, let newLift = makeLift(value) {
                lift.wrappedValue = newLift
            }
            lift.wrappedValue?.location = value.location
            guard let target = reorderTarget(
                at: frameStore.contentPoint(for: value.location),
                in: frameStore.frames,
                excluding: id,
                orderedIDs: orderedIDs()
            ) else { return }
            var moved = false
            withAnimation(Motion.spring) {
                moved = reorder(target)
            }
            if moved { Haptics.snap() }
        }
        .onEnded { _ in
            active.wrappedValue = nil
            lift.wrappedValue = nil
            // Close before clearing state, and unconditionally: a drag that returned to its origin still
            // ends here, and leaving the scope open would swallow every later undo step.
            onEditEnded()
        }
}

func reorderTarget(
    at location: CGPoint,
    in frames: [String: CGRect],
    excluding draggedID: String,
    orderedIDs: [String]
) -> String? {
    guard let from = orderedIDs.firstIndex(of: draggedID) else { return nil }
    let crossingThreshold = 0.20
    let draggedFrame = frames[draggedID]

    for id in orderedIDs where id != draggedID {
        guard let to = orderedIDs.firstIndex(of: id),
              let frame = frames[id]
        else { continue }

        guard frame.insetBy(dx: 0, dy: -2).contains(location) else { continue }

        // Side-by-side limit tiles share a horizontal row; check horizontal crossing there so
        // dragging left/right across the top or bottom edge of a neighbor still reorders cleanly.
        if let draggedFrame {
            let verticalOverlap = min(draggedFrame.maxY, frame.maxY) - max(draggedFrame.minY, frame.minY)
            let minHeight = min(draggedFrame.height, frame.height)
            if minHeight > 0, verticalOverlap > minHeight * 0.5 {
                if frame.midX > draggedFrame.midX {
                    return location.x >= frame.minX + frame.width * crossingThreshold ? id : nil
                } else {
                    return location.x <= frame.maxX - frame.width * crossingThreshold ? id : nil
                }
            }
            // Different vertical rows: compare actual visual position so reordered sections (such as
            // limits grouped ahead of full-width rows) keep the right crossing edge.
            if frame.midY > draggedFrame.midY {
                return location.y >= frame.minY + frame.height * crossingThreshold ? id : nil
            } else {
                return location.y <= frame.maxY - frame.height * crossingThreshold ? id : nil
            }
        }

        // Fallback when the dragged item's own frame isn't recorded yet.
        if to > from {
            return location.y >= frame.minY + frame.height * crossingThreshold ? id : nil
        } else {
            return location.y <= frame.maxY - frame.height * crossingThreshold ? id : nil
        }
    }

    return nil
}

import AppKit
import SwiftUI

extension View {
    /// SwiftUI's `.popover` exposes neither `NSPopover.animates` (reduced motion) nor
    /// `NSPopover.behavior`, and the default `.transient` behavior closes the popover on any click
    /// outside it — including taps elsewhere in the panel that were meant to keep it. Every hover
    /// popover therefore presents through the AppKit controller below; SwiftUI remains the source
    /// of truth through `isPresented`.
    func motionAwareHoverPopover<PopoverContent: View>(
        isPresented: Binding<Bool>,
        reduceAnimations: Bool,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) -> some View {
        modifier(MotionAwareHoverPopoverModifier(
            isPresented: isPresented,
            reduceAnimations: reduceAnimations,
            popoverContent: content
        ))
    }
}

extension EnvironmentValues {
    /// The tallest the hover popover's content can be and still fit on screen; nil outside a popover.
    @Entry var hoverPopoverMaxHeight: CGFloat? = nil
}

private struct MotionAwareHoverPopoverModifier<PopoverContent: View>: ViewModifier {
    @Environment(\.hoverTooltipsDisabled) private var hoverDisabled
    @Binding var isPresented: Bool
    let reduceAnimations: Bool
    @ViewBuilder let popoverContent: () -> PopoverContent

    @ViewBuilder
    func body(content: Content) -> some View {
        if hoverDisabled {
            content
        } else {
            content.background {
                HoverPopoverPresenter(
                    isPresented: $isPresented,
                    reduceAnimations: reduceAnimations,
                    popoverContent: popoverContent
                )
            }
        }
    }
}

/// An invisible anchor that owns the AppKit presentation details SwiftUI does not expose:
/// `NSPopover.animates` and `.applicationDefined` behavior (the hover coordinator in
/// `HoverPopoverState` is the sole owner of dismissal — hover-out grace, single-popover
/// supersede, panel close).
private struct HoverPopoverPresenter<PopoverContent: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let reduceAnimations: Bool
    @ViewBuilder let popoverContent: () -> PopoverContent

    func makeCoordinator() -> HoverPopoverController {
        HoverPopoverController(isPresented: $isPresented)
    }

    func makeNSView(context: Context) -> PopoverAnchorView {
        let view = PopoverAnchorView()
        view.onWindowChange = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.synchronize(with: view)
        }
        return view
    }

    func updateNSView(_ nsView: PopoverAnchorView, context: Context) {
        context.coordinator.isPresented = $isPresented
        // Building the content (detail views, AnyView erasure) is only needed once actually
        // presented — building it while hidden re-erased the subtree on every row render of a
        // fresh dashboard mount. When not presented, just reconcile the close state.
        guard isPresented else {
            context.coordinator.synchronize(with: nsView)
            return
        }
        context.coordinator.update(
            content: AnyView(popoverContent()),
            reduceAnimations: reduceAnimations,
            anchor: nsView
        )
    }

    static func dismantleNSView(_ nsView: PopoverAnchorView, coordinator: HoverPopoverController) {
        nsView.onWindowChange = nil
        coordinator.dismissWithoutUpdatingBinding()
    }

    @MainActor
    final class PopoverAnchorView: NSView {
        var onWindowChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }
    }
}

/// Owns the AppKit objects and delegate lifecycle outside the generic SwiftUI representable.
@MainActor
final class HoverPopoverController: NSObject, NSPopoverDelegate {
    private static let live = NSHashTable<HoverPopoverController>.weakObjects()

    var isPresented: Binding<Bool>
    private let makePopover: () -> NSPopover

    /// `nil` until the first presentation: every `motionAwareHoverPopover` site builds one of these
    /// coordinators at mount (one per hoverable row), but most are never hovered, so the NSPopover
    /// and its hosting controller stay unallocated until a popover actually opens.
    private var createdPopover: NSPopover?
    private var host: NSHostingController<AnyView>?

    /// The popover, materialized on first access. Internal (not private) so tests can reach the
    /// AppKit object; production paths must use `createdPopover`/`ensurePopover()` instead, so a
    /// never-presented site never allocates one.
    var popover: NSPopover {
        ensurePopover().popover
    }

    private var ignoreNextClose = false
    /// Bumped on each fresh presentation and applied as `.id` to the hosted view. The hosting
    /// controller survives `performClose`, so without a new identity the popover's @State —
    /// expanded rows, claim banners, pending request IDs — would reopen with its previous values.
    private var presentationGeneration = 0

    /// A presentation requested while the anchor had no visible window. `NSPopover.show` silently
    /// does nothing when the positioning view's window is ordered out (and throws when it has no
    /// window at all), and ordering the window front afterwards fires neither `viewDidMoveToWindow`
    /// nor a guaranteed SwiftUI update — so the request is remembered and retried until it lands or
    /// is dismissed. Content is optional because an `onWindowChange`-driven `synchronize` can arrive
    /// before any `update` applied one.
    private struct PendingPresentation {
        var content: AnyView? = nil
        var reduceAnimations = false
        weak var anchor: NSView? = nil
    }
    private var pendingPresentation: PendingPresentation?
    private var pendingRetryTask: Task<Void, Never>?
    private var pendingRetryGeneration = 0

    init(isPresented: Binding<Bool>, makePopover: @escaping () -> NSPopover = { NSPopover() }) {
        self.isPresented = isPresented
        self.makePopover = makePopover
        super.init()
        Self.live.add(self)
    }

    /// The popover + content host pair, allocated on first use. `.transient` would close on any
    /// click outside the popover — a tap on another panel row or a near-miss inside the popover then
    /// tears the surface down. Dismissal is owned by the hover coordinator (hover-out grace,
    /// one-popover-at-a-time, panel close), so AppKit only still closes it when the positioning
    /// view's window goes away.
    private func ensurePopover() -> (popover: NSPopover, host: NSHostingController<AnyView>) {
        if let createdPopover, let host { return (createdPopover, host) }
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        let popover = makePopover()
        popover.behavior = .applicationDefined
        popover.contentViewController = host
        popover.delegate = self
        self.host = host
        self.createdPopover = popover
        return (popover, host)
    }

    func update(content: AnyView, reduceAnimations: Bool, anchor: NSView) {
        // `updateNSView` only reaches this while presented; bail before `ensurePopover` so a
        // close-path call can never allocate the popover just to tear it down.
        guard isPresented.wrappedValue else {
            synchronize(with: anchor)
            return
        }
        let wasShown = createdPopover?.isShown == true
        pendingPresentation = PendingPresentation(content: content, reduceAnimations: reduceAnimations, anchor: anchor)
        synchronize(with: anchor)
        // Deferred (pending still set: the anchor's window is not visible yet) or a content
        // refresh while already shown — apply here. A show `synchronize` just performed applied
        // the pending content itself, so it must not apply twice.
        if pendingPresentation != nil || wasShown {
            apply(content: content, reduceAnimations: reduceAnimations, anchor: anchor)
        }
    }

    private func apply(content: AnyView, reduceAnimations: Bool, anchor: NSView) {
        let (popover, host) = ensurePopover()
        if !popover.isShown { presentationGeneration += 1 }
        let maxHeight = availableContentHeight(for: anchor)
        host.rootView = AnyView(content
            .environment(\.hoverPopoverMaxHeight, maxHeight)
            .animationReduction(reduceAnimations)
            .id(presentationGeneration))
        popover.animates = !reduceAnimations
        host.view.layoutSubtreeIfNeeded()
        let size = host.view.fittingSize
        if size.width > 0, size.height > 0 {
            popover.contentSize = NSSize(width: size.width, height: min(size.height, maxHeight ?? size.height))
        }
    }

    /// The tallest popover content that fits on screen beside the anchor. A tall panel leaves a
    /// hovered row near the bottom of the screen, and NSPopover neither shrinks nor scrolls content
    /// that fits on neither side, so it ran off the screen. The popover opens below the row and
    /// flips above when that side has more room, so the larger side is the budget.
    private func availableContentHeight(for anchor: NSView) -> CGFloat? {
        guard let window = anchor.window, let screen = window.screen else { return nil }
        let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        return Self.availableContentHeight(anchor: anchorRect, visibleFrame: screen.visibleFrame)
    }

    /// Room for content above or below `anchor`, minus the popover's arrow and edge margin.
    nonisolated static func availableContentHeight(anchor: CGRect, visibleFrame: CGRect) -> CGFloat {
        let chrome: CGFloat = 28
        let below = anchor.minY - visibleFrame.minY
        let above = visibleFrame.maxY - anchor.maxY
        return max(max(below, above) - chrome, 120)
    }

    /// Closing the panel still dismisses AppKit hover presentations synchronously: even with the
    /// dashboard host torn down to EmptyView, a live NSPopover can otherwise linger one frame.
    static func dismissAll() {
        for controller in live.allObjects {
            controller.clearPendingPresentation()
            if controller.createdPopover?.isShown == true {
                controller.createdPopover?.performClose(nil)
            }
        }
    }

    func synchronize(with anchor: NSView) {
        guard isPresented.wrappedValue else {
            clearPendingPresentation()
            if let createdPopover, createdPopover.isShown { createdPopover.performClose(nil) }
            return
        }
        guard createdPopover?.isShown != true else {
            clearPendingPresentation()
            return
        }
        guard let window = anchor.window, window.isVisible else {
            // Not showable yet: `show` here would be silently dropped (hidden window) or throw
            // (no window). Remember the request and retry once the window is on screen instead
            // of losing it until the next SwiftUI update that may never come.
            var pending = pendingPresentation ?? PendingPresentation()
            pending.anchor = anchor
            pendingPresentation = pending
            startPendingRetryIfNeeded()
            return
        }
        if let pending = pendingPresentation {
            clearPendingPresentation()
            // Re-apply against the now-visible anchor so the height budget measures the real
            // screen and position instead of the deferred apply's best guess.
            if let content = pending.content {
                apply(content: content, reduceAnimations: pending.reduceAnimations, anchor: anchor)
            }
        }
        ensurePopover().popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    /// Retries a deferred presentation until it shows or is dismissed. The first hop runs after
    /// the synchronous stack that requested the show — the status-item controller mounts the
    /// dashboard and orders its panel front in the same turn, so the deferred show usually lands
    /// on that hop; later hops cover windows that become visible on their own schedule. The loop
    /// reads the current pending anchor each time, so an anchor replacement is picked up, and it
    /// exits on show, dismiss (binding flips), or dismantle (pending cleared).
    private func startPendingRetryIfNeeded() {
        guard pendingRetryTask == nil else { return }
        pendingRetryGeneration += 1
        let generation = pendingRetryGeneration
        pendingRetryTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, pendingPresentation != nil else { break }
                if let anchor = pendingPresentation?.anchor {
                    synchronize(with: anchor)
                }
                if pendingPresentation == nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, pendingRetryGeneration == generation else { return }
            pendingRetryTask = nil
        }
    }

    private func clearPendingPresentation() {
        pendingPresentation = nil
        pendingRetryGeneration += 1
        pendingRetryTask?.cancel()
        pendingRetryTask = nil
    }

    func dismissWithoutUpdatingBinding() {
        clearPendingPresentation()
        guard let createdPopover, createdPopover.isShown else { return }
        ignoreNextClose = true
        createdPopover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        if ignoreNextClose {
            ignoreNextClose = false
            return
        }
        if isPresented.wrappedValue {
            isPresented.wrappedValue = false
        }
    }
}

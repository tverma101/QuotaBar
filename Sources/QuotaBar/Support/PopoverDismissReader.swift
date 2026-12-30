import SwiftUI
import AppKit

/// Handles the popover's two bare navigation keys via a local key monitor. SwiftUI
/// `.keyboardShortcut` is unreliable here — a hidden/zero-size shortcut button never registers, and
/// even a visible default button only fires when the popover is the key window — so the popover's
/// keyboard navigation rides this low-level monitor instead, which sees the raw keyDown the moment
/// the app processes it.
///
/// - **Esc**: `onEscape` gets first refusal (e.g. backing out of Customize); when it declines, the
///   popover is dismissed through `MenuBarPopover.dismiss`, the same path a status-item click takes
///   — so it stays in sync, reopens in one click, and trips the controller's visibility reset
///   (cancelling edit mode + the jiggle).
/// - **Return**: `onReturn` opens Customize from Usage. In configuration screens it falls through
///   to the focused control.
struct PopoverKeyReader: NSViewRepresentable {
    /// Called first on Esc. Return `true` when the press was handled in-popover (Esc then does
    /// NOT close); return `false` to let the popover dismiss.
    var onEscape: @MainActor () -> Bool = { false }
    /// Called on plain (unmodified) Return. Return `true` to consume it (e.g. toggling Customize);
    /// `false` lets the key fall through to a focused control.
    var onReturn: @MainActor () -> Bool = { false }
    /// Called on ⌘, to open or close Settings from the popover.
    var onSettings: @MainActor () -> Bool = { false }
    var onQuickActions: @MainActor () -> Bool = { false }
    var quickActionsPresented = false
    /// Called on plain ⌘Z (undo). Rides this monitor — same reasons as Esc/Return: a hidden SwiftUI
    /// shortcut only fires when the popover is the key window, which the panel isn't always for. By the
    /// time this runs the monitor has already confirmed the panel owns the keystroke and no text field is
    /// editing (those keep their own ⌘Z), so callers should return `true` and consume it whether or not an
    /// undo happened — returning `false` only lets AppKit beep on an empty undo.
    var onUndo: @MainActor () -> Bool = { false }
    /// Called on ⌘1, ⌘2 or ⌘3 with the digit: jump between the dashboard and the two report screens.
    var onScreenShortcut: @MainActor (Int) -> Bool = { _ in false }
    /// Called on a bare ← (-1) or → (+1). Screens that page through periods consume it; others return
    /// `false` so the key reaches the focused control.
    var onHorizontalArrow: @MainActor (Int) -> Bool = { _ in false }

    func makeNSView(context: Context) -> NSView {
        let view = MonitorView()
        view.onEscape = onEscape
        view.onReturn = onReturn
        view.onSettings = onSettings
        view.onQuickActions = onQuickActions
        view.quickActionsPresented = quickActionsPresented
        view.onUndo = onUndo
        view.onScreenShortcut = onScreenShortcut
        view.onHorizontalArrow = onHorizontalArrow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? MonitorView else { return }
        view.onEscape = onEscape
        view.onReturn = onReturn
        view.onSettings = onSettings
        view.onQuickActions = onQuickActions
        view.quickActionsPresented = quickActionsPresented
        view.onUndo = onUndo
        view.onScreenShortcut = onScreenShortcut
        view.onHorizontalArrow = onHorizontalArrow
    }

    /// Whether a bare-key keyDown belongs to the popover: its key window must *be* the panel. The
    /// panel is a non-activating key window that takes focus the instant it opens, so a foreign key
    /// window (an open About panel, a tracking `NSMenu` from the Options menu or a Settings picker) — or
    /// no key window at all — is correctly *not* the popover's, and Esc/Return leave it alone instead
    /// of hijacking it. (An earlier build also claimed a nil key window, to paper over `NSPopover`'s
    /// activation race; the `NSPanel` removed that race, so the strict match is correct and safer.)
    // `nonisolated`: a pure comparison of two Sendable `ObjectIdentifier`s. The enclosing struct is
    // implicitly @MainActor (it stores @MainActor closures), which would otherwise wall this helper off
    // from non-MainActor callers — including its own tests (3 verified [#ActorIsolatedCall] warnings).
    nonisolated static func keyTargetsPopover(eventWindowID: ObjectIdentifier?, popoverWindowID: ObjectIdentifier) -> Bool {
        eventWindowID == popoverWindowID
    }

    final class MonitorView: NSView {
        var onEscape: (@MainActor () -> Bool)?
        var onReturn: (@MainActor () -> Bool)?
        var onSettings: (@MainActor () -> Bool)?
        var onQuickActions: (@MainActor () -> Bool)?
        var quickActionsPresented = false
        var onUndo: (@MainActor () -> Bool)?
        var onScreenShortcut: (@MainActor (Int) -> Bool)?
        var onHorizontalArrow: (@MainActor (Int) -> Bool)?
        private var monitor: Any?
        private static let escapeKeyCode: UInt16 = 53
        private static let returnKeyCode: UInt16 = 36
        private static let commaKeyCode: UInt16 = 43
        private static let zKeyCode: UInt16 = 6
        private static let digitKeyCodes: [UInt16: Int] = [18: 1, 19: 2, 20: 3]
        private static let leftArrowKeyCode: UInt16 = 123
        private static let rightArrowKeyCode: UInt16 = 124

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let keyCode = event.keyCode
                let isQuickActions = event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command]
                    && event.charactersIgnoringModifiers?.lowercased() == "k"
                guard isQuickActions || keyCode == MonitorView.escapeKeyCode
                    || keyCode == MonitorView.returnKeyCode
                    || keyCode == MonitorView.commaKeyCode
                    || keyCode == MonitorView.zKeyCode
                    || MonitorView.digitKeyCodes[keyCode] != nil
                    || keyCode == MonitorView.leftArrowKeyCode
                    || keyCode == MonitorView.rightArrowKeyCode else {
                    return event
                }
                let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
                let screenDigit = modifiers == [.command] ? MonitorView.digitKeyCodes[keyCode] : nil
                if MonitorView.digitKeyCodes[keyCode] != nil, screenDigit == nil { return event }
                let arrow = keyCode == MonitorView.leftArrowKeyCode ? -1 : keyCode == MonitorView.rightArrowKeyCode ? 1 : 0
                // Only bare arrows page; modified arrows belong to text and selection.
                if arrow != 0, !modifiers.isEmpty { return event }
                let isReturn = keyCode == MonitorView.returnKeyCode
                let isComma = keyCode == MonitorView.commaKeyCode
                let isUndo = keyCode == MonitorView.zKeyCode
                // Only bare Return navigates; ⌘⏎, ⌥⏎, etc. belong to other controls.
                if isReturn,
                   !event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                    return event
                }
                // Only plain ⌘, navigates; a bare comma (typing) or ⌥⌘, etc. belong elsewhere.
                if isComma,
                   event.modifierFlags.intersection([.command, .option, .control, .shift]) != [.command] {
                    return event
                }
                // Only plain ⌘Z undoes; a bare z (typing) or ⇧⌘Z (redo) belong elsewhere.
                if isUndo,
                   event.modifierFlags.intersection([.command, .option, .control, .shift]) != [.command] {
                    return event
                }
                let eventWindowID = event.window.map(ObjectIdentifier.init)
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    // Only act while the popover is on-screen; the SwiftUI tree (and this monitor) can
                    // outlive a close, and `isVisible` stands in for `NSPopover.isShown`.
                    guard let self, let window = self.window, window.isVisible else { return false }
                    // The key must target the popover — its key window must be the panel, so a key
                    // pressed while a menu / About panel owns focus is left alone (see `keyTargetsPopover`).
                    guard PopoverKeyReader.keyTargetsPopover(
                        eventWindowID: eventWindowID,
                        popoverWindowID: ObjectIdentifier(window)
                    ) else { return false }
                    // A text control is editing, or the Settings shortcut recorder is capturing a
                    // combo: the key belongs to it (insert / cancel / record), not to popover nav.
                    guard !ShortcutRecorderField.isRecordingActive else { return false }
                    if isQuickActions, self.quickActionsPresented { return self.onQuickActions?() ?? false }
                    if window.firstResponder is NSText { return false }
                    if isQuickActions { return self.onQuickActions?() ?? false }
                    if self.quickActionsPresented && keyCode != MonitorView.escapeKeyCode { return false }
                    if let screenDigit {
                        return self.onScreenShortcut?(screenDigit) ?? false
                    }
                    if arrow != 0 {
                        return self.onHorizontalArrow?(arrow) ?? false
                    }
                    if isComma {
                        return self.onSettings?() ?? false
                    }
                    if isUndo {
                        return self.onUndo?() ?? false
                    }
                    if isReturn {
                        return self.onReturn?() ?? false
                    }
                    if self.onEscape?() == true {
                        return true
                    }
                    MenuBarPopover.dismiss(fallback: window)
                    return true
                }
                return consumed ? nil : event
            }
        }
    }
}

/// Lets views inside the popover close it without knowing who owns it.
@MainActor
enum MenuBarPopover {
    /// Installed by `StatusItemController` at launch; closes the popover through the same code
    /// path as a status-item click.
    static var dismissHandler: (() -> Void)?

    /// Installed by `StatusItemController` at launch; opens the popover (e.g. when the user taps a
    /// quota pace notification banner).
    static var showHandler: (() -> Void)?

    /// Auto-resize bridge — the "single clock". SwiftUI owns the animated height and the AppKit panel
    /// is a passive follower: `applyHeight` is called once per animation frame from a SwiftUI
    /// `Animatable` modifier with the interpolated height, and the controller hops it onto the main
    /// queue (mandatory — it's invoked from inside SwiftUI's layout pass, and `setFrame` re-enters
    /// AppKit layout on the constraint-pinned host, which would trip `_NSDetectedLayoutRecursion`) and
    /// `setFrame`s the panel. `clampHeight` lets SwiftUI clamp its target to the same [min, screen-max]
    /// range the panel will actually sit at, so the spring settles exactly on-frame.
    static var applyHeight: ((CGFloat) -> Void)?
    static var clampHeight: ((CGFloat) -> CGFloat)?

    /// Closes the popover. Falls back to ordering the given window out if no owner has installed
    /// a handler (which would be a wiring bug, so it's logged loudly by the caller's absence of
    /// effect rather than silently swallowed here).
    static func dismiss(fallback window: NSWindow?) {
        if let dismissHandler {
            dismissHandler()
        } else {
            window?.orderOut(nil)
        }
    }

    static func show() {
        showHandler?()
    }
}

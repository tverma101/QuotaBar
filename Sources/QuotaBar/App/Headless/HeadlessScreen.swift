import AppKit
import ObjectiveC

/// Keeps everything a headless run opens out of sight, whichever view opens it: tooltips, popovers, and
/// alerts become fully transparent windows, menus are caught instead of shown, and file pickers cancel.
/// Transparent windows still draw their views, so a run can read, click, and photograph them.
@MainActor
final class HeadlessScreen {
    /// The menu the last click asked for, until something else is clicked.
    var menu: NSMenu?
    /// Where the pretend pointer is.
    var pointer: (window: NSWindow, point: NSPoint)?

    private let created = NSHashTable<NSWindow>.weakObjects()
    private var trackingObserver: NSObjectProtocol?
    private var originals: [(method: Method, implementation: IMP)] = []

    /// The windows opened since this began that are up now, oldest first.
    var windows: [NSWindow] {
        created.allObjects.filter { $0.isVisible && $0.contentView != nil }.sorted { $0.windowNumber < $1.windowNumber }
    }

    init() {
        hideWindows()
        catchMenus()
        cancelFilePickers()
    }

    /// Puts AppKit back, for a test process that has other work to do.
    func stop() {
        for (method, implementation) in originals.reversed() { method_setImplementation(method, implementation) }
        originals = []
        trackingObserver.map(NotificationCenter.default.removeObserver)
        trackingObserver = nil
    }

    private func hideWindows() {
        let setAlpha = #selector(setter: NSWindow.alphaValue)
        typealias SetAlpha = @convention(c) (AnyObject, Selector, CGFloat) -> Void
        let hide = unsafeBitCast(implementation(of: setAlpha), to: SetAlpha.self)
        let stayHidden: @convention(block) (NSWindow, CGFloat) -> Void = { window, _ in hide(window, setAlpha, 0) }
        replace(setAlpha, of: NSWindow.self, with: stayHidden)

        let ignoreMouse = #selector(setter: NSWindow.ignoresMouseEvents)
        typealias SetFlag = @convention(c) (AnyObject, Selector, Bool) -> Void
        let ignore = unsafeBitCast(implementation(of: ignoreMouse), to: SetFlag.self)
        let stayUntouchable: @convention(block) (NSWindow, Bool) -> Void = { window, _ in ignore(window, ignoreMouse, true) }
        replace(ignoreMouse, of: NSWindow.self, with: stayUntouchable)

        let create = #selector(NSWindow.init(contentRect:styleMask:backing:defer:))
        typealias Create = @convention(c) (AnyObject, Selector, NSRect, UInt, UInt, Bool) -> Unmanaged<NSWindow>?
        let original = unsafeBitCast(implementation(of: create), to: Create.self)
        let createHidden: @convention(block) (AnyObject, NSRect, UInt, UInt, Bool) -> Unmanaged<NSWindow>? = {
            [created] object, frame, style, backing, deferred in
            let window = original(object, create, frame, style, backing, deferred)
            if let window = window?.takeUnretainedValue() {
                hide(window, setAlpha, 0)
                ignore(window, ignoreMouse, true)
                created.add(window)
            }
            return window
        }
        replace(create, of: NSWindow.self, with: createHidden)

        // Views ask their window where the pointer is. SwiftUI asks as the window opens, and ignores
        // every later move if the pointer was outside, so it rests in the bottom corner until moved.
        let location: @convention(block) (NSWindow) -> NSPoint = { [weak self] window in
            guard let pointer = self?.pointer, pointer.window === window else { return NSPoint(x: 1, y: 1) }
            return pointer.point
        }
        replace(#selector(getter: NSWindow.mouseLocationOutsideOfEventStream), of: NSWindow.self, with: location)

        // macOS hides the real cursor while someone types, and SwiftUI ignores hovers until it returns.
        if let isHidden = class_getClassMethod(NSCursor.self, NSSelectorFromString("_isHidden")) {
            let neverHidden: @convention(block) (AnyObject) -> Bool = { _ in false }
            replace(isHidden, with: neverHidden)
        }
    }

    /// Showing a menu runs a loop that takes over the real pointer and keyboard. Most ways in start with
    /// `popUp`; matching the name covers the ones a later macOS adds. Pop-up buttons go around those, so
    /// any menu that does begin is noted and ended before it reads an event.
    private func catchMenus() {
        trackingObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { [weak self] notification in
            nonisolated(unsafe) let menu = notification.object as? NSMenu
            MainActor.assumeIsolated {
                self?.menu = menu
                // The loop hasn't started yet; this is the first thing it runs.
                RunLoop.main.perform(inModes: [.eventTracking, .common]) {
                    MainActor.assumeIsolated { menu?.cancelTrackingWithoutAnimation() }
                }
            }
        }
        for (type, isClass) in [(NSMenu.self as AnyClass, false), (object_getClass(NSMenu.self)!, true)] {
            var count: UInt32 = 0
            guard let methods = class_copyMethodList(type, &count) else { continue }
            defer { free(methods) }
            for index in 0..<Int(count) {
                let name = NSStringFromSelector(method_getName(methods[index]))
                guard name.hasPrefix("popUp") || name.hasPrefix("_popUp") else { continue }
                // Class methods take the menu as their first argument; the rest are sent to it.
                let caught: @convention(block) (AnyObject, UnsafeRawPointer?) -> Bool = { [weak self] receiver, argument in
                    self?.menu = isClass
                        ? argument.map { Unmanaged<NSMenu>.fromOpaque($0).takeUnretainedValue() } : receiver as? NSMenu
                    return false
                }
                replace(methods[index], with: caught)
            }
        }
    }

    /// File pickers belong to another process, so they would be visible.
    private func cancelFilePickers() {
        let cancel: @convention(block) (AnyObject) -> Int = { _ in NSApplication.ModalResponse.cancel.rawValue }
        replace(#selector(NSSavePanel.runModal), of: NSSavePanel.self, with: cancel)
        if class_getInstanceMethod(NSOpenPanel.self, #selector(NSSavePanel.runModal))
            != class_getInstanceMethod(NSSavePanel.self, #selector(NSSavePanel.runModal)) {
            replace(#selector(NSSavePanel.runModal), of: NSOpenPanel.self, with: cancel)
        }
    }

    // MARK: - Replacing methods

    private func method(_ selector: Selector, of type: AnyClass) -> Method {
        guard let method = class_getInstanceMethod(type, selector) else {
            fatalError("AppKit no longer has \(type).\(selector); the headless panel can't stay hidden without it")
        }
        return method
    }

    private func implementation(of selector: Selector) -> IMP {
        method_getImplementation(method(selector, of: NSWindow.self))
    }

    private func replace(_ selector: Selector, of type: AnyClass, with block: Any) {
        replace(method(selector, of: type), with: block)
    }

    private func replace(_ method: Method, with block: Any) {
        originals.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
    }
}

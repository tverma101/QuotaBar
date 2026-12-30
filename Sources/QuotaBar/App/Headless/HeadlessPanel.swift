import AppKit
import SwiftUI

/// The dashboard in a window far outside every display, driven by label instead of by pointer. It hosts
/// the same root view as the menu-bar panel, at its full height.
@MainActor
final class HeadlessPanel {
    struct Element {
        let role: String
        let label: String
        /// In its window's coordinates.
        var frame = NSRect.zero
        var window: NSWindow?
        /// Set for an entry of the open menu, which has no place on screen.
        var menuItem: NSMenuItem?

        var isControl: Bool {
            menuItem != nil || role.contains("Button") || ["AXCheckBox", "AXLink", "AXDisclosureTriangle"].contains(role)
        }
        var line: String { "\(role.replacingOccurrences(of: "AX", with: "")): \(label)" }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Timing: Sendable {
        let settlePollInterval: Duration
        let settleRequiredSteady: Int
        let hoverDwell: Duration

        static let live = Timing(
            settlePollInterval: .milliseconds(50),
            settleRequiredSteady: 3,
            hoverDwell: .milliseconds(600)
        )
        static let fast = Timing(
            settlePollInterval: .milliseconds(15),
            settleRequiredSteady: 2,
            hoverDwell: .milliseconds(25)
        )
    }

    let screen = HeadlessScreen()
    private let window: NSPanel
    private let controller: NSHostingController<AnyView>
    /// Whether the last reading of the screen met a spinner.
    private var isBusy = false
    private let timing: Timing
    private let show: (PopoverScreen) -> Void

    init(
        rootView: AnyView, height: CGFloat? = nil, timing: Timing = .live,
        show: @escaping (PopoverScreen) -> Void
    ) {
        self.timing = timing
        self.show = show
        controller = NSHostingController(rootView: rootView)
        window = NSPanel(
            contentRect: NSRect(
                x: -20_000, y: -20_000, width: PanelHeightController.panelWidth,
                height: height ?? PanelHeightController.defaultHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
        window.contentView = controller.view
        // Views only take clicks in a window that is ordered in. This one stays off every display.
        window.orderFrontRegardless()
        // SwiftUI builds its labels once an accessibility client asks for them.
        NSApplication.shared.perform(
            Selector(("accessibilitySetValue:forAttribute:")), with: true as NSNumber, with: "AXEnhancedUserInterface"
        )
        MenuBarPopover.clampHeight = { max($0, PanelGeometry.minimumHeight) }
        MenuBarPopover.applyHeight = { [weak window] height in
            window?.setContentSize(NSSize(width: PanelHeightController.panelWidth, height: height))
        }
    }

    func perform(_ step: HeadlessPanelScript.Step, output: URL) async throws {
        switch step {
        case .open(let destination):
            screen.menu = nil
            show(destination)
            try await settle()
        case .click(let text):
            let all = elements(), controls = all.filter(\.isControl)
            // Some views take clicks without calling themselves a control.
            let target = try (try? find(text, among: controls)) ?? find(text, among: all)
            // An entry doesn't keep its menu alive.
            let menu = target.menuItem?.menu
            screen.menu = nil
            if let item = target.menuItem, let menu {
                guard item.isEnabled else { throw Failure("“\(item.title)” is disabled.") }
                menu.performActionForItem(at: menu.index(of: item))
            } else {
                send(.leftMouseDown, to: target, at: target.frame.center)
                send(.leftMouseUp, to: target, at: target.frame.center)
            }
            print("clicked \(target.line)")
            try await settle()
        case .menu(let text):
            let target = try find(text, among: elements().filter { $0.menuItem == nil })
            screen.menu = nil
            send(.rightMouseDown, to: target, at: target.frame.center)
            send(.rightMouseUp, to: target, at: target.frame.center)
            guard screen.menu != nil else { throw Failure("\(target.line) has no menu.") }
            print("opened the menu of \(target.line)")
        case .hover(let text, let x, let y):
            let target = try find(text, among: elements().filter { $0.menuItem == nil })
            // Accessibility and window coordinates both start at the bottom; the command reads top-down.
            move(to: NSPoint(x: target.frame.minX + target.frame.width * x,
                             y: target.frame.maxY - target.frame.height * y), in: target)
            print("hovering \(target.line)")
            // Tooltips and detail popovers wait for the pointer to rest.
            if timing.hoverDwell > .zero {
                try await Task.sleep(for: timing.hoverDwell)
            }
            try await settle()
        case .list:
            elements().forEach { print($0.line) }
        case .shot(let name):
            try save(png(), as: name, in: output)
            for (index, popup) in popups.enumerated() {
                try save(png(of: popup), as: "\(name)-popup\(index == 0 ? "" : "-\(index + 1)")", in: output)
            }
        case .wait(let seconds):
            try await Task.sleep(for: .seconds(seconds))
        }
    }

    // MARK: - Reading the screen

    /// The open menu's entries, then popovers, tooltips, and alerts, then the panel itself.
    func elements() -> [Element] {
        isBusy = false
        return (screen.menu.map(entries) ?? []) + popups.flatMap(elements) + elements(in: window)
    }

    private var popups: [NSWindow] { screen.windows.filter { $0 !== window } }

    private func entries(of menu: NSMenu) -> [Element] {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.flatMap { item in
            [Element(role: "AXMenuItem", label: item.title, menuItem: item)] + (item.submenu.map(entries) ?? [])
        }
    }

    private func elements(in window: NSWindow) -> [Element] {
        guard let root = window.contentView else { return [] }
        root.layoutSubtreeIfNeeded()
        var found: [Element] = []
        func visit(_ node: Any) {
            guard let node = node as? NSObject else { return }
            func read(_ key: String) -> Any? { Self.read(key, of: node) }
            // A picker's name is a separate element beside it.
            let name = (read("accessibilityTitleUIElement") as? NSObject).map(Self.texts) ?? []
            let label = (name + Self.texts(of: node))
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .joined(separator: " / ")
            let role = read("accessibilityRole") as? String ?? "Unknown"
            if role == "AXBusyIndicator" || role == "AXProgressIndicator" { isBusy = true }
            let frame = window.convertFromScreen((read("accessibilityFrame") as? NSValue)?.rectValue ?? .zero)
            // Screens beside the current one stay mounted, off to the side.
            if !label.isEmpty, root.convert(root.bounds, to: nil).contains(frame.center) {
                found.append(Element(role: role, label: label, frame: frame, window: window))
            }
            (read("accessibilityChildren") as? [Any])?.forEach(visit)
        }
        visit(root)
        return found
    }

    /// SwiftUI's nodes answer the accessibility selectors without adopting the protocol.
    private static func read(_ key: String, of node: NSObject) -> Any? {
        node.responds(to: Selector(key)) ? node.value(forKey: key) : nil
    }

    private static func texts(of node: NSObject) -> [String] {
        ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
            .compactMap { key in
                let value = read(key, of: node)
                return value as? String ?? (value as? NSAttributedString)?.string
            }
            .filter { !$0.isEmpty }
    }

    /// The best match for `text`: an exact label, then one starting with it, then one containing it.
    private func find(_ text: String, among elements: [Element]) throws -> Element {
        let wanted = text.lowercased()
        let tests: [(String) -> Bool] = [{ $0 == wanted }, { $0.hasPrefix(wanted) }, { $0.contains(wanted) }]
        for matches in tests {
            if let element = elements.first(where: { matches($0.label.lowercased()) }) { return element }
        }
        throw Failure("Nothing on this screen matches “\(text)”. It has:\n"
            + elements.map { "  \($0.line)" }.joined(separator: "\n"))
    }

    /// Waits until the screen stops changing and no spinner is left on it.
    func settle(timeout: Duration = .seconds(45)) async throws {
        let deadline = ContinuousClock.now + timeout
        var previous: [String] = []
        var steady = 0
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: timing.settlePollInterval)
            let current = elements().map { "\($0.line)\($0.frame)" }
            steady = !isBusy && !current.isEmpty && current == previous ? steady + 1 : 0
            previous = current
            if steady >= timing.settleRequiredSteady { return }
        }
        throw Failure("The screen hadn’t settled after \(timeout). It shows \(previous.count) elements"
            + (previous.isEmpty ? "." : ":\n" + previous.prefix(20).joined(separator: "\n")))
    }

    private func save(_ image: Data, as name: String, in folder: URL) throws {
        let file = folder.appendingPathComponent(name).appendingPathExtension("png")
        try image.write(to: file)
        print("saved \(file.path)")
    }

    func png() throws -> Data { try png(of: window) }

    private func png(of window: NSWindow) throws -> Data {
        guard let view = window.contentViewController?.view ?? window.contentView else { throw Failure("Nothing to draw.") }
        view.layoutSubtreeIfNeeded()
        let size = view.bounds.size
        func canvas() -> NSBitmapImageRep? {
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )
            bitmap?.size = size
            return bitmap
        }
        guard let drawing = canvas(), let page = canvas(), let context = NSGraphicsContext(bitmapImageRep: page) else {
            throw Failure("Could not draw \(size).")
        }
        view.cacheDisplay(in: view.bounds, to: drawing)
        // A popup's own background is a system material, which only the window server draws.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            if window !== self.window {
                NSColor.windowBackgroundColor.setFill()
                NSRect(origin: .zero, size: size).fill()
            }
            drawing.draw(in: NSRect(origin: .zero, size: size))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = page.representation(using: .png, properties: [:]) else { throw Failure("Could not save the image.") }
        return data
    }

    // MARK: - The pointer

    private func event(_ type: NSEvent.EventType, in window: NSWindow, at point: NSPoint) -> NSEvent? {
        screen.pointer = (window, point)
        return NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 0
        )
    }

    private func send(_ type: NSEvent.EventType, to target: Element, at point: NSPoint) {
        guard let window = target.window, let event = event(type, in: window, at: point) else { return }
        window.sendEvent(event)
    }

    /// Moves reach the views that track the pointer directly; a window only passes on the real one's.
    private func move(to point: NSPoint, in target: Element) {
        guard let window = target.window, let event = event(.mouseMoved, in: window, at: point) else { return }
        func visit(_ view: NSView) {
            if view.trackingAreas.contains(where: { $0.owner === view }), view.convert(view.bounds, to: nil).contains(point) {
                view.mouseMoved(with: event)
            }
            view.subviews.forEach(visit)
        }
        window.contentView.map(visit)
    }
}

private extension NSRect {
    var center: NSPoint { NSPoint(x: midX, y: midY) }
}

import Foundation

/// The steps a headless run performs, in the order they were typed.
struct HeadlessPanelScript: Equatable {
    enum Step: Equatable {
        case open(PopoverScreen)
        case click(String)
        /// Opens an element's right-click menu.
        case menu(String)
        /// Rests the pointer on an element; `x` and `y` are fractions of its size.
        case hover(String, x: Double, y: Double)
        case list
        case shot(String)
        case wait(Double)
    }

    enum Appearance: String { case light, dark }
    enum Fixture: String { case codexLimitSpeed = "codex-limit-speed" }

    struct InvalidArguments: LocalizedError {
        let message: String
        var errorDescription: String? { "\(message)\n\n\(HeadlessPanelScript.help)" }
    }

    var steps: [Step] = []
    var appearance: Appearance?
    var fixture: Fixture?
    var output = FileManager.default.currentDirectoryPath

    static let help = """
    Usage: quotabar headless-panel [--light | --dark] [--out FOLDER] [--fixture codex-limit-speed] STEP...

    Runs a second, invisible QuotaBar panel on this Mac's saved usage. The real panel, the
    pointer, and the keyboard are never touched, and nothing it does is saved or sent.

    Steps, performed in order:
      open SCREEN          usage, history, speed, customize, or settings
      click TEXT           click the control whose label is, starts with, or contains TEXT
                           (a menu's entries can be clicked next, by their titles)
      menu TEXT            open an element's right-click menu
      hover TEXT[@X,Y]     rest the pointer on an element; X,Y are 0–1 across it (default 0.5,0.5)
      list                 print everything on the screen, one element per line
      shot NAME            save FOLDER/NAME.png, and NAME-popup.png for an open tooltip or popover
      wait SECONDS         let something finish

    Example:
      quotabar headless-panel --dark --out /tmp/panel \\
        open history click Codex shot accounts open speed hover "Over Time@0.3,0.5" shot readout
    """

    static func parse(_ arguments: [String]) throws -> Self {
        var script = Self()
        var remaining = arguments[...]
        func value(_ name: String) throws -> String {
            guard let value = remaining.popFirst(), !value.isEmpty else {
                throw InvalidArguments(message: "\(name) needs a value.")
            }
            return value
        }
        while let word = remaining.popFirst() {
            switch word {
            case "--light": script.appearance = .light
            case "--dark": script.appearance = .dark
            case "--fixture":
                guard let fixture = Fixture(rawValue: try value(word)) else {
                    throw InvalidArguments(message: "Unknown fixture.")
                }
                script.fixture = fixture
            case "--out": script.output = (try value(word) as NSString).expandingTildeInPath
            case "open": script.steps.append(.open(try screen(try value(word))))
            case "click": script.steps.append(.click(try value(word)))
            case "menu": script.steps.append(.menu(try value(word)))
            case "hover": script.steps.append(hover(try value(word)))
            case "list": script.steps.append(.list)
            case "shot":
                let name = try value(word)
                guard !name.contains("/"), !name.hasPrefix(".") else {
                    throw InvalidArguments(message: "A shot takes a plain name; use --out for its folder.")
                }
                script.steps.append(.shot(name))
            case "wait":
                guard let seconds = Double(try value(word)), (0...60).contains(seconds) else {
                    throw InvalidArguments(message: "wait takes 0 to 60 seconds.")
                }
                script.steps.append(.wait(seconds))
            default: throw InvalidArguments(message: "Unknown step: \(word)")
            }
        }
        guard !script.steps.isEmpty else { throw InvalidArguments(message: "No steps given.") }
        return script
    }

    private static func screen(_ name: String) throws -> PopoverScreen {
        switch name.lowercased() {
        case "usage": .dashboard
        case "history": .history
        case "speed": .generationSpeed
        case "customize": .customize
        case "settings": .settings
        default: throw InvalidArguments(message: "Unknown screen: \(name)")
        }
    }

    /// A trailing `@x,y` is a position; anything else after an `@` belongs to the label.
    private static func hover(_ target: String) -> Step {
        if let at = target.lastIndex(of: "@") {
            let position = target[target.index(after: at)...].split(separator: ",").compactMap { Double($0) }
            if position.count == 2, position.allSatisfy({ (0...1).contains($0) }) {
                return .hover(String(target[..<at]), x: position[0], y: position[1])
            }
        }
        return .hover(target, x: 0.5, y: 0.5)
    }
}

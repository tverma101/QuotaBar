import Foundation

extension ProviderCustomizationCLI {
    /// One command, already checked for shape. Names are resolved later, by the app that owns them.
    struct Request: Codable, Equatable {
        let action: String
        var arguments: [String] = []
        /// The layout file for `import`, read by the CLI and checked in full by the app.
        var document: CustomizationDocument?

        static let metricActions = ["show", "hide", "always", "on-demand", "pin", "unpin"]

        static func isShortArgument(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.count <= 512 && !text.contains(where: \.isNewline) && !text.contains("\0")
        }

        static func parse(_ commandLine: [String], document: CustomizationDocument? = nil) throws -> Self {
            let action = commandLine.first ?? "list"
            let arguments = Array(commandLine.dropFirst())
            let last = arguments.last ?? ""
            let valid = switch action {
            case "list", "undo", "export": arguments.isEmpty
            case "import", "check-import": arguments.isEmpty && document != nil
            case "show", "enable", "disable", "reset": arguments.count == 1
            case "menu-bar": arguments.count == 2 && ["show", "hide"].contains(last)
            case "history": arguments.isEmpty || (arguments.count == 2 && ["include", "exclude"].contains(last))
            case "metric": (2...3).contains(arguments.count) && metricActions.contains(last)
            case "move": Move(arguments) != nil
            case "settings": arguments == ["list"] || (arguments.count == 2 && arguments[0] == "get")
                || (arguments.count == 3 && arguments[0] == "set")
            default: false
            }
            guard valid else {
                let group = action == "settings" ? "settings" : "customize"
                throw Failure("Use 'quotabar \(group) --help' for available commands.")
            }
            guard arguments.allSatisfy(isShortArgument) else {
                throw Failure("Names and values must be single lines of 1 to 512 bytes.")
            }
            return Self(action: action, arguments: arguments, document: ["import", "check-import"].contains(action) ? document : nil)
        }
    }

    /// `move <provider> [metric] first|last` or `move <provider> [metric] before|after <other>`.
    struct Move: Equatable {
        enum Place: Equatable {
            case first, last
            case before(String), after(String)
        }

        let provider: String
        var metric: String?
        let place: Place

        init?(_ arguments: [String]) {
            guard let provider = arguments.first else { return nil }
            self.provider = provider
            var rest = Array(arguments.dropFirst())
            switch rest.last {
            case "first" where rest.count <= 2: place = .first
            case "last" where rest.count <= 2: place = .last
            default:
                guard rest.count >= 2 else { return nil }
                let other = rest.removeLast()
                switch rest.last {
                case "before": place = .before(other)
                case "after": place = .after(other)
                default: return nil
                }
            }
            rest.removeLast()
            guard rest.count <= 1 else { return nil }
            metric = rest.first
        }
    }
}

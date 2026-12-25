import AppKit
import Darwin
import Foundation

/// `quotabar provider card new|fields|row|edit|test|key|show`: build and change a card without writing JSON.
/// Everything is checked against the live service before it is saved.
@MainActor
public enum ProviderCardCLI {
    public nonisolated static let commands: Set<String> = ["new", "fields", "row", "edit", "test", "key", "show", "help", "--help", "-h"]

    public nonisolated static let help = """
    Usage: quotabar provider card new <usage-url> [options]
           quotabar provider card fields <usage-url | card-id [path]>
           quotabar provider card row <card-id> <usage-url | path> [row options]
           quotabar provider card row <card-id> remove <title>
           quotabar provider card edit <card-id> [--name] [--icon] [--link] [--header]
           quotabar provider card test <card-id>
           quotabar provider card key <card-id>
           quotabar provider card show <card-id>
           quotabar provider card add <card.json> | list | remove <card-id>

    "new" asks for the API key, checks the service, and adds the card. Without row options it picks
    rows from the field names and shows them. "fields" lists every number the service returns.

    Card options:
      --name <name>        Name on the card (default: from the address)
      --id <id>            Short ID (default: from the address)
      --icon <symbol>      SF Symbol, such as bolt.fill
      --link <label=url>   Button on the card. Use twice for two
      --header <X-Name>    Send the key in this header instead of Authorization: Bearer
      --key-stdin          Read the key from standard input
      --replace            Replace a card that has the same ID
      --dry-run            Check and print the card as JSON without saving
      --no-check           Save without contacting the service (needs row options)

    Row options, repeatable:
      --value "Today=cost:dollars"                 A number. Join fields with +, add numbers with ,
      --meter "Requests=used/limit:requests@reset" A bar. "Weekly=percent" works without a limit
      --left  "Credits=remaining/limit:credits"    A bar from what is left
      --period <today|month|30-days>               Fills {start} and {end} in the URL. Use commas for several
      --on-demand, --optional                      Behind the caret; hidden when the service has none

    Units: dollars, cents, or any word. Fields use dots, such as data.0.cost.

    Example:
      quotabar provider card new "https://api.example.com/v1/usage?from={start}" \\
        --period today,month --value "Spend=totals.cost:dollars,totals.tokens:tokens"
    """

    struct Environment {
        var store = ProviderCardStore()
        var http: any HTTPClient = NoRedirectHTTPClient()
        /// Receives the prompt and whether to read standard input.
        var readKey: @MainActor (String, Bool) throws -> String = ProviderCardCLI.readKey
        var notify: @MainActor () -> Void = ProviderCardStore.notifyRunningApp
    }

    public static func run(_ arguments: [String]) async throws -> String {
        try await run(arguments, in: Environment())
    }

    static func run(_ arguments: [String], in environment: Environment) async throws -> String {
        guard let command = arguments.first, !["help", "--help", "-h"].contains(command) else { return help }
        let options = try Options(Array(arguments.dropFirst()))
        if options.showsHelp { return help }
        switch command {
        case "new": return try await create(options, environment)
        case "fields": return try await fields(options, environment)
        case "row": return try await row(options, environment)
        case "edit": return try await edit(options, environment)
        case "test":
            try options.allow([], words: 1...1)
            let recipe = try environment.store.recipe(options.words[0].lowercased())
            return try await check(recipe, key: savedKey(recipe, environment), environment)
        case "key":
            try options.allow(["--key-stdin"], words: 1...1)
            let recipe = try environment.store.recipe(options.words[0].lowercased())
            let key = try environment.readKey("\(recipe.name) API key: ", options.has("--key-stdin"))
            let report = try await check(recipe, key: key, environment)
            try environment.store.keyStore(for: recipe).saveKey(key)
            environment.notify()
            return "Saved the \(recipe.name) key.\n\(report)"
        case "show":
            try options.allow([], words: 1...1)
            return try ProviderCardStore.json(environment.store.recipe(options.words[0].lowercased()))
        default: throw ProviderCardError.usage("Unknown card command \"\(command)\"")
        }
    }

    // MARK: - Commands

    private static func create(_ options: Options, _ environment: Environment) async throws -> String {
        try options.allow(Options.card.union(Options.row).union(["--id", "--key-stdin", "--replace", "--dry-run", "--no-check"]), words: 1...1)
        let endpoint = try ProviderCardDraft.endpoint(options.words[0])
        let id = options.last("--id") ?? ProviderCardDraft.suggestedID(host: endpoint.host)
        guard !ProviderCardRecipe.reservedIDs.contains(id) else {
            throw ProviderCardError.invalidRecipe("\"\(id)\" is a built-in name. Choose another with --id")
        }
        guard options.has("--replace") || options.has("--dry-run") || !environment.store.ids().contains(id) else {
            throw ProviderCardError.usage("\"\(id)\" already exists. Add --replace, choose another --id, or use 'card row' or 'card edit'")
        }
        var recipe = ProviderCardRecipe(version: 1, id: id, name: ProviderCardDraft.suggestedName(id: id), host: endpoint.host, metrics: [])
        try apply(options, to: &recipe)
        recipe.metrics = try options.rows(for: endpoint.request)
        let guesses = recipe.metrics.isEmpty
        // Report a typing mistake before asking for the key.
        var draft = recipe
        if guesses { draft.metrics = [.init(id: "usage", title: "Usage", request: endpoint.request, period: try options.periods.first, meter: .init(used: "usage"))] }
        try draft.validate()

        let keys = environment.store.keyStore(for: recipe)
        if options.has("--no-check") {
            guard !guesses else { throw ProviderCardError.usage("--no-check needs at least one --value, --meter, or --left") }
            if options.has("--dry-run") { return try ProviderCardStore.json(recipe) }
            let key = options.has("--key-stdin") ? try environment.readKey("", true) : nil
            try save(recipe, key: key, environment)
            return "Added \(recipe.name) (\(id)) without checking it."
                + (key == nil && keys.loadKey() == nil ? " Add its key: quotabar provider card key \(id)" : "")
        }

        let saved = options.has("--key-stdin") ? nil : keys.loadKey()
        let key = try saved ?? environment.readKey("\(recipe.name) API key: ", options.has("--key-stdin"))
        if guesses {
            let response = try await response(draft, draft.metrics[0], key: key, environment)
            let rows = ProviderCardSuggestions.rows(for: response, request: endpoint.request)
            guard !rows.isEmpty else {
                throw ProviderCardError.usage("The service answered, but no field name says what to show. Pick from these with --value, --meter, or --left:\n"
                    + describe(ProviderCardSuggestions.fields(in: response)))
            }
            recipe.metrics = try options.styled(ProviderCardDraft.repeating(rows, for: options.periods))
            recipe.metrics = Array(recipe.metrics.prefix(12))
        }
        try recipe.validate()
        let report = try await check(recipe, key: key, environment)
        if options.has("--dry-run") { return try ProviderCardStore.json(recipe) }
        try save(recipe, key: key, environment)
        return "Added \(recipe.name) (\(id)).\n\(report)" + (guesses
            ? "\nThese rows were picked from the field names. To change one: quotabar provider card row \(id) \(endpoint.request.path) --value \"Title=field:unit\""
            : "")
    }

    private static func fields(_ options: Options, _ environment: Environment) async throws -> String {
        try options.allow(["--header", "--period", "--key-stdin"], words: 1...2)
        let target = options.words[0]
        let recipe: ProviderCardRecipe, request: ProviderCardRecipe.Request, key: String
        if environment.store.ids().contains(target.lowercased()) {
            recipe = try environment.store.recipe(target.lowercased())
            request = try options.words.count == 2
                ? ProviderCardDraft.endpoint(options.words[1], host: recipe.host).request : recipe.metrics[0].request
            key = try savedKey(recipe, environment)
        } else {
            guard options.words.count == 1 else { throw ProviderCardError.notFound(target) }
            let endpoint = try ProviderCardDraft.endpoint(target)
            recipe = ProviderCardRecipe(version: 1, id: "draft", name: endpoint.host, host: endpoint.host,
                                        apiKeyHeader: options.last("--header"), metrics: [])
            request = endpoint.request
            var draft = recipe
            draft.name = "Draft"
            draft.metrics = [.init(id: "usage", title: "Usage", request: request, period: try options.periods.first, meter: .init(used: "usage"))]
            try draft.validate()
            key = try environment.readKey("\(endpoint.host) API key: ", options.has("--key-stdin"))
        }
        let period = try options.periods.first ?? recipe.metrics.first { $0.request == request }?.period
        let probe = ProviderCardRecipe.Metric(id: "usage", title: "Usage", request: request, period: period)
        let found = ProviderCardSuggestions.fields(in: try await response(recipe, probe, key: key, environment))
        return found.isEmpty ? "The service answered with no numbers." : describe(found)
    }

    private static func row(_ options: Options, _ environment: Environment) async throws -> String {
        guard options.words.count >= 2 else {
            throw ProviderCardError.usage("Use: quotabar provider card row <card-id> <usage-url | path> --value \"Title=field:unit\"")
        }
        var recipe = try environment.store.recipe(options.words[0].lowercased())
        if options.words[1] == "remove" {
            try options.allow([], words: 3...3)
            let wanted = ProviderCardDraft.slug(options.words[2])
            let kept = recipe.metrics.filter { $0.id != wanted && ProviderCardDraft.slug($0.title) != wanted }
            guard kept.count < recipe.metrics.count else {
                throw ProviderCardError.usage("\(recipe.name) has no row \"\(options.words[2])\". It has: \(recipe.metrics.map(\.title).joined(separator: ", "))")
            }
            guard !kept.isEmpty else {
                throw ProviderCardError.usage("That is the last row. To remove the card: quotabar provider card remove \(recipe.id)")
            }
            recipe.metrics = kept
            try save(recipe, key: nil, environment)
            return "Removed \(options.words[2]) from \(recipe.name)."
        }
        try options.allow(Options.row, words: 2...2)
        let endpoint = try ProviderCardDraft.endpoint(options.words[1], host: recipe.host)
        let rows = try options.rows(for: endpoint.request)
        guard !rows.isEmpty else { throw ProviderCardError.usage("Add at least one --value, --meter, or --left") }
        // The same title replaces the row in place, so the rest of the card keeps its order.
        for row in rows {
            if let index = recipe.metrics.firstIndex(where: { $0.id == row.id || $0.title == row.title }) {
                var row = row
                row.id = recipe.metrics[index].id
                recipe.metrics[index] = row
            } else {
                recipe.metrics.append(row)
            }
        }
        try recipe.validate()
        let report = try await check(recipe, key: savedKey(recipe, environment), environment)
        try save(recipe, key: nil, environment)
        return "Updated \(recipe.name).\n\(report)"
    }

    private static func edit(_ options: Options, _ environment: Environment) async throws -> String {
        try options.allow(Options.card, words: 1...1)
        var recipe = try environment.store.recipe(options.words[0].lowercased())
        let before = recipe
        try apply(options, to: &recipe)
        guard recipe != before else { throw ProviderCardError.usage("Nothing to change. Use --name, --icon, --link, or --header") }
        try recipe.validate()
        if recipe.apiKeyHeader != before.apiKeyHeader { _ = try await check(recipe, key: savedKey(recipe, environment), environment) }
        try save(recipe, key: nil, environment)
        return "Updated \(recipe.name)."
    }

    // MARK: - Shared steps

    private static func apply(_ options: Options, to recipe: inout ProviderCardRecipe) throws {
        if let name = options.last("--name") { recipe.name = name }
        if let header = options.last("--header") {
            // Authorization is the default, so naming it puts a card back to that.
            recipe.apiKeyHeader = header.lowercased() == "authorization" ? nil : header
        }
        if let icon = options.last("--icon") {
            guard NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil else {
                throw ProviderCardError.invalidRecipe("\"\(icon)\" is not an SF Symbol on this Mac. Try bolt.fill or cloud.fill")
            }
            recipe.icon = icon
        }
        let links = options.all("--link")
        if !links.isEmpty {
            recipe.links = try links.map { text in
                guard let equals = text.firstIndex(of: "=") else {
                    throw ProviderCardError.invalidRecipe("write a link like \"Console=https://example.com\"")
                }
                return .init(label: String(text[..<equals]), url: String(text[text.index(after: equals)...]))
            }
        }
    }

    private static func save(_ recipe: ProviderCardRecipe, key: String?, _ environment: Environment) throws {
        // Key first: a card must never appear without the key that was just checked.
        if let key { try environment.store.keyStore(for: recipe).saveKey(key) }
        try environment.store.save(recipe)
        environment.notify()
    }

    private static func savedKey(_ recipe: ProviderCardRecipe, _ environment: Environment) throws -> String {
        guard let key = environment.store.keyStore(for: recipe).loadKey() else {
            throw ProviderCardError.usage("\(recipe.name) has no key yet. Run: quotabar provider card key \(recipe.id)")
        }
        return key
    }

    /// Reads every row once. Any row that fails stops the command, so a broken card is never saved quietly.
    private static func check(_ recipe: ProviderCardRecipe, key: String, _ environment: Environment) async throws -> String {
        let runtime = ProviderCardRuntime(recipe: recipe, keys: environment.store.keyStore(for: recipe), http: environment.http)
        let snapshot = await runtime.read(key: key)
        if let error = snapshot.lines.first(where: \.isError), case .badge(_, let text, _, _) = error {
            throw ProviderCardError.usage("\(recipe.name): \(text)")
        }
        if let warning = snapshot.warning {
            throw ProviderCardError.usage("\(recipe.name): \(warning) See the fields: quotabar provider card fields <usage-url>")
        }
        let width = recipe.metrics.map(\.title.count).max() ?? 0
        return recipe.metrics.map { metric in
            let text = snapshot.lines.first { $0.label == metric.title }.map(describe) ?? "nothing to show (optional)"
            return "  \(metric.title.padding(toLength: width, withPad: " ", startingAt: 0))  \(text)"
        }.joined(separator: "\n")
    }

    private static func response(
        _ recipe: ProviderCardRecipe, _ metric: ProviderCardRecipe.Metric, key: String, _ environment: Environment
    ) async throws -> [String: Any] {
        let runtime = ProviderCardRuntime(recipe: recipe, keys: environment.store.keyStore(for: recipe), http: environment.http)
        let url = try ProviderCardRuntime.url(for: metric, host: recipe.host, now: Date(), calendar: .current)
        guard let result = await runtime.responses(for: [url], key: key)[url] else { throw ProviderCardError.invalidResponse }
        return try result.get()
    }

    private static func describe(_ line: MetricLine) -> String {
        switch line {
        case .progress(_, let used, let limit, let format, let resetsAt, _, _, _):
            let amount = switch format {
            case .percent: "\(number(used))% used"
            case .dollars: "$\(number(used)) of $\(number(limit)) used"
            case .currency(let code): "\(number(used)) of \(number(limit)) \(code) used"
            case .count(let suffix): "\(number(used)) of \(number(limit)) \(suffix) used"
            }
            return amount + (resetsAt.map { ", resets \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")
        case .values(_, let values, _, _, _, _):
            return values.map { $0.kind == .dollars ? "$\(number($0.number))" : "\(number($0.number)) \($0.label ?? "")" }
                .joined(separator: ", ")
        default: return "no data"
        }
    }

    private static func describe(_ fields: [ProviderCardSuggestions.Field]) -> String {
        let width = fields.map(\.path.count).max() ?? 0
        return fields.map { "  \($0.path.padding(toLength: width, withPad: " ", startingAt: 0))  \(number($0.value))" }.joined(separator: "\n")
    }

    private static func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...4))) }

    /// Hidden typing in a terminal, or one line of standard input. Never an argument: those are visible to other apps.
    private static func readKey(_ prompt: String, fromStandardInput: Bool) throws -> String {
        let text: String?
        if fromStandardInput {
            text = readLine()
        } else {
            guard isatty(STDIN_FILENO) == 1 else {
                throw ProviderCardError.usage("No terminal to ask for the key. Pipe it in and add --key-stdin")
            }
            var buffer = [CChar](repeating: 0, count: 8192)
            defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
            text = readpassphrase(prompt, &buffer, buffer.count, RPP_ECHO_OFF).map { String(cString: $0) }
        }
        let key = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty, !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ProviderCardError.usage("No usable API key was entered")
        }
        return key
    }

    // MARK: - Options

    private struct Options {
        static let card: Set<String> = ["--name", "--icon", "--link", "--header"]
        static let row: Set<String> = ["--value", "--meter", "--left", "--period", "--on-demand", "--optional"]
        private static let flags: Set<String> = ["--on-demand", "--optional", "--key-stdin", "--replace", "--dry-run", "--no-check"]
        private static let valued: Set<String> = card.union(["--id", "--value", "--meter", "--left", "--period"])

        private(set) var words: [String] = []
        private(set) var showsHelp = false
        private var entries: [(name: String, value: String)] = []

        init(_ arguments: [String]) throws {
            var rest = arguments[...]
            while let argument = rest.popFirst() {
                if ["--help", "-h"].contains(argument) {
                    showsHelp = true
                } else if Self.flags.contains(argument) {
                    entries.append((argument, ""))
                } else if Self.valued.contains(argument) {
                    guard let value = rest.popFirst(), !value.hasPrefix("--") else { throw ProviderCardError.usage("\(argument) needs a value") }
                    entries.append((argument, value))
                } else if argument == "--key" || argument.hasPrefix("--key=") {
                    throw ProviderCardError.usage("Keys can't be typed as an option, because other apps can see them. Leave it out to be asked, or use --key-stdin")
                } else if argument.hasPrefix("--") {
                    throw ProviderCardError.usage("Unknown option \(argument). See: quotabar provider card help")
                } else {
                    words.append(argument)
                }
            }
        }

        func has(_ name: String) -> Bool { entries.contains { $0.name == name } }
        func all(_ name: String) -> [String] { entries.filter { $0.name == name }.map(\.value) }
        func last(_ name: String) -> String? { all(name).last }

        func allow(_ names: Set<String>, words count: ClosedRange<Int>) throws {
            if let entry = entries.first(where: { !names.contains($0.name) }) {
                throw ProviderCardError.usage("\(entry.name) doesn't work with this command. See: quotabar provider card help")
            }
            guard count.contains(words.count) else {
                throw ProviderCardError.usage("Check the number of names given. See: quotabar provider card help")
            }
        }

        var periods: [ProviderCardRecipe.Period] {
            get throws {
                try all("--period").flatMap { $0.split(separator: ",") }.map { try .init(typed: String($0)) }
            }
        }

        /// Rows in the order they were typed.
        func rows(for request: ProviderCardRecipe.Request) throws -> [ProviderCardRecipe.Metric] {
            let kinds: [String: ProviderCardDraft.RowKind] = ["--value": .value, "--meter": .meter, "--left": .left]
            let rows = try entries.compactMap { entry in
                try kinds[entry.name].map { try ProviderCardDraft.row(entry.value, kind: $0, request: request) }
            }
            return styled(ProviderCardDraft.repeating(rows, for: try periods))
        }

        func styled(_ rows: [ProviderCardRecipe.Metric]) -> [ProviderCardRecipe.Metric] {
            rows.map { row in
                var row = row
                if has("--on-demand") { row.onDemand = true }
                if has("--optional") { row.optional = true }
                return row
            }
        }
    }
}

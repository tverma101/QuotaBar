import AppKit
import Foundation

/// Runs one `ProviderCardRecipe` as an ordinary provider: read the saved key, make the recipe's GET
/// requests, and map the named response fields to rows.
@MainActor
final class ProviderCardRuntime: ProviderRuntime {
    let provider: Provider
    let recipe: ProviderCardRecipe
    private let keys: UserAPIKeyStore
    private let http: any HTTPClient
    private let now: @Sendable () -> Date
    private let calendar: Calendar

    /// All data comes from the recipe's requests, so the local-log worker has nothing to fold.
    var usesAccountingWorker: Bool { false }

    init(
        recipe: ProviderCardRecipe,
        keys: UserAPIKeyStore,
        http: any HTTPClient = NoRedirectHTTPClient(),
        now: @escaping @Sendable () -> Date = { Date() },
        calendar: Calendar = .current
    ) {
        self.recipe = recipe
        self.keys = keys
        self.http = http
        self.now = now
        self.calendar = calendar
        provider = Provider(
            id: recipe.id, displayName: recipe.name, icon: Self.icon(for: recipe),
            links: (recipe.links ?? []).map { ProviderLink(label: $0.label, url: $0.url) }
        )
    }

    private static func icon(for recipe: ProviderCardRecipe) -> IconSource {
        guard let symbol = recipe.icon, NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil else {
            return .providerMark(recipe.id)
        }
        return .symbol(symbol)
    }

    var widgetDescriptors: [WidgetDescriptor] {
        recipe.metrics.map { metric in
            let id = Self.metricID(metric, in: recipe)
            var descriptor: WidgetDescriptor
            if let meter = metric.meter {
                switch meter.unit {
                case nil:
                    descriptor = .percent(id: id, provider: provider, title: metric.title)
                        .exportingLimit(metric.id, unit: "percent")
                case "dollars", "cents":
                    descriptor = .boundedDollars(id: id, provider: provider, title: metric.title, limit: 100)
                        .exportingLimit(metric.id, unit: "usd")
                case let unit?:
                    descriptor = .boundedCount(id: id, provider: provider, title: metric.title, limit: 100, suffix: unit)
                        .exportingLimit(metric.id, unit: unit)
                }
            } else {
                descriptor = .values(id: id, provider: provider, title: metric.title, valueWord: metric.word,
                                     isUsagePeriod: metric.period != nil)
            }
            descriptor.hidesWhenEmpty = metric.optional == true
            return descriptor
        }
    }

    var defaultMetricIDs: [String] { recipe.metrics.map { Self.metricID($0, in: recipe) } }
    var defaultOnDemandMetricIDs: [String] {
        recipe.metrics.filter { $0.onDemand == true }.map { Self.metricID($0, in: recipe) }
    }

    private static func metricID(_ metric: ProviderCardRecipe.Metric, in recipe: ProviderCardRecipe) -> String {
        "\(recipe.id).\(metric.id)"
    }

    func hasLocalCredentials() async -> Bool {
        let keys = keys
        return await loadOffMainActor { keys.hasKeyOrUnreadableConfig() }
    }

    func refresh() async -> ProviderSnapshot {
        let keys = keys
        let key: String
        do {
            guard let saved = try await loadOffMainActor({ try keys.loadKeyForRefresh() }) else {
                throw ProviderCardError.missingKey(recipe.name)
            }
            key = saved
        } catch let error as ProviderCardError {
            return .error(provider: provider, error: error)
        } catch {
            return .error(provider: provider, error: ProviderCardError.keyUnreadable(recipe.name))
        }
        return await read(key: key)
    }

    /// One pass with the given key, so the command line can check a card before saving anything.
    func read(key: String) async -> ProviderSnapshot {
        let date = now()
        var urls: [URL] = []
        do {
            urls = try recipe.metrics.map { try Self.url(for: $0, host: recipe.host, now: date, calendar: calendar) }
        } catch {
            return .error(provider: provider, error: error)
        }
        // Metrics that read the same URL share one response.
        let responses = await responses(for: Set(urls), key: key)
        guard !Task.isCancelled else { return cancelledRefreshSnapshot(provider: provider) }

        var lines: [MetricLine] = []
        var failures: [(title: String, error: ProviderCardError)] = []
        for (metric, url) in zip(recipe.metrics, urls) {
            do {
                guard let response = responses[url] else { throw ProviderCardError.invalidResponse }
                lines.append(try Self.line(for: metric, in: response.get()))
            } catch let error as ProviderCardError {
                if case .keyRejected = error { return .error(provider: provider, error: error) }
                AppLog.warn(.refresh, "\(provider.id).\(metric.id): \(error.localizedDescription)")
                if metric.optional == true, error.meansNotOffered { continue }
                failures.append((metric.title, error))
            } catch {
                failures.append((metric.title, .invalidResponse))
            }
        }
        if lines.isEmpty, let first = failures.first { return .error(provider: provider, error: first.error) }
        MetricLine.appendNoDataIfNeeded(&lines)
        return ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName, lines: lines, refreshedAt: date,
            warning: failures.isEmpty ? nil : "Could not load \(failures.map(\.title).joined(separator: ", "))."
        )
    }

    func responses(for urls: Set<URL>, key: String) async -> [URL: Result<[String: Any], ProviderCardError>] {
        let http = http
        let header = recipe.apiKeyHeader ?? "Authorization"
        let value = recipe.apiKeyHeader == nil ? "Bearer \(key)" : key
        let name = recipe.name
        let fetched = await withTaskGroup(of: (URL, Result<Data, ProviderCardError>).self) { group in
            for url in urls {
                group.addTask {
                    do {
                        let response = try await http.send(HTTPRequest(
                            method: "GET", url: url, headers: [header: value, "Accept": "application/json"]
                        ))
                        switch response.statusCode {
                        case 200..<300: return (url, .success(response.body))
                        case 401: return (url, .failure(.keyRejected(name)))
                        default: return (url, .failure(.requestFailed(response.statusCode)))
                        }
                    } catch {
                        return (url, .failure(.connectionFailed))
                    }
                }
            }
            var results: [URL: Result<Data, ProviderCardError>] = [:]
            for await (url, result) in group { results[url] = result }
            return results
        }
        return fetched.mapValues { result in
            result.flatMap { data in
                ProviderParse.jsonObject(data).map { .success($0) } ?? .failure(.invalidResponse)
            }
        }
    }

    nonisolated static func url(
        for metric: ProviderCardRecipe.Metric, host: String, now: Date, calendar: Calendar
    ) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = metric.request.path
        if let query = metric.request.query, !query.isEmpty {
            let start = try metric.period?.start(now: now, calendar: calendar)
            components.queryItems = query.sorted { $0.key < $1.key }.map { name, value in
                var value = value
                if let start {
                    value = value.replacingOccurrences(of: "{start}", with: start.ISO8601Format())
                        .replacingOccurrences(of: "{end}", with: now.ISO8601Format())
                }
                return URLQueryItem(name: name, value: value)
            }
            // `URLComponents` leaves "+" alone, and servers read it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw ProviderCardError.invalidRecipe("a request URL could not be built") }
        return url
    }

    nonisolated static func line(
        for metric: ProviderCardRecipe.Metric, in response: [String: Any]
    ) throws -> MetricLine {
        func field(_ path: String) -> Any? {
            path.split(separator: ".").reduce(response as Any?) { value, part in
                if let list = value as? [Any] { return Int(part).flatMap { list.indices.contains($0) ? list[$0] : nil } }
                return (value as? [String: Any])?[String(part)]
            }
        }
        func number(_ path: String) throws -> Double {
            guard let number = ProviderParse.number(field(path)) else { throw ProviderCardError.missingField(path) }
            return number
        }
        if let meter = metric.meter {
            let format: ProgressFormat = switch meter.unit {
            case nil: .percent
            case "dollars", "cents": .dollars
            case let unit?: .count(suffix: unit)
            }
            let scale = meter.unit == "cents" ? 0.01 : 1
            let limit = try meter.limit.map(number).map { $0 * scale } ?? 100
            let amount = try number(meter.used) * scale
            return .progress(
                label: metric.title, used: meter.remaining == true ? max(0, limit - amount) : amount, limit: limit,
                format: format, resetsAt: meter.resetsAt.flatMap { date(field($0)) }
            )
        }
        return .values(label: metric.title, values: try (metric.values ?? []).map { value in
            let total = try value.fields.reduce(0) { try $0 + number($1) }
            return switch value.unit {
            case "dollars": MetricValue(number: total, kind: .dollars)
            case "cents": MetricValue(number: total / 100, kind: .dollars)
            default: MetricValue(number: total, kind: .count, label: value.unit)
            }
        })
    }

    /// An ISO 8601 string, or Unix time in seconds or milliseconds.
    private nonisolated static func date(_ value: Any?) -> Date? {
        if let number = ProviderParse.number(value) {
            return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1000 : number)
        }
        return (value as? String).flatMap(OpenUsageISO8601.date(from:))
    }
}

private extension ProviderCardError {
    /// The service answered, but this account or key has no such number.
    var meansNotOffered: Bool {
        switch self {
        case .requestFailed(403), .requestFailed(404), .missingField: true
        default: false
        }
    }
}

extension ProviderCardRuntime: APIKeyManaging {
    var apiKeyStatus: APIKeyStatus { keys.keyStatus() }
    func currentAPIKey() -> String? { keys.loadKey() }
    func saveAPIKey(_ key: String) throws { try keys.saveKey(key) }
    func deleteAPIKey() throws { try keys.deleteKey() }
}

import Foundation

struct MuseUsageCommand: Sendable {
    var runner: any ProcessRunning = SystemProcessRunner()
    var environment: any EnvironmentReading = QuotaBarEnvironmentReader()
    var files: any TextFileAccessing = LocalTextFileAccessor()
    var home = FileManager.default.homeDirectoryForCurrentUser.path
    var isExecutable: @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }

    func executable() -> String? {
        let searchPath = (environment.value(for: "PATH") ?? "").split(separator: ":")
            .filter { $0.hasPrefix("/") }.map { "\($0)/muse" }
        return (["\(home)/.local/bin/muse", "/opt/homebrew/bin/muse", "/usr/local/bin/muse"] + searchPath)
            .first(where: isExecutable)
    }

    private var authPath: String {
        if let override = environment.value(for: "MUSE_AUTH_PATH"), !override.isEmpty { return override }
        let config = environment.value(for: "XDG_CONFIG_HOME").flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.config"
        return "\(config)/muse/auth.json"
    }

    func hasLocalLogin() -> Bool { executable() != nil && files.exists(authPath) }

    func usage() throws -> MuseCommandResponse {
        guard let executable = executable() else { throw MuseUsageError.missingCLI }
        let result: ProcessResult
        do {
            result = try runner.run(executable: executable, arguments: ["usage", "--json"],
                                    environment: ["MUSE_NO_AUTO_UPDATE": "1", "MUSE_LAUNCHER_INSTALL": "0",
                                                  "MUSE_AUTH_PATH": authPath], timeout: 12)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw MuseUsageError.unavailable
        }
        guard result.succeeded else {
            if result.stderr.localizedCaseInsensitiveContains("not logged in") { throw MuseUsageError.signIn }
            if result.stderr.localizedCaseInsensitiveContains("keychain") { throw MuseUsageError.signInAccess }
            throw MuseUsageError.unavailable
        }
        guard let response = try? JSONDecoder().decode(MuseCommandResponse.self, from: Data(result.stdout.utf8)),
              response.schemaVersion == 1 else { throw MuseUsageError.response }
        return response
    }
}

struct MuseCommandResponse: Decodable, Sendable {
    let schemaVersion: Int
    let allowance: Allowance?
    let reason: String?

    struct Allowance: Decodable, Sendable {
        let tier: String?
        let window: Window?
        let weekly: Window?
    }

    struct Window: Decodable, Sendable {
        let usedPercent: Double
        let resetsAtMs: Double?
    }

    func quota() throws -> Allowance {
        if let allowance { return allowance }
        if reason == "api_key" { throw MuseUsageError.apiKey }
        if reason == "server_sent_no_usage" { throw MuseUsageError.noReadings }
        if reason == "no_allowance" { throw MuseUsageError.noAllowance }
        throw MuseUsageError.response
    }
}

extension MuseCommandResponse.Allowance {
    func lines() throws -> [MetricLine] {
        let lines: [MetricLine] = try [("Session", window, MetricPeriod.sessionMs), ("Weekly", weekly, MetricPeriod.weekMs)]
            .compactMap { label, window, period in
                guard let window else { return nil }
                // Clamp over-100 readings (an exhausted window can report them) instead of failing
                // the whole card; non-finite stays unreadable.
                guard window.usedPercent.isFinite else { throw MuseUsageError.response }
                let reset = window.resetsAtMs.map { Date(timeIntervalSince1970: $0 / 1_000) }
                return .progress(label: label, used: ProviderParse.clampPercent(window.usedPercent), limit: 100, format: .percent,
                                 resetsAt: reset, periodDurationMs: period)
            }
        guard !lines.isEmpty else { throw MuseUsageError.noReadings }
        return lines
    }
}

enum MuseUsageError: LocalizedError, CategorizedError {
    case missingCLI, signIn, signInAccess, apiKey, noReadings, noAllowance, unavailable, response

    var errorCategory: ErrorCategory {
        switch self {
        case .missingCLI, .signIn: .notLoggedIn
        case .signInAccess: .credentialAccess
        case .apiKey, .noReadings, .noAllowance: .notAvailable
        case .unavailable: .network
        case .response: .decoding
        }
    }

    var errorDescription: String? {
        switch self {
        case .missingCLI: "Install or update the Muse Code CLI to read its subscription limits."
        case .signIn: "Sign in to Meta in Muse Code, then refresh this card."
        case .signInAccess: "Open Muse Code and check that it can access its saved Meta sign-in."
        case .apiKey: "An API-key login does not report Muse Code subscription limits."
        case .noReadings: "Muse Code did not return any quota windows yet."
        case .noAllowance: "Muse Code did not report a subscription allowance for this account."
        case .unavailable: "Muse Code could not check the allowance. Try muse usage in Terminal."
        case .response: "Muse Code returned an unreadable quota response. Update the Muse Code CLI and try again."
        }
    }
}

@MainActor
final class MuseProvider: ProviderRuntime {
    let provider = Provider(id: "muse", displayName: "Muse Code", icon: .providerMark("muse"))
    private let command: MuseUsageCommand
    private let history: MuseLocalHistory
    private let pricing: @Sendable () async -> ModelPricing
    private let now: @Sendable () -> Date

    private static let historySourceNote =
        "From local Muse Code sessions; estimated at Meta's public API rates"

    init(command: MuseUsageCommand = .init(), history: MuseLocalHistory? = nil,
         pricing: @escaping @Sendable () async -> ModelPricing = { ModelPricingStore.shared.current() },
         now: @escaping @Sendable () -> Date = Date.init) {
        self.command = command
        self.history = history ?? MuseLocalHistory(environment: command.environment)
        self.pricing = pricing
        self.now = now
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "muse.session", provider: provider, title: "Session", sessionStartSignal: .zeroUsage)
                .exportingLimit("session", unit: "percent").hidingWhenEmpty(),
            .percent(id: "muse.weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent").hidingWhenEmpty(),
            .usageTrend(provider: provider)
                .exportingHistory(scope: .machineLocal, estimatedCost: true,
                                  sourceNote: Self.historySourceNote)
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        let command = command
        let history = history
        // Mirror refresh(): the CLI sign-in is one source, local session history is the other, so
        // a history-only install (no CLI on PATH, or no saved sign-in) still marks setup present.
        return await loadOffMainActor { command.hasLocalLogin() || history.hasLocalHistory() }
    }

    func refresh() async -> ProviderSnapshot {
        let scope = ProviderRefreshContext.scope
        let date = now()
        let history = history
        let pricing = pricing
        async let local = scope.skipsLocalAccounting ? nil : history.scan(now: date, pricing: pricing())
        var snapshot = scope.suppressesLiveQuota
            ? .make(provider: provider, plan: nil, lines: [], refreshedAt: date)
            : await refreshQuota(at: date)
        if let local = await local {
            SpendTileMapper.appendTokenUsage(local.series, to: &snapshot.lines, now: date, estimated: true,
                                             unknownModelsByDay: local.unknownModelsByDay,
                                             modelUsage: local.modelUsage, modelSourceNote: Self.historySourceNote,
                                             apiEstimateByDay: local.apiEstimateByDay,
                                             estimatedCostDays: local.estimatedCostDays)
            SpendTileMapper.appendUsageTrend(local.series, to: &snapshot.lines, now: date, note: "Local Muse Code tokens")
            snapshot.usageHistory = ProviderUsageHistory(
                series: local.series, modelUsage: local.modelUsage,
                unknownModelsByDay: local.unknownModelsByDay, apiEstimateByDay: local.apiEstimateByDay,
                apiEstimateIncompleteDays: local.apiEstimateIncompleteDays,
                estimatedCostDays: local.estimatedCostDays
            )
            snapshot.historyRefreshedAt = date
        } else if !scope.skipsLocalAccounting && !Task.isCancelled {
            snapshot.historyWarning = "Muse Code history could not be read. QuotaBar will retry."
        }
        return snapshot
    }

    private func refreshQuota(at date: Date) async -> ProviderSnapshot {
        do {
            let command = command
            let usage = try await loadOffMainActor { try command.usage().quota() }
            try Task.checkCancellation()
            let lines = try usage.lines()
            return .make(provider: provider, plan: usage.tier, lines: lines, refreshedAt: date,
                         replacesPriorQuotaProgress: true)
        } catch let error as MuseUsageError {
            switch error {
            case .apiKey, .noReadings, .noAllowance:
                return .make(provider: provider, plan: nil, lines: [], refreshedAt: date,
                             warning: error.localizedDescription, clearsPriorMenuBarQuotaState: true)
            case .missingCLI, .signIn, .signInAccess:
                return .error(provider: provider, error: error, clearsPriorMenuBarQuotaState: true)
            case .unavailable, .response:
                return .error(provider: provider, error: error)
            }
        } catch {
            return .error(provider: provider, error: error)
        }
    }
}

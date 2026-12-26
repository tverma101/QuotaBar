import Foundation

/// Outcome of a Cloud Code call, split so the orchestrator can tell a genuine auth failure (refresh)
/// apart from a transient outage (try the next base URL / strategy, don't refresh).
enum CloudCodeOutcome: Sendable {
    case ok(Data)
    case notFound
    case authFailed
    case forbidden
    case unavailable

    var isUnavailable: Bool {
        switch self {
        case .notFound, .unavailable: return true
        case .ok, .authFailed, .forbidden: return false
        }
    }
}

enum CloudCodeBatchOutcome: Sendable {
    case ok([Data], allHostsAnswered: Bool)
    case authFailed
    case forbidden
    case notFound
    case unavailable
}

/// All network I/O for Antigravity: the local language-server RPC (loopback HTTPS, self-signed), the
/// Google Cloud Code endpoints.
struct AntigravityUsageClient: Sendable {
    static let lsService = "exa.language_server_pb.LanguageServerService"
    static let cloudCodeURLs = [
        "https://daily-cloudcode-pa.googleapis.com",
        "https://cloudcode-pa.googleapis.com"
    ]
    static let fetchModelsPath = "/v1internal:fetchAvailableModels"
    static let loadCodeAssistPath = "/v1internal:loadCodeAssist"
    static let retrieveQuotaPath = "/v1internal:retrieveUserQuota"
    static let quotaSummaryPath = "/v1internal:retrieveUserQuotaSummary"
    static let lsMetadata = ["ideName": "antigravity", "extensionName": "antigravity", "ideVersion": "unknown", "locale": "en"]

    /// Loopback session that trusts the LS's self-signed cert; remote calls use full validation.
    var lsHTTP: HTTPClient
    var http: HTTPClient
    var summaryUserAgent: String

    init(
        lsHTTP: HTTPClient = URLSessionHTTPClient(allowsInsecureLoopback: true),
        http: HTTPClient = URLSessionHTTPClient(),
        summaryUserAgent: String = "antigravity"
    ) {
        self.lsHTTP = lsHTTP
        self.http = http
        self.summaryUserAgent = summaryUserAgent
    }

    /// Call a language-server RPC method. Returns nil on a transport failure (port not the live one).
    func callLS(scheme: String, port: Int, csrf: String, method: String) async throws -> HTTPResponse? {
        try Task.checkCancellation()
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/\(Self.lsService)/\(method)") else { return nil }
        let body = try? JSONSerialization.data(withJSONObject: ["metadata": Self.lsMetadata])
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1",
                "x-codeium-csrf-token": csrf
            ],
            body: body,
            timeout: 10
        )
        do {
            let response = try await lsHTTP.send(request)
            try Task.checkCancellation()
            return response
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try ProviderCancellation.rethrowIfCancellation(error)
            return nil
        }
    }

    /// POST a Cloud Code endpoint, trying each base URL in turn. A 401 is evidence of invalid/expired
    /// authentication; a 403 is a permission denial and must not trigger OAuth refresh. Both
    /// short-circuit because the same request would fail on the other base. Other non-2xx / transport
    /// errors fall through to the next base and finally `.unavailable`.
    func cloudCode(path: String, token: String, userAgent: String, body: [String: String]) async throws -> CloudCodeOutcome {
        switch try await cloudCodeResponses(path: path, token: token, userAgent: userAgent, body: body, collectSummaries: false) {
        case .ok(let bodies, _): return .ok(bodies[0])
        case .authFailed: return .authFailed
        case .forbidden: return .forbidden
        case .notFound: return .notFound
        case .unavailable: return .unavailable
        }
    }

    /// A host can omit an entire quota pool. Consult the other host only when the first usable body
    /// cannot supply all shared meters; a failed supplemental host never discards measured limits.
    func cloudCodeSummaries(token: String) async throws -> CloudCodeBatchOutcome {
        try await cloudCodeResponses(path: Self.quotaSummaryPath, token: token, userAgent: summaryUserAgent, body: [:], collectSummaries: true)
    }

    private func cloudCodeResponses(
        path: String, token: String, userAgent: String, body: [String: String], collectSummaries: Bool
    ) async throws -> CloudCodeBatchOutcome {
        let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        var sawNotFound = false
        var sawOtherFailure = false
        var bodies: [Data] = []
        for base in Self.cloudCodeURLs {
            try Task.checkCancellation()
            guard let url = URL(string: base + path) else { continue }
            let request = HTTPRequest(
                method: "POST",
                url: url,
                headers: [
                    "Accept": "application/json",
                    "Content-Type": "application/json",
                    "Authorization": "Bearer \(token)",
                    "User-Agent": userAgent
                ],
                body: payload,
                timeout: 15
            )
            let response: HTTPResponse
            do {
                response = try await http.send(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try ProviderCancellation.rethrowIfCancellation(error)
                try Task.checkCancellation()
                sawOtherFailure = true
                continue
            }
            try Task.checkCancellation()
            if response.statusCode == 401 || response.statusCode == 403 {
                if !bodies.isEmpty { return .ok(bodies, allHostsAnswered: false) }
                return response.statusCode == 401 ? .authFailed : .forbidden
            }
            if (200..<300).contains(response.statusCode) {
                bodies.append(response.body)
                if !collectSummaries || AntigravityUsageMapper.hasAllSharedQuotaMeters(response.body, sourceID: "cloud-code-\(bodies.count - 1)") {
                    return .ok(bodies, allHostsAnswered: true)
                }
                continue
            }
            if response.statusCode == 404 {
                sawNotFound = true
            } else {
                sawOtherFailure = true
            }
        }
        if !bodies.isEmpty {
            return .ok(bodies, allHostsAnswered: !sawNotFound && !sawOtherFailure)
        }
        return sawNotFound && !sawOtherFailure ? .notFound : .unavailable
    }
}

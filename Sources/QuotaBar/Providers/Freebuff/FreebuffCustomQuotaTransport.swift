import Foundation

struct FreebuffCustomQuotaTransport: Sendable {
    private let store: CustomProviderQuotas
    private let http: any HTTPClient
    private let timeZone: @Sendable () -> String

    init(
        store: CustomProviderQuotas = CustomProviderQuotas(),
        http: any HTTPClient = QuotaHTTPSClient(),
        timeZone: @escaping @Sendable () -> String = { TimeZone.current.identifier }
    ) {
        self.store = store
        self.http = http
        self.timeZone = timeZone
    }

    var hasRecipe: Bool { store.hasRecipe(.freebuff) }

    func client() throws -> FreebuffUsageClient {
        guard let recipe = try store.load(.freebuff) else { return FreebuffUsageClient() }
        return FreebuffUsageClient(transport: { operation, auth in
            let endpoint: CustomProviderQuotas.Recipe.Endpoint
            // A local recipe can select paths only. Credentials cannot move to another origin.
            var url = URLComponents()
            url.scheme = "https"
            url.host = "www.codebuff.com"
            switch operation {
            case .session:
                endpoint = recipe.session
                url.path = endpoint.path
            case let .history(path, cursor):
                guard let history = recipe.history else { throw FreebuffUsageError.liveAccessUnavailable }
                endpoint = history
                url.percentEncodedPath = endpoint.path + "/" + path
                let limit = path.hasSuffix("/events") ? 500 : 100
                url.percentEncodedQuery = "limit=\(limit)" + (cursor.map { "&cursor=\($0.urlFormEncoded)" } ?? "")
            case .modelCatalog:
                throw FreebuffUsageError.liveAccessUnavailable
            }
            guard let destination = url.url else { throw FreebuffUsageError.invalidResponse }
            var headers = endpoint.headers ?? [:]
            headers["Accept"] = "application/json"
            headers["Authorization"] = "Bearer \(auth.token)"
            if let name = endpoint.timeZoneHeader { headers[name] = timeZone() }
            return try await http.send(HTTPRequest(method: "GET", url: destination, headers: headers))
        }, supportsHostedDetail: recipe.history != nil, supportsModelCatalog: false)
    }
}

private struct QuotaHTTPSClient: HTTPClient {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoQuotaRedirect(), delegateQueue: nil)

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url, timeoutInterval: request.timeout)
        urlRequest.httpMethod = request.method
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        let (body, response) = try await Self.session.data(for: urlRequest)
        guard let response = response as? HTTPURLResponse else { throw HTTPClientError.invalidResponse }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { headers, field in
            headers[String(describing: field.key)] = String(describing: field.value)
        }
        return HTTPResponse(statusCode: response.statusCode, headers: headers, body: body)
    }
}

private final class NoQuotaRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

import Foundation

/// For requests whose host comes from a local recipe. A redirect could forward the credential to
/// another host, so this client returns the redirect response instead of following it.
struct NoRedirectHTTPClient: HTTPClient {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        if let proxy = ProxyConfig.current { configuration.proxyConfigurations = [proxy.proxyConfiguration()] }
        return URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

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

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

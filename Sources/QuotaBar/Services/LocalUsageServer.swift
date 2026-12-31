import Foundation
import Network

/// Loopback-only HTTP/1.1 listener for the read-only usage API on `127.0.0.1:6736`. Starts with
/// the app; when the port stays taken for a few seconds the feature is disabled for the session
/// (matching the original app). At most 16 requests are served concurrently — beyond that a
/// connection gets `503 {"error":"server_busy"}` immediately.
@MainActor
final class LocalUsageServer {
    static let port: UInt16 = 6736
    private static let maxConcurrentConnections = 16
    private static let headLimit = 8192
    /// A provider-list reload hands the port to a new server, and the old one releases it asynchronously.
    private static let bindRetries = 5

    let port: UInt16
    private struct ActiveConnection {
        let connection: NWConnection
        let timeout: DispatchWorkItem
        var headReceived = false
    }

    private let retryDelay: Duration
    private let headTimeout: DispatchTimeInterval
    private let state: @MainActor () -> LocalUsageAPI.State
    private let queue = DispatchQueue(label: "openusage.local-api")
    private var listener: NWListener?
    private var retry: Task<Void, Never>?
    private var activeConnections: [ObjectIdentifier: ActiveConnection] = [:]

    var activeConnectionCount: Int {
        activeConnections.count
    }

    init(
        port: UInt16 = LocalUsageServer.port,
        retryDelay: Duration = .seconds(1),
        headTimeout: DispatchTimeInterval = .seconds(5),
        state: @escaping @MainActor () -> LocalUsageAPI.State
    ) {
        self.port = port
        self.retryDelay = retryDelay
        self.headTimeout = headTimeout
        self.state = state
    }

    func start() {
        // Idempotent: replacing `listener` without cancelling the old one does not free the
        // port (a released NWListener keeps listening), and the replacement then fails to bind
        // while `stop()` can no longer reach the listener actually serving. Ignore re-starts;
        // `stop()` clears the reference so a later restart binds fresh.
        guard listener == nil, retry == nil else { return }
        listen(retriesLeft: Self.bindRetries)
    }

    private func listen(retriesLeft: Int) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!
        )

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            AppLog.info(.localAPI, "disabled: \(error.localizedDescription)")
            return
        }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case .failed(let error) = state else { return }
            listener?.cancel()
            guard error == .posix(.EADDRINUSE), retriesLeft > 0 else {
                AppLog.info(.localAPI, "disabled: \(error.localizedDescription)")
                return
            }
            Task { @MainActor in
                // `stop()` may have run first, or a later start may own the port now.
                guard let self, let listener, self.listener === listener else { return }
                self.listener = nil
                self.retry = Task { [weak self] in
                    if let delay = self?.retryDelay, delay > .zero {
                        try? await Task.sleep(for: delay)
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.retry = nil
                    self.listen(retriesLeft: retriesLeft - 1)
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.accept(connection)
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        retry?.cancel()
        retry = nil
        listener?.cancel()
        listener = nil
        for (_, active) in activeConnections {
            active.timeout.cancel()
            active.connection.cancel()
        }
        activeConnections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        guard activeConnections.count < Self.maxConcurrentConnections else {
            Self.send(LocalUsageAPI.busy, over: connection)
            return
        }
        let connID = ObjectIdentifier(connection)
        let timeout = DispatchWorkItem { @Sendable [weak self, weak connection] in
            Task { @MainActor in
                guard let self, let connection else { return }
                guard let active = self.activeConnections[connID], !active.headReceived else { return }
                AppLog.debug(.localAPI, "connection timed out waiting for request head")
                self.finish(connection, with: nil)
            }
        }
        activeConnections[connID] = ActiveConnection(connection: connection, timeout: timeout)
        queue.asyncAfter(deadline: .now() + headTimeout, execute: timeout)
        receiveHead(connection, buffered: Data())
    }

    /// Reads until the end of the request head (`\r\n\r\n`). GET/OPTIONS bodies are irrelevant,
    /// so the head is all the router needs.
    private func receiveHead(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else {
                    connection.cancel()
                    return
                }
                var buffered = buffered
                if let data {
                    buffered.append(data)
                }
                if let headEnd = buffered.range(of: Data("\r\n\r\n".utf8)) {
                    guard headEnd.upperBound <= Self.headLimit,
                          let head = String(data: buffered[..<headEnd.lowerBound], encoding: .utf8) else {
                        self.finish(connection, with: LocalUsageAPI.forbidden)
                        return
                    }
                    self.respond(to: head, over: connection)
                } else if error != nil || isComplete || buffered.count >= Self.headLimit {
                    self.finish(connection, with: nil)
                } else {
                    self.receiveHead(connection, buffered: buffered)
                }
            }
        }
    }

    private func respond(to head: String, over connection: NWConnection) {
        // The request head is complete, so the head timeout must not cancel a large response while
        // its JSON is still being encoded off the main actor. Mark the phase before cancelling so a
        // timeout task that was already queued on the main actor also leaves the connection alone.
        let connID = ObjectIdentifier(connection)
        if var active = activeConnections[connID] {
            active.headReceived = true
            active.timeout.cancel()
            activeConnections[connID] = active
        }
        guard LocalAPIAccessPolicy.allows(head, port: port) else {
            finish(connection, with: LocalUsageAPI.forbidden)
            return
        }
        let (method, path) = Self.parseRequestLine(head)
        // Path is secret-free (the loopback API serves only normalized usage); Debug-only.
        AppLog.debug(.localAPI, "\(method) \(path)")
        // Capture the MainActor-owned state here; JSON encoding is pure and runs off the main actor
        // so a large history response does not stall menu-bar rendering or refresh work.
        let requestState = state()
        Task.detached(priority: .userInitiated) { [weak self, weak connection] in
            let response = LocalUsageAPI.respond(method: method, path: path, state: requestState)
            await MainActor.run {
                guard let self, let connection else { return }
                self.finish(connection, with: response)
            }
        }
    }

    /// Parse the HTTP request line into `(method, path)`. Tolerates an empty/malformed head: a
    /// request that begins with `\r\n\r\n`, or carries invalid UTF-8 (decoded to `""` at the call
    /// site), yields no request line — which must route to a normal `404` rather than trap. The
    /// previous `head.split(...)[0]` force-index crashed the whole `@MainActor` menu-bar process on
    /// any such loopback payload. `nonisolated` + pure so it's unit-testable without the listener.
    nonisolated static func parseRequestLine(_ head: String) -> (method: String, path: String) {
        guard let requestLine = head.split(separator: "\r\n", maxSplits: 1).first else {
            return ("", "/")
        }
        let parts = requestLine.split(separator: " ")
        let method = parts.indices.contains(0) ? String(parts[0]) : ""
        let path = parts.indices.contains(1) ? String(parts[1]) : "/"
        return (method, path)
    }

    private func finish(_ connection: NWConnection, with response: LocalUsageAPI.Response?) {
        let connID = ObjectIdentifier(connection)
        guard let active = activeConnections.removeValue(forKey: connID) else { return }
        active.timeout.cancel()
        if let response {
            Self.send(response, over: connection)
        } else {
            connection.cancel()
        }
    }

    private nonisolated static func send(_ response: LocalUsageAPI.Response, over connection: NWConnection) {
        let reason: String = switch response.status {
        case 200: "OK"
        case 204: "No Content"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 503: "Service Unavailable"
        default: "OK"
        }
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Connection: close\r\n"
        if let body = response.body {
            head += "Content-Type: application/json\r\n"
            head += "Content-Length: \(body.count)\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
                connection.cancel()
            })
        } else {
            head += "Content-Length: 0\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

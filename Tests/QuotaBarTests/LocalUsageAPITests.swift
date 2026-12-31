import Network
import os
import XCTest
@testable import QuotaBar

/// Covers the local HTTP API's routing and wire format (ported from the original's
/// docs/local-http-api.md): collection ordering + enablement filtering, single-provider status
/// codes, method/route errors, and the documented JSON keys (`providerId`, `fetchedAt`, tagged
/// `lines` with `format.kind`).
final class LocalUsageAPITests: XCTestCase {
    private func makeState() -> LocalUsageAPI.State {
        let refreshedAt = OpenUsageISO8601.date(from: "2026-03-26T11:16:29.000Z")!
        let claude = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            plan: "Pro",
            lines: [
                .progress(label: "Session", used: 42, limit: 100, format: .percent,
                          resetsAt: OpenUsageISO8601.date(from: "2026-03-26T13:00:00.161Z"),
                          periodDurationMs: 18_000_000),
                .values(label: "Today", values: [
                    MetricValue(number: 5.17, kind: .dollars),
                    MetricValue(number: 9_200_000, kind: .count, label: "tokens")
                ])
            ],
            refreshedAt: refreshedAt
        )
        let cursor = ProviderSnapshot(
            providerID: "cursor",
            displayName: "Cursor",
            lines: [.progress(label: "Requests", used: 12, limit: 500, format: .count(suffix: "requests"))],
            refreshedAt: refreshedAt
        )
        return LocalUsageAPI.State(
            enabledOrderedIDs: ["cursor", "claude"],          // user order, devin disabled
            knownIDs: ["claude", "cursor", "devin"],
            snapshots: ["claude": claude, "cursor": cursor]
        )
    }

    private func json(_ data: Data?) throws -> Any {
        try JSONSerialization.jsonObject(with: XCTUnwrap(data))
    }

    func testCollectionReturnsEnabledProvidersInUserOrder() throws {
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage", state: makeState())

        XCTAssertEqual(response.status, 200)
        let array = try XCTUnwrap(try json(response.body) as? [[String: Any]])
        XCTAssertEqual(array.map { $0["providerId"] as? String }, ["cursor", "claude"])
        XCTAssertEqual(array[1]["plan"] as? String, "Pro")
        XCTAssertEqual(array[1]["fetchedAt"] as? String, "2026-03-26T11:16:29.000Z")
    }

    func testWireShapeMatchesDocumentedFormat() throws {
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: makeState())

        XCTAssertEqual(response.status, 200)
        let array = try XCTUnwrap(try json(response.body) as? [[String: Any]])
        let object = try XCTUnwrap(array.first)
        XCTAssertEqual(array.count, 1)
        let lines = try XCTUnwrap(object["lines"] as? [[String: Any]])

        let progress = try XCTUnwrap(lines.first { $0["type"] as? String == "progress" })
        XCTAssertEqual(progress["used"] as? Double, 42)
        XCTAssertEqual((progress["format"] as? [String: Any])?["kind"] as? String, "percent")
        XCTAssertEqual(progress["resetsAt"] as? String, "2026-03-26T13:00:00.161Z")
        XCTAssertEqual(progress["periodDurationMs"] as? Int, 18_000_000)
        XCTAssertTrue(progress.keys.contains("color"))        // explicit null, like the original

        let text = try XCTUnwrap(lines.first { $0["type"] as? String == "text" })
        XCTAssertEqual(text["value"] as? String, "$5.17 · 9.2M tokens")
        XCTAssertTrue(text.keys.contains("subtitle"))
    }

    func testLegacyWireKeepsKnownSubtotalAndMarksUnknownModelsPartial() throws {
        var state = makeState()
        let refreshedAt = OpenUsageISO8601.date(from: "2026-03-26T11:16:29.000Z")!
        state.snapshots["claude"] = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            plan: "Pro",
            lines: [.values(
                label: "Today",
                values: [
                    MetricValue(number: 5.17, kind: .dollars),
                    MetricValue(number: 9_200_000, kind: .count, label: "tokens")
                ],
                unknownModels: ["opaque-model"]
            )],
            refreshedAt: refreshedAt
        )

        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: state)
        let object = try XCTUnwrap((try json(response.body) as? [[String: Any]])?.first)
        let line = try XCTUnwrap((object["lines"] as? [[String: Any]])?.first)

        XCTAssertEqual(line["value"] as? String, "$5.17 · 9.2M tokens",
                       "keep the known priced subtotal while marking the line partial")
        XCTAssertEqual(line["partial"] as? Bool, true)
    }

    func testWireMarksAnActiveSessionSpendLinePartial() throws {
        var state = makeState()
        let refreshedAt = OpenUsageISO8601.date(from: "2026-03-26T11:16:29.000Z")!
        state.snapshots["claude"] = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            plan: "Pro",
            lines: [.values(label: "Today", values: [
                MetricValue(number: 5.17, kind: .dollars, isPartial: true),
                MetricValue(number: 9_200_000, kind: .count, label: "tokens", isPartial: true)
            ])],
            refreshedAt: refreshedAt
        )

        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: state)
        let object = try XCTUnwrap((try json(response.body) as? [[String: Any]])?.first)
        let line = try XCTUnwrap((object["lines"] as? [[String: Any]])?.first)

        XCTAssertEqual(line["value"] as? String, "$5.17 · 9.2M tokens")
        XCTAssertEqual(line["partial"] as? Bool, true)
    }

    func testWireMarksLowerBoundCostAndSaturatedTokensPartial() throws {
        var state = makeState()
        let refreshedAt = OpenUsageISO8601.date(from: "2026-03-26T11:16:29.000Z")!
        state.snapshots["claude"] = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            plan: "Pro",
            lines: [.values(label: "Today", values: [
                MetricValue(number: 5.17, kind: .dollars, isLowerBound: true),
                MetricValue(
                    number: 9_200_000,
                    kind: .count,
                    label: "tokens",
                    tokenCountSaturated: true
                )
            ])],
            refreshedAt: refreshedAt
        )

        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: state)
        let object = try XCTUnwrap((try json(response.body) as? [[String: Any]])?.first)
        let line = try XCTUnwrap((object["lines"] as? [[String: Any]])?.first)

        XCTAssertEqual(line["value"] as? String, "≥$5.17 · ≥9.2M tokens")
        XCTAssertEqual(line["partial"] as? Bool, true)
    }

    func testCountFormatCarriesSuffix() throws {
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/cursor", state: makeState())
        let object = try XCTUnwrap((try json(response.body) as? [[String: Any]])?.first)
        let line = try XCTUnwrap((object["lines"] as? [[String: Any]])?.first)

        XCTAssertEqual((line["format"] as? [String: Any])?["kind"] as? String, "count")
        XCTAssertEqual((line["format"] as? [String: Any])?["suffix"] as? String, "requests")
    }

    func testSingleTokenStatusCodes() throws {
        let state = makeState()

        // Known but never fetched → 200 with an empty array (the shape never changes; "no data yet"
        // is just zero elements).
        let pending = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/devin", state: state)
        XCTAssertEqual(pending.status, 200)
        XCTAssertEqual(try XCTUnwrap(try json(pending.body) as? [Any]).count, 0)

        // A token naming no known card and no family → 404 provider_not_found. (The limits route's
        // unknown-token 404 is covered in LocalLimitsAPITests.)
        let unknown = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/nope", state: state)
        XCTAssertEqual(unknown.status, 404)
        XCTAssertEqual((try json(unknown.body) as? [String: Any])?["error"] as? String, "provider_not_found")
    }

    func testFamilyTokenMatchesEveryCardOfTheFamily() throws {
        // Matching is plain string comparison — a token names an exact card id or, as a family id,
        // every card of that family. Nothing about the answer depends on runtime state.
        var state = makeState()
        let refreshedAt = OpenUsageISO8601.date(from: "2026-03-26T11:16:29.000Z")!
        state.knownIDs.insert("claude@ab12cd34")
        state.snapshots["claude@ab12cd34"] = ProviderSnapshot(
            providerID: "claude@ab12cd34",
            displayName: "Claude",
            lines: [.progress(label: "Session", used: 7, limit: 100, format: .percent)],
            refreshedAt: refreshedAt
        )

        let family = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: state)
        XCTAssertEqual(family.status, 200)
        let matched = try XCTUnwrap(try json(family.body) as? [[String: Any]])
        XCTAssertEqual(matched.compactMap { $0["providerId"] as? String }, ["claude", "claude@ab12cd34"])

        // The exact card id names just that card.
        let exact = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude@ab12cd34", state: state)
        let single = try XCTUnwrap(try json(exact.body) as? [[String: Any]])
        XCTAssertEqual(single.compactMap { $0["providerId"] as? String }, ["claude@ab12cd34"])

        // The limits envelope is keyed by card id, so a family token carries every matched card too.
        let limits = LocalUsageAPI.respond(method: "GET", path: "/v1/limits/claude", state: state)
        XCTAssertEqual(limits.status, 200)
        let envelope = try XCTUnwrap(try json(limits.body) as? [String: Any])
        let providers = try XCTUnwrap(envelope["providers"] as? [String: Any])
        XCTAssertEqual(Set(providers.keys), ["claude", "claude@ab12cd34"])
    }

    func testMethodAndRouteErrors() throws {
        let state = makeState()

        let post = LocalUsageAPI.respond(method: "POST", path: "/v1/usage", state: state)
        XCTAssertEqual(post.status, 405)
        XCTAssertEqual((try json(post.body) as? [String: Any])?["error"] as? String, "method_not_allowed")

        let preflight = LocalUsageAPI.respond(method: "OPTIONS", path: "/v1/usage", state: state)
        XCTAssertEqual(preflight.status, 204)

        let unknownRoute = LocalUsageAPI.respond(method: "GET", path: "/v2/everything", state: state)
        XCTAssertEqual(unknownRoute.status, 404)
        XCTAssertEqual((try json(unknownRoute.body) as? [String: Any])?["error"] as? String, "not_found")
    }
}

final class LocalUsageServerRequestLineTests: XCTestCase {
    func testParsesWellFormedRequestLine() {
        let (method, path) = LocalUsageServer.parseRequestLine("GET /v1/usage HTTP/1.1\r\nHost: localhost\r\n")
        XCTAssertEqual(method, "GET")
        XCTAssertEqual(path, "/v1/usage")
    }

    func testEmptyHeadDegradesToDefaultsInsteadOfCrashing() {
        // A request that begins with the CRLFCRLF terminator (or carries invalid UTF-8, decoded to "")
        // yields an empty head. The previous `head.split(...)[0]` force-index trapped here, crashing
        // the whole menu-bar process; it must now degrade to ("", "/") so the router returns a 404.
        let (method, path) = LocalUsageServer.parseRequestLine("")
        XCTAssertEqual(method, "")
        XCTAssertEqual(path, "/")
    }

    func testRequestLineWithoutPathDefaultsPath() {
        let (method, path) = LocalUsageServer.parseRequestLine("GET\r\n")
        XCTAssertEqual(method, "GET")
        XCTAssertEqual(path, "/")
    }
}

final class LocalUsageServerLifecycleTests: XCTestCase {
    @MainActor
    func testServerStartAndStopCleansUpActiveConnections() async throws {
        let testPort: UInt16 = 19842
        let server = LocalUsageServer(port: testPort, state: {
            LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        })
        server.start()
        defer { server.stop() }

        XCTAssertEqual(server.activeConnectionCount, 0)
        server.stop()
        XCTAssertEqual(server.activeConnectionCount, 0)
    }

    /// Regression: a second `start()` replaced the listener without cancelling the first.
    /// A released NWListener keeps the port bound, so the replacement failed to bind and
    /// `stop()` — which only reaches the replacement — left the first listener serving
    /// forever. `start()` is now idempotent and `stop()` frees the port.
    @MainActor
    func testDoubleStartThenStopFreesPort() async throws {
        let testPort: UInt16 = 19847
        let server = LocalUsageServer(port: testPort, state: {
            LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        })
        server.start()
        defer { server.stop() }
        let listening = try await waitUntil { Self.accepts(port: testPort) }
        XCTAssertTrue(listening)

        server.start()
        server.stop()

        let closed = try await waitUntil { !Self.accepts(port: testPort) }
        XCTAssertTrue(closed, "the port must stop accepting connections after stop()")
    }

    /// Regression: after a provider-list reload the replacement server found the port still held and
    /// gave up, leaving the local API unanswered until the next launch.
    @MainActor
    func testReplacementServesOnceThePreviousServerStops() async throws {
        let testPort: UInt16 = 19853
        let empty = LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        let previous = LocalUsageServer(port: testPort, state: { empty })
        previous.start()
        defer { previous.stop() }
        let listening = try await waitUntil { Self.accepts(port: testPort) }
        XCTAssertTrue(listening)

        var replacementServed = false
        let replacement = LocalUsageServer(port: testPort, retryDelay: .milliseconds(25), state: {
            replacementServed = true
            return empty
        })
        replacement.start()
        defer { replacement.stop() }
        try await Task.sleep(for: .milliseconds(50))
        previous.stop()

        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(testPort)/v1/limits"))
        let deadline = ContinuousClock.now + .seconds(TestLimit.hang)
        while !replacementServed, ContinuousClock.now < deadline {
            _ = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 1))
            if !replacementServed { try await Task.sleep(for: .milliseconds(15)) }
        }
        XCTAssertTrue(replacementServed)
    }

    @MainActor
    func testServerDeniesForeignOriginWithoutCORSAndServesNativeClient() async throws {
        let testPort: UInt16 = 19858
        var routed = 0
        let server = LocalUsageServer(port: testPort, state: {
            routed += 1
            return LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        })
        server.start()
        defer { server.stop() }
        let listening = try await waitUntil { Self.accepts(port: testPort) }
        XCTAssertTrue(listening)

        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(testPort)/v1/usage"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        var foreignRequest = URLRequest(url: url, timeoutInterval: 5)
        foreignRequest.setValue("https://example.invalid", forHTTPHeaderField: "Origin")
        let (rejected, foreignResponse) = try await session.data(for: foreignRequest)
        let foreignHTTP = try XCTUnwrap(foreignResponse as? HTTPURLResponse)
        XCTAssertEqual(foreignHTTP.statusCode, 403)
        XCTAssertNil(foreignHTTP.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
        XCTAssertEqual(routed, 0)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: rejected) as? [String: String])?["error"],
                       "browser_request_not_allowed")

        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 5))
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertNil(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
        XCTAssertEqual(routed, 1)
        XCTAssertEqual(String(data: data, encoding: .utf8), "[]")
    }

    /// Regression: a response that takes longer to build than the head timeout must still be
    /// delivered once the complete request head arrived; the timeout guards only the head read.
    @MainActor
    func testSlowResponseOutlivesHeadTimeout() async throws {
        let testPort: UInt16 = 19861
        let server = LocalUsageServer(
            port: testPort,
            retryDelay: .milliseconds(25),
            headTimeout: .milliseconds(150),
            state: {
                Thread.sleep(forTimeInterval: 0.35)
                return LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
            }
        )
        server.start()
        defer { server.stop() }
        let listening = try await waitUntil { Self.accepts(port: testPort) }
        XCTAssertTrue(listening)

        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(testPort)/v1/usage"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 5))
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), "[]")
    }

    /// Regression: a connection that sends no request head is still closed by the head timeout.
    @MainActor
    func testIdleConnectionTimesOutWaitingForHead() async throws {
        let testPort: UInt16 = 19862
        let server = LocalUsageServer(
            port: testPort,
            retryDelay: .milliseconds(25),
            headTimeout: .milliseconds(150),
            state: {
                LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
            }
        )
        server.start()
        defer { server.stop() }
        let listening = try await waitUntil { Self.accepts(port: testPort) }
        XCTAssertTrue(listening)

        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = testPort.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        XCTAssertTrue(connected)
        let accepted = try await waitUntil { server.activeConnectionCount == 1 }
        XCTAssertTrue(accepted)
        let closed = try await waitUntil { server.activeConnectionCount == 0 }
        XCTAssertTrue(closed, "the head timeout must close idle connections")
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(TestLimit.hang)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private static func accepts(port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

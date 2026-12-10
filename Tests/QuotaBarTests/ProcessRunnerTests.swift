import XCTest
@testable import QuotaBar

final class ProcessRunnerTests: XCTestCase {
    /// Regression: a child whose output exceeds the ~64KB OS pipe buffer must not deadlock. Before the
    /// pipes were drained concurrently, this blocked the child on write, so it never exited and tripped
    /// the timeout. (`ps -ax -o command=` — used by language-server discovery — is ~240KB.)
    func testLargeStdoutDoesNotDeadlock() throws {
        let runner = SystemProcessRunner()
        let result = try runner.run(
            executable: "/bin/sh",
            arguments: ["-c", "yes 0123456789 | head -c 200000"],
            environment: [:],
            timeout: 10
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout.count, 200_000)
    }

    func testCapturesStdoutAndExitCode() throws {
        let runner = SystemProcessRunner()
        let result = try runner.run(executable: "/bin/echo", arguments: ["hello"], environment: [:], timeout: 5)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
    }

    func testStreamingStdoutDeliversAShortLineBeforeProcessExit() throws {
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: gate) }
        let result = try SystemProcessRunner().run(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'fi'; printf 'rst\\n'; while [ ! -f \"$1\" ]; do sleep 0.02; done", "test", gate.path],
            environment: [:],
            timeout: 4,
            onStdoutLine: { line in
                if line == Data("first".utf8) { try? Data().write(to: gate) }
            }
        )
        XCTAssertTrue(result.succeeded)
    }

    func testCancellationStopsLongRunningSubprocessPromptly() async throws {
        let startedAt = Date()
        let task = Task.detached {
            try SystemProcessRunner().run(
                executable: "/bin/sleep",
                arguments: ["5"],
                environment: [:],
                timeout: 10
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("a cancelled subprocess should not return a successful result")
        } catch is CancellationError {
            // The cancellation loop wakes once per 100 ms wait tick plus subprocess teardown; on a
            // loaded CI host (2 test jobs, 2.5k tests in flight) the total can transiently exceed
            // 1 s without any regression — the sibling tree test uses the same 2 s budget.
            XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        }
    }

    func testCancellationStopsSubprocessTreeWithInheritedOutputPipes() async throws {
        let startedAt = Date()
        let task = Task.detached {
            try SystemProcessRunner().run(
                executable: "/bin/sh",
                arguments: ["-c", "/bin/sleep 5 & wait"],
                environment: [:],
                timeout: 10
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("cancellation should terminate a child that inherited the output pipes")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        }
    }

    func testLanguageServerSnapshotTreatsCancellationAsNoSnapshot() {
        let discovery = LanguageServerDiscovery(processRunner: CancellationProcessRunner())

        XCTAssertNil(discovery.processSnapshot())
    }
}

private struct CancellationProcessRunner: ProcessRunning {
    func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
        throw CancellationError()
    }
}

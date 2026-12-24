import os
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
            timeout: TestLimit.hang
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout.count, 200_000)
    }

    /// Regression: stdin was written synchronously on the caller's thread, so a >64KB payload to
    /// a child that never reads it blocked past the deadline — and when the child later exited,
    /// the blocked write raised SIGPIPE and killed the whole app process. The deadline must now
    /// fire near 0.25s and the process must survive. (Before the fix this test died with SIGPIPE.)
    func testLargeStdinToChildThatIgnoresItStillTimesOutAtDeadline() {
        let runner = SystemProcessRunner()
        let payload = Data(repeating: 0x61, count: 1_000_000)
        let startedAt = Date()
        XCTAssertThrowsError(
            try runner.run(
                executable: "/bin/sleep",
                arguments: ["600"],
                environment: [:],
                standardInput: payload,
                timeout: 0.25
            )
        ) { error in
            guard case ProcessRunnerError.timedOut = error else {
                return XCTFail("expected timedOut, got \(error)")
            }
        }
        // Far from both the deadline and the child's own end, so a slow machine cannot blur the two.
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), TestLimit.hang)
    }

    func testLargeStdinIsDeliveredToChildThatReadsIt() throws {
        let payload = Data(repeating: 0x62, count: 1_000_000)
        let result = try SystemProcessRunner().run(
            executable: "/bin/cat",
            arguments: [],
            environment: [:],
            standardInput: payload,
            timeout: TestLimit.hang
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(Data(result.stdout.utf8), payload)
    }

    /// Regression (same SIGPIPE defect): a child that exits immediately, before consuming a
    /// payload larger than the pipe buffer, must not kill the host process; its exit status is
    /// the result. (Before the fix this test died with SIGPIPE.)
    func testChildExitingEarlyWithLargeStdinDoesNotKillProcess() throws {
        let payload = Data(repeating: 0x63, count: 1_000_000)
        let result = try SystemProcessRunner().run(
            executable: "/usr/bin/true",
            arguments: [],
            environment: [:],
            standardInput: payload,
            timeout: TestLimit.hang
        )
        XCTAssertEqual(result.exitCode, 0)
    }

    func testCapturesStdoutAndExitCode() throws {
        let runner = SystemProcessRunner()
        let result = try runner.run(executable: "/bin/echo", arguments: ["hello"], environment: [:], timeout: TestLimit.hang)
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
            timeout: TestLimit.hang,
            onStdoutLine: { line in
                if line == Data("first".utf8) { try? Data().write(to: gate) }
            }
        )
        XCTAssertTrue(result.succeeded)
    }

    /// The children outlive the runner's own limit, so `CancellationError` instead of a timeout
    /// proves that cancelling is what ended them.
    func testCancellationStopsLongRunningSubprocess() async throws {
        try await assertCancellationEnds(command: "exec /bin/sleep 600", processes: 1)
    }

    func testCancellationStopsSubprocessTreeWithInheritedOutputPipes() async throws {
        try await assertCancellationEnds(command: "/bin/sleep 600 & wait", processes: 2)
    }

    private func assertCancellationEnds(command: String, processes: Int) async throws {
        let existing = Set(ProcessTree.children(of: getpid()))
        let started = OSAllocatedUnfairLock<[pid_t]>(initialState: [])
        let task = Task.detached {
            try SystemProcessRunner().run(
                executable: "/bin/sh", arguments: ["-c", command], environment: [:], timeout: TestLimit.hang
            )
        }
        let outcome = await result(of: task) {
            guard let child = ProcessTree.children(of: getpid()).first(where: { !existing.contains($0) }) else { return false }
            let tree = ProcessTree.pids(root: child)
            started.withLock { $0 = tree }
            return tree.count == processes
        }
        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let tree = started.withLock { $0 }
        XCTAssertEqual(tree.count, processes, "cancelled before the whole tree was running")
        // A grandchild is reaped by launchd, moments after it is killed.
        await waitUntil({ tree.allSatisfy { kill($0, 0) == -1 } }, "every process is gone")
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

import Darwin
import XCTest
@testable import QuotaBar

/// The scan worker's CPU limit is enforced from outside, so these tests use children that make no
/// effort to behave: plain busy loops in a shell and its subprocesses.
final class ScanCPUGovernorTests: XCTestCase {
    func testMeterSpendsTheBurstThenHoldsTheAverage() {
        var meter = ScanCPUMeter(budget: ScanCPUBudget(coreFraction: 0.25, burst: 0.1), now: 0)
        _ = meter.sample(used: 0.09, now: 0)
        XCTAssertFalse(meter.isPaused, "work inside the burst must not be delayed")
        _ = meter.sample(used: 0.35, now: 0)
        XCTAssertTrue(meter.isPaused)
        // 0.25 CPU seconds of overdraft costs a second at a quarter of a core.
        _ = meter.sample(used: 0.35, now: 0.9)
        XCTAssertTrue(meter.isPaused)
        _ = meter.sample(used: 0.35, now: 1.1)
        XCTAssertFalse(meter.isPaused)
        // Idle time never banks more than the burst.
        _ = meter.sample(used: 0.35, now: 1_000)
        _ = meter.sample(used: 0.5, now: 1_000)
        XCTAssertTrue(meter.isPaused)
    }

    func testMeterIgnoresCPUTimeThatVanishesWhenAHelperExits() {
        var meter = ScanCPUMeter(budget: ScanCPUBudget(coreFraction: 0.25, burst: 1), now: 0)
        _ = meter.sample(used: 0.9, now: 0)
        _ = meter.sample(used: 0.2, now: 0)
        _ = meter.sample(used: 0.9, now: 0)
        XCTAssertFalse(meter.isPaused, "the same CPU time was charged twice")
    }

    func testBackgroundBudgetHalvesWhenMacOSAsksForLess() {
        XCTAssertEqual(ScanCPUBudget.background(conserving: false).coreFraction, 0.25)
        XCTAssertEqual(ScanCPUBudget.background(conserving: true).coreFraction, 0.125)
    }

    func testGovernedLimitsAllowForPausedTime() {
        let environment = ScanCPUBudget(coreFraction: 0.25, burst: 0.1).childEnvironment
        let fraction = ScanCPUBudget.fraction(in: environment)
        XCTAssertEqual(ScanCPUBudget.stretched(10, by: fraction), 40)
        XCTAssertEqual(ScanCPUBudget.stretched(10, by: ScanCPUBudget.fraction(in: [:])), 10)
        XCTAssertNil(ScanCPUBudget.fraction(in: [ScanCPUBudget.environmentKey: "0"]))
        XCTAssertNil(ScanCPUBudget.fraction(in: [ScanCPUBudget.environmentKey: "nonsense"]))
    }

    /// Three busy processes would use about three cores. The whole tree must share a quarter of one.
    func testAnUncooperativeProcessTreeStaysInsideItsBudget() throws {
        let runner = SystemProcessRunner().limited(to: ScanCPUBudget(coreFraction: 0.25, burst: 0.1))
        let before = Self.reapedChildCPU()
        XCTAssertThrowsError(try runner.run(
            executable: "/bin/sh",
            arguments: ["-c", "(while :; do :; done) & (while :; do :; done) & while :; do :; done"],
            environment: [:],
            timeout: 4
        )) { error in
            guard case ProcessRunnerError.timedOut = error else { return XCTFail("\(error)") }
        }
        let share = (Self.reapedChildCPU() - before) / 4
        XCTAssertLessThan(share, 0.6)
    }

    func testALimitedChildStillFinishesAndReturnsItsOutput() throws {
        let result = try SystemProcessRunner()
            .limited(to: ScanCPUBudget(coreFraction: 0.5, burst: 0.02))
            .run(
                executable: "/bin/sh",
                arguments: ["-c", "i=0; while [ $i -lt 60000 ]; do i=$((i+1)); done; echo $i $QUOTABAR_CPU_GOVERNED"],
                environment: [:],
                timeout: 30
            )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout, "60000 0.5\n")
    }

    func testCancellingEndsAPausedChildPromptly() async throws {
        let task = Task.detached {
            // One sample spends the whole allowance, so the child is paused nearly all the time.
            try SystemProcessRunner()
                .limited(to: ScanCPUBudget(coreFraction: 0.1, burst: 0.001))
                .run(executable: "/bin/sh", arguments: ["-c", "while :; do :; done"], environment: [:], timeout: 30)
        }
        try await Task.sleep(for: .milliseconds(700))
        let cancelled = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(3))
    }

    func testProcessTreeFindsDescendantsAndTheirCPUTime() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "/bin/sh -c 'while :; do :; done' & wait"]
        try process.run()
        defer {
            for pid in ProcessTree.pids(root: process.processIdentifier).reversed() { kill(pid, SIGKILL) }
            process.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(5)
        var used: TimeInterval = 0
        while Date() < deadline, used < 0.05 {
            Thread.sleep(forTimeInterval: 0.05)
            used = ProcessTree.pids(root: process.processIdentifier).reduce(0) { $0 + ProcessTree.cpuSeconds(of: $1) }
        }
        XCTAssertEqual(ProcessTree.pids(root: process.processIdentifier).count, 2)
        XCTAssertGreaterThanOrEqual(used, 0.05)
        XCTAssertLessThan(used, 5, "mach ticks must be converted to seconds")
    }

    private static func reapedChildCPU() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_CHILDREN, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
}

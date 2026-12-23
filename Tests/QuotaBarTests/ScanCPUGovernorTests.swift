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
    /// A busy machine can starve the thread that pauses them, so one calm reading out of three is
    /// enough. Without a working budget every reading is far over the limit.
    func testAnUncooperativeProcessTreeStaysInsideItsBudget() throws {
        var shares: [Double] = []
        repeat { shares.append(try busyTreeShare()) } while shares.last! >= 0.6 && shares.count < 3
        XCTAssertLessThan(shares.last!, 0.6, "\(shares)")
    }

    /// Cores used by three busy processes under a quarter-core budget.
    private func busyTreeShare() throws -> Double {
        let runner = SystemProcessRunner().limited(to: ScanCPUBudget(coreFraction: 0.25, burst: 0.1))
        let before = Self.reapedChildCPU()
        let started = ContinuousClock.now
        XCTAssertThrowsError(try runner.run(
            executable: "/bin/sh",
            arguments: ["-c", "(while :; do :; done) & (while :; do :; done) & while :; do :; done"],
            environment: [:],
            timeout: 2
        )) { error in
            guard case ProcessRunnerError.timedOut = error else { return XCTFail("\(error)") }
        }
        // A busy machine runs past the two-second timeout, and the budget keeps accruing meanwhile.
        let elapsed = (ContinuousClock.now - started) / .seconds(1)
        return (Self.reapedChildCPU() - before) / elapsed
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
        let existingChildren = Set(ProcessTree.children(of: getpid()))
        let task = Task.detached {
            // One sample spends the whole allowance, so the child is paused nearly all the time.
            try SystemProcessRunner()
                .limited(to: ScanCPUBudget(coreFraction: 0.1, burst: 0.001))
                .run(executable: "/bin/sh", arguments: ["-c", "while :; do :; done"], environment: [:], timeout: 30)
        }
        // Wait for the governor to stop the child instead of guessing with a fixed sleep. A busy
        // machine can take seconds just to start it.
        let deadline = ContinuousClock.now + .seconds(15)
        var pausedChild: pid_t?
        while ContinuousClock.now < deadline, pausedChild == nil {
            pausedChild = ProcessTree.children(of: getpid()).first {
                !existingChildren.contains($0) && Self.isStopped($0)
            }
            if pausedChild == nil { try? await Task.sleep(for: .milliseconds(5)) }
        }
        guard pausedChild != nil else {
            task.cancel()
            _ = try? await task.value
            return XCTFail("the limited child never paused before cancellation")
        }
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

    /// The worker installs its watch from the main actor and Dispatch reports the exit elsewhere. A
    /// handler tied to the main actor crashed the worker whenever the app quit during a scan.
    @MainActor
    func testParentExitIsReportedOffTheMainActorWithoutCrashing() async throws {
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        parent.arguments = ["30"]
        try parent.run()
        defer { if parent.isRunning { parent.terminate() } }

        let exited = expectation(description: "exit reported")
        let watch = ScanWorkerOrphanGuard.watch(parent.processIdentifier) { exited.fulfill() }
        defer { watch.cancel() }
        parent.terminate()
        await fulfillment(of: [exited], timeout: 10)
    }

    private static func isStopped(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return result == size && info.pbi_status == UInt32(SSTOP)
    }

    private static func reapedChildCPU() -> TimeInterval {
        var usage = rusage()
        getrusage(RUSAGE_CHILDREN, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
}

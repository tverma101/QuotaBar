import Darwin
import os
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
    /// Checked where the limiter lets them run again: by then enough time must have passed to pay for
    /// everything they used. A busy machine only adds time, so load cannot fail this, whereas a share
    /// measured over a fixed period goes over whenever the thread that pauses them is starved.
    func testAnUncooperativeProcessTreeStaysInsideItsBudget() throws {
        let budget = ScanCPUBudget(coreFraction: 0.25, burst: 0.1)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "(while :; do :; done) & (while :; do :; done) & while :; do :; done"]
        let started = ProcessInfo.processInfo.systemUptime
        try process.run()
        let root = process.processIdentifier
        let governor = ScanCPUGovernor(rootPID: root, budget: budget)
        defer {
            for pid in ProcessTree.pids(root: root).reversed() { kill(pid, SIGKILL) }
            process.waitUntilExit()
        }

        var resumes = 0
        var used: TimeInterval = 0
        let deadline = ContinuousClock.now + .seconds(TestLimit.hang)
        while resumes < 5, ContinuousClock.now < deadline {
            let tree = ProcessTree.pids(root: root)
            let wasPaused = tree.allSatisfy(Self.isStopped)
            // Read while nothing in the tree can run, so the figure cannot move before the tick.
            if wasPaused { used = tree.reduce(0) { $0 + ProcessTree.cpuSeconds(of: $1) } }
            let wait = governor.tick()
            if wasPaused, !governor.isPaused {
                resumes += 1
                XCTAssertEqual(tree.count, 3, "every process must be paused, not only the first")
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                XCTAssertLessThanOrEqual(used, budget.burst + budget.coreFraction * elapsed)
            }
            Thread.sleep(forTimeInterval: wait)
        }
        XCTAssertEqual(resumes, 5, "the tree must be paused and resumed repeatedly")
        XCTAssertGreaterThan(used, budget.burst, "too little work to show the limit")
    }

    /// macOS drops a pause that lands while a process is replacing itself, which `/bin/sh` does as it
    /// starts. Continuing the child behind the limiter's back leaves it in the same state every time.
    func testAChildThatSlippedOutOfItsPauseIsPausedAgain() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while :; do :; done"]
        try process.run()
        let child = process.processIdentifier
        defer {
            kill(child, SIGKILL)
            process.waitUntilExit()
        }
        // Too small a burst to resume from, so the limiter wants the child paused from then on.
        let governor = ScanCPUGovernor(rootPID: child, budget: ScanCPUBudget(coreFraction: 0.1, burst: 0.001))
        func tickUntilStopped() -> Bool {
            let deadline = ContinuousClock.now + .seconds(TestLimit.hang)
            while ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: governor.tick())
                if Self.isStopped(child) { return true }
            }
            return false
        }
        XCTAssertTrue(tickUntilStopped(), "the child was never paused")
        kill(child, SIGCONT)
        XCTAssertFalse(Self.isStopped(child))
        XCTAssertTrue(tickUntilStopped(), "a child that slipped out of its pause ran without a limit")
    }

    func testALimitedChildStillFinishesAndReturnsItsOutput() throws {
        let result = try SystemProcessRunner()
            .limited(to: ScanCPUBudget(coreFraction: 0.5, burst: 0.02))
            .run(
                executable: "/bin/sh",
                arguments: ["-c", "i=0; while [ $i -lt 60000 ]; do i=$((i+1)); done; echo $i $QUOTABAR_CPU_GOVERNED"],
                environment: [:],
                timeout: TestLimit.hang
            )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout, "60000 0.5\n")
    }

    /// The child never finishes by itself, so `CancellationError` instead of a timeout proves that a
    /// paused child can be ended. How fast that happens depends on the machine and is not checked.
    func testCancellingEndsAPausedChild() async throws {
        let existing = Set(ProcessTree.children(of: getpid()))
        let paused = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
        let task = Task.detached {
            // One sample spends the whole allowance, and this burst is too small to resume from.
            try SystemProcessRunner()
                .limited(to: ScanCPUBudget(coreFraction: 0.1, burst: 0.001))
                .run(executable: "/bin/sh", arguments: ["-c", "while :; do :; done"], environment: [:], timeout: TestLimit.hang)
        }
        let outcome = await result(of: task) {
            let child = ProcessTree.children(of: getpid()).first { !existing.contains($0) && Self.isStopped($0) }
            paused.withLock { $0 = child }
            return child != nil
        }
        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let child = try XCTUnwrap(paused.withLock { $0 }, "the limited child never paused")
        XCTAssertEqual(kill(child, 0), -1, "the paused child must be gone")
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
        let deadline = Date().addingTimeInterval(TestLimit.hang)
        var used: TimeInterval = 0
        while Date() < deadline, used < 0.05 {
            Thread.sleep(forTimeInterval: 0.05)
            used = ProcessTree.pids(root: process.processIdentifier).reduce(0) { $0 + ProcessTree.cpuSeconds(of: $1) }
        }
        XCTAssertEqual(ProcessTree.pids(root: process.processIdentifier).count, 2)
        XCTAssertGreaterThanOrEqual(used, 0.05)
        XCTAssertLessThan(used, TestLimit.hang, "mach ticks must be converted to seconds")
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
        await fulfillment(of: [exited], timeout: TestLimit.hang)
    }

    private static func isStopped(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return result == size && info.pbi_status == UInt32(SSTOP)
    }
}

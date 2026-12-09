import XCTest
@testable import QuotaBar

/// Pins the timer semantics all three popover pills now share (pin-denial, share confirmation,
/// Customize notice): present bumps the replay trigger and re-arms the auto-clear; a re-present
/// cancels the earlier timer so the newer value gets its full stay; `clear()` resets immediately.
///
/// Driven by `ManualClock` (below): time only moves when a test advances it, so these assertions
/// are exact instead of "sleeps only ever run long" margins — and cost no real milliseconds.
@MainActor
final class TransientNoticeTests: XCTestCase {
    func testPresentBumpsTriggerAndAutoClears() async {
        let clock = ManualClock()
        let notice = TransientNotice<String?>(clearedValue: nil, timeout: .milliseconds(100), sleep: clock.sleep)
        notice.present("Starred for menu bar")
        XCTAssertEqual(notice.value, "Starred for menu bar")
        XCTAssertEqual(notice.trigger, 1)
        // The clear task registers its wait asynchronously; let it arm before touching the clock.
        let armed = await clock.pump(until: { clock.pendingCount == 1 })
        XCTAssertTrue(armed, "present arms exactly one auto-clear timer")

        clock.advance(by: .milliseconds(99))
        await clock.pump(until: { clock.pendingCount == 0 }, budget: 5)
        XCTAssertEqual(notice.value, "Starred for menu bar", "the value survives until the timeout elapses")

        clock.advance(by: .milliseconds(1))
        let settled = await clock.pump(until: { notice.value == nil })
        XCTAssertTrue(settled, "the timer clears the value at the timeout")
        XCTAssertEqual(notice.trigger, 1, "auto-clear does not bump the replay trigger")
    }

    func testRePresentRestartsTheClearTimer() async {
        let clock = ManualClock()
        let notice = TransientNotice<String?>(clearedValue: nil, timeout: .milliseconds(800), sleep: clock.sleep)
        notice.present("first")
        let firstArmed = await clock.pump(until: { clock.pendingCount == 1 })
        XCTAssertTrue(firstArmed, "the first timer arms")
        clock.advance(by: .milliseconds(400))
        notice.present("second")

        // The re-present cancels the first timer: only the second wait stays registered, so nothing
        // can fire at the first present's 800ms deadline to wipe "second".
        let settled = await clock.pump(until: { clock.pendingCount == 1 })
        XCTAssertTrue(settled, "re-present replaces the pending timer")
        clock.advance(by: .milliseconds(400))
        await clock.pump(budget: 20)
        XCTAssertEqual(notice.value, "second", "past the first deadline, well before the second's")
        XCTAssertEqual(notice.trigger, 2)

        clock.advance(by: .milliseconds(400))
        let cleared = await clock.pump(until: { notice.value == nil })
        XCTAssertTrue(cleared, "the newer value gets its full stay, then clears")
    }

    func testClearResetsImmediatelyAndCancelsTheTimer() async {
        let clock = ManualClock()
        let notice = TransientNotice<Bool>(clearedValue: false, timeout: .milliseconds(100), sleep: clock.sleep)
        notice.present(true)
        notice.clear()
        XCTAssertFalse(notice.value)
        // The trigger only moves on present — clear must not replay the pill.
        XCTAssertEqual(notice.trigger, 1)

        let settled = await clock.pump(until: { clock.pendingCount == 0 })
        XCTAssertTrue(settled, "clear cancels the pending timer")
        clock.advance(by: .seconds(10))
        await clock.pump(budget: 20)
        XCTAssertFalse(notice.value, "the cancelled timer never fires later")
        XCTAssertEqual(notice.trigger, 1)
    }
}

/// A deterministic clock for timer-driven tests: `sleep` suspends until a test advances virtual
/// time past the waiter's deadline. Cancellation
/// unregisters and resumes the waiter with `CancellationError`, mirroring `Task.sleep`.
///
/// Thread-safe (lock-guarded) so it can be injected as a `@Sendable` sleep closure into
/// `@MainActor` production types. Tests advance time explicitly, then `pump(until:)` yields to
/// the main actor until the resumed tasks have run — no real time passes either way.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed: Duration = .zero
    private var waiters: [UUID: (deadline: Duration, continuation: CheckedContinuation<Void, Error>)] = [:]

    var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return waiters.count
    }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let deadline = elapsed + duration
                if deadline <= elapsed {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters[id] = (deadline: deadline, continuation: continuation)
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let waiter = waiters.removeValue(forKey: id)
            lock.unlock()
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves virtual time forward and resumes every waiter whose deadline has been reached,
    /// earliest deadline first.
    func advance(by duration: Duration) {
        lock.lock()
        elapsed += duration
        let due = waiters
            .filter { $0.value.deadline <= elapsed }
            .sorted { $0.value.deadline < $1.value.deadline }
        for (id, _) in due { waiters.removeValue(forKey: id) }
        lock.unlock()
        for (_, waiter) in due { waiter.continuation.resume() }
    }

    /// Yields to the main actor until `condition` holds (or the yield budget runs out), so tasks
    /// resumed by `advance(by:)` get to run. Returns whether the condition was met within budget.
    @MainActor
    func pump(until condition: @MainActor () -> Bool, budget: Int = 1_000) async -> Bool {
        for _ in 0..<budget {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    /// Yields a fixed number of times with no condition — for "nothing further happens" checks
    /// after advancing past every deadline.
    @MainActor
    func pump(budget: Int) async {
        _ = await pump(until: { false }, budget: budget)
    }
}

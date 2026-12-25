import XCTest
@testable import QuotaBar

@MainActor
final class AppLaunchOrderTests: XCTestCase {
    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters = []
            for waiter in pending { waiter.resume() }
        }
    }

    /// A failed launch shell capture must not hold the container behind a second shell timeout.
    /// Finish launching first, then run the bounded retry off the launch path.
    func testFinishesLaunchingBeforeRetryingFailedShellCapture() async {
        let gate = Gate()
        let retryStarted = expectation(description: "retry started")
        let finishCalled = expectation(description: "finish called")

        let launch = Task { @MainActor in
            await AppDelegate.runShellCaptureBeforeLaunch(
                capture: { false },
                retry: {
                    retryStarted.fulfill()
                    await gate.wait()
                },
                finish: {
                    finishCalled.fulfill()
                }
            )
        }

        await fulfillment(of: [retryStarted, finishCalled], timeout: 2)
        await gate.open()
        await launch.value
    }
}

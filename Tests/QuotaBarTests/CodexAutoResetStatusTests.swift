import XCTest
@testable import QuotaBar

/// The status block above the reset-credit timeline must not promise a uniform
/// "five minutes before expiry" attempt (retries are scheduled 15s after the prior
/// attempt) and must only claim the app needs to stay running when a future attempt
/// actually depends on it.
final class CodexAutoResetStatusTests: XCTestCase {
    func testScheduledDetailDoesNotClaimFiveMinutesBeforeExpiry() {
        XCTAssertEqual(CodexAutoResetStatus.scheduled(Date()).detail, "Next attempt:")
    }

    func testRequiresRunningOnlyWhenAFutureAttemptDependsOnIt() {
        XCTAssertFalse(CodexAutoResetStatus.off.requiresRunning)
        XCTAssertFalse(CodexAutoResetStatus.unverified.requiresRunning)
        XCTAssertFalse(CodexAutoResetStatus.checking.requiresRunning)
        XCTAssertTrue(CodexAutoResetStatus.monitoring.requiresRunning)
        XCTAssertTrue(CodexAutoResetStatus.due.requiresRunning)
        XCTAssertTrue(CodexAutoResetStatus.scheduled(Date()).requiresRunning)
        XCTAssertTrue(CodexAutoResetStatus.attention("message").requiresRunning)
        XCTAssertTrue(CodexAutoResetStatus.windowPassed(nextAttempt: nil).requiresRunning)
    }
}

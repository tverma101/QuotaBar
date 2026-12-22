import Foundation
import XCTest
@testable import QuotaBar

/// Regression tests for the frozen-usage fix (Oct 2026): a priced-aggregate invalidation forces cold
/// re-folds of the local corpora, and with the pacer's old hard-coded 7.5% ceiling those folds blew
/// through the 120s provider deadline — every refresh timed out (`0 ok / 5 failed`) and the codex
/// cards froze with stale data. These pin the layers that prevent a repeat: the scope-aware
/// ceiling, the refresh loop's unpaced-full-pass wiring, and the pacer's disabled fast path.
final class RefreshPacingRegressionTests: XCTestCase {
    /// The pacer's ceiling must follow the scope: the interactive budget when the user is actively
    /// waiting (full scope, manual refresh, CLI), the background one for menu-bar ticks. The regression was a
    /// single hard-coded 0.075, which paced a ~40-100s cold fold into a >120s wall and tripped the
    /// provider deadline on every pass.
    func testTargetCPUFractionFollowsScope() {
        ProviderRefreshContext.$scope.withValue(.full) {
            XCTAssertEqual(
                JSONLAccountingWorkPacer.targetCPUFraction, ScanCPUBudget.interactive.coreFraction,
                accuracy: 0.0001,
                "full-scope passes must get the interactive budget, not the background ceiling"
            )
        }
        ProviderRefreshContext.$scope.withValue(.menuBar) {
            XCTAssertEqual(
                JSONLAccountingWorkPacer.targetCPUFraction, ScanCPUBudget.background.coreFraction,
                accuracy: 0.0001,
                "background menu-bar ticks share the scan worker's background budget"
            )
        }
        ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            ProviderRefreshContext.$isManual.withValue(true) {
                XCTAssertEqual(
                    JSONLAccountingWorkPacer.targetCPUFraction, ScanCPUBudget.interactive.coreFraction,
                    accuracy: 0.0001,
                    "manual retry folds use the interactive budget despite their narrower accounting scope"
                )
            }
        }
    }

    func testManualPanelMeterRetryUsesInteractivePacedContext() async {
        let context = await withManualRefresh {
            await withThrottledPanelMeters {
                (
                    ProviderRefreshContext.scope,
                    ProviderRefreshContext.isManual,
                    ProviderRefreshContext.accountingCPUThrottleEnabled,
                    JSONLAccountingWorkPacer.targetCPUFraction
                )
            }
        }

        XCTAssertEqual(context.0, .panelMeters)
        XCTAssertTrue(context.1)
        XCTAssertTrue(context.2)
        XCTAssertEqual(context.3, ScanCPUBudget.interactive.coreFraction, accuracy: 0.0001)
    }

    func testSilentSupersessionRetryUsesInteractiveBudgetWithoutManualKeychainPermission() async {
        let context = await ProviderRefreshContext.$scope.withValue(.panelMeters) {
            await ProviderRefreshContext.$isManual.withValue(false) {
                await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                    await ProviderRefreshContext.$accountingCPUInteractiveBudgetEnabled.withValue(true) {
                        (
                            ProviderRefreshContext.isManual,
                            ProviderRefreshContext.accountingCPUThrottleEnabled,
                            JSONLAccountingWorkPacer.targetCPUFraction
                        )
                    }
                }
            }
        }

        XCTAssertFalse(context.0, "silent recovery must not inherit Keychain interaction permission")
        XCTAssertTrue(context.1)
        XCTAssertEqual(context.2, ScanCPUBudget.interactive.coreFraction, accuracy: 0.0001)
    }

    func testDetachedProviderWorkPreservesSilentInteractiveBudget() async {
        let context = await ProviderRefreshContext.$scope.withValue(.panelMeters) {
            await ProviderRefreshContext.$isManual.withValue(false) {
                await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                    await ProviderRefreshContext.$accountingCPUInteractiveBudgetEnabled.withValue(true) {
                        ProviderRefreshContext.detachedValues
                    }
                }
            }
        }
        let observed = await Task.detached {
            context.withValue {
                (
                    ProviderRefreshContext.isManual,
                    ProviderRefreshContext.accountingCPUThrottleEnabled,
                    JSONLAccountingWorkPacer.targetCPUFraction
                )
            }
        }.value

        XCTAssertFalse(observed.0)
        XCTAssertTrue(observed.1)
        XCTAssertEqual(observed.2, ScanCPUBudget.interactive.coreFraction, accuracy: 0.0001)
    }

    func testUsesBackgroundAccountingBudgetStaysOffForInteractiveRefreshes() async {
        // Manual full refresh (⌘R / menu refresh) must never pass background pacing to Rust/workers.
        let manualFull = await withManualRefresh {
            await withThrottledFullAccounting {
                ProviderRefreshContext.usesBackgroundAccountingBudget
            }
        }
        XCTAssertFalse(manualFull)

        // Non-manual full-scope pass also runs at the interactive allowance.
        let full = await withThrottledFullAccounting {
            ProviderRefreshContext.usesBackgroundAccountingBudget
        }
        XCTAssertFalse(full)

        // Visible retry history fold (`accountingCPUInteractiveBudgetEnabled = true`) stays interactive.
        let interactiveRetry = await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                await ProviderRefreshContext.$accountingCPUInteractiveBudgetEnabled.withValue(true) {
                    ProviderRefreshContext.usesBackgroundAccountingBudget
                }
            }
        }
        XCTAssertFalse(interactiveRetry)

        // Scheduled background accounting pass uses background pacing.
        let scheduledBackground = await ProviderRefreshContext.$scope.withValue(.panelAccounting) {
            await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                ProviderRefreshContext.usesBackgroundAccountingBudget
            }
        }
        XCTAssertTrue(scheduledBackground)

        let scheduledLocal = await ProviderRefreshContext.$scope.withValue(.localAccounting) {
            await ProviderRefreshContext.$accountingCPUThrottleEnabled.withValue(true) {
                ProviderRefreshContext.usesBackgroundAccountingBudget
            }
        }
        XCTAssertTrue(scheduledLocal)
    }

    func testMeterPassDoesNotRunBeforeQuotaIsDue() {
        XCTAssertFalse(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: false,
            quotaRefreshDue: false,
            lastAllMeterCheckUptime: nil,
            nowUptime: 100
        ))
    }

    func testOneMinuteQuotaTickDoesNotWidenToAllProviders() {
        XCTAssertFalse(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: false,
            quotaRefreshDue: true,
            lastAllMeterCheckUptime: 40,
            nowUptime: 100
        ))
    }

    func testPendingExplicitPassRunsIndependentOfQuotaDeadline() {
        XCTAssertTrue(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: true,
            quotaRefreshDue: false,
            lastAllMeterCheckUptime: 40,
            nowUptime: 100
        ))
    }

    func testUnpinnedMetersRefreshAtLaunchAndAtTheBackgroundDeadline() {
        let lastAllMeterCheckUptime: TimeInterval = 100
        let deadline = lastAllMeterCheckUptime + RefreshSetting.backgroundAllMeterInterval

        XCTAssertTrue(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: false,
            quotaRefreshDue: true,
            lastAllMeterCheckUptime: nil,
            nowUptime: lastAllMeterCheckUptime
        ))
        XCTAssertFalse(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: false,
            quotaRefreshDue: true,
            lastAllMeterCheckUptime: lastAllMeterCheckUptime,
            nowUptime: deadline - 1
        ))
        XCTAssertTrue(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: false,
            quotaRefreshDue: true,
            lastAllMeterCheckUptime: lastAllMeterCheckUptime,
            nowUptime: deadline
        ))
    }

    // Simulated sleep: the Mac is awake 10s after the last quota refresh, sleeps 1h, then wakes.
    // Sleep-aware monotonic time (mach_continuous_time) advances by the full 3610s, whereas
    // systemUptime would advance by only the 10 awake seconds — the old due-ness therefore left
    // stale meters for the remaining interval after wake while the wall-clock footer showed 0s.
    func testSleepTimeCountsTowardQuotaDeadlineAtACAndBatteryIntervals() {
        let lastRefresh = 1_000.0
        let afterWake = lastRefresh + 10 + 3_600

        XCTAssertTrue(AppContainer.quotaRefreshIsDue(
            lastQuotaRefreshContinuousTime: lastRefresh,
            nowContinuousTime: afterWake,
            interval: RefreshSetting.quotaInterval
        ), "one minute on AC must be long past due after an hour asleep")
        XCTAssertTrue(AppContainer.quotaRefreshIsDue(
            lastQuotaRefreshContinuousTime: lastRefresh,
            nowContinuousTime: afterWake,
            interval: TimeInterval(RefreshSetting.onBatteryBackgroundMinutes * 60)
        ), "the two-minute battery/low-power interval must also be due after wake")
        XCTAssertEqual(AppContainer.quotaWaitRemaining(
            lastQuotaRefreshContinuousTime: lastRefresh,
            nowContinuousTime: afterWake,
            interval: RefreshSetting.quotaInterval
        ), 0, "the wait deadline must agree with due-ness instead of sleeping out the uptime remainder")
        XCTAssertTrue(AppContainer.hasPriorityRefreshPass(
            quotaRefreshDue: true,
            fullScopePassPending: false,
            historyAccountingPassPending: false,
            localAccountingPassPending: false
        ), "a wake-due quota pass is priority work and must not be dropped by the trigger cooldown")
    }

    func testShortSleepNeitherMakesQuotaDueEarlyNorWaitsPastTheDeadline() {
        let lastRefresh = 1_000.0
        // 10s awake + 5s asleep: 15s of the 60s AC interval have elapsed.
        let afterWake = lastRefresh + 15

        XCTAssertFalse(AppContainer.quotaRefreshIsDue(
            lastQuotaRefreshContinuousTime: lastRefresh,
            nowContinuousTime: afterWake,
            interval: RefreshSetting.quotaInterval
        ))
        XCTAssertEqual(AppContainer.quotaWaitRemaining(
            lastQuotaRefreshContinuousTime: lastRefresh,
            nowContinuousTime: afterWake,
            interval: RefreshSetting.quotaInterval
        ), 45, accuracy: 0.0001)
    }

    func testSleepLandingExactlyOnTheDeadlineIsDue() {
        let lastRefresh = 1_000.0

        XCTAssertFalse(AppContainer.quotaRefreshIsDue(
            lastQuotaRefreshContinuousTime: lastRefresh,
            nowContinuousTime: lastRefresh + 59,
            interval: RefreshSetting.quotaInterval
        ))
        XCTAssertTrue(AppContainer.quotaRefreshIsDue(
            lastQuotaRefreshContinuousTime: lastRefresh,
            nowContinuousTime: lastRefresh + 60,
            interval: RefreshSetting.quotaInterval
        ))
        XCTAssertTrue(AppContainer.quotaRefreshIsDue(
            lastQuotaRefreshContinuousTime: nil,
            nowContinuousTime: lastRefresh,
            interval: RefreshSetting.quotaInterval
        ), "before the first refresh a quota tick is always due")
        XCTAssertEqual(AppContainer.quotaWaitRemaining(
            lastQuotaRefreshContinuousTime: nil,
            nowContinuousTime: lastRefresh,
            interval: RefreshSetting.quotaInterval
        ), 0)
    }

    func testAllMeterWideningCountsSleepTowardItsDeadline() {
        let lastAllMeterCheck = 1_000.0
        // 10s awake + 1h asleep passes the five-minute all-provider interval on the same clock.
        XCTAssertTrue(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: false,
            quotaRefreshDue: true,
            lastAllMeterCheckUptime: lastAllMeterCheck,
            nowUptime: lastAllMeterCheck + 10 + 3_600
        ))
        // A short sleep inside the interval stays meter-only.
        XCTAssertFalse(AppContainer.runsAllMeterRefresh(
            fullScopePassPending: false,
            quotaRefreshDue: true,
            lastAllMeterCheckUptime: lastAllMeterCheck,
            nowUptime: lastAllMeterCheck + 10 + 60
        ))
    }

    func testLedgerAccountingWorkIsPriorityDuringTriggerCooldown() {
        XCTAssertTrue(AppContainer.hasPriorityRefreshPass(
            quotaRefreshDue: false,
            fullScopePassPending: false,
            historyAccountingPassPending: false,
            localAccountingPassPending: true
        ))
        XCTAssertFalse(AppContainer.hasPriorityRefreshPass(
            quotaRefreshDue: false,
            fullScopePassPending: false,
            historyAccountingPassPending: false,
            localAccountingPassPending: false
        ))
    }

    /// With pacing disabled (the full-pass wiring), the pacer must run work directly — no pacing
    /// sleep after the slice. A busy ~40ms work item finishes in its own CPU time, well under a
    /// second; the old bug slept the equivalent CPU share back (40ms at 7.5% ≈ 0.5s+ of wall).
    func testDisabledPacerRunsWorkWithoutPacingSleep() throws {
        // Generous margins: the assert proves the sleep loop never ran, not exact timing.
        let workCPU: TimeInterval = 0.04
        let start = DispatchTime.now().uptimeNanoseconds
        let produced = try JSONLAccountingWorkPacer.shared.perform(enabled: false) {
            Self.busyWork(seconds: workCPU)
        }
        let wall = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        XCTAssertTrue(produced, "the work item must actually run")
        XCTAssertLessThan(
            wall, 0.75,
            "an unpaced slice must complete in roughly its own CPU time (\(workCPU)s); pacing sleeps would stretch it toward \(workCPU / 0.075)s"
        )
    }

    private static func busyWork(seconds: TimeInterval) -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        var sink = 0
        while DispatchTime.now().uptimeNanoseconds < deadline {
            for _ in 0..<10_000 { sink = sink &+ 1 }
        }
        return sink >= 0
    }
}

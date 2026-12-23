import XCTest
@testable import QuotaBar

@MainActor
final class FreebuffHistoryTriggerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    private final class Counter: @unchecked Sendable { var posts = 0 }

    private func makeTrigger() -> (FreebuffHistoryTrigger, Counter) {
        let center = NotificationCenter()
        let counter = Counter()
        center.addObserver(forName: FreebuffHistoryTrigger.didChangeNotification, object: nil, queue: nil) { _ in
            counter.posts += 1
        }
        return (FreebuffHistoryTrigger(center: center, minimumInterval: 900), counter)
    }

    private func observation(spent: Double) -> FreebuffQuotaObservation {
        FreebuffQuotaObservation(response: HTTPResponse(
            statusCode: 200, headers: [:],
            body: Data(#"{"freebucks":{"balance":10,"daily":{"limit":20,"spent":\#(spent)}}}"#.utf8)
        ))
    }

    func testActiveSessionFoldsOncePerIntervalAndOnceMoreAfterItEnds() {
        let (trigger, counter) = makeTrigger()
        func read(_ minute: Double, active: Bool) {
            trigger.quotaWasRead(observation(spent: 4), hasActiveSession: active, accountToken: "a",
                                 now: start.addingTimeInterval(minute * 60))
        }
        for minute in 0..<15 { read(Double(minute), active: true) }
        XCTAssertEqual(counter.posts, 1, "the launch catch-up is the only fold inside the first interval")
        // The session ended at minute 14 without a fold having seen its last receipts.
        read(15, active: false)
        XCTAssertEqual(counter.posts, 2)
        for minute in 16..<120 { read(Double(minute), active: false) }
        XCTAssertEqual(counter.posts, 2, "an idle account must not keep folding")
    }

    func testNewSpendWithoutASessionFoldsAndAnOrdinarySweepRestartsTheInterval() {
        let (trigger, counter) = makeTrigger()
        trigger.quotaWasRead(observation(spent: 1), hasActiveSession: false, accountToken: "a", now: start)
        trigger.historyWasFolded(now: start.addingTimeInterval(1_000))
        trigger.quotaWasRead(observation(spent: 2), hasActiveSession: false, accountToken: "a",
                             now: start.addingTimeInterval(1_100))
        XCTAssertEqual(counter.posts, 1)
        trigger.quotaWasRead(observation(spent: 2), hasActiveSession: false, accountToken: "a",
                             now: start.addingTimeInterval(1_900))
        XCTAssertEqual(counter.posts, 2, "spend seen during the wait still gets its fold")
    }

    func testClockMovingBackwardsDoesNotPostponeTheFold() {
        let (trigger, counter) = makeTrigger()
        trigger.quotaWasRead(observation(spent: 1), hasActiveSession: true, accountToken: "a", now: start)
        trigger.quotaWasRead(observation(spent: 1), hasActiveSession: true, accountToken: "a",
                             now: start.addingTimeInterval(-86_400))
        XCTAssertEqual(counter.posts, 2)
    }

    func testQuotaTicksRequestHistoryOnlyWhenHostedHistoryIsOn() async throws {
        for enabled in [false, true] {
            let (trigger, counter) = makeTrigger()
            let suite = "FreebuffHistoryTriggerTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(enabled, forKey: FreebuffProvider.hostedDetailDefaultsKey)
            let body = Data(#"{"status":"none","freebucks":{"balance":26,"daily":{"limit":20,"spent":4,"remaining":16},"wallet":{"balance":10}}}"#.utf8)
            let provider = FreebuffProvider(
                historyScanner: FreebuffDesktopUsageScanner(databasePaths: { [] }),
                authStore: FreebuffAuthStore(
                    files: FakeFiles(["/Users/tester/.config/manicode/credentials.json":
                        #"{"default":{"authToken":"test-token"}}"#]),
                    keychain: FakeKeychain(), environment: FakeEnvironment(),
                    homeDirectory: { URL(fileURLWithPath: "/Users/tester") }
                ),
                usageClient: FreebuffUsageClient(transport: { _, _ in
                    HTTPResponse(statusCode: 200, headers: [:], body: body)
                }),
                historyTrigger: trigger,
                defaults: defaults
            )
            let snapshot = await ProviderRefreshContext.$scope.withValue(.menuBar) { await provider.refresh() }
            XCTAssertNil(snapshot.errorCategory)
            XCTAssertEqual(counter.posts, enabled ? 1 : 0)
        }
    }
}

import Foundation
import XCTest
@testable import QuotaBar

final class CodexRouterLedgerWatcherTests: XCTestCase {
    func testLedgerAppendPostsWake() async throws {
        let (directory, ledger) = try makeLedger()
        defer { try? FileManager.default.removeItem(at: directory) }

        let center = NotificationCenter()
        let watcher = CodexRouterLedgerWatcher(
            ledgerPaths: { [ledger.path] },
            center: center,
            debounceNanoseconds: 20_000_000
        )
        watcher.start()
        defer { watcher.stop() }
        guard await watcher.waitUntilSourcesArmed() else {
            XCTFail("Ledger vnode source was not armed")
            return
        }

        let woke = expectation(description: "ledger append wakes the refresh loop")
        let observer = center.addObserver(
            forName: CodexRouterLedgerWatcher.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            woke.fulfill()
        }
        defer { center.removeObserver(observer) }

        try append(line: #"{"at":"2026-09-24T12:00:01Z"}"#, to: ledger)
        await fulfillment(of: [woke], timeout: TestLimit.hang)
    }

    func testLedgerAppendBurstCoalescesAndTrailingWakeArrivesWithoutAnotherAppend() async throws {
        let (directory, ledger) = try makeLedger()
        defer { try? FileManager.default.removeItem(at: directory) }

        let center = NotificationCenter()
        let name = CodexRouterLedgerWatcher.didChangeNotification
        let minimumInterval: TimeInterval = 0.15
        let watcher = CodexRouterLedgerWatcher(
            ledgerPaths: { [ledger.path] },
            center: center,
            debounceNanoseconds: 20_000_000,
            wakeGate: BackgroundRefreshGate(minimumInterval: minimumInterval)
        )
        watcher.start()
        defer { watcher.stop() }
        guard await watcher.waitUntilSourcesArmed() else {
            XCTFail("Ledger vnode source was not armed")
            return
        }

        let firstAppendAt: Date
        do {
            let first = expectation(description: "first ledger wake")
            let observer = center.addObserver(forName: name, object: nil, queue: nil) { _ in
                first.fulfill()
            }
            defer { center.removeObserver(observer) }
            firstAppendAt = Date()
            try append(line: #"{"at":"2026-09-24T12:00:00Z"}"#, to: ledger)
            await fulfillment(of: [first], timeout: TestLimit.hang)
        }

        let trailing = expectation(description: "one trailing wake arrives after the gate")
        let trailingObserver = center.addObserver(forName: name, object: nil, queue: nil) { _ in
            // The gate's first acceptance is after the write. Check when the next wake
            // actually fires so a delay resuming the test cannot move the observation window.
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(firstAppendAt), minimumInterval)
            trailing.fulfill()
        }
        defer { center.removeObserver(trailingObserver) }

        try append(line: #"{"at":"2026-09-24T12:00:01Z"}"#, to: ledger)
        try append(line: #"{"at":"2026-09-24T12:00:02Z"}"#, to: ledger)
        try append(line: #"{"at":"2026-09-24T12:00:03Z"}"#, to: ledger)

        await fulfillment(of: [trailing], timeout: TestLimit.hang)
    }

    private func makeLedger() throws -> (directory: URL, ledger: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotabar-ledger-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ledger = directory.appendingPathComponent("usage-events.jsonl")
        try Data().write(to: ledger)
        return (directory, ledger)
    }

    private func append(line: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }
}

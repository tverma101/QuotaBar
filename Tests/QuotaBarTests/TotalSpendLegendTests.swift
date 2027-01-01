import SwiftUI
import XCTest
@testable import QuotaBar

@MainActor
final class TotalSpendLegendTests: XCTestCase {
    func testEmailsShortenToTheNameBeforeTheAt() {
        XCTAssertEqual(
            TotalSpendAccountLabels.shorten([
                "alex.work@example.com", "sam@example.com's Organization", "Acme Corp", "team — east", "on-call @ night"
            ]),
            ["alex.work", "sam", "Acme Corp", "team — east", "on-call @ night"]
        )
    }

    func testNamesThatWouldMatchKeepWhatTellsThemApart() {
        XCTAssertEqual(
            TotalSpendAccountLabels.shorten(["sam@example.com", "Sam@example.org", "alex@example.com"]),
            ["sam@example.com", "Sam@example.org", "alex"]
        )
        XCTAssertEqual(
            TotalSpendAccountLabels.shorten(["sam@example.com", "sam@example.com's Organization"]),
            ["sam@example.com", "sam@example.com's Organization"]
        )
        XCTAssertEqual(TotalSpendAccountLabels.shorten(["sam", "sam@example.com"]), ["sam", "sam@example.com"])
    }

    func testAProviderWithoutAnAccountHasNoLabel() {
        let providers = [provider("codex@a", "Codex — sam@example.com"), provider("codex", "Codex")]
        XCTAssertEqual(TotalSpendAccountLabels.labels(for: providers), ["codex@a": "sam"])
    }

    func testOneClickRevealsEveryAccountInTheFamilyAndCollapsingHidesThem() async throws {
        let suite = "QuotaBarTests.TotalSpendLegend.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AccountNamePrivacySetting.key)

        let accounts = [
            slice("codex@a", "Codex — alex.work@example.com", 3), slice("codex@b", "Codex — team — east", 2)
        ]
        func projection(_ metric: TotalSpendMetric) -> TotalSpendProjection {
            var result = TotalSpend(period: .today, slices: []).projection(for: metric)
            result.slices = [slice("codex", "Codex", 5)]
            result.accountsByFamily = ["codex": accounts]
            return result
        }
        let pair = TotalSpendPair(focused: projection(.tokens), companion: projection(.cost))
        let view = TotalSpendLegend(pair: pair, palette: [:]).padding().defaultAppStorage(defaults)

        let clamp = MenuBarPopover.clampHeight, apply = MenuBarPopover.applyHeight
        let panel = HeadlessPanel(rootView: AnyView(view), timing: .fast) { _ in }
        addTeardownBlock { @MainActor in
            MenuBarPopover.clampHeight = clamp
            MenuBarPopover.applyHeight = apply
            panel.screen.windows.forEach { $0.orderOut(nil) }
            panel.screen.stop()
        }
        func labels() -> [String] { panel.elements().map(\.label) }
        func click(_ text: String) async throws {
            try await panel.perform(.click(text), output: FileManager.default.temporaryDirectory)
        }
        let hidden = "Codex, account name hidden"

        try await panel.settle()
        try await click("Codex")
        XCTAssertEqual(labels().filter { $0 == hidden }.count, 2)
        XCTAssertFalse(labels().contains { $0.contains("alex") || $0.contains("team") })

        try await click(hidden)
        XCTAssertTrue(labels().contains("alex.work"))
        XCTAssertTrue(labels().contains("team — east"))
        XCTAssertFalse(labels().contains(hidden))

        try await click("alex.work")
        XCTAssertEqual(labels().filter { $0 == hidden }.count, 2)

        try await click(hidden)
        try await click("Codex")
        try await click("Codex")
        XCTAssertEqual(labels().filter { $0 == hidden }.count, 2)
    }

    private func provider(_ id: String, _ name: String) -> Provider {
        Provider(id: id, displayName: name, icon: .providerMark("codex"))
    }

    private func slice(_ id: String, _ name: String, _ amount: Double) -> TotalSpendProjectedSlice {
        TotalSpendProjectedSlice(
            provider: provider(id, name), displayAmount: amount, displayAmountIsLowerBound: false, estimated: false
        )
    }
}

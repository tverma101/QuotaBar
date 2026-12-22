import SwiftUI
import XCTest
@testable import QuotaBar

final class AccountNameTextTests: XCTestCase {
    func testSynthesizedProviderLabelsDoNotLeakTheHiddenSuffix() {
        XCTAssertEqual(
            AccountNameText.accessibleName("Codex — team — east", maskEnabled: true),
            "Codex, account name hidden"
        )
        XCTAssertEqual(
            AccountNameText.accessibleName("Codex — team — east", maskEnabled: false),
            "Codex — team — east"
        )
        XCTAssertEqual(AccountNameText.accessibleName("Codex", maskEnabled: true), "Codex")
    }

    func testOrdinaryProviderNameCarriesNoAccountSuffix() {
        XCTAssertNil(AccountNameText.splitAccountSuffix("Claude"))
        XCTAssertNil(AccountNameText.splitAccountSuffix("Codex"))
        XCTAssertNil(AccountNameText.splitAccountSuffix("OpenCode"))
    }

    func testManagedAccountNameSplitsAtTheFirstDash() {
        let parts = AccountNameText.splitAccountSuffix("Claude — Acme Corp")
        XCTAssertEqual(parts?.family, "Claude")
        XCTAssertEqual(parts?.account, "Acme Corp")
    }

    func testAccountLabelContainingDashesStaysIntactInTheSuffix() {
        let parts = AccountNameText.splitAccountSuffix("Codex — team — east")
        XCTAssertEqual(parts?.family, "Codex")
        XCTAssertEqual(parts?.account, "team — east")
    }

    func testEmptySuffixIsNotAccountShaped() {
        XCTAssertNil(AccountNameText.splitAccountSuffix("Claude — "))
    }

    func testNewDashSeparatorIsNotAccountShaped() {
        XCTAssertNil(AccountNameText.splitAccountSuffix("Claude - Acme Corp"))
    }

    @MainActor
    func testPrivacyMaskRendersDifferentlyWithoutResizingTheHeader() throws {
        let suite = "QuotaBarTests.AccountNameText.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func render(masked: Bool) throws -> CGImage {
            defaults.set(masked, forKey: AccountNamePrivacySetting.key)
            let renderer = ImageRenderer(
                content: AccountNameText(text: "Claude — Fixture Account", interactiveReveal: false)
                    .defaultAppStorage(defaults)
            )
            return try XCTUnwrap(renderer.cgImage)
        }

        let masked = try render(masked: true)
        let visible = try render(masked: false)
        XCTAssertLessThanOrEqual(abs(masked.width - visible.width), 2)
        XCTAssertEqual(masked.height, visible.height)
        let maskedPixels = try XCTUnwrap(masked.dataProvider?.data)
        let visiblePixels = try XCTUnwrap(visible.dataProvider?.data)
        XCTAssertNotEqual(maskedPixels as Data, visiblePixels as Data)
    }
}

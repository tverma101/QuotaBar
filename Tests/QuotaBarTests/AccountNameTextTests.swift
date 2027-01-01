import SwiftUI
import XCTest
@testable import QuotaBar

final class AccountNameTextTests: XCTestCase {
    func testSynthesizedProviderLabelsHonorAccountNamePrivacy() {
        XCTAssertEqual(
            AccountNameText.accessibleName("Codex — team — east", maskEnabled: true),
            "Codex, account name hidden"
        )
        XCTAssertEqual(
            AccountNameText.accessibleName("Codex — team — east", maskEnabled: false),
            "Codex — team — east"
        )
        XCTAssertEqual(AccountNameText.accessibleName("Codex", maskEnabled: true), "Codex")
        XCTAssertEqual(AccountNameText.accessibleName("Claude — ", maskEnabled: true), "Claude — ")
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
    func testALongHiddenAccountNeverCutsTheProviderName() throws {
        let suite = "QuotaBarTests.AccountNameText.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AccountNamePrivacySetting.key)
        /// The left edge, which holds only the provider name.
        func providerName(rowWidth: CGFloat) throws -> Data {
            let row = AccountNameText(text: "Claude — a.very.long.account.name@example.com's Organization")
                .frame(width: rowWidth, alignment: .leading)
                .frame(width: 60, alignment: .leading)
                .clipped()
                .defaultAppStorage(defaults)
            return try XCTUnwrap(ImageRenderer(content: row).cgImage?.dataProvider?.data) as Data
        }
        XCTAssertEqual(try providerName(rowWidth: 110), try providerName(rowWidth: 600))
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

    @MainActor
    func testBareAccountNameMaskingHidesPooledLegendEmailsAndVoiceOverLabels() throws {
        XCTAssertEqual(
            AccountNameText.accessibleName("alice@example.com", maskEnabled: true, masksEntireText: true, maskedLabel: "Account 1"),
            "Account 1"
        )
        XCTAssertEqual(
            AccountNameText.accessibleName("alice@example.com", maskEnabled: false, masksEntireText: true, maskedLabel: "Account 1"),
            "alice@example.com"
        )

        XCTAssertEqual(
            AccountNameText.accessibleName("team — east", maskEnabled: true, masksEntireText: true, maskedLabel: "Account 1"),
            "Account 1"
        )

        let suite = "QuotaBarTests.BareAccountNameText.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        func render(masked: Bool) throws -> CGImage {
            defaults.set(masked, forKey: AccountNamePrivacySetting.key)
            let renderer = ImageRenderer(
                content: AccountNameText(
                    text: "alice@example.com",
                    interactiveReveal: false,
                    masksEntireText: true,
                    maskedAccessibilityLabel: "Account 1"
                )
                .defaultAppStorage(defaults)
            )
            return try XCTUnwrap(renderer.cgImage)
        }

        let masked = try render(masked: true)
        let visible = try render(masked: false)
        XCTAssertLessThanOrEqual(abs(masked.width - visible.width), 2)
        XCTAssertEqual(masked.height, visible.height)
        XCTAssertNotEqual(
            try XCTUnwrap(masked.dataProvider?.data) as Data,
            try XCTUnwrap(visible.dataProvider?.data) as Data
        )
    }
}

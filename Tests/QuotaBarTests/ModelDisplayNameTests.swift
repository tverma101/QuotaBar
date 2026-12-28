import XCTest
@testable import QuotaBar

final class ModelDisplayNameTests: XCTestCase {
    func testRoutedNamesKeepTheModelAndItsVariant() {
        let id = "opencode-free/space-bunny-free"
        let other = "anthropic/opencode_go/deepseek-v4.1-flash:free"
        let labels = ModelDisplayName.labels(for: [id, other, id])
        XCTAssertEqual(labels[id], ModelDisplayName(title: "space-bunny-free"))
        XCTAssertEqual(labels[other], ModelDisplayName(title: "deepseek-v4.1-flash:free"))
        XCTAssertEqual(Set(labels.keys), [id, other])
    }

    func testCollidingNamesShowTheirRoutesWithoutMergingIDs() {
        let first = "stealth/space-bunny-alpha"
        let second = "nousresearch/stealth/SPACE-BUNNY-ALPHA"
        let bare = "space-bunny-alpha"
        let labels = ModelDisplayName.labels(for: [first, second, bare])

        XCTAssertEqual(labels[first], ModelDisplayName(title: bare, qualifier: "stealth"))
        XCTAssertEqual(labels[second], ModelDisplayName(title: "SPACE-BUNNY-ALPHA", qualifier: "nousresearch/stealth"))
        XCTAssertEqual(labels[bare], ModelDisplayName(title: bare))
        XCTAssertEqual(labels, ModelDisplayName.labels(for: [bare, second, first]))
    }

    func testOpaqueNamesAreShownAsRecorded() {
        for id in ["Opus 5 (Auto Balanced)", "image / text", "/models/local", "./model", "vendor/", "https://host/model"] {
            XCTAssertEqual(ModelDisplayName.shortName(id), id)
        }
    }

    func testFullIDsKeepRoutesAndUseTheSameRowIdentity() {
        let ids = ["opencode-free/space-bunny-free", "opencode-go/space-bunny-free"]
        let labels = ModelDisplayName.labels(for: ids + ids, showFullIDs: true)
        XCTAssertEqual(Set(labels.keys), Set(ids))
        for id in ids {
            XCTAssertEqual(labels[id], ModelDisplayName(title: id))
        }
    }
}

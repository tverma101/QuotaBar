import Foundation
import XCTest
@testable import QuotaBar

/// Verifies that every shared cross-platform golden fixture in `fixtures/customization/cases/`
/// produces byte-identical canonical JSON through macOS's `CustomizationEngine` → `CQuotabarCore`
/// C ABI boundary.
final class CustomizationFixtureTests: XCTestCase {
    func testAllSharedCustomizationGoldenFixturesMatchViaSwiftCABIBridge() throws {
        let fixturesDir = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "fixtures/customization/cases", directoryHint: .isDirectory)

        let files = try FileManager.default.contentsOfDirectory(
            at: fixturesDir,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        XCTAssertGreaterThanOrEqual(files.count, 9, "expected shared customization fixtures in \(fixturesDir.path)")

        for file in files {
            let raw = try Data(contentsOf: file)
            let root = try XCTUnwrap(
                JSONSerialization.jsonObject(with: raw) as? [String: Any],
                "fixture \(file.lastPathComponent) must be a JSON object"
            )
            let name = try XCTUnwrap(root["name"] as? String)
            let method = try XCTUnwrap(root["method"] as? String)
            let input = try XCTUnwrap(root["input"])
            let inputData = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .fragmentsAllowed])

            if let expected = root["expected"] {
                let actualData = try CustomizationEngine.callRaw(method: method, paramsJSON: inputData)
                let expectedData = try JSONSerialization.data(
                    withJSONObject: expected,
                    options: [.sortedKeys, .fragmentsAllowed]
                )
                XCTAssertEqual(
                    String(decoding: actualData, as: UTF8.self),
                    String(decoding: expectedData, as: UTF8.self),
                    "fixture '\(name)' (\(file.lastPathComponent)) mismatch over C ABI"
                )
            } else if let expectedError = root["expectedErrorContains"] as? String {
                do {
                    let unexpected = try CustomizationEngine.callRaw(method: method, paramsJSON: inputData)
                    XCTFail(
                        "fixture '\(name)' (\(file.lastPathComponent)) succeeded with "
                        + "\(String(decoding: unexpected, as: UTF8.self)) but expected error containing '\(expectedError)'"
                    )
                } catch {
                    XCTAssertTrue(
                        error.localizedDescription.contains(expectedError),
                        "fixture '\(name)' error '\(error.localizedDescription)' did not contain '\(expectedError)'"
                    )
                }
            } else {
                XCTFail("fixture '\(name)' must define 'expected' or 'expectedErrorContains'")
            }
        }
    }

    @MainActor
    func testSharedCatalogMatchesEmbeddedDefaultsAndRetiredIDs() throws {
        let catalog = try XCTUnwrap(CustomizationEngine.catalog)
        XCTAssertEqual(catalog.schemaVersion, 1)
        let maxPins = LayoutStore.maxPinsPerProvider
        XCTAssertEqual(catalog.maxPinsPerProvider, maxPins)
        XCTAssertEqual(Set(catalog.retired.metricIDs), CustomizationEngine.retiredDescriptorIDs)
        XCTAssertEqual(catalog.defaults.metricIDs, DefaultLayout.metricIDs)
        XCTAssertEqual(catalog.defaults.pinnedMetricIDs, DefaultLayout.pinnedMetricIDs)
        XCTAssertEqual(catalog.defaults.expandedMetricIDs, DefaultLayout.expandedMetricIDs)
    }

    /// A default row missing from this list would be dropped by exporting and importing a layout.
    func testSavedLayoutsCarryEveryDefaultRow() throws {
        for (provider, metrics) in try PortableLayoutProfile.Catalog.load().providers {
            let rows = DefaultLayout.metricIDs.filter { $0.hasPrefix("\(provider).") }.map { $0.dropFirst(provider.count + 1) }
            XCTAssertEqual(rows.filter { metrics[String($0)] == nil }, [], provider)
        }
    }
}

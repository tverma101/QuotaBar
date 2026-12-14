import Foundation
import XCTest

final class TestUserDefaultsTests: XCTestCase {
    func testPersistsInTemporaryDirectoryAndCleansUpAfterLastReader() throws {
        var writer: TestUserDefaults? = TestUserDefaults()
        let suiteName = try XCTUnwrap(writer?.suiteName)
        let plist = URL(fileURLWithPath: suiteName).appendingPathExtension("plist")
        let directory = plist.deletingLastPathComponent()
        let files = FileManager.default
        XCTAssertEqual(directory.deletingLastPathComponent().resolvingSymlinksInPath().path,
                       files.temporaryDirectory.resolvingSymlinksInPath().path)

        writer?.set("persisted", forKey: "fixture-probe")
        XCTAssertEqual(writer?.synchronize(), true)
        XCTAssertTrue(files.fileExists(atPath: plist.path), "prove the test actually wrote a plist")
        var reader = writer?.reopen()
        let unrelated = TestUserDefaults()
        XCTAssertNil(unrelated.string(forKey: "fixture-probe"))
        writer = nil
        XCTAssertEqual(reader?.string(forKey: "fixture-probe"), "persisted")
        XCTAssertTrue(files.fileExists(atPath: plist.path))
        reader = nil
        XCTAssertFalse(files.fileExists(atPath: directory.path))
    }
}

import XCTest
@testable import QuotaBar

final class CredentialSystemClientIntegrityTests: XCTestCase {
    func testReadTextIfPresentReturnsNilOnlyForMissingFile() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageTests.missing.\(UUID().uuidString)")
        XCTAssertNil(try LocalTextFileAccessor().readTextIfPresent(missing.path))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageTests.directory.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertThrowsError(try LocalTextFileAccessor().readTextIfPresent(directory.path))
    }

    func testSQLiteQueryDoesNotCreateMissingDatabase() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests.missing.\(UUID().uuidString).sqlite")
        XCTAssertNil(try NativeSQLiteAccessor().queryValue(path: path.path, sql: "SELECT 1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testSQLiteReadCannotWriteAndPreservesListOutput() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaBarTests.native.\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: path) }
        let sqlite = NativeSQLiteAccessor(allowsReadWriteFallback: false)
        try sqlite.execute(path: path.path, sql: """
            CREATE TABLE items (id INTEGER, value TEXT);
            INSERT INTO items VALUES (1, 'example'), (2, NULL);
            """)

        XCTAssertThrowsError(try sqlite.queryValue(path: path.path, sql: "DELETE FROM items RETURNING id"))
        XCTAssertEqual(
            try sqlite.queryValue(path: path.path, sql: "SELECT id, value FROM items ORDER BY id"),
            "1|example\n2|"
        )
    }
}

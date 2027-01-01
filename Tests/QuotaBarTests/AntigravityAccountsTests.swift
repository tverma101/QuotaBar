import XCTest
@testable import QuotaBar

final class AntigravityAccountsTests: XCTestCase {
    private var userHome: URL!

    override func setUpWithError() throws {
        userHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("antigravity-accounts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: userHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: userHome)
    }

    func testAddedAccountsSurviveAndRemovingOneKeepsItsFolder() throws {
        let store = AntigravityAccounts(userHome: userHome)
        XCTAssertEqual(try store.list(), [])
        let work = try store.add(name: "Work Team", folder: nil)
        XCTAssertEqual(work.home, userHome.appendingPathComponent(".quotabar/antigravity/work-team").path)
        let permissions = try FileManager.default.attributesOfItem(atPath: work.home)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)
        let lab = try store.add(name: "Lab", folder: userHome.appendingPathComponent("lab").path)

        // A fresh store stands in for the next app version.
        let reopened = AntigravityAccounts(userHome: userHome)
        XCTAssertEqual(try reopened.list(), [work, lab])
        try reopened.remove(name: "work team")
        XCTAssertEqual(try store.list(), [lab])
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.home))
    }

    func testRefusesAccountsThatWouldBeAmbiguous() throws {
        let store = AntigravityAccounts(userHome: userHome)
        try store.add(name: "Work", folder: nil)
        XCTAssertThrowsError(try store.add(name: "WORK", folder: "/tmp/elsewhere"))
        XCTAssertThrowsError(try store.add(name: "main", folder: nil))
        XCTAssertThrowsError(try store.add(name: " ", folder: nil))
        XCTAssertThrowsError(try store.add(name: "日本", folder: nil))
        XCTAssertThrowsError(try store.add(name: "Mine", folder: userHome.path), "the main sign-in's own home")
        XCTAssertThrowsError(try store.add(name: "Other", folder: userHome.path + "/.quotabar/antigravity/work"))
        XCTAssertThrowsError(try store.remove(name: "Unknown"))
        XCTAssertEqual(try store.list().map(\.name), ["Work"])
    }

    func testDamagedListIsReportedAndNeverOverwritten() throws {
        let registry = userHome.appendingPathComponent(AntigravityAccounts.registrySubpath)
        try FileManager.default.createDirectory(
            at: registry.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("damaged".utf8).write(to: registry)
        XCTAssertThrowsError(try AntigravityAccounts(userHome: userHome).add(name: "Work", folder: nil))
        XCTAssertEqual(try String(contentsOf: registry, encoding: .utf8), "damaged")
        XCTAssertNotNil(AntigravityConversationRoots.discover(home: userHome).failures[registry.path])
    }

    func testSignInCommandQuotesTheFolder() {
        let account = AntigravityAccounts.Account(name: "Work", home: "/Users/example/my 'work'")
        XCTAssertEqual(account.signInCommand, #"HOME='/Users/example/my '\''work'\''' agy"#)
    }

    func testHistoryInAnAccountFolderIsWatched() throws {
        let store = AntigravityAccounts(userHome: userHome)
        let work = try store.add(name: "Work", folder: nil)
        let conversations = URL(fileURLWithPath: work.home)
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        let found = AntigravityConversationRoots.discover(home: userHome).directories
        XCTAssertEqual(found.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       [conversations.resolvingSymlinksInPath().path])
    }

    func testEngineAccountRowsDecode() throws {
        let json = Data(#"{"id":2,"name":"Work","meters":[],"notice":"Sign in."}"#.utf8)
        let quota = try JSONDecoder().decode(ProviderAccountQuota.self, from: json)
        XCTAssertEqual(quota, ProviderAccountQuota(id: 2, name: "Work", plan: nil, meters: [], notice: "Sign in."))
    }

    @MainActor
    func testEveryAccountWindowMatchesAnAntigravityRow() {
        let provider = RustAntigravityProvider()
        let titles = Set(provider.widgetDescriptors.map(\.title))
        XCTAssertFalse(provider.accountQuotaWindows.isEmpty)
        XCTAssertTrue(titles.isSuperset(of: provider.accountQuotaWindows.map(\.meterLabel)))
    }
}

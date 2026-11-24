import XCTest
#if os(macOS)
@testable import maxuseMac
#else
@testable import maxuse
#endif

/// The app ships without a source index; browsing and next-episode downloads need one set by the user.
@MainActor final class SourceIndexSettingsTests: XCTestCase {
    func testIndexAddressIsUserConfiguredAndCanBeTurnedOff() throws {
        let defaults = UserDefaults(suiteName: "source-index-" + UUID().uuidString)!
        let updates = EpisodeUpdateModel(defaults: defaults)
        XCTAssertEqual(updates.baseURL, TorrentClawClient.configuredBaseURL, "Only the build-time setting may preset it")

        try updates.setBaseURL("")
        XCTAssertFalse(updates.isConfigured)
        XCTAssertThrowsError(try updates.catalogClient())

        XCTAssertThrowsError(try updates.setBaseURL("http://index.example"), "Plain HTTP is refused")
        XCTAssertFalse(updates.isConfigured)

        try updates.setBaseURL(" https://index.example ")
        XCTAssertEqual(updates.baseURL, "https://index.example")
        XCTAssertTrue(updates.isConfigured)
        XCTAssertNoThrow(try updates.catalogClient())
    }

    func testDemoKeepsItsOfflineCatalog() {
        let updates = EpisodeUpdateModel(defaults: UserDefaults(suiteName: "source-index-demo-" + UUID().uuidString)!, demo: true)
        XCTAssertTrue(updates.isConfigured)
    }
}

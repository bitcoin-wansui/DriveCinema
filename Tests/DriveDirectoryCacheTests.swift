import XCTest
@testable import DriveCinemaCore

final class DriveDirectoryCacheTests: XCTestCase {
    func testReturningToDirectoryAvoidsNetworkAndExplicitRefreshBypassesCache() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let client = DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
        var requests = 0
        MockURLProtocol.install { _ in
            requests += 1
            let json = #"{"files":[{"id":"video","name":"version\#(requests).mkv","mimeType":"video/mkv"}]}"#
            return (200, [:], Data(json.utf8))
        }
        let first = try await client.directoryPage(account: "one", parentID: "folder")
        let second = try await client.directoryPage(account: "one", parentID: "folder")
        XCTAssertEqual(first.files, second.files); XCTAssertEqual(requests, 1)
        let refreshed = try await client.directoryPage(account: "one", parentID: "folder", refresh: true)
        XCTAssertEqual(refreshed.files.first?.name, "version2.mkv"); XCTAssertEqual(requests, 2)
        _ = try await client.directoryPage(account: "two", parentID: "folder")
        XCTAssertEqual(requests, 3)
    }
    func testDiskCacheSurvivesReopenAndIsolatesAccountsQueriesAndPages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = DriveDirectoryCache(directory: directory)
        let key = DriveDirectoryCache.Key(account: "one", parent: "folder", search: "", page: nil)
        let file = DriveFile(id: "video", name: "video.mkv", mimeType: "video/mkv")
        await cache.store(DrivePage(files: [file], nextPageToken: "second"), for: key)
        let reopened = DriveDirectoryCache(directory: directory)
        let entry = await reopened.entry(for: key)
        XCTAssertEqual(entry?.page.files, [file]); XCTAssertEqual(entry?.page.nextPageToken, "second")
        XCTAssertTrue(try XCTUnwrap(entry).isFresh())
        for other in [DriveDirectoryCache.Key(account: "two", parent: "folder", search: "", page: nil),
                      .init(account: "one", parent: "folder", search: "query", page: nil),
                      .init(account: "one", parent: "folder", search: "", page: "second")] {
            let value = await reopened.entry(for: other); XCTAssertNil(value)
        }
        await reopened.clear()
        let afterClear = DriveDirectoryCache(directory: directory)
        let value = await afterClear.entry(for: key); XCTAssertNil(value)
    }
    func testStaleResultsRemainAvailableAndIncompleteRefreshNeverReplacesThem() async throws {
        let cache = DriveDirectoryCache()
        let key = DriveDirectoryCache.Key(account: "one", parent: "folder", search: "", page: nil)
        let start = Date(timeIntervalSince1970: 1000)
        let file = DriveFile(id: "video", name: "video.mkv", mimeType: "video/mkv")
        await cache.store(DrivePage(files: [file], nextPageToken: nil), for: key, now: start)
        await cache.store(DrivePage(files: [], nextPageToken: nil, incompleteSearch: true), for: key, now: start + 1800)
        let stale = await cache.entry(for: key, now: start + 1800)
        XCTAssertFalse(try XCTUnwrap(stale).isFresh(at: start + 1800))
        XCTAssertEqual(stale?.page.files, [file])
        let expired = await cache.entry(for: key, now: start + 8 * 24 * 3600); XCTAssertNil(expired)
    }
}

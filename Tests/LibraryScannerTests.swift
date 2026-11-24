import XCTest
@testable import DriveCinemaCore

final class LibraryScannerTests: XCTestCase {
    private func client() -> DriveClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
    }

    func testAllPagesNestedFoldersAndNoMetadataRequired() async throws {
        MockURLProtocol.install { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let parent = query.first { $0.name == "q" }!.value!
            let page = query.first { $0.name == "pageToken" }?.value
            let response: String
            if parent.contains("'nested'") {
                response = #"{"files":[{"id":"episode","name":"Show.S01E02.mkv","mimeType":"application/octet-stream"},{"id":"subtitle","name":"Show.S01E02.srt","mimeType":"text/plain"},{"id":"ignored","name":"readme.txt","mimeType":"text/plain"}]}"#
            } else if page == "second" {
                response = #"{"files":[{"id":"movie","name":"Movie.M2TS","mimeType":"application/octet-stream"},{"id":"episode","name":"Show.S01E02.mkv","mimeType":"application/octet-stream"}]}"#
            } else {
                response = #"{"files":[{"id":"nested","name":"TV","mimeType":"application/vnd.google-apps.folder"},{"id":"first","name":"Show.S01E01.mp4","mimeType":"video/mp4"}],"nextPageToken":"second"}"#
            }
            return (200, [:], Data(response.utf8))
        }
        let files = try await DriveLibraryScanner(drive: client()).snapshot(root: "root")
        XCTAssertEqual(Set(files.map(\.id)), ["first", "episode", "movie", "subtitle"])
        XCTAssertEqual(files.filter(\.isVideo).count, 3)
    }

    func testFailedSubfolderNeverReturnsPartialSnapshot() async throws {
        MockURLProtocol.install { request in
            let q = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "q" }!.value!
            if q.contains("'nested'") { return (403, [:], Data()) }
            return (200, [:], Data(#"{"files":[{"id":"nested","name":"TV","mimeType":"application/vnd.google-apps.folder"},{"id":"one","name":"one.mp4","mimeType":"video/mp4"}]}"#.utf8))
        }
        do {
            _ = try await DriveLibraryScanner(drive: client()).snapshot(root: "root")
            XCTFail("A partial scan must not mark existing library files missing")
        } catch { XCTAssertTrue(error is CinemaError) }
    }
}

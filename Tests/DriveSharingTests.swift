import XCTest
@testable import DriveCinemaCore

final class DriveSharingTests: XCTestCase {
    private let metadata = Data(#"{"id":"video-1","name":"Movie.mkv","mimeType":"video/x-matroska","size":"100","ownedByMe":true,"capabilities":{"canDownload":true,"canShare":true},"resourceKey":"key_1"}"#.utf8)
    private func client() -> DriveClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return DriveClient(tokens: MockTokens(), session: URLSession(configuration: config))
    }
    private func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var output = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            output.append(buffer, count: count)
        }
        return output
    }

    func testLinksRoundTripAndRejectAmbiguousOrForeignURLs() throws {
        let link = try SharedDriveLink(fileID: "video-1", resourceKey: "key_1")
        XCTAssertEqual(try SharedDriveLink(link.appURL.absoluteString), link)
        XCTAssertEqual(try SharedDriveLink(link.driveURL.absoluteString), link)
        XCTAssertEqual(try SharedDriveLink("https://drive.google.com/open?id=video-1&resourcekey=key_1"), link)
        XCTAssertEqual(try SharedDriveLink(" https://drive.google.com/file/d/video-1/view?usp=sharing \n").fileID, "video-1")
        for invalid in ["https://evil.example/file/d/video-1/view", "https://drive.google.com.evil.example/file/d/video-1/view",
                        "https://drive.google.com/drive/folders/video-1", "http://drive.google.com/open?id=video-1",
                        "https://user@drive.google.com/open?id=video-1", "https://drive.google.com:123/open?id=video-1",
                        "drivecinema://watch?file=video-1&file=video-2", "drivecinema://watch?file=video%2Fother",
                        "drivecinema://watch?file=video-1&resourcekey=bad%0D%0Aheader", "drivecinema://watch?file=video-1&resourcekey=one&RESOURCEKEY=two",
                        "drivecinema://watch?file=", "drivecinema://watch/path?file=video-1"] {
            XCTAssertThrowsError(try SharedDriveLink(invalid), invalid)
        }
        // Existing cached files remain decodable without a migration.
        let legacy = try JSONDecoder().decode(DriveFile.self, from: Data(#"{"id":"one","name":"one.mp4","mimeType":"video/mp4"}"#.utf8))
        XCTAssertNil(legacy.resourceKey); XCTAssertNil(legacy.ownedByMe)
    }

    func testResourceKeySurvivesMetadataReadAndRangeRead() async throws {
        let client = client()
        MockURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys"), "video-1/key_1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-old")
            if request.value(forHTTPHeaderField: "Range") != nil {
                return (206, ["Content-Range": "bytes 0-9/100"], Data(repeating: 1, count: 10))
            }
            // Even a metadata response omitting the key must preserve the imported link key.
            return (200, [:], Data(#"{"id":"video-1","name":"Movie.mp4","mimeType":"video/mp4","size":"100","capabilities":{"canDownload":true}}"#.utf8))
        }
        let file = try await client.file(id: "video-1", resourceKey: "key_1")
        XCTAssertEqual(file.resourceKey, "key_1")
        let data = try await client.read(file: file, range: ByteRange(lower: 0, upper: 9))
        XCTAssertEqual(data.count, 10)
    }

    func testPublishingCreatesOnlyUnlistedReaderForSelectedVideo() async throws {
        let client = client(); var writes = 0
        MockURLProtocol.install { request in
            XCTAssertTrue(request.url!.path.hasPrefix("/drive/v3/files/video-1"))
            if request.httpMethod == "POST" {
                writes += 1
                let body = try JSONSerialization.jsonObject(with: self.body(request)) as! [String: Any]
                XCTAssertEqual(body["type"] as? String, "anyone")
                XCTAssertEqual(body["role"] as? String, "reader")
                XCTAssertEqual(body["allowFileDiscovery"] as? Bool, false)
                XCTAssertEqual(body.count, 3)
                return (200, [:], Data(#"{"id":"anyoneWithLink","type":"anyone","role":"reader","allowFileDiscovery":false}"#.utf8))
            }
            return request.url!.path.hasSuffix("permissions") ? (200, [:], Data(#"{"permissions":[]}"#.utf8)) : (200, [:], self.metadata)
        }
        let created = try await client.publishVideo(id: "video-1")
        XCTAssertEqual(created?.id, "anyoneWithLink"); XCTAssertEqual(writes, 1)
    }

    func testExistingPublicPermissionOnLaterPageIsReusedWithoutMutation() async throws {
        let client = client(); var pages = 0
        MockURLProtocol.install { request in
            XCTAssertEqual(request.httpMethod, "GET")
            if !request.url!.path.hasSuffix("permissions") { return (200, [:], self.metadata) }
            pages += 1
            if request.url!.query!.contains("pageToken=next") {
                return (200, [:], Data(#"{"permissions":[{"id":"existing","type":"anyone","role":"reader"}]}"#.utf8))
            }
            return (200, [:], Data(#"{"permissions":[{"id":"owner","type":"user","role":"owner"}],"nextPageToken":"next"}"#.utf8))
        }
        let result = try await client.publishVideo(id: "video-1")
        XCTAssertNil(result); XCTAssertEqual(pages, 2)
    }

    func testFoldersAndNonOwnedVideosCannotBePublished() async throws {
        let client = client()
        for json in [#"{"id":"video-1","name":"Folder.mp4","mimeType":"application/vnd.google-apps.folder","ownedByMe":true,"capabilities":{"canShare":true}}"#,
                     #"{"id":"video-1","name":"Shortcut.mp4","mimeType":"application/vnd.google-apps.shortcut","ownedByMe":true,"capabilities":{"canShare":true}}"#,
                     #"{"id":"video-1","name":"Movie.mp4","mimeType":"video/mp4","ownedByMe":false,"capabilities":{"canShare":true}}"#,
                     #"{"id":"video-1","name":"Movie.mp4","mimeType":"video/mp4","ownedByMe":true,"copyRequiresWriterPermission":true,"capabilities":{"canShare":true}}"#] {
            MockURLProtocol.install { request in
                XCTAssertEqual(request.httpMethod, "GET")
                return request.url!.path.hasSuffix("permissions") ? (200, [:], Data(#"{"permissions":[]}"#.utf8)) : (200, [:], Data(json.utf8))
            }
            do { _ = try await client.publishVideo(id: "video-1"); XCTFail("Must reject") } catch { }
        }
    }

    func testMutationFailureIsNotBlindlyRetried() async throws {
        let client = client(); var writes = 0
        MockURLProtocol.install { request in
            if request.httpMethod == "POST" { writes += 1; return (500, [:], Data()) }
            return request.url!.path.hasSuffix("permissions") ? (200, [:], Data(#"{"permissions":[]}"#.utf8)) : (200, [:], self.metadata)
        }
        do { _ = try await client.publishVideo(id: "video-1"); XCTFail("Expected failure") } catch { }
        XCTAssertEqual(writes, 1)
    }

    func testRevocationDeletesOnlyRecordedDirectReaderPermission() async throws {
        let client = client(); var deleted = [String]()
        MockURLProtocol.install { request in
            if request.httpMethod == "DELETE" {
                deleted.append(request.url!.lastPathComponent)
                return (204, [:], Data())
            }
            return request.url!.path.hasSuffix("permissions") ? (200, [:], Data(#"{"permissions":[{"id":"recorded","type":"anyone","role":"reader","permissionDetails":[{"inherited":false}]},{"id":"other","type":"anyone","role":"writer"}]}"#.utf8)) : (200, [:], self.metadata)
        }
        try await client.revokePublishedVideo(id: "video-1", permissionID: "recorded")
        XCTAssertEqual(deleted, ["recorded"])
        for permission in [#"{"id":"recorded","type":"anyone","role":"reader","permissionDetails":[{"inherited":true}]}"#,
                           #"{"id":"recorded","type":"anyone","role":"writer"}"#,
                           #"{"id":"recorded","type":"user","role":"reader"}"#] {
            MockURLProtocol.install { request in
                XCTAssertEqual(request.httpMethod, "GET")
                return request.url!.path.hasSuffix("permissions") ? (200, [:], Data("{\"permissions\":[\(permission)]}".utf8)) : (200, [:], self.metadata)
            }
            do { try await client.revokePublishedVideo(id: "video-1", permissionID: "recorded"); XCTFail("Must preserve changed or inherited permission") } catch { }
        }
    }

    func testRedirectPreservesResourceKeyOnlyOnGoogleAPIHost() throws {
        var original = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/video-1?alt=media")!)
        original.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        original.setValue("video-1/key_1", forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: original)
        let response = HTTPURLResponse(url: original.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let policy = DriveRedirectPolicy()
        for host in ["www.googleapis.com", "evil.example"] {
            policy.urlSession(session, task: task, willPerformHTTPRedirection: response,
                              newRequest: URLRequest(url: URL(string: "https://\(host)/redirect")!)) { redirected in
                if host == "evil.example" { XCTAssertNil(redirected) }
                else { XCTAssertEqual(redirected?.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys"), "video-1/key_1") }
            }
        }
    }
}

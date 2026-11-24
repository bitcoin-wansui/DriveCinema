import XCTest
@testable import DriveCinemaCore

final class MockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
    static func install(_ callback: @escaping (URLRequest) throws -> (Int, [String: String], Data)) {
        lock.lock(); handler = callback; lock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler; Self.lock.unlock()
        do {
            guard let handler else { throw CinemaError.invalidResponse }
            let (code, headers, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}

actor MockTokens: AccessTokenProvider {
    private(set) var refreshes = 0
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String {
        if forceRefresh { refreshes += 1 }
        return refreshes == 0 ? "test-old" : "test-new"
    }
}

final class DriveClientTests: XCTestCase {
    private func makeClient(tokens: MockTokens = MockTokens()) -> DriveClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return DriveClient(tokens: tokens, session: URLSession(configuration: configuration))
    }
    private let file = DriveFile(id: "test-file", name: "test.mkv", mimeType: "video/x-matroska", size: "100", modifiedTime: "one")

    func test401RefreshRetriesSameRangeOnce() async throws {
        let tokens = MockTokens()
        let client = makeClient(tokens: tokens)
        MockURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=10-19")
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer test-old" { return (401, [:], Data()) }
            return (206, ["Content-Range": "bytes 10-19/100"], Data(repeating: 1, count: 10))
        }
        let data = try await client.read(file: file, range: ByteRange(lower: 10, upper: 19))
        XCTAssertEqual(data.count, 10)
        let refreshes = await tokens.refreshes
        XCTAssertEqual(refreshes, 1)
    }
    func testRepeated401StopsAfterOneRefresh() async throws {
        let tokens = MockTokens(); let client = makeClient(tokens: tokens)
        MockURLProtocol.install { _ in (401, [:], Data()) }
        do { _ = try await client.read(file: file, range: ByteRange(lower: 0, upper: 9)); XCTFail("Expected 401 failure") }
        catch { XCTAssertEqual(error.localizedDescription, CinemaError.notSignedIn.localizedDescription) }
        let count = await tokens.refreshes; XCTAssertEqual(count, 1)
    }
    func testIgnoredRangeRejected() async throws {
        let client = makeClient()
        MockURLProtocol.install { _ in (200, [:], Data(repeating: 1, count: 100)) }
        do { _ = try await client.read(file: file, range: ByteRange(lower: 0, upper: 9)); XCTFail("Expected Range failure") }
        catch { XCTAssertEqual(error.localizedDescription, CinemaError.incompleteRange.localizedDescription) }
    }
    func testWrongTotalAndTruncatedBodyRejected() async throws {
        let client = makeClient()
        for (header, count) in [("bytes 0-9/101", 10), ("bytes 0-9/100", 9)] {
            MockURLProtocol.install { _ in (206, ["Content-Range": header], Data(repeating: 1, count: count)) }
            do { _ = try await client.read(file: file, range: ByteRange(lower: 0, upper: 9)); XCTFail("Expected body validation failure") }
            catch { XCTAssertEqual(error.localizedDescription, CinemaError.incompleteRange.localizedDescription) }
        }
    }
    func testPaginationAndSearchQuery() async throws {
        let client = makeClient()
        MockURLProtocol.install { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            if query.first(where: { $0.name == "pageToken" })?.value == "next" {
                return (200, [:], Data(#"{"files":[{"id":"two","name":"two.mp4","mimeType":"video/mp4"}]}"#.utf8))
            }
            XCTAssertTrue(query.first(where: { $0.name == "q" })!.value!.contains("'root' in parents"))
            return (200, [:], Data(#"{"files":[{"id":"one","name":"one.mkv","mimeType":"video/x-matroska"}],"nextPageToken":"next"}"#.utf8))
        }
        let files = try await client.allChildren(parentID: "root")
        XCTAssertEqual(files.map(\.id), ["one", "two"])
    }
    func test403ReasonIsPreservedWithoutErrorBody() async throws {
        let client = makeClient()
        MockURLProtocol.install { _ in (403, [:], Data(#"{"error":{"message":"private user info","errors":[{"reason":"downloadRestricted"}]}}"#.utf8)) }
        do { _ = try await client.allChildren(parentID: "root"); XCTFail("Expected permission error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("downloadRestricted")); XCTAssertFalse(error.localizedDescription.contains("private user info")) }
    }
    func testMemoryCacheDeduplicationAndVersionIsolation() async throws {
        let client = makeClient(); let source = MediaDataSource(drive: client)
        let lock = NSLock(); var requests = 0
        MockURLProtocol.install { _ in
            lock.lock(); requests += 1; lock.unlock()
            return (206, ["Content-Range": "bytes 0-9/100"], Data(repeating: 1, count: 10))
        }
        let range = try ByteRange(lower: 0, upper: 9)
        async let first = source.read(account: "a", file: file, range: range)
        async let second = source.read(account: "a", file: file, range: range)
        _ = try await (first, second)
        _ = try await source.read(account: "a", file: file, range: range)
        XCTAssertEqual(requests, 1)
        var changed = file; changed.modifiedTime = "two"
        _ = try await source.read(account: "a", file: changed, range: range)
        _ = try await source.read(account: "b", file: file, range: range)
        XCTAssertEqual(requests, 3)
        await source.clear()
        let usage = await source.usage(); XCTAssertEqual(usage, 0)
    }
}

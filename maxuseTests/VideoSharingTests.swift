import XCTest
import SwiftData
import SwiftUI
#if os(macOS)
@testable import maxuseMac
#else
@testable import maxuse
#endif

@MainActor final class VideoSharingTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    private func client() -> DriveClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SharedVideoFixtureProtocol.self]
        return DriveClient(tokens: SharedVideoTokens(), session: URLSession(configuration: config))
    }

    func testImportProbesWithViewerTokenAndPersistsResourceKeyWithoutAddingFolder() async throws {
        let app = AppModel()
        app.auth.signInForPreview(accountID: "viewer", name: "Viewer")
        let store = try container()
        app.sharedVideoInput = "drivecinema://watch?file=shared-video&resourcekey=link-key"
        var reads = 0
        SharedVideoFixtureProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer viewer-fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys"), "shared-video/link-key")
            if request.value(forHTTPHeaderField: "Range") != nil {
                reads += 1
                XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-99")
                return (206, ["Content-Range": "bytes 0-99/100"], Data(repeating: 1, count: 100))
            }
            return (200, [:], Data(#"{"id":"shared-video","name":"Shared Movie.mp4","mimeType":"video/mp4","size":"100","ownedByMe":false,"capabilities":{"canDownload":true}}"#.utf8))
        }
        let first = try await app.importSharedVideo(context: store.mainContext, using: client())
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(first.accountID, "viewer")
        XCTAssertEqual(first.driveFile?.resourceKey, "link-key")
        XCTAssertEqual(first.rootIDs, ["shared-links"])
        XCTAssertTrue(try store.mainContext.fetch(FetchDescriptor<LibraryRoot>()).isEmpty)
        first.position = 42; first.isFavorite = true
        let second = try await app.importSharedVideo(context: store.mainContext, using: client())
        XCTAssertEqual(first.key, second.key); XCTAssertEqual(second.position, 42); XCTAssertTrue(second.isFavorite)
        XCTAssertEqual(try store.mainContext.fetch(FetchDescriptor<IndexedFile>()).count, 1)
        // Later scans that omit resourceKey cannot break the imported link.
        var noKey = second.driveFile!; noKey.resourceKey = nil
        try second.update(noKey, rootID: "another-root")
        XCTAssertEqual(second.driveFile?.resourceKey, "link-key")
    }

    func testInaccessibleOrRestrictedVideoNeverEntersLibrary() async throws {
        let app = AppModel()
        app.auth.signInForPreview(accountID: "viewer", name: "Viewer")
        app.sharedVideoInput = "https://drive.google.com/file/d/shared-video/view"
        let store = try container()
        for response in [(404, Data()),
                         (200, Data(#"{"id":"shared-video","name":"Private.mp4","mimeType":"video/mp4","size":"100","capabilities":{"canDownload":false}}"#.utf8)),
                         (200, Data(#"{"id":"shared-video","name":"Folder","mimeType":"application/vnd.google-apps.folder"}"#.utf8))] {
            SharedVideoFixtureProtocol.handler = { _ in (response.0, [:], response.1) }
            do { _ = try await app.importSharedVideo(context: store.mainContext, using: client()); XCTFail("Must reject") } catch { }
            XCTAssertTrue(try store.mainContext.fetch(FetchDescriptor<IndexedFile>()).isEmpty)
        }
    }

    func testAccountChangeDuringProbeDoesNotSaveVideoToEitherLibrary() async throws {
        let app = AppModel()
        app.auth.signInForPreview(accountID: "viewer", name: "Viewer")
        app.sharedVideoInput = "drivecinema://watch?file=shared-video"
        let store = try container()
        let switched = expectation(description: "Account changed")
        SharedVideoFixtureProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "Range") != nil {
                Task { @MainActor in app.auth.signInForPreview(accountID: "another", name: "Another"); switched.fulfill() }
                Thread.sleep(forTimeInterval: 0.1)
                return (206, ["Content-Range": "bytes 0-99/100"], Data(repeating: 1, count: 100))
            }
            return (200, [:], Data(#"{"id":"shared-video","name":"Shared.mp4","mimeType":"video/mp4","size":"100"}"#.utf8))
        }
        do { _ = try await app.importSharedVideo(context: store.mainContext, using: client()); XCTFail("Must reject changed account") } catch { }
        await fulfillment(of: [switched], timeout: 2)
        XCTAssertTrue(try store.mainContext.fetch(FetchDescriptor<IndexedFile>()).isEmpty)
    }

    func testAppLinksRemainPendingBeforeDriveConnection() throws {
        let app = AppModel()
        app.handleURL(try XCTUnwrap(URL(string: "drivecinema://watch?file=shared-video&resourcekey=key")))
        XCTAssertTrue(app.showSharedVideoImport)
        XCTAssertEqual(try SharedDriveLink(app.sharedVideoInput).fileID, "shared-video")
        XCTAssertNil(app.auth.accountID)
        XCTAssertFalse(GoogleAuthService.contentScopes.contains(GoogleAuthService.driveSharingScope))
        let demo = AppModel(demo: true)
        demo.handleURL(try XCTUnwrap(URL(string: "drivecinema://watch?file=shared-video")))
        XCTAssertFalse(demo.showSharedVideoImport)
    }

    #if os(iOS)
    func testIncomingLinkWaitsForPlayerDismissal() throws {
        let app = AppModel()
        app.playingFile = try IndexedFile(accountID: "viewer", file: DriveFile(id: "current", name: "Current.mp4", mimeType: "video/mp4"), rootID: "root")
        app.handleURL(try XCTUnwrap(URL(string: "drivecinema://watch?file=next-video")))
        XCTAssertNil(app.playingFile)
        XCTAssertFalse(app.showSharedVideoImport)
        app.handleURL(try XCTUnwrap(URL(string: "drivecinema://watch?file=latest-video")))
        XCTAssertFalse(app.showSharedVideoImport)
        app.presentPendingSharedVideo()
        XCTAssertTrue(app.showSharedVideoImport)
        XCTAssertEqual(try SharedDriveLink(app.sharedVideoInput).fileID, "latest-video")
    }

    func testSharingFormsFitNarrowPhone() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let store = try container()
        let app = AppModel()
        app.sharedVideoInput = "drivecinema://watch?file=long-file-identifier&resourcekey=long-resource-key-identifier"
        for width in [CGFloat(320), 393] {
            let views = [AnyView(SharedVideoImportView()), AnyView(VideoSharingView(file: DriveFile(id: "video", name: "分享的影片.2026.1080p.mkv", mimeType: "video/x-matroska")))]
            for (index, view) in views.enumerated() {
                let host = UIHostingController(rootView: view.environmentObject(app).modelContainer(store).preferredColorScheme(.dark))
                window.rootViewController = host; window.frame = CGRect(x: 0, y: 0, width: width, height: 852)
                window.makeKeyAndVisible(); host.view.frame = window.bounds
                try await Task.sleep(nanoseconds: 300_000_000)
                let scroll = try XCTUnwrap(descendants(host.view).compactMap { $0 as? UIScrollView }.first)
                XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1)
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let attachment = XCTAttachment(image: image); attachment.name = "video-sharing-\(Int(width))-\(index)"; attachment.lifetime = .keepAlways; add(attachment)
                let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("TestSnapshots")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try image.pngData()?.write(to: directory.appendingPathComponent(attachment.name! + ".png"))
            }
        }
    }
    private func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
    #endif
}

private struct SharedVideoTokens: AccessTokenProvider {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String { "viewer-fixture" }
}
private final class SharedVideoFixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, headers, data) = Self.handler!(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

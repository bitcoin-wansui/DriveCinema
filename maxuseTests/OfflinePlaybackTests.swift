import XCTest
import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
@testable import maxuseMac
#else
import UIKit
@testable import maxuse
#endif

@MainActor final class OfflinePlaybackTests: XCTestCase {
    private func drive(file: DriveFile,data: Data) -> DriveClient {
        OfflineFixtureProtocol.install(file: file,data: data)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineFixtureProtocol.self]
        return DriveClient(tokens: OfflineFixtureTokens(),session: URLSession(configuration: config))
    }
    func testCachedMP4PlaysAndSeeksWithoutNetwork() async throws { try await playOffline("mp4") }
    func testCachedMKVPlaysAndSeeksWithoutNetwork() async throws { try await playOffline("mkv") }
    private func playOffline(_ ext: String) async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe",withExtension: ext))
        let data = try Data(contentsOf: fixture)
        let file = DriveFile(id: "offline-player",name: "probe."+ext,mimeType: "video/"+ext,size: String(data.count))
        let drive = drive(file: file,data: data)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = OfflineMediaCache(directory: directory)
        let model = OfflineDownloadModel(cache: first)
        model.start(account: "offline-user",file: file,drive: drive)
        try await wait { !model.status(account: "offline-user",file: file).running }
        XCTAssertTrue(model.status(account: "offline-user",file: file).complete)
        let requests = OfflineFixtureProtocol.requestCount
        OfflineFixtureProtocol.goOffline()
        let source = MediaDataSource(drive: drive,offline: OfflineMediaCache(directory: directory))
        let resolved = try await source.playbackFile(account: "offline-user",file: file)
        try await PlaybackReadProbe.verify(source: source,account: "offline-user",file: resolved)
        let stream = DriveMediaInputStream(source: source,account: "offline-user",file: resolved,buffering: .playback)
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0,y: 0,width: 320,height: 180))
        #if os(macOS)
        let window = NSWindow(contentRect: surface.frame,styleMask: [.titled],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false; window.contentView = surface; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController(); host.view = surface; window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        #endif
        engine.attach(surface)
        defer { engine.stop() }
        engine.open(stream,resume: 0)
        try await wait { engine.state == .playing && engine.videoSize.width > 0 && engine.duration > 0 }
        if ext == "mkv" { try await wait { engine.subtitleTracks.contains { $0.id != -1 } } }
        engine.seek(to: 3)
        try await wait { abs(engine.probeActualPosition-3) < 0.8 && engine.probeIsPlaying }
        XCTAssertNil(stream.streamError)
        XCTAssertEqual(OfflineFixtureProtocol.requestCount,requests,"Playback and seeking must make no network requests")
    }

    #if os(iOS)
    func testCacheSheetFitsPhoneWidthsAndShowsCompletedAndPendingEpisodes() async throws {
        let container = try ModelContainer(for: LibraryRoot.self,IndexedFile.self,MediaItem.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = OfflineMediaCache(directory: directory)
        let app = AppModel(offlineCache: cache)
        app.auth.signInForPreview(accountID: "offline-user",name: "测试")
        let data = Data(repeating: 42,count: 100)
        let media = DriveFile(id: "episode6",name: "JoJos.Bizarre.Adventure.S06E06.1080p.mkv",mimeType: "video/mkv",size: "100")
        let first = try IndexedFile(accountID: "offline-user",file: media,rootID: "root")
        let next = try IndexedFile(accountID: "offline-user",file: DriveFile(id: "episode7",name: "JoJos.Bizarre.Adventure.S06E07.1080p.mkv",mimeType: "video/mkv",size: "942419437"),rootID: "root")
        container.mainContext.insert(first); container.mainContext.insert(next)
        app.offlineDownloads.start(account: first.accountID,file: media,drive: drive(file: media,data: data))
        try await wait { !app.offlineDownloads.status(account: first.accountID,file: media).running }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: OfflineCacheView(files: [first,next],selectedKey: first.key,subtitles: [])
            .environmentObject(app).modelContainer(container))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // Allow the initial navigation/list presentation to finish before resizing the window.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        for width in [CGFloat(320),393] {
            window.frame = CGRect(x: 0,y: 0,width: width,height: 852); host.view.frame = window.bounds
            host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 400_000_000)
            func descendants(_ view: UIView) -> [UIView] { [view]+view.subviews.flatMap { descendants($0) } }
            for scroll in descendants(host.view).compactMap({ $0 as? UIScrollView }) {
                XCTAssertLessThanOrEqual(scroll.contentSize.width,width+1)
            }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds,afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: image); attachment.name = "Offline-cache-\(Int(width))"; attachment.lifetime = .keepAlways; add(attachment)
            let folder = FileManager.default.urls(for: .documentDirectory,in: .userDomainMask)[0].appendingPathComponent("TestSnapshots")
            try FileManager.default.createDirectory(at: folder,withIntermediateDirectories: true)
            try image.pngData()?.write(to: folder.appendingPathComponent("offline-cache-\(Int(width)).png"))
        }
    }
    #endif
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            if Date() > deadline { XCTFail("Offline fixture timed out"); throw CinemaError.invalidResponse }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

private struct OfflineFixtureTokens: AccessTokenProvider {
    func accessToken(forceRefresh: Bool,rejectedToken: String?) async throws -> String { "offline-fixture" }
}
private final class OfflineFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var file: DriveFile?
    private static var data = Data()
    private static var offline = false
    private static var count = 0
    static var requestCount: Int { lock.lock(); defer { lock.unlock() }; return count }
    static func install(file: DriveFile,data: Data) {
        lock.lock(); defer { lock.unlock() }; self.file = file; self.data = data; offline = false; count = 0
    }
    static func goOffline() { lock.lock(); offline = true; lock.unlock() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let file = Self.file, data = Self.data, offline = Self.offline; Self.count += 1; Self.lock.unlock()
        do {
            if offline { throw URLError(.notConnectedToInternet) }
            let body: Data, status: Int, headers: [String:String]
            if let header = request.value(forHTTPHeaderField: "Range") {
                let range = try ByteRange.parse(header,length: Int64(data.count))
                status = 206; headers = ["Content-Range":"bytes \(range.lower)-\(range.upper)/\(data.count)"]
                body = data.subdata(in: Int(range.lower)..<Int(range.upper+1))
            } else { status = 200; headers = [:]; body = try JSONEncoder().encode(file) }
            let response = HTTPURLResponse(url: request.url!,statusCode: status,httpVersion: "HTTP/1.1",headerFields: headers)!
            client?.urlProtocol(self,didReceive: response,cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self,didLoad: body); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError: error) }
    }
    override func stopLoading() { }
}

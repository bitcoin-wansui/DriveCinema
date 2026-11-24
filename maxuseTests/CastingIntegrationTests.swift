import XCTest
import SwiftUI
import SwiftData
#if os(macOS)
@testable import maxuseMac
#else
@testable import maxuse
#endif

@MainActor final class CastingIntegrationTests: XCTestCase {
    func testBundledVLCProvidesRendererDiscovery() {
        let names = CastingModel.rendererDiscoveryNames
        XCTAssertFalse(names.isEmpty, "The bundled VLC must provide renderer discovery: \(names)")
        #if os(iOS)
        XCTAssertTrue(names.allSatisfy { $0.lowercased().contains("bonjour") })
        #endif
    }

    func testLocalCastingSessionStreamsSelectedFileAndStops() async throws {
        guard let address = LocalNetworkAddress.available().first else { throw XCTSkip("No LAN IPv4 interface on this test host") }
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let model = CastingModel()
        let started = await model.startLAN(app: AppModel(), file: nil, localURL: fixture, address: address, resume: 2)
        XCTAssertTrue(started, model.error ?? "Casting session failed")
        let url = try XCTUnwrap(model.mediaURL)
        XCTAssertEqual(url.host, address)
        XCTAssertFalse(model.isRemote)
        var request = URLRequest(url: url); request.setValue("bytes=0-31", forHTTPHeaderField: "Range")
        let config = URLSessionConfiguration.ephemeral; config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        let (bytes, response) = try await session.data(for: request)
        XCTAssertEqual(bytes, try Data(contentsOf: fixture).prefix(32))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        await model.stopAndWait()
        XCTAssertNil(model.mediaURL); XCTAssertNil(model.pageURL); XCTAssertFalse(model.hasSession)
        do { _ = try await session.data(for: request); XCTFail("A closed casting session must reject old URLs") } catch { }
    }

    func testStoppingDuringInitialDLNASeekCannotResurrectSession() async throws {
        guard let address = LocalNetworkAddress.available().first else { throw XCTSkip("No LAN IPv4 interface") }
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [DelayedDLNAProtocol.self]
        let model = CastingModel(dlna: DLNAClient(session: URLSession(configuration: config)))
        let seekStarted = expectation(description: "Initial resume is in flight")
        let gate = DLNAReplyGate()
        DelayedDLNAProtocol.handler = { request, reply in
            if request.value(forHTTPHeaderField: "SOAPAction")?.contains("#Seek") == true {
                gate.hold(reply); seekStarted.fulfill()
            } else { reply() }
        }
        let target = DLNADevice(name: "Fixture TV", controlURL: URL(string: "http://192.168.1.20/control")!, serviceType: "urn:schemas-upnp-org:service:AVTransport:1")
        let work = Task { await model.castDLNA(target, app: AppModel(), file: nil, localURL: fixture, address: address, resume: 3) }
        await fulfillment(of: [seekStarted], timeout: 3)
        model.stop()
        gate.release()
        let started = await work.value
        XCTAssertFalse(started)
        XCTAssertFalse(model.isRemote); XCTAssertFalse(model.hasSession); XCTAssertFalse(model.busy)
        await model.stopAndWait()
    }

    func testLatePauseCannotChangeStoppedSessionAndRestartWaitsForStop() async throws {
        guard let address = LocalNetworkAddress.available().first else { throw XCTSkip("No LAN IPv4 interface") }
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [DelayedDLNAProtocol.self]
        let model = CastingModel(dlna: DLNAClient(session: URLSession(configuration: config)))
        let pauseStarted = expectation(description: "Pause in flight")
        let stopStarted = expectation(description: "Stop follows pause")
        let prematureLoad = expectation(description: "New load must wait for old Stop response"); prematureLoad.isInverted = true
        let pauseGate = DLNAReplyGate(); let stopGate = DLNAReplyGate()
        let counter = DLNALoadCounter()
        DelayedDLNAProtocol.handler = { request, reply in
            let action = request.value(forHTTPHeaderField: "SOAPAction") ?? ""
            if action.contains("#Pause") { pauseGate.hold(reply); pauseStarted.fulfill() }
            else if action.contains("#Stop") { stopGate.hold(reply); stopStarted.fulfill() }
            else {
                if action.contains("#SetAVTransportURI"), counter.next() > 1, !stopGate.wasReleased { prematureLoad.fulfill() }
                reply()
            }
        }
        let target = DLNADevice(name: "Fixture TV", controlURL: URL(string: "http://192.168.1.20/control")!, serviceType: "urn:schemas-upnp-org:service:AVTransport:1")
        let started = await model.castDLNA(target, app: AppModel(), file: nil, localURL: fixture, address: address, resume: 0)
        XCTAssertTrue(started)
        let pause = Task { await model.toggle() }
        await fulfillment(of: [pauseStarted], timeout: 3)
        model.stop()
        pauseGate.release()
        await pause.value
        XCTAssertFalse(model.paused)
        await fulfillment(of: [stopStarted], timeout: 3)
        let replacement = Task { await model.castDLNA(target, app: AppModel(), file: nil, localURL: fixture, address: address, resume: 0) }
        await fulfillment(of: [prematureLoad], timeout: 0.2)
        stopGate.release()
        let restarted = await replacement.value
        XCTAssertTrue(restarted)
        XCTAssertFalse(model.paused)
        DelayedDLNAProtocol.handler = { _, reply in reply() }
        await model.stopAndWait()
    }

    #if os(iOS)
    func testCastingControlsFitNarrowPhone() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        for width in [CGFloat(320), 393] {
            let view = CastingView(casting: CastingModel(), file: nil, localURL: nil, position: 0, onRemoteStarted: {}, onReturnToLocal: { _ in })
            let host = UIHostingController(rootView: view.environmentObject(AppModel()).modelContainer(container).preferredColorScheme(.dark))
            window.rootViewController = host; window.frame = CGRect(x: 0, y: 0, width: width, height: 852)
            window.makeKeyAndVisible(); host.view.frame = window.bounds
            try await Task.sleep(nanoseconds: 300_000_000)
            let scroll = try XCTUnwrap(descendants(host.view).compactMap { $0 as? UIScrollView }.first)
            XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1)
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: image); attachment.name = "casting-\(Int(width))"; attachment.lifetime = .keepAlways; add(attachment)
            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("TestSnapshots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try image.pngData()?.write(to: folder.appendingPathComponent("casting-\(Int(width)).png"))
        }
    }
    private func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
    #endif
}

private final class DLNAReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: (() -> Void)?
    private var released = false
    var wasReleased: Bool { lock.lock(); defer { lock.unlock() }; return released }
    func hold(_ callback: @escaping () -> Void) {
        lock.lock()
        if released { lock.unlock(); callback() }
        else { reply = callback; lock.unlock() }
    }
    func release() {
        lock.lock(); released = true; let callback = reply; reply = nil; lock.unlock()
        callback?()
    }
}
private final class DLNALoadCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
}
private final class DelayedDLNAProtocol: URLProtocol {
    static var handler: ((URLRequest, @escaping () -> Void) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.handler?(request) { [self] in
            let data = Data("<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body/></s:Envelope>".utf8)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { }
}

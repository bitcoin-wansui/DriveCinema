import XCTest
import SwiftUI
import SwiftData
import Vision
@testable import maxuse

@MainActor final class PosterMatchingLayoutTests: XCTestCase {
    func testSearchKeepsSheetOpenAndShowsEmptyOrErrorFeedback() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let file = try IndexedFile(accountID: "search-fixture", file: DriveFile(
            id: "search-fixture", name: "[ANi] FX 戰士久留美 - 02 [1080P].mkv", mimeType: "video/x-matroska"), rootID: "root")
        // Simulate a previously indexed filename so reopening the form must reparse it.
        file.title = "ANi] FX 戰士久留美 - 02"; file.season = nil; file.episode = nil
        container.mainContext.insert(file)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        for status in [200, 401] {
            let requested = expectation(description: "Search request \(status)")
            SearchFixtureProtocol.handler = { request in
                if request.url?.host == "torrentclaw.com" {
                    return 200
                }
                XCTAssertEqual(request.url?.path, "/3/search/tv")
                XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "query" }?.value, "FX 戰士久留美")
                requested.fulfill()
                return status
            }
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SearchFixtureProtocol.self]
            let session = URLSession(configuration: config)
            let app = AppModel(tmdb: TMDBClient(session: session), episodeUpdates: EpisodeUpdateModel(session: session))
            let host = UIHostingController(rootView: MatchingSheetFixture(file: file)
                .environmentObject(app).modelContainer(container).preferredColorScheme(.light))
            window.rootViewController = host; window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.makeKeyAndVisible()
            try await Task.sleep(nanoseconds: 500_000_000)
            let sheet = try XCTUnwrap(host.presentedViewController)
            let field = try XCTUnwrap(descendants(sheet.view).compactMap { $0 as? UITextField }.first)
            XCTAssertEqual(field.text, "FX 戰士久留美")
            XCTAssertTrue(field.becomeFirstResponder())
            try await Task.sleep(nanoseconds: 200_000_000)
            field.sendActions(for: .editingDidEndOnExit)
            _ = field.delegate?.textFieldShouldReturn?(field)
            await fulfillment(of: [requested], timeout: 3)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertTrue(host.presentedViewController === sheet)
            let snapshot = capture(window, name: "tmdb-search-\(status)")
            let expected = status == 200 ? "没有找到匹配结果" : "401"
            let labels = accessibleLabels(sheet.view)
            let visibleTexts = labels.contains { $0.contains(expected) } ? labels : labels + recognizedTexts(in: snapshot)
            XCTAssertTrue(visibleTexts.contains { $0.contains(expected) }, visibleTexts.joined(separator: " | "))
            host.dismiss(animated: false)
        }
    }

    func testSettingsAndSingleMatchFitNarrowPhone() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let file = try IndexedFile(accountID: "poster-layout-fixture", file: DriveFile(
            id: "poster-layout-fixture", name: "沙丘.Dune.2021.1080p.mkv", mimeType: "video/x-matroska"), rootID: "root")
        container.mainContext.insert(file)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        for width in [CGFloat(393), 320] {
            let settings = UIHostingController(rootView: NavigationStack { SettingsView() }
                .environmentObject(AppModel()).modelContainer(container).preferredColorScheme(.light))
            window.rootViewController = settings
            window.frame = CGRect(x: 0, y: 0, width: width, height: 852)
            window.makeKeyAndVisible()
            settings.view.frame = window.bounds
            try await Task.sleep(nanoseconds: 300_000_000)
            let scroll = try XCTUnwrap(descendants(settings.view).compactMap { $0 as? UIScrollView }.first)
            XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1)
            scroll.setContentOffset(CGPoint(x: 0, y: 720), animated: false)
            try await Task.sleep(nanoseconds: 150_000_000)
            capture(window, name: "settings-\(Int(width))")

            let matching = UIHostingController(rootView: MetadataMatchView(files: [file])
                .environmentObject(AppModel()).modelContainer(container).preferredColorScheme(.light))
            window.rootViewController = matching
            matching.view.frame = window.bounds
            try await Task.sleep(nanoseconds: 300_000_000)
            let matchingScroll = try XCTUnwrap(descendants(matching.view).compactMap { $0 as? UIScrollView }.first)
            XCTAssertLessThanOrEqual(matchingScroll.contentSize.width, width + 1)
            capture(window, name: "single-match-\(Int(width))")
        }
    }

    private func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
    private func accessibleLabels(_ view: UIView) -> [String] {
        accessibleElements(view).compactMap(\.accessibilityLabel)
    }
    private func accessibleElements(_ view: UIView) -> [NSObject] {
        var elements: [NSObject] = []
        var visited: Set<ObjectIdentifier> = []
        func collect(_ element: NSObject, depth: Int) {
            guard depth < 12, visited.insert(ObjectIdentifier(element)).inserted else { return }
            elements.append(element)
            if let children = element.accessibilityElements as? [NSObject] {
                for child in children { collect(child, depth: depth + 1) }
            }
            let count = element.accessibilityElementCount()
            if count > 0 && count < 500 {
                for index in 0..<count {
                    if let child = element.accessibilityElement(at: index) as? NSObject { collect(child, depth: depth + 1) }
                }
            }
        }
        for child in [view] + descendants(view) { collect(child, depth: 0) }
        return elements
    }
    private func recognizedTexts(in image: UIImage) -> [String] {
        guard let cgImage = image.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage)
        try? handler.perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }
    @discardableResult
    private func capture(_ window: UIWindow, name: String) -> UIImage {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("TestSnapshots")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.pngData()?.write(to: folder.appendingPathComponent(name + ".png"))
        return image
    }
}

private struct MatchingSheetFixture: View {
    let file: IndexedFile
    @State private var matching = true
    var body: some View {
        Text("Details fixture").sheet(isPresented: $matching) { MetadataMatchView(files: [file], tmdbToken: { "search-fixture" }) }
    }
}

private final class SearchFixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) -> Int)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status = Self.handler?(request) ?? 500
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"results":[]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

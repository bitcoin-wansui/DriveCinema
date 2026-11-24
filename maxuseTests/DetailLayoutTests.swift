import XCTest
import SwiftUI
import SwiftData
@testable import maxuse

@MainActor final class DetailLayoutTests: XCTestCase {
    func testDetailKeepsSystemBackButtonAndPopGesture() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let file = try IndexedFile(accountID: "navigation-test", file: DriveFile(id: "nav", name: "Test.mp4", mimeType: "video/mp4"), rootID: "root")
        container.mainContext.insert(file)
        let entry = LibraryEntry(id: "navigation-test", files: [file], metadata: nil)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: DetailNavigationFixture(entry: entry)
            .environmentObject(AppModel()).modelContainer(container))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 500_000_000)
        let navigation = try XCTUnwrap(controllers(host).compactMap { $0 as? UINavigationController }.first)
        XCTAssertEqual(navigation.viewControllers.count, 2)
        XCTAssertFalse(try XCTUnwrap(navigation.topViewController).navigationItem.hidesBackButton)
        XCTAssertTrue(try XCTUnwrap(navigation.interactivePopGestureRecognizer).isEnabled)
    }

    private func controllers(_ controller: UIViewController) -> [UIViewController] {
        [controller] + controller.children.flatMap { controllers($0) }
    }
    func testDetailFitsPhoneWidthWithLongText() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let file = DriveFile(id: "layout-fixture", name: "Layout.Test.S06E01.Very.Long.Filename.1080p.mkv",
                             mimeType: "video/x-matroska", size: "1024", videoMediaMetadata: .init(width: 1920, height: 1080, durationMillis: "2880000"))
        let indexed = try IndexedFile(accountID: "layout-fixture", file: file, rootID: "test-root")
        container.mainContext.insert(indexed)
        try container.mainContext.save()
        // Regression coverage for the reported Array<String> warning; preserve membership on save/fetch.
        let fetched = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<IndexedFile>()).first)
        XCTAssertEqual(fetched.rootIDs, ["test-root"])
        let metadata = MediaMetadata(id: 1, kind: .tv, title: "详情布局测试 · 一个很长的中文标题",
            overview: String(repeating: "这是一段用于检查手机宽度约束、换行和安全区的测试文字。", count: 12),
            year: "2012", genres: ["动画", "动作冒险", "Sci-Fi & Fantasy"], rating: 8.5, certification: "美国 TV-MA",
            cast: (0..<8).map { .init(id: String($0), name: "测试演员名字\($0)", role: "A Long Character Name (voice)", profilePath: nil) }, fetchedAt: .now)
        let entry = LibraryEntry(id: "layout-fixture", files: [indexed], metadata: metadata)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let view = NavigationStack { MediaDetailView(entry: entry) }
            .environmentObject(AppModel()).modelContainer(container).preferredColorScheme(.light)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for width in [CGFloat(393), 320, 760, 1024, 393] {
            window.frame = CGRect(x: 0, y: 0, width: width, height: 852)
            host.view.frame = window.bounds
            host.view.setNeedsLayout(); host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 300_000_000)
            let scrolls = descendants(host.view).compactMap { $0 as? UIScrollView }
            let vertical = try XCTUnwrap(scrolls.first { $0.contentSize.height > $0.bounds.height })
            XCTAssertLessThanOrEqual(vertical.contentSize.width, width + 1)
            vertical.setContentOffset(CGPoint(x: 0, y: -vertical.adjustedContentInset.top), animated: false)
            capture(window: window, width: width, suffix: "top")
            vertical.setContentOffset(CGPoint(x: 0, y: max(0, vertical.contentSize.height - vertical.bounds.height + vertical.adjustedContentInset.bottom)), animated: false)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertLessThanOrEqual(vertical.contentSize.width, width + 1)
            capture(window: window, width: width, suffix: "bottom")
        }
    }

    func testFileInfoSheetFitsPhoneWidthWithInlineHeader() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let file = DriveFile(id: "info-fixture", name: "Very.Long.Movie.Title.For.FileInfo.2026.2160p.WEB-DL.mkv",
                             mimeType: "video/x-matroska", size: "4294967296")
        let indexed = try IndexedFile(accountID: "info-fixture", file: file, rootID: "root")
        container.mainContext.insert(indexed)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        for width in [CGFloat(320), 393] {
            let host = UIHostingController(rootView: FileInfoView(file: indexed).preferredColorScheme(.dark))
            window.rootViewController = host
            window.frame = CGRect(x: 0, y: 0, width: width, height: 852)
            window.makeKeyAndVisible()
            host.view.frame = window.bounds
            try await Task.sleep(nanoseconds: 300_000_000)
            let scroll = try XCTUnwrap(descendants(host.view).compactMap { $0 as? UIScrollView }.first)
            XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1)
            let nav = try XCTUnwrap(controllers(host).compactMap { $0 as? UINavigationController }.first)
            XCTAssertEqual(nav.topViewController?.navigationItem.largeTitleDisplayMode, .never)
        }
    }

    private func capture(window: UIWindow, width: CGFloat, suffix: String) {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: image)
            attachment.name = "Detail-layout-\(Int(width))-\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("TestSnapshots")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? image.pngData()?.write(to: folder.appendingPathComponent("detail-\(Int(width))-\(suffix).png"))
    }

    private func descendants(_ view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}

private struct DetailNavigationFixture: View {
    let entry: LibraryEntry
    @State private var path = [1]
    var body: some View {
        NavigationStack(path: $path) {
            Text("影视库").navigationDestination(for: Int.self) { _ in MediaDetailView(entry: entry) }
        }
    }
}

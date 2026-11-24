import XCTest
import SwiftUI
import SwiftData
@testable import maxuse

@MainActor final class CloudDownloadLayoutTests: XCTestCase {
    func testCloudDownloadAndConfigurationFitNarrowPhone() async throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        for width in [CGFloat(393), 320] {
            let views = [AnyView(TransmissionView()), AnyView(TransmissionConfigurationView()), AnyView(AddCloudDownloadView(downloads: CloudDownloadModel()))]
            for (index, view) in views.enumerated() {
                let host = UIHostingController(rootView: NavigationStack { view }
                    .environmentObject(AppModel()).modelContainer(container).preferredColorScheme(.dark))
                window.rootViewController = host; window.frame = CGRect(x: 0, y: 0, width: width, height: 852)
                window.makeKeyAndVisible(); host.view.frame = window.bounds
                try await Task.sleep(nanoseconds: 300_000_000)
                let scroll = try XCTUnwrap(descendants(host.view).compactMap { $0 as? UIScrollView }.first)
                XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1)
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let name = "cloud-download-\(Int(width))-\(index)"
                let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
                let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("TestSnapshots")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? image.pngData()?.write(to: folder.appendingPathComponent(name + ".png"))
            }
        }
    }
    private func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
}

#if os(iOS)
import XCTest
import SwiftUI
import SwiftData
@testable import maxuse

/// Renders every main screen with a fixture library into `.build/shots/latest` for visual review.
@MainActor final class ScreenshotTourTests: XCTestCase {
    private let account = "screenshot-fixture"
    private var output: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/shots/latest")
    }

    func testCaptureScreens() async throws {
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let entries = try seed(container.mainContext)
        let app = AppModel()
        app.auth.signInForPreview(accountID: account, name: "Yang")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        defer { window.isHidden = true }

        var tabs = [(0, "library"), (1, "files")]
        tabs += [(2, "downloads"), (3, "browse")]
        for (tab, name) in tabs {
            app.tab = tab
            let host = UIHostingController(rootView: ContentView().environmentObject(app).modelContainer(container))
            window.rootViewController = host; window.makeKeyAndVisible()
            try await Task.sleep(nanoseconds: tab == 0 ? 4_000_000_000 : 1_000_000_000)
            capture(window, name: "\(name)-1")
            let scroll = verticalScroll(host.view)
            if let scroll {
                for page in 2...3 {
                    let maximum = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                    let previous = scroll.contentOffset.y
                    let offset = min(CGFloat(page - 1) * 700 - scroll.adjustedContentInset.top, maximum)
                    guard offset > previous + 1 else { break }
                    scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                    capture(window, name: "\(name)-\(page)")
                }
            }
        }

        let settings = UIHostingController(rootView: NavigationStack { SettingsView() }.environmentObject(app).modelContainer(container))
        window.rootViewController = settings; window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        capture(window, name: "settings-1")

        let cards = UIHostingController(rootView: NavigationStack { DownloadCardsFixture() }
            .environmentObject(app).modelContainer(container))
        window.rootViewController = cards; window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        capture(window, name: "downloads-cards")

        let grid = UIHostingController(rootView: NavigationStack { LibraryView(collection: 4) }
            .environmentObject(app).modelContainer(container).preferredColorScheme(.dark))
        window.rootViewController = grid; window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        capture(window, name: "grid-1")

        for (entry, name) in [(entries.movie, "detail-movie"), (entries.series, "detail-series")] {
            let host = UIHostingController(rootView: NavigationStack { MediaDetailView(entry: entry) }
                .environmentObject(app).modelContainer(container).preferredColorScheme(.dark))
            window.rootViewController = host; window.makeKeyAndVisible()
            try await Task.sleep(nanoseconds: 4_000_000_000)
            capture(window, name: "\(name)-1")
            if let scroll = verticalScroll(host.view) {
                scroll.setContentOffset(CGPoint(x: 0, y: 700 - scroll.adjustedContentInset.top), animated: false)
                try await Task.sleep(nanoseconds: 2_000_000_000)
                capture(window, name: "\(name)-2")
            }
        }
    }

    private struct Fixtures { let movie: LibraryEntry; let series: LibraryEntry }

    private func seed(_ context: ModelContext) throws -> Fixtures {
        let root = LibraryRoot(accountID: account, folderID: "root", name: "我的云端硬盘")
        root.lastScannedAt = .now
        context.insert(root)
        let films: [(Int, MediaKind, String, String, String, String, String, [String], Double, String)] = [
            (438631, .movie, "沙丘", "2021", "/6hsJknqlPceFxExOe87z5VGgNG9.jpg", "/zRKQW58MBEY078AxkHxEJzUskCl.jpg", "Dune.2021.2160p.mkv", ["科幻", "冒险"], 7.8, "PG-13"),
            (693134, .movie, "沙丘2", "2024", "/9uaCR4HEZqxUqgORq0uZqTNm43G.jpg", "/eZ239CUp1d6OryZEBPnO2n87gMG.jpg", "Dune.Part.Two.2024.2160p.mkv", ["科幻", "冒险"], 8.1, "PG-13"),
            (872585, .movie, "奥本海默", "2023", "/cUi3EOIxMZWfvRzbKGQryv1fCUK.jpg", "/neeNHeXjMF5fXoCJRsOmkNGC7q.jpg", "Oppenheimer.2023.1080p.mkv", ["剧情", "历史"], 8.1, "R"),
            (157336, .movie, "星际穿越", "2014", "/spQm5r317XPNHK1941ChWmqzkZs.jpg", "/8sNiAPPYU14PUepFNeSNGUTiHW.jpg", "Interstellar.2014.1080p.mkv", ["冒险", "剧情", "科幻"], 8.4, "PG-13"),
            (94997, .tv, "权力的游戏前传：龙族", "2022", "/w5iFwPk6h9fv3zxLN2QkxVEVyBw.jpg", "/577eXC8wFQT0eUrJcgznSiFPRmk.jpg", "House.of.the.Dragon", ["剧情", "奇幻"], 8.4, "TV-MA"),
            (1399, .tv, "权力的游戏", "2011", "/38mXOIoDceMzlcbuNClVnVYvSiY.jpg", "/zZqpAXxVSBtxV9qPBcscfXBcL2w.jpg", "Game.of.Thrones", ["剧情", "奇幻"], 8.5, "TV-MA"),
            (100088, .tv, "最后生还者", "2023", "/ydyTjqxZsPlcFSTBNY2INYrmEvk.jpg", "/lY2DhbA7Hy44fAKddr06UrXWWaQ.jpg", "The.Last.of.Us", ["剧情"], 8.6, "TV-MA"),
            (66732, .tv, "怪奇物语", "2016", "/AgXfcxQzD2lHTW8r0JmyEUHW3Nh.jpg", "/9P4IIMYY3HifqeruZq0ZZ9g7YUi.jpg", "Stranger.Things", ["剧情", "悬疑", "科幻"], 8.6, "TV-14"),
        ]
        var all: [IndexedFile] = []
        var items: [MediaItem] = []
        for (index, film) in films.enumerated() {
            let (id, kind, title, year, poster, backdrop, name, genres, rating, certification) = film
            let metadata = MediaMetadata(id: id, kind: kind, title: title,
                overview: "\(title)讲述了一段跨越时间与命运的旅程。主角在动荡的世界中做出抉择，身边的人和他自己都将因此改变。",
                year: year, posterPath: poster, backdropPath: backdrop, logoPath: id == 438631 ? "/6C3HR9TNssagEt0Po7rfp9AzBKw.png" : nil,
                runtime: kind == .movie ? 155 : 55, genres: genres, rating: rating, certification: certification,
                cast: (0..<6).map { .init(id: "\(id)-\($0)", name: "演员 \($0 + 1)", role: "角色 \($0 + 1)", profilePath: nil) },
                trailer: nil, fetchedAt: .now)
            let item = try MediaItem(accountID: account, metadata: metadata)
            context.insert(item); items.append(item)
            let names = kind == .movie ? [name] : (1...6).map { String(format: "\(name).S01E%02d.1080p.mkv", $0) }
            for (offset, fileName) in names.enumerated() {
                let drive = DriveFile(id: "\(id)-\(offset)", name: fileName, mimeType: "video/x-matroska", size: "4294967296",
                                      videoMediaMetadata: .init(width: 3840, height: 2160, durationMillis: "9300000"))
                let file = try IndexedFile(accountID: account, file: drive, rootID: "root")
                file.metadataKey = item.key; file.matchLocked = true
                file.discoveredAt = Date(timeIntervalSinceNow: -Double(index * 3600 + offset))
                if index == 1 || (index == 4 && offset == 2) || (index == 6 && offset == 0) {
                    file.duration = 9300; file.position = Double(1200 + index * 600); file.progressUpdatedAt = Date(timeIntervalSinceNow: -Double(index * 60))
                }
                if index == 3 || index == 5 { file.isFavorite = true }
                context.insert(file); all.append(file)
            }
        }
        try context.save()
        let entries = LibraryEntry.group(files: all, items: items)
        return Fixtures(movie: try XCTUnwrap(entries.first { $0.title == "沙丘" }),
                        series: try XCTUnwrap(entries.first { $0.title == "权力的游戏前传：龙族" }))
    }

    private func verticalScroll(_ view: UIView) -> UIScrollView? {
        descendants(view).compactMap { $0 as? UIScrollView }
            .filter { $0.contentSize.height > $0.bounds.height + 1 && $0.bounds.width > 300 }
            .max { $0.contentSize.height < $1.contentSize.height }
    }
    private func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
    private func capture(_ window: UIWindow, name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try? image.pngData()?.write(to: output.appendingPathComponent(name + ".png"))
    }
}
private struct DownloadCardsFixture: View {
    private static func job(_ name: String, _ state: String, total: Int64, downloaded: Int64, uploaded: Int64, cleaned: Bool = false, error: String? = nil) -> CloudDownloadJob {
        let json: [String: Any?] = ["id": UUID().uuidString, "name": name, "state": state, "pendingAction": nil, "totalBytes": total,
            "downloadedBytes": downloaded, "uploadedBytes": uploaded, "downloadProgress": Double(downloaded) / Double(total),
            "uploadProgress": Double(uploaded) / Double(total), "error": error, "driveFolderID": state == "uploaded" ? "folder" : nil,
            "cleanupAt": nil, "completedAt": nil, "localCleaned": cleaned]
        let data = try! JSONSerialization.data(withJSONObject: json.mapValues { $0 ?? NSNull() })
        return try! JSONDecoder().decode(CloudDownloadJob.self, from: data)
    }
    private let jobs: [(CloudDownloadJob, Int64?)] = [
        (job("沙丘2.Dune.Part.Two.2024.2160p.WEB-DL.H265.mkv", "downloading", total: 3_800_000_000, downloaded: 1_420_000_000, uploaded: 0), 12_400_000),
        (job("[ANi] FX 戰士久留美 - 03 [1080P][Baha][WEB-DL][AAC AVC][CHT].mp4", "uploading", total: 410_344_879, downloaded: 410_344_879, uploaded: 250_000_000), 6_100_000),
        (job("蜘蛛侠：崭新之日.2026.HD1080P.AAC.H264.CHS-ENG.BTSJ6", "uploaded", total: 2_400_000_000, downloaded: 2_400_000_000, uploaded: 2_400_000_000), nil),
        (job("[ANi] FX 戰士久留美 - 02 [1080P][Baha][WEB-DL][AAC AVC][CHT].mp4", "uploaded", total: 410_344_879, downloaded: 410_344_879, uploaded: 410_344_879, cleaned: true), nil),
        (job("Some.Show.S01E01.1080p.mkv", "failed", total: 900_000_000, downloaded: 300_000_000, uploaded: 0, error: "Transmission 报告下载错误，请检查后重试。"), nil),
    ]
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) { ForEach(jobs, id: \.0.id) { DownloadJobCard(job: $0.0, rate: $0.1) } }.padding(.horizontal, 16)
        }.background(CinemaTheme.canvas).navigationTitle("云端下载").preferredColorScheme(.dark)
    }
}
#endif

import SwiftUI
import SwiftData

/// A public, offline sample library. It never signs in or reads the user's Drive.
enum DemoLibrary {
    static let account = "drivecinema-public-demo"
    static let titles = ["光的旅程", "流动的边界", "无垠", "日落之后", "微观宇宙", "漫游"]
    static var videoURL: URL? { Bundle.main.url(forResource: "LightJourney", withExtension: "mp4") }
    static let subtitle = "1\n00:00:00,000 --> 00:00:06,000\nDriveCinema · 原创抽象影像\n\n2\n00:00:06,000 --> 00:00:12,000\n免登录体验 · 本机演示\n"
    static func metadata(index: Int, kind: MediaKind? = nil) -> MediaMetadata {
        let index = min(max(0, index), titles.count - 1)
        return MediaMetadata(id: index + 1, kind: kind ?? (index >= 4 ? .tv : .movie), title: titles[index],
            overview: "DriveCinema 原创抽象影像示例。所有条目播放同一段内置的 12 秒原创片段。文件、资料匹配、共享权限、下载上传及同步均在本机模拟，可实际操作；不访问 Google Drive，不提供商业影视资源。退出体验后清除本次数据。",
            year: "2026", posterPath: "demo:\(index)", backdropPath: "demo:\(index)",
            genres: ["原创示例", "抽象影像"], cast: [], fetchedAt: .now)
    }
    static var driveFiles: [DriveFile] {
        let size = videoURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
        var files = [DriveFile(id: "demo-movies", name: "电影", mimeType: "application/vnd.google-apps.folder", parents: ["root"]),
                     DriveFile(id: "demo-series", name: "电视剧", mimeType: "application/vnd.google-apps.folder", parents: ["root"]),
                     DriveFile(id: "demo-downloads", name: "演示下载", mimeType: "application/vnd.google-apps.folder", parents: ["root"])]
        for (index, title) in titles.enumerated() {
            let series = index >= 4
            for episode in 1...(series ? 3 : 1) {
                let name = title + (series ? String(format: ".S01E%02d", episode) : ".2026") + ".mp4"
                files.append(DriveFile(id: "demo-\(index)-\(episode)", name: name, mimeType: "video/mp4", size: String(size),
                    parents: [series ? "demo-series" : "demo-movies"],
                    capabilities: .init(canDownload: true, canShare: true),
                    videoMediaMetadata: .init(width: 960, height: 540, durationMillis: "12000"), ownedByMe: true))
            }
        }
        files.append(DriveFile(id: "demo-subtitle", name: "光的旅程.2026.srt", mimeType: "application/x-subrip",
                               size: String(subtitle.utf8.count), parents: ["demo-movies"]))
        return files
    }
    static func playbackURL(for file: IndexedFile) -> URL? {
        guard file.accountID == account else { return nil }
        return videoURL
    }
    @MainActor static func container() throws -> ModelContainer {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        for index in titles.indices {
            let series = index >= 4
            let metadata = metadata(index: index)
            let item = try MediaItem(accountID: account, metadata: metadata)
            context.insert(item)
            for episode in 1...(series ? 3 : 1) {
                let drive = driveFiles.first { $0.id == "demo-\(index)-\(episode)" }!
                let file = try IndexedFile(accountID: account, file: drive, rootID: "demo")
                file.metadataKey = item.key; file.matchLocked = true; file.duration = 12
                file.discoveredAt = Date(timeIntervalSince1970: 1_790_000_000 - Double(index * 60 + episode))
                context.insert(file)
            }
        }
        try context.save()
        return container
    }
}

struct DemoArtwork: View {
    let index: Int
    private var colors: [Color] {
        let palettes: [[Color]] = [[.purple, .pink, .orange], [.teal, .cyan, .blue], [.indigo, .purple, .blue],
                                  [.orange, .red, .purple], [.blue, .mint, .teal], [.pink, .purple, .indigo]]
        return palettes[abs(index) % palettes.count]
    }
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                Canvas { context, size in
                    for layer in 0..<8 {
                        var path = Path()
                        let y = size.height * (0.23 + Double(layer) * 0.10)
                        path.move(to: CGPoint(x: -20, y: y))
                        path.addCurve(to: CGPoint(x: size.width + 20, y: y + size.height * 0.15),
                            control1: CGPoint(x: size.width * 0.28, y: y - size.height * 0.3),
                            control2: CGPoint(x: size.width * 0.67, y: y + size.height * 0.3))
                        path.addLine(to: CGPoint(x: size.width + 20, y: size.height + 20))
                        path.addLine(to: CGPoint(x: -20, y: size.height + 20)); path.closeSubpath()
                        context.fill(path, with: .color(.black.opacity(0.06 + Double(layer) * 0.018)))
                    }
                    let diameter = min(size.width, size.height) * 0.30
                    context.fill(Path(ellipseIn: CGRect(x: size.width * 0.58, y: size.height * 0.15,
                        width: diameter, height: diameter)), with: .color(.white.opacity(0.28)))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(geometry.size.height > 350 ? "" : "DRIVECINEMA ORIGINAL").font(.system(size: 10, weight: .medium, design: .monospaced)).tracking(2)
                    Spacer()
                    Text(geometry.size.height > 350 ? "" : DemoLibrary.titles[abs(index) % DemoLibrary.titles.count])
                        .font(.system(size: min(geometry.size.width * 0.12, 46), weight: .light)).tracking(4)
                    Text("原创示例 · 2026").font(.caption).foregroundStyle(.white.opacity(0.7))
                }.padding(max(14, geometry.size.width * 0.07)).foregroundStyle(.white)
            }.clipped()
        }
    }
}

struct DemoExperienceView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var app = AppModel(demo: true)
    @State private var container: ModelContainer?
    @State private var error: String?
    var body: some View {
        Group {
            if let container {
                ContentView()
                        .safeAreaInset(edge: .bottom) {
                            HStack {
                                Text("免登录体验 · 云端操作为本机模拟").font(.caption)
                                Spacer()
                                Button("结束体验") { dismiss() }.font(.subheadline.weight(.medium))
                            }.padding().background(.ultraThinMaterial)
                        }
                .environmentObject(app).modelContainer(container)
                .defaultAppStorage(app.preferences)
            } else if let error {
                VStack(spacing: 16) {
                    ContentUnavailableView("示例暂时无法打开", systemImage: "film", description: Text(error))
                    Button("关闭") { dismiss() }
                }
            } else { ProgressView() }
        }
        .preferredColorScheme(.dark).tint(CinemaTheme.orange)
        .task { if container == nil { do { container = try DemoLibrary.container() } catch { self.error = error.localizedDescription } } }
    }
}

extension View {
    @ViewBuilder func demoPresentation(isPresented: Binding<Bool>) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented) { DemoExperienceView() }
        #else
        sheet(isPresented: isPresented) { DemoExperienceView().frame(minWidth: 800, minHeight: 560) }
        #endif
    }
}

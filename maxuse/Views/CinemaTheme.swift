import SwiftUI
import CryptoKit

enum CinemaTheme {
    static let orange = Color(red: 0.96, green: 0.45, blue: 0.10)
    static let canvas = Color(red: 0.05, green: 0.05, blue: 0.06)
    static let surface = Color.white.opacity(0.08)
}

enum ArtworkDisplay: Equatable { case placeholder, poster, frame }

/// How far a page's hero has scrolled under the navigation bar: 0 leaves the bar clear, 1 backs it fully.
@Observable final class HeaderFade {
    var progress: CGFloat = 0
}

extension View {
    /// Backs the navigation bar gradually as a hero of `heroHeight` scrolls under it; a background
    /// switched on at one offset cuts the rest of the hero off at once. Apply to a scroll view that
    /// extends under the bar, with `barHeight` the top safe area it ignores.
    @ViewBuilder func heroHeaderFade(_ fade: HeaderFade, heroHeight: CGFloat, barHeight: CGFloat) -> some View {
        #if os(iOS)
        onScrollGeometryChange(for: CGFloat.self) { scroll in
            // Only this small backdrop redraws, in steps coarse enough to skip most scroll frames.
            let remaining = heroHeight - barHeight - (scroll.contentOffset.y + scroll.contentInsets.top)
            return (min(max(1 - remaining / 120, 0), 1) * 25).rounded() / 25
        } action: { _, progress in
            fade.progress = progress
        }
        .overlay {
            // An overlay keeps to the safe area unless told otherwise, which would put this below the bar.
            VStack(spacing: 0) {
                HeaderBackdrop(fade: fade).frame(height: barHeight)
                Spacer(minLength: 0)
            }
            .ignoresSafeArea(edges: .top).allowsHitTesting(false)
        }
        #else
        self
        #endif
    }
}

private struct HeaderBackdrop: View {
    let fade: HeaderFade
    var body: some View {
        // Blurred rather than solid, so what scrolls under the bar dims away instead of vanishing.
        Rectangle().fill(.ultraThinMaterial).overlay(CinemaTheme.canvas.opacity(0.5)).opacity(fade.progress)
    }
}

struct Artwork: View {
    let path: String?
    var symbol = "film"
    var size = "w500"
    var localFile: DriveFile? = nil
    var accountID: String? = nil
    var videoFile: DriveFile? = nil
    var onDisplayChange: ((ArtworkDisplay) -> Void)? = nil
    @EnvironmentObject private var app: AppModel
    @AppStorage("preferDirectoryArtwork") private var preferDirectoryArtwork = true
    @State private var image: CinemaImage?
    @State private var loadedIdentity: String?
    private var source: DriveFile? { preferDirectoryArtwork ? localFile : nil }
    private var identity: String {
        [accountID ?? "", app.auth.accountID ?? "", source?.id ?? "", source?.version ?? "",
         path ?? "", size, videoFile?.id ?? "", videoFile?.version ?? ""].joined(separator: "|")
    }
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LinearGradient(colors: [Color(white: 0.17), Color(white: 0.10)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: symbol).font(.system(size: 34, weight: .light)).foregroundStyle(.white.opacity(0.25))
                if let path, path.hasPrefix("demo:"), let index = Int(path.dropFirst(5)) {
                    DemoArtwork(index: index)
                } else if let image, loadedIdentity == identity {
                    Image(cinemaImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                }
            }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .task(id: identity) {
            image = nil; loadedIdentity = nil
            onDisplayChange?(.placeholder)
            guard path?.hasPrefix("demo:") != true else { onDisplayChange?(.poster); return }
            let requested = identity
            var result: CinemaImage?
            var display = ArtworkDisplay.poster
            if let source, let accountID, app.auth.accountID == accountID {
                result = try? await app.artwork.image(file: source, account: accountID)
            }
            guard !Task.isCancelled else { return }
            if result == nil, let url = TMDBClient.imageURL(path, size: size) {
                result = try? await app.artwork.image(url: url)
            }
            guard !Task.isCancelled else { return }
            if result == nil, let videoFile, let accountID, app.auth.accountID == accountID, !app.isDemo {
                result = try? await app.artwork.firstFrame(file: videoFile, account: accountID)
                display = .frame
            }
            guard !Task.isCancelled, identity == requested else { return }
            image = result; loadedIdentity = requested
            onDisplayChange?(result == nil ? .placeholder : display)
        }
    }
}

/// Logos use fit instead of fill, but share the same persistent cache as posters.
struct CachedRemoteImage<Placeholder: View>: View {
    let url: URL
    @ViewBuilder var placeholder: () -> Placeholder
    @EnvironmentObject private var app: AppModel
    @State private var image: CinemaImage?
    @State private var loadedURL: URL?
    var body: some View {
        Group {
            if let image, loadedURL == url { Image(cinemaImage: image).resizable().scaledToFit() }
            else { placeholder() }
        }.task(id: url) {
            image = nil; loadedURL = nil
            let result = try? await app.artwork.image(url: url)
            guard !Task.isCancelled else { return }
            image = result; loadedURL = url
        }
    }
}

struct EmptyPanel: View {
    var symbol: String
    var title: String
    var message: String? = nil
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.title3.bold())
            if let message { Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }.frame(maxWidth: .infinity).padding(.horizontal, 28).padding(.vertical, 48)
    }
}

struct SetupPanel: View {
    @EnvironmentObject private var app: AppModel
    @State private var showingDemo = false
    var body: some View {
        VStack(spacing: 18) {
            EmptyPanel(symbol: "externaldrive.badge.person.crop", title: "连接 Google Drive",
                       message: "连接你的视频来源，浏览和播放自己存放在 Google Drive 中的文件。无需注册 DriveCinema 账号，也可直接播放本地视频。")
            if app.auth.isRestoring { ProgressView("正在恢复 Drive 连接…") }
            else if app.auth.isConfigured {
                if app.auth.isConnecting { ProgressView("正在连接 Google Drive…") }
                else {
                    Button(action: app.login) { Label("连接 Google Drive", systemImage: "externaldrive.badge.plus") }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            } else {
                Button { app.openSettings() } label: { Label("开始配置", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.borderedProminent).controlSize(.large)
            }
            LocalVideoButton()
            Button("免登录体验全部功能", systemImage: "play.circle") { showingDemo = true }
                .accessibilityIdentifier("review.demo.open")
        }.padding(.bottom, 32)
            .demoPresentation(isPresented: $showingDemo)
    }
}

struct LibraryEntry: Identifiable {
    let id: String
    let files: [IndexedFile]
    let metadata: MediaMetadata?
    var isCollection: Bool { files.first?.libraryPlacement?.collectionID != nil }
    var title: String { (isCollection ? files.first?.libraryPlacement?.collectionTitle : nil) ?? metadata?.title ?? files.first?.title ?? "未命名" }
    var hasAttemptedPosterMatch: Bool {
        let signature = posterSignature
        return files.allSatisfy { $0.posterAttemptSignature == signature }
    }
    var posterSignature: String {
        let values = ["v2", title, String(files.first?.year ?? 0), isSeries ? "tv" : "movie"] + files.map(\.name).sorted()
        let data = (try? JSONEncoder().encode(values)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    var isSeries: Bool { !isCollection && (files.first?.isEpisode == true || metadata?.kind == .tv) }
    var latest: IndexedFile { files.max { ($0.progressUpdatedAt ?? .distantPast) < ($1.progressUpdatedAt ?? .distantPast) }! }
    var representative: IndexedFile {
        if latest.position > 0 && !latest.watched { return latest }
        return files.first(where: { !$0.watched }) ?? files[0]
    }
    var discoveredAt: Date { files.map(\.discoveredAt).max() ?? .distantPast }
    var localPoster: DriveFile? { representative.localArtwork?.poster ?? files.compactMap { $0.localArtwork?.poster }.first }
    var localBackdrop: DriveFile? { representative.localArtwork?.backdrop ?? files.compactMap { $0.localArtwork?.backdrop }.first }
    static func group(files: [IndexedFile], items: [MediaItem], defaults: UserDefaults = .standard) -> [LibraryEntry] {
        let metadata = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0.metadata) })
        let visible = files.filter { !$0.isLibrarySupplement }
        var seriesKeysToMetadata: [String: Set<String>] = [:]
        for file in visible where file.isEpisode {
            guard let key = file.metadataKey else { continue }
            let fileSeries = FilenameParser.seriesKey(file.title)
            if !fileSeries.isEmpty { seriesKeysToMetadata[fileSeries, default: []].insert(key) }
            if let meta = metadata[key] ?? nil {
                let metaSeries = FilenameParser.seriesKey(meta.title)
                if !metaSeries.isEmpty { seriesKeysToMetadata[metaSeries, default: []].insert(key) }
            }
        }
        let account = visible.first?.accountID ?? ""
        let aliases = EpisodeSeriesAliasStore.aliases(account: account, defaults: defaults)
        for (aliasSeriesKey, target) in aliases {
            if metadata[target] != nil {
                seriesKeysToMetadata[aliasSeriesKey, default: []].insert(target)
            } else if let linked = seriesKeysToMetadata[target] {
                seriesKeysToMetadata[aliasSeriesKey, default: []].formUnion(linked)
            }
        }
        let grouped = Dictionary(grouping: visible) { file in
            if let collection = file.libraryPlacement?.collectionID { return file.accountID + ":folder:" + collection }
            if let key = file.metadataKey { return key }
            if file.isEpisode {
                let series = FilenameParser.seriesKey(file.title)
                if !file.matchLocked, let candidates = seriesKeysToMetadata[series], candidates.count == 1, let matchedKey = candidates.first {
                    return matchedKey
                }
                if let canonical = aliases[series], !canonical.contains(":tv:") {
                    return "tv:\(canonical)"
                }
                return "tv:\(series)"
            }
            return "movie:\(file.title.lowercased()):\(file.year ?? 0)"
        }
        return grouped.map { id, files in
            let sorted = files.sorted { ($0.season ?? 0, $0.episode ?? 0, $0.name) < ($1.season ?? 0, $1.episode ?? 0, $1.name) }
            let keys = Set(files.compactMap(\.metadataKey))
            let consistent = sorted[0].libraryPlacement?.collectionID == nil ? keys.count == 1 : (keys.count == 1 && files.allSatisfy { $0.metadataKey != nil })
            let matchedKey = consistent ? keys.first : nil
            return LibraryEntry(id: id, files: sorted, metadata: matchedKey.flatMap { metadata[$0] ?? nil })
        }.sorted { $0.discoveredAt > $1.discoveredAt }
    }
}

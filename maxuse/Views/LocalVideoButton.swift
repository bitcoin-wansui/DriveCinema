import SwiftUI
import SwiftData
import Combine
import UniformTypeIdentifiers

/// Local playback is available before connecting any cloud content source.
struct LocalVideoButton: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @State private var importing = false
    #if os(iOS)
    @StateObject private var playback = LocalPlaybackState()
    #endif

    var body: some View {
        Button("播放本地视频", systemImage: "play.rectangle") { importing = true }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                do {
                    let url = try result.get()
                    guard ["mp4", "mkv", "mov", "m4v", "avi", "ts", "webm"].contains(url.pathExtension.lowercased()) else {
                        throw CinemaError.configuration("请选择视频文件。")
                    }
                    #if os(macOS)
                    try app.openLocalPlayback(url)
                    #else
                    guard url.startAccessingSecurityScopedResource() else {
                        throw CinemaError.configuration("无法访问所选文件，请重新选择。")
                    }
                    playback.open(url)
                    #endif
                } catch { app.report(error) }
            }
            #if os(iOS)
            .horizontalFullScreenCover(item: $playback.item, onDismiss: {
                playback.finish()
            }) { item in
                PlayerView(localURL: item.url)
                    .id(item.id)
                    .environmentObject(app)
                    .modelContainer(context.container)
                    .defaultAppStorage(app.preferences)
            }
            #endif
    }
}

#if os(iOS)
private struct LocalPlaybackItem: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor private final class LocalPlaybackState: ObservableObject {
    @Published var item: LocalPlaybackItem?
    private var scopedURL: URL?

    func open(_ url: URL) {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = url
        item = LocalPlaybackItem(url: url)
    }

    func finish() {
        PlaybackOrientation.restoreBrowser()
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        item = nil
    }
}
#endif

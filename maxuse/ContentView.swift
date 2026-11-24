import SwiftUI
import SwiftData

struct ContentView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("cloudDownload.baseURL") private var cloudEndpoint = CloudDownloadClient.defaultBaseURL
    #if os(macOS)
    private var isPlaying: Bool { app.playingFile != nil || app.localPlaybackURL != nil }
    #endif
    var body: some View {
        Group {
            if app.isDemo && app.auth.accountID == nil {
                EmptyPanel(symbol: "checkmark.circle", title: "演示数据已删除", message: "请结束体验后重新进入，以恢复初始示例数据。")
            } else {
            #if os(macOS)
            ZStack {
                NavigationSplitView {
                    List(selection: Binding<Int?>(get: { app.tab }, set: { if let value = $0 { app.tab = value } })) {
                        Label("影视库", systemImage: "play.rectangle").tag(0)
                        Label("文件", systemImage: "folder").tag(1)
                        Label("云端下载", systemImage: "arrow.down.circle").tag(2)
                        Label("浏览", systemImage: "flame").tag(3)
                        Label("设置", systemImage: "gearshape").tag(AppModel.settingsTab)
                    }
                    .navigationTitle("DriveCinema")
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 260)
                } detail: {
                    NavigationStack {
                        switch app.tab {
                        case 1: DriveBrowserView()
                        case 2: TransmissionView()
                        case 3: BrowseView()
                        case AppModel.settingsTab: AppSettingsView()
                        default: LibraryView()
                        }
                    }.id(app.tab)
                }
                .opacity(isPlaying ? 0 : 1)
                .allowsHitTesting(!isPlaying)
                .accessibilityHidden(isPlaying)
                if let file = app.playingFile {
                    PlayerView(file: file).id(file.key)
                        .transition(.opacity)
                } else if let url = app.localPlaybackURL {
                    PlayerView(localURL: url).id(url)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isPlaying)
            .toolbar(isPlaying ? .hidden : .visible, for: .windowToolbar)
            #else
            TabView(selection: $app.tab) {
            NavigationStack { LibraryView() }.tabItem { Label("影视库", systemImage: "play.rectangle") }.tag(0)
            NavigationStack { DriveBrowserView() }.tabItem { Label("文件", systemImage: "folder") }.tag(1)
            NavigationStack { TransmissionView() }.tabItem { Label("云端下载", systemImage: "arrow.down.circle") }.tag(2)
            NavigationStack { BrowseView() }.tabItem { Label("浏览", systemImage: "flame") }.tag(3)
        }
            #endif
            }
        }
        .tint(CinemaTheme.orange)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $app.showSharedVideoImport) { SharedVideoImportView() }
        .task { await app.auth.restore() }
        .task(id: (app.auth.accountID ?? "") + "|" + cloudEndpoint) {
            app.cloudDownloads.restore(account: app.auth.accountID, endpoint: cloudEndpoint)
            app.monitorCloudDownloads(context: context)
        }
        .task(id: (app.auth.accountID ?? "") + (app.auth.canSync ? "|sync" : "")) { app.sync.now(context: context) }
        // Pull other devices' changes when returning, and push pending ones before the app is suspended.
        .onChange(of: scenePhase) { _, phase in
            if phase != .inactive { app.sync.now(context: context) }
            // Downloads the server finished meanwhile belong in the library without visiting their tab.
            if phase == .active { app.monitorCloudDownloads(context: context) }
        }
        .alert("DriveCinema", isPresented: Binding(get: { app.message != nil }, set: { if !$0 { app.message = nil } })) {
            Button("知道了") { app.message = nil }
        } message: { Text(app.message ?? "") }
        #if os(iOS)
        .horizontalFullScreenCover(item: $app.playingFile, onDismiss: {
            PlaybackOrientation.restoreBrowser()
            app.presentPendingSharedVideo()
        }) { file in
            PlayerView(file: file)
                .id(file.key)
                .environmentObject(app)
                .modelContainer(context.container)
                .defaultAppStorage(app.preferences)
        }
        .onAppear { PlaybackOrientation.restoreBrowser() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { PlaybackOrientation.restoreBrowser() } }
        #endif
    }
}

struct AppSettingsView: View {
    @EnvironmentObject private var app: AppModel
    var body: some View {
        if app.isDemo { DemoSettingsView() } else { SettingsView() }
    }
}

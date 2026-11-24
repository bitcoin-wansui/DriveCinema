import SwiftUI
import SwiftData

@main struct maxuseApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(CinemaAppDelegate.self) private var delegate
    #endif
    @StateObject private var app = AppModel()
    private let container: ModelContainer?
    private let startupError: String?
    init() {
        do {
            container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self)
            startupError = nil
        } catch {
            container = nil
            startupError = "无法打开本地影视库。请保留应用数据并检查设备剩余空间。（\((error as NSError).code)）"
        }
    }
    var body: some Scene {
        #if os(macOS)
        Window("DriveCinema", id: "main") {
            appContent.frame(minWidth: 800, minHeight: 560)
        }
        .defaultSize(width: 1100, height: 760)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { app.openSettings() }.keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("导航") {
                Button("影视库") { app.tab = 0 }.keyboardShortcut("1", modifiers: .command)
                Button("文件") { app.tab = 1 }.keyboardShortcut("2", modifiers: .command)
                Button("云端下载") { app.tab = 2 }.keyboardShortcut("3", modifiers: .command)
                Button("浏览") { app.tab = 3 }.keyboardShortcut("4", modifiers: .command)
            }
        }
        #else
        WindowGroup { appContent }
        #endif
    }
    @ViewBuilder private var appContent: some View {
        Group {
            if let container {
                ContentView().environmentObject(app).modelContainer(container)
                    .onOpenURL { app.handleURL($0) }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "externaldrive.badge.exclamationmark").font(.largeTitle)
                    Text(startupError ?? "存储暂时不可用").multilineTextAlignment(.center)
                }.padding()
            }
        }
    }
}

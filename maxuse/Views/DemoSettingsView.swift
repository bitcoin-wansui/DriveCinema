import SwiftUI
import SwiftData

/// Demo settings never read or overwrite the real account's Keychain or preferences.
struct DemoSettingsView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @AppStorage("drive.videoOnly") private var videoOnly = false
    @AppStorage("preferDirectoryArtwork") private var directoryArtwork = true
    @State private var confirmingDeletion = false

    var body: some View {
        Form {
            Section("免登录演示账号") {
                LabeledContent("账号", value: "本机演示 · 无需密码")
                Text("播放使用内置原创视频，文件浏览、匹配、分享、下载上传及同步使用独立的本机模拟服务。无需 Google 或 TMDB 凭据。演示不访问私人 Drive，不执行真实下载或公开文件。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("文件浏览") {
                Toggle("只看视频", isOn: $videoOnly)
                Toggle("优先使用目录图片", isOn: $directoryArtwork)
                Button("扫描演示文件") { app.addRoot(id: "root", name: "演示文件", context: context) }
            }
            Section("资料匹配") {
                Button("模拟自动刮削") { app.autoMatchPosters(context: context, force: true) }
                if let summary = app.posterMatchSummary { Text(summary).font(.footnote) }
                Text("影片详情 → ⋯ → 纠正匹配，可操作示例搜索和自动匹配。正式模式使用用户自行配置的 TMDB 服务。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("状态", value: app.sync.lastSynced.map { "已同步 · " + $0.formatted(date: .omitted, time: .shortened) } ?? "等待同步")
                Button("立即同步演示记录") { app.sync.now(context: context) }.disabled(app.sync.syncing)
                if let error = app.sync.error { Text(error).foregroundStyle(.red) }
            } header: { Text("同步") } footer: {
                Text("使用与正式模式相同的记录合并流程，保存到本次体验专属的内存服务；不会同步到其他真实设备或读写你的配置和密钥。")
            }
            Section {
                LocalVideoButton()
                NavigationLink("关于与隐私") { AcknowledgementsView() }
                Button("删除演示账号与数据", role: .destructive) { confirmingDeletion = true }
            }
        }
        .cinemaForm().navigationTitle("演示设置")
        .confirmationDialog("删除本次体验的演示账号与数据？", isPresented: $confirmingDeletion, titleVisibility: .visible) {
            Button("删除演示数据", role: .destructive) {
                Task {
                    do {
                        try await app.cloudDownloads.deleteAccount(auth: app.auth)
                        app.signOut()
                        for file in try context.fetch(FetchDescriptor<IndexedFile>()) { context.delete(file) }
                        for item in try context.fetch(FetchDescriptor<MediaItem>()) { context.delete(item) }
                        for root in try context.fetch(FetchDescriptor<LibraryRoot>()) { context.delete(root) }
                        try context.save()
                    } catch { app.report(error) }
                }
            }
        } message: { Text("仅删除本次演示的片库、记录和模拟云端数据。结束体验后可重新进入。") }
    }
}

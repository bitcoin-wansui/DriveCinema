import SwiftUI
import SwiftData

struct SettingsView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Query private var roots: [LibraryRoot]
    @State private var token = ""
    @State private var saved = false
    @State private var torrentClawKey = ""
    @State private var torrentClawURL = ""
    @AppStorage("episodeUpdate.autoNext") private var autoNextEpisode = true
    @AppStorage("aiPosterAutoMatch") private var autoMatch = true
    @AppStorage("drive.videoOnly") private var videoOnly = false
    @AppStorage("preferDirectoryArtwork") private var preferDirectoryArtwork = true
    @State private var cacheUsage = 0
    @State private var cacheGeneration = 0
    @State private var revokeConfirmation = false
    @State private var revokingAuth = false
    @State private var deleteConfirmation = false
    @State private var deletingAccount = false
    @State private var showingDemo = false
    var body: some View {
        Form {
            Section {
                LabeledContent("已连接账号", value: app.auth.accountID == nil ? "未连接" : app.auth.displayName)
                if !app.auth.isConfigured { LabeledContent("OAuth 配置", value: "待配置") }
                if app.auth.accountID == nil {
                    Button("连接 Google Drive", action: app.login).disabled(!app.auth.isConfigured || app.auth.isRestoring || app.auth.isConnecting || app.cloudDownloads.busy)
                } else {
                    Button("断开 Google Drive") { app.signOut() }
                        .disabled(revokingAuth || deletingAccount)
                    Button(role: .destructive) { revokeConfirmation = true } label: {
                        if revokingAuth {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在撤销授权…")
                            }
                        } else {
                            Text("撤销 Google 授权")
                        }
                    }
                    .disabled(revokingAuth || deletingAccount || app.cloudDownloads.busy)
                    Button(deletingAccount ? "正在提交删除…" : "删除 DriveCinema 云端账号", role: .destructive) { deleteConfirmation = true }
                        .disabled(deletingAccount || revokingAuth || app.cloudDownloads.busy)
                }
            } header: { Text("Google Drive") } footer: {
                Text("Google 授权仅用于访问你的 Drive 内容。浏览和播放只需读取权限；同步、公开分享及云端下载在使用时另行请求授权。播放本地视频无需连接账号。")
            }
            if app.auth.accountID != nil { syncSection }
            Section("文件浏览") {
                Toggle("只看视频", isOn: $videoOnly)
            }
            Section("影视目录") {
                let current = roots.filter { $0.accountID == app.auth.accountID }
                if current.isEmpty { Button("添加影视目录") { app.tab = 1 } }
                ForEach(current) { root in
                    HStack {
                        Text(root.name)
                        Spacer()
                        if app.scanningRoots.contains(root.key) { ProgressView() }
                        else { Button { app.scan(root, context: context) } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新 \(root.name)") }
                    }
                }
            }
            Section {
                SecureField("Read Access Token", text: $token).cinemaTextInput()
                Button("保存") {
                    do {
                        try KeychainStore.write(token.trimmingCharacters(in: .whitespacesAndNewlines), key: "tmdb"); saved = true
                        AccountSync.settingsEdited(); app.sync.request(context: context, delay: 1)
                        app.reloadPosterConfiguration(context: context)
                    }
                    catch { app.report(error) }
                }
                Link("获取 Token", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
            } header: { Text("TMDB") }
            Section {
                Toggle("优先使用目录图片", isOn: $preferDirectoryArtwork)
                Toggle("收录后自动刮削资料", isOn: $autoMatch)
                    .onChange(of: autoMatch) { _, enabled in
                        if enabled { app.autoMatchPosters(context: context) }
                        else { app.cancelPosterMatching() }
                    }
                Button("刮削缺失资料") { app.autoMatchPosters(context: context, force: true) }
                    .disabled(app.auth.accountID == nil || app.matchingPosters)
                if app.matchingPosters {
                    ProgressView(app.posterMatchProgress ?? "正在刮削…")
                    Button("停止") { app.cancelPosterMatching() }
                } else if let summary = app.posterMatchSummary { Text(summary).font(.footnote).foregroundStyle(.secondary) }
            } header: { Text("海报") }
            torrentSections
            Section {
                LabeledContent("缓存", value: ByteCountFormatter.string(fromByteCount: Int64(cacheUsage), countStyle: .memory))
                Button("清理缓存") {
                    cacheGeneration += 1
                    cacheUsage = 0
                    let clearing = app.artwork.clear()
                    let mediaSource = app.mediaSource
                    let directoryCache = app.drive.directoryCache
                    Task.detached(priority: .utility) {
                        await clearing.value
                        await mediaSource.clear()
                        await directoryCache.clear()
                        URLCache.shared.removeAllCachedResponses()
                    }
                }
            }
            Section {
                NavigationLink("云端下载服务") { TransmissionConfigurationView() }
                LocalVideoButton()
                Button("免登录体验全部功能") { showingDemo = true }
                NavigationLink("关于") { AcknowledgementsView() }
            }
        }
        .cinemaForm()
        .demoPresentation(isPresented: $showingDemo)
        .navigationTitle("设置").tint(CinemaTheme.orange)
        .task {
            loadKeys()
            let capturedGen = cacheGeneration
            let usage = await app.mediaSource.usage() + app.artwork.disk.usage()
            if cacheGeneration == capturedGen { cacheUsage = usage }
        }
        .onChange(of: app.sync.settingsRevision) { _, _ in loadKeys() }
        .alert("配置已保存", isPresented: $saved) { Button("完成", role: .cancel) {} }
        .confirmationDialog("撤销授权后需重新连接 Google Drive", isPresented: $revokeConfirmation, titleVisibility: .visible) {
            Button("撤销授权", role: .destructive) {
                guard !revokingAuth else { return }
                revokingAuth = true
                Task {
                    defer { revokingAuth = false }
                    do { try await app.auth.revoke(); app.signOut() }
                    catch { app.report(error) }
                }
            }
        }
        .confirmationDialog("删除 DriveCinema 云端账号？", isPresented: $deleteConfirmation, titleVisibility: .visible) {
            Button("删除账号和本机片库", role: .destructive) { Task { await deleteAccount() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("停止当前账号的云端任务，删除服务器账号、授权凭据、任务记录和暂存文件，以及本机该账号的片库与观看记录。服务器通常在数分钟内完成清理，故障时会自动重试。Google 账号、Drive 中的视频及你自己的应用同步文件保留。其他已连接设备可能重新同步本机记录，请同时断开。若会话已过期，将先请你重新连接 Google Drive 以确认账号。此操作无法撤销。")
        }
    }
}

extension SettingsView {
    private func deleteAccount() async {
        guard let identity = app.auth.accountID, !deletingAccount else { return }
        deletingAccount = true; defer { deletingAccount = false }
        do {
            try await app.cloudDownloads.deleteAccount(auth: app.auth)
            guard app.auth.accountID == identity else { throw CinemaError.notSignedIn }
            app.signOut()
            app.episodeUpdates.clearAccount(identity)
            let filePredicate = #Predicate<IndexedFile> { $0.accountID == identity }
            let itemPredicate = #Predicate<MediaItem> { $0.accountID == identity }
            let rootPredicate = #Predicate<LibraryRoot> { $0.accountID == identity }
            for file in try context.fetch(FetchDescriptor<IndexedFile>(predicate: filePredicate)) { context.delete(file) }
            for item in try context.fetch(FetchDescriptor<MediaItem>(predicate: itemPredicate)) { context.delete(item) }
            for root in try context.fetch(FetchDescriptor<LibraryRoot>(predicate: rootPredicate)) { context.delete(root) }
            try context.save()
            let offlineDownloads = app.offlineDownloads
            Task.detached(priority: .utility) {
                try? await offlineDownloads.removeAccount(identity)
            }
            app.message = "账号删除已提交，本机片库已清除。服务器会清理该账号的授权凭据、任务记录和暂存文件；Drive 中的文件保留。"
        } catch { app.report(error) }
    }

    private func loadKeys() {
        token = KeychainStore.read("tmdb")
        torrentClawKey = KeychainStore.read("torrentclaw")
        torrentClawURL = app.episodeUpdates.baseURL
    }

    @ViewBuilder private var torrentSections: some View {
        Section {
            NavigationLink("MCP 接入") { AIAccessView() }
                .disabled(app.cloudDownloads.session == nil)
        } header: { Text("外部 AI 接入") } footer: {
            Text("为 Claude、ChatGPT 等支持 MCP 的 AI 工具生成访问令牌，由它们管理你的云端下载。App 本身不调用任何 AI 服务。")
        }
        Section {
            TextField("HTTPS 服务地址（留空则关闭）", text: $torrentClawURL).cinemaURLInput()
            SecureField("API Key（可选）", text: $torrentClawKey).cinemaTextInput()
            Button("保存") {
                do {
                    try app.episodeUpdates.setBaseURL(torrentClawURL)
                    torrentClawURL = app.episodeUpdates.baseURL
                    try KeychainStore.write(torrentClawKey.trimmingCharacters(in: .whitespacesAndNewlines), key: "torrentclaw")
                    saved = true
                } catch { app.report(error) }
            }
            Toggle("看完自动下载下一集", isOn: $autoNextEpisode).disabled(torrentClawURL.isEmpty)
        } header: { Text("片源索引") } footer: {
            Text("DriveCinema 不内置片源。填写兼容 TorrentClaw API 的索引服务后，才会出现「浏览」中的内容、片库搜索里的片源，以及追加剧集和看完自动下载下一集（按已有剧集的发布组与分辨率匹配，提交到云端下载）。请只下载你有权获取的内容。")
        }
    }

    private var syncSection: some View {
        Section {
            if app.auth.canSync {
                LabeledContent("状态") {
                    if app.sync.syncing { ProgressView() }
                    else { Text(app.sync.lastSynced.map { "已同步 · " + $0.formatted(date: .omitted, time: .shortened) } ?? "等待同步") }
                }
                Button("立即同步") { app.sync.now(context: context) }.disabled(app.sync.syncing)
                if let error = app.sync.error { Text(error).font(.footnote).foregroundStyle(.red) }
            } else {
                Button("开启多端同步") {
                    Task {
                        do { try await app.auth.enableSync(); app.sync.now(context: context) }
                        catch { app.report(error) }
                    }
                }.disabled(app.auth.isConnecting || app.auth.isRestoring || app.cloudDownloads.busy)
            }
        } header: { Text("多端同步") } footer: {
            Text("TMDB Token、云端下载地址、观看进度、已看、收藏、评分和影视目录保存在此 Google 账号 Drive 的应用专用隐藏空间，其他设备连接同一 Google Drive 后自动同步。")
        }
    }
}

struct ConfigurationGuideView: View {
    var body: some View {
        List {
            Section("1 · Google Cloud") {
                Text("创建项目，启用 Google Drive API，并把自己的账号加入测试用户。")
                Link("打开 Google Cloud 控制台", destination: URL(string: "https://console.cloud.google.com/")!)
            }
            Section("2 · OAuth 客户端") {
                Text("创建 iOS 类型的 OAuth Client ID，Bundle ID 填 \(Bundle.main.bundleIdentifier ?? "Config/Local.xcconfig 中的 DRIVECINEMA_BUNDLE_ID")。")
            }
            Section("3 · 填写配置并编译") {
                Text("复制 Config/Local.xcconfig.example 为 Local.xcconfig，填写 Bundle ID、Team ID、GOOGLE_CLIENT_ID 和 GOOGLE_REVERSED_CLIENT_ID。")
            }
            Section("4 · 连接 Drive 并添加目录") {
                Text("连接 Google Drive 后在「文件」里把影视文件夹添加到影视库。")
            }
        }.navigationTitle("配置指南").cinemaInlineTitle().toolbarRole(.editor)
    }
}

struct AcknowledgementsView: View {
    var body: some View {
        List {
            Section {
                LabeledContent("最低系统", value: CinemaPlatform.minimumSystem)
                LabeledContent(CinemaPlatform.decoderName, value: CinemaPlatform.decoderVersion)
                LabeledContent("Google Sign-In", value: "10.0.0")
            }
            Section("TMDB") {
                Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                Link("themoviedb.org", destination: URL(string: "https://www.themoviedb.org/")!)
            }
            Section("开源许可") {
                NavigationLink("完整第三方许可文本") { ThirdPartyNoticesView() }
                Link("\(CinemaPlatform.decoderName) · LGPL 2.1", destination: URL(string: "https://github.com/videolan/vlckit")!)
                Link("Google Sign-In · Apache 2.0", destination: URL(string: "https://github.com/google/GoogleSignIn-iOS")!)
            }
        }.navigationTitle("关于").cinemaInlineTitle().toolbarRole(.editor)
    }
}


private struct ThirdPartyNoticesView: View {
    @State private var notices: String?
    var body: some View {
        ScrollView {
            if let notices {
                Text(notices).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .navigationTitle("第三方许可").cinemaInlineTitle().toolbarRole(.editor)
        .task {
            guard notices == nil else { return }
            let loaded = await Task.detached(priority: .userInitiated) {
                guard let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt"),
                      let text = try? String(contentsOf: url, encoding: .utf8) else {
                    return "许可文本暂时不可用。"
                }
                return text
            }.value
            notices = loaded
        }
    }
}

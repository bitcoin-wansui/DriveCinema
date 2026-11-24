import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct TransmissionView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @AppStorage("cloudDownload.baseURL") private var endpoint = CloudDownloadClient.defaultBaseURL
    private var downloads: CloudDownloadModel { app.cloudDownloads }
    @State private var adding = false
    @State private var cleanup: CloudDownloadJob?
    @State private var deleting: CloudDownloadJob?
    @State private var showingConfiguration = false
    @State private var openedFolder: DriveBrowserView.Folder?
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if app.isDemo {
                    Text("本机模拟下载与上传 · 不连接 BT 网络或 Google Drive")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if app.auth.accountID == nil {
                    SetupPanel().padding(.top, 40)
                } else if downloads.session == nil, endpoint.isEmpty, !app.isDemo {
                    EmptyPanel(symbol: "server.rack", title: "未配置云端下载服务")
                    Text("云端下载需要你自己部署的下载服务（见项目 Server/README.md）。填写它的 HTTPS 地址后再授权。")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("填写服务地址", systemImage: "server.rack") { showingConfiguration = true }.buttonStyle(.borderedProminent)
                } else if downloads.session == nil {
                    EmptyPanel(symbol: "icloud.and.arrow.down", title: "云端下载")
                    Text("将你添加的下载上传到 Google Drive。此可选服务需要单独授权；浏览和播放 Drive 视频不需要开启。")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if downloads.busy { ProgressView("正在授权云端下载…") }
                    else {
                        Button("授权并开启云端下载", action: app.connectCloudDownloads).buttonStyle(.borderedProminent)
                            .disabled(app.auth.isRestoring || app.auth.isConnecting)
                    }
                    if let error = downloads.error { Text(error).font(.footnote).foregroundStyle(.red) }
                } else {
                    if let error = downloads.error {
                        HStack(alignment: .top, spacing: 8) {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote).foregroundStyle(.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button { downloads.error = nil } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭错误提示")
                        }
                    }
                    if let quota = downloads.quota { QuotaSummary(quota: quota) }
                    if downloads.jobs.isEmpty {
                        EmptyPanel(symbol: "arrow.down.circle", title: "暂无任务")
                        Button("添加磁力 / 种子", systemImage: "plus") { adding = true }.buttonStyle(.borderedProminent).disabled(downloads.busy)
                    }
                    ForEach(downloads.jobs) { job in
                        card(job)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }
            }
            .animation(.snappy, value: downloads.jobs.map(\.id))
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(CinemaTheme.canvas).tint(CinemaTheme.orange).navigationTitle("云端下载")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if downloads.session != nil && app.auth.accountID != nil {
                    Button { adding = true } label: { Image(systemName: "plus") }.accessibilityLabel("添加磁力 / 种子").disabled(downloads.busy)
                }
                Menu {
                    Button("刷新", systemImage: "arrow.clockwise") {
                        downloads.error = nil
                        Task { await downloads.refresh() }
                    }
                    if downloads.session != nil, app.auth.accountID != nil, !app.isDemo {
                        Button("重新授权云端下载", systemImage: "key") { app.connectCloudDownloads(force: true) }
                            .disabled(downloads.busy || app.auth.isRestoring || app.auth.isConnecting)
                    }
                    Button("服务设置", systemImage: "server.rack") { showingConfiguration = true }
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("下载操作")
            }
        }
        .task(id: (app.auth.accountID ?? "") + "|" + endpoint) {
            downloads.restore(account: app.auth.accountID, endpoint: endpoint)
            guard app.auth.accountID != nil else { return }
            while !Task.isCancelled {
                await downloads.refresh()
                app.indexFinishedDownloads(context: context)
                for tick in 0..<5 {
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                    if downloads.hasPendingActions { break }
                    if tick == 4 { break }
                }
            }
        }
        .navigationDestination(isPresented: $showingConfiguration) { TransmissionConfigurationView() }
        .navigationDestination(item: $openedFolder) { folder in
            DriveBrowserView(folder: folder, parentNames: ["DriveCinema 下载"])
        }
        .sheet(isPresented: $adding) { AddCloudDownloadView(downloads: downloads) }
        .confirmationDialog("清理服务器上的下载文件？", isPresented: Binding(get: { cleanup != nil }, set: { if !$0 { cleanup = nil } }), titleVisibility: .visible) {
            if let cleanup {
                Button("清理服务器副本", role: .destructive) {
                    let target = cleanup
                    self.cleanup = nil
                    withAnimation(.snappy) { _ = downloads.startAction("cleanup", job: target) }
                }
            }
        } message: { Text("Drive 中的文件会保留。") }
        .confirmationDialog("删除此任务？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            if let deleting {
                Button("删除任务", role: .destructive) {
                    let target = deleting
                    self.deleting = nil
                    withAnimation(.snappy) { _ = downloads.startAction("delete", job: target) }
                }
            }
        } message: {
            Text(deleting.map { ["uploaded", "cancelled", "failed"].contains($0.state) } ?? true
                 ? "任务将从列表移除，服务器上的副本一并删除；已上传到 Drive 的文件会保留。"
                 : "任务会停止并从列表移除，服务器上的副本一并删除；已上传到 Drive 的文件会保留。")
        }
    }

    @ViewBuilder private func card(_ job: CloudDownloadJob) -> some View {
        let isPending = downloads.pendingAction(for: job.id) != nil
        let content = DownloadJobCard(job: job, rate: downloads.rates[job.id], isPending: isPending)
        Group {
            if let folder = job.driveFolderID, job.state == "uploaded" {
                NavigationLink {
                    DriveBrowserView(folder: .init(id: folder, name: job.name), parentNames: ["DriveCinema 下载"])
                } label: { content }.buttonStyle(.plain)
            } else { content }
        }
        .overlay(alignment: .topTrailing) { menu(job, isPending: isPending) }
    }

    private func menu(_ job: CloudDownloadJob, isPending: Bool) -> some View {
        Menu {
            if let folder = job.driveFolderID {
                Button("打开文件夹", systemImage: "folder") {
                    openedFolder = DriveBrowserView.Folder(id: folder, name: job.name)
                }
            }
            if job.state == "downloading" {
                Button("暂停", systemImage: "pause") {
                    withAnimation(.snappy) { _ = downloads.startAction("pause", job: job) }
                }.disabled(isPending)
            }
            if job.state == "paused" {
                Button("继续", systemImage: "play") {
                    withAnimation(.snappy) { _ = downloads.startAction("resume", job: job) }
                }.disabled(isPending)
            }
            if job.state == "failed" {
                Button("重试", systemImage: "arrow.clockwise") {
                    withAnimation(.snappy) { _ = downloads.startAction("retry", job: job) }
                }.disabled(isPending)
            }
            if ["queued","adding","downloading","paused","uploading","failed"].contains(job.state) {
                Button("取消任务", systemImage: "xmark") {
                    withAnimation(.snappy) { _ = downloads.startAction("cancel", job: job) }
                }.disabled(isPending)
            }
            if ["uploaded","cancelled"].contains(job.state) && !job.localCleaned {
                Button("清理服务器副本", systemImage: "externaldrive.badge.minus") { cleanup = job }
                    .disabled(isPending)
            }
            Divider()
            Button("删除任务", systemImage: "trash", role: .destructive) { deleting = job }
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("任务操作")
    }
}

struct QuotaSummary: View {
    let quota: CloudDownloadQuota
    private nonisolated static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("本月流量")
                Spacer(minLength: 8)
                Text(Self.bytes(quota.monthlyUsedBytes) + " / " + (quota.monthlyLimitBytes.map(Self.bytes) ?? "不限")).monospacedDigit()
            }
            if let limit = quota.monthlyLimitBytes, limit > 0 {
                ProgressBar(value: min(1, Double(quota.monthlyUsedBytes) / Double(limit)),
                            color: quota.monthlyUsedBytes >= limit ? .red : CinemaTheme.orange)
            }
            Text("单任务上限 " + (quota.taskLimitBytes.map(Self.bytes) ?? "不限")).foregroundStyle(.secondary)
        }
        .font(.caption.weight(.medium)).padding(14)
        .background(CinemaTheme.surface, in: RoundedRectangle(cornerRadius: 14))
    }
}
struct DownloadJobCard: View {
    let job: CloudDownloadJob
    let rate: Int64?
    var isPending = false
    private var phase: (label: String, icon: String, color: Color) {
        if let pending = job.pendingAction {
            switch pending {
            case "pause": return ("已暂停", "pause.fill", .secondary)
            case "resume": return ("下载中", "arrow.down", CinemaTheme.orange)
            case "cancel": return ("已取消", "xmark", .secondary)
            case "retry": return ("排队中", "clock", .secondary)
            case "cleanup": return job.state == "uploaded" ? ("已完成", "checkmark", .green) : ("已取消", "xmark", .secondary)
            default: return ("处理中", "hourglass", .secondary)
            }
        }
        switch job.state {
        case "queued", "adding": return ("排队中", "clock", .secondary)
        case "downloading": return ("下载中", "arrow.down", CinemaTheme.orange)
        case "paused": return ("已暂停", "pause.fill", .secondary)
        case "uploading": return ("上传到 Drive", "arrow.up", .blue)
        case "uploaded": return (job.localCleaned ? "已完成" : "已完成 · 做种中", "checkmark", .green)
        case "failed": return ("失败", "exclamationmark", .red)
        case "cancelled": return ("已取消", "xmark", .secondary)
        default: return (job.state, "questionmark", .secondary)
        }
    }
    private var progress: Double? {
        switch job.state {
        case "downloading", "paused", "queued", "adding": job.totalBytes > 0 ? job.downloadProgress : nil
        case "uploading": job.uploadProgress
        case "failed": job.downloadProgress < 1 ? job.downloadProgress : job.uploadProgress
        default: nil
        }
    }
    private var showsRate: Bool {
        guard job.pendingAction != "pause", job.pendingAction != "cancel", job.pendingAction != "retry" else { return false }
        return ["downloading", "uploading"].contains(job.state)
    }
    private nonisolated static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: phase.icon).font(.system(size: 15, weight: .bold)).foregroundStyle(phase.color)
                .frame(width: 36, height: 36).background(phase.color.opacity(0.15), in: Circle())
            VStack(alignment: .leading, spacing: 10) {
                Text(job.name).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                    .padding(.trailing, 28).frame(maxWidth: .infinity, alignment: .leading)
                if let progress {
                    ProgressBar(value: progress, color: phase.color)
                }
                HStack(spacing: 6) {
                    Text(phase.label).foregroundStyle(phase.color)
                    if isPending {
                        ProgressView().controlSize(.mini)
                    }
                    if let rate, showsRate {
                        Text(Self.bytes(rate) + "/s").monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    if job.totalBytes > 0 {
                        if let progress, job.state != "uploaded" {
                            Text("\(Int(progress * 100))% · " + Self.bytes(job.totalBytes)).monospacedDigit()
                        } else { Text(Self.bytes(job.totalBytes)) }
                    }
                }.font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                if let error = job.error, job.pendingAction != "retry" { Text(error).font(.caption).foregroundStyle(.red).lineLimit(3) }
            }
        }
        .padding(14)
        .background(CinemaTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}
struct TransmissionConfigurationView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @State private var endpoint = CloudDownloadClient.defaultBaseURL
    @State private var saved = false
    @State private var checking = false
    @State private var result: String?
    var body: some View {
        Form {
            Section {
                TextField("HTTPS 服务地址", text: $endpoint).cinemaURLInput()
                Button("保存") {
                    do { let url = try CloudDownloadClient.validatedBaseURL(endpoint); endpoint = url.absoluteString; app.preferences.set(endpoint, forKey: "cloudDownload.baseURL"); saved = true
                         if !app.isDemo { AccountSync.settingsEdited() }; app.sync.request(context: context, delay: 1) }
                    catch { app.report(error) }
                }
                Button("测试连接") {
                    checking = true
                    Task {
                        defer { checking = false }
                        do {
                            let configuration = try await CloudDownloadClient(baseURL: endpoint, session: app.demoServices?.session).configuration()
                            result = configuration.configured ? "连接成功" : "服务可达，Google OAuth 待配置"
                        } catch { result = (error as? CinemaError)?.localizedDescription ?? "连接失败，请检查地址与网络。" }
                    }
                }.disabled(checking)
                if let result { Text(result).font(.footnote) }
            } header: { Text("服务地址") }
        }.cinemaForm().navigationTitle("云端下载服务").cinemaInlineTitle().toolbarRole(.editor).tint(CinemaTheme.orange)
            .task { endpoint = app.isDemo ? DemoServices.endpoint : (app.preferences.string(forKey: "cloudDownload.baseURL") ?? CloudDownloadClient.defaultBaseURL) }
            .alert("连接地址已保存", isPresented: $saved) { Button("完成", role: .cancel) {} }
    }
}
struct AddCloudDownloadView: View {
    private struct Torrent: Identifiable, Sendable { let id = UUID(); let name: String; let data: Data }
    @ObservedObject var downloads: CloudDownloadModel
    @Environment(\.dismiss) private var dismiss
    @State private var magnet = ""
    @State private var torrents: [Torrent] = []
    // Stable per-link request IDs keep resubmissions after a partial failure idempotent.
    @State private var requestIDs: [String: UUID] = [:]
    @State private var importing = false
    @State private var readingFiles = false
    @State private var submitting = false
    @State private var error: String?
    private var links: [String] { CloudDownloadClient.magnetLinks(in: magnet) }
    private var count: Int { links.count + torrents.count }
    var body: some View {
        NavigationStack {
            Form {
                if downloads.isDemo {
                    Section {
                        Text("本机演示：提交后模拟下载、上传和完成状态，不访问此链接。")
                        Button("填入原创视频演示任务") {
                            magnet = "magnet:?xt=urn:btih:0000000000000000000000000000000000000000&dn=原创视频演示"
                        }
                    }
                }
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        TextField("magnet:?xt=urn:btih:…", text: $magnet, axis: .vertical)
                            .lineLimit(3...8)
                            .cinemaTextInput().disabled(submitting)
                        Button(action: submit) {
                            if submitting { ProgressView() }
                            else { Image(systemName: "checkmark.circle.fill").font(.title)
                                .foregroundStyle(count == 0 ? Color.secondary : CinemaTheme.orange) }
                        }
                        .buttonStyle(.plain).frame(minWidth: 44, minHeight: 44)
                        .disabled(submitting || readingFiles || count == 0)
                        .accessibilityLabel(count > 1 ? "确认添加 \(count) 个下载" : "确认添加下载")
                    }
                } header: { Text("磁力链接") } footer: {
                    Text(links.count > 1 ? "已识别 \(links.count) 个磁力链接，将分别创建任务。" : "可一次粘贴多个链接，每行一个。")
                }
                Section("或选择种子") {
                    HStack(spacing: 8) {
                        Button("选择 .torrent 文件") { importing = true }.disabled(submitting || readingFiles)
                        if readingFiles { ProgressView().controlSize(.small) }
                    }
                    ForEach(torrents) { torrent in Text(torrent.name) }
                        .onDelete { torrents.remove(atOffsets: $0) }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }.cinemaForm().navigationTitle("添加下载").cinemaInlineTitle().tint(CinemaTheme.orange).cinemaSheetSize()
                .toolbar { Button("关闭") { dismiss() } }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                    let urls: [URL]
                    do { urls = try result.get() }
                    catch { self.error = (error as? CinemaError)?.localizedDescription ?? "种子读取失败。"; return }
                    readingFiles = true
                    error = nil
                    Task {
                        defer { readingFiles = false }
                        do {
                            let loaded = try await Task.detached(priority: .userInitiated) { () throws -> [Torrent] in
                                var items: [Torrent] = []
                                items.reserveCapacity(urls.count)
                                for url in urls {
                                    guard url.pathExtension.lowercased() == "torrent",
                                          url.startAccessingSecurityScopedResource() else {
                                        throw CinemaError.configuration("请选择 .torrent 文件。")
                                    }
                                    defer { url.stopAccessingSecurityScopedResource() }
                                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                                    guard size > 0, size <= 2 * 1024 * 1024 else {
                                        throw CinemaError.configuration("种子文件上限 2 MiB：\(url.lastPathComponent)")
                                    }
                                    items.append(Torrent(name: url.lastPathComponent, data: try Data(contentsOf: url)))
                                }
                                return items
                            }.value
                            torrents.append(contentsOf: loaded)
                            error = nil
                        } catch {
                            self.error = (error as? CinemaError)?.localizedDescription ?? "种子读取失败。"
                        }
                    }
                }
        }
    }

    private func submit() {
        guard !submitting, !readingFiles, count > 0 else { return }
        var jobs: [CloudDownloadModel.NewJob] = []
        for link in links {
            let id = requestIDs[link] ?? UUID()
            requestIDs[link] = id
            let name = URLComponents(string: link)?.queryItems?.first { $0.name.lowercased() == "dn" }?.value
            jobs.append(.init(id: id, kind: "magnet", source: link, label: name ?? String(link.prefix(40)) + "…"))
        }
        let pendingTorrents = torrents
        error = nil
        submitting = true
        Task {
            defer { submitting = false }
            let torrentJobs = await Task.detached(priority: .userInitiated) {
                pendingTorrents.map {
                    CloudDownloadModel.NewJob(id: $0.id, kind: "torrent", source: $0.data.base64EncodedString(), label: $0.name)
                }
            }.value
            let allJobs = jobs + torrentJobs
            let failures = await downloads.add(allJobs)
            guard !failures.isEmpty else { dismiss(); return }
            // Keep only what failed so the user can fix or resubmit it.
            magnet = allJobs.filter { $0.kind == "magnet" && failures[$0.id] != nil }.map(\.source).joined(separator: "\n")
            torrents.removeAll { failures[$0.id] == nil }
            let added = allJobs.count - failures.count
            let details = allJobs.compactMap { job in failures[job.id].map { "\(job.label)：\($0)" } }
            error = (added > 0 ? "已添加 \(added) 个，\(failures.count) 个未提交：\n" : "") + details.joined(separator: "\n")
        }
    }
}

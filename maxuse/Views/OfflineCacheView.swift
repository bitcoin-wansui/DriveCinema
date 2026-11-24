import SwiftUI

struct OfflineCacheView: View {
    let files: [IndexedFile]
    let selectedKey: String
    let subtitles: [IndexedFile]
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var removing: IndexedFile?
    private var ordered: [IndexedFile] {
        files.sorted {
            if ($0.key == selectedKey) != ($1.key == selectedKey) { return $0.key == selectedKey }
            return ($0.season ?? 0,$0.episode ?? 0,$0.name) < ($1.season ?? 0,$1.episode ?? 0,$1.name)
        }
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("完整缓存后可断网观看。缓存时请保持 App 打开；离开此页面可继续缓存，中断后可续传。同名的已收录字幕会一起缓存。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section(files.count > 1 ? "选择要缓存的剧集" : "视频") {
                    ForEach(ordered) { file in
                        if let media = file.driveFile { row(file,media: media) }
                    }
                }
                if !subtitles.isEmpty {
                    Section("字幕") {
                        ForEach(subtitles) { file in
                            if let media = file.driveFile { row(file,media: media) }
                        }
                    }
                }
            }
            .cinemaForm().navigationTitle("提前缓存").cinemaInlineTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task {
                for file in files+subtitles {
                    if let media = file.driveFile { await app.offlineDownloads.refresh(account: file.accountID,file: media) }
                }
            }
            .confirmationDialog("删除本机缓存？", isPresented: Binding(get: { removing != nil },set: { if !$0 { removing = nil } }),titleVisibility: .visible) {
                if let file = removing, let media = file.driveFile {
                    Button("删除缓存",role: .destructive) {
                        let account = file.accountID
                        removing = nil
                        Task { do { try await app.offlineDownloads.remove(account: account,file: media) } catch { app.report(error) } }
                    }
                }
                Button("取消",role: .cancel) { removing = nil }
            } message: { Text("仅删除本机副本，Google Drive 文件会保留。") }
        }.tint(CinemaTheme.orange).cinemaSheetSize()
    }
    private func row(_ file: IndexedFile,media: DriveFile) -> some View {
        let status = app.offlineDownloads.status(account: file.accountID,file: media)
        return VStack(alignment: .leading,spacing: 10) {
            Text(file.isEpisode ? "第 \(file.season ?? 1) 季 · 第 \(file.episode ?? 1) 集" : file.name)
                .font(.headline).fixedSize(horizontal: false,vertical: true)
            if file.isEpisode { Text(file.name).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            if status.running || status.bytes > 0 && !status.complete {
                ProgressView(value: Double(status.bytes),total: Double(max(1,media.byteCount)))
            }
            HStack {
                if status.complete {
                    Label("已缓存 · 可离线观看",systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Text(status.bytes > 0 ? status.bytes.formatted(.byteCount(style: .file))+" / "+media.byteCount.formatted(.byteCount(style: .file)) : "未缓存 · "+media.byteCount.formatted(.byteCount(style: .file)))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 8)
                if status.running {
                    Button("暂停") { withAnimation(.snappy) { app.offlineDownloads.pause(account: file.accountID,file: media) } }
                } else if !status.complete {
                    Button(status.bytes > 0 ? "继续缓存" : "开始缓存") { withAnimation(.snappy) { start(file,media: media) } }
                        .disabled(file.accountID != app.auth.accountID || media.capabilities?.canDownload == false)
                }
                if status.bytes > 0 && !status.running {
                    Button(role: .destructive) { removing = file } label: { Image(systemName: "trash") }
                        .accessibilityLabel("删除 \(file.name) 的缓存")
                }
            }.font(.caption).buttonStyle(.borderless)
            if status.running && status.bytes == media.byteCount { Text("正在校验缓存…").font(.caption).foregroundStyle(.secondary) }
            if let error = status.error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false,vertical: true) }
        }
        .padding(.vertical,6)
        .animation(.snappy, value: status.running)
        .animation(.snappy, value: status.complete)
        .animation(.snappy, value: status.bytes == 0)
    }
    private func start(_ indexed: IndexedFile,media: DriveFile) {
        app.offlineDownloads.start(account: indexed.accountID,file: media,drive: app.driveClient(for: indexed.accountID))
        guard !indexed.isSubtitle else { return }
        let base = (media.name as NSString).deletingPathExtension.lowercased()
        for subtitle in subtitles {
            guard let file = subtitle.driveFile, file.parents?.first == media.parents?.first else { continue }
            let name = (file.name as NSString).deletingPathExtension.lowercased()
            if name == base || name.hasPrefix(base+".") {
                app.offlineDownloads.start(account: subtitle.accountID,file: file,drive: app.driveClient(for: subtitle.accountID))
            }
        }
    }
}

import SwiftUI
import SwiftData

struct DriveBrowserView: View {
    struct Folder: Identifiable, Hashable { let id: String; let name: String }
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Query private var indexed: [IndexedFile]
    @Query private var roots: [LibraryRoot]
    var folder = Folder(id: "root", name: "我的云端硬盘")
    var parentNames: [String] = []
    @State private var files: [DriveFile] = []
    @State private var nextPage: String?
    @State private var search = ""
    @AppStorage("drive.videoOnly") private var videoOnly = false
    @State private var loading = false
    @State private var error: String?
    @State private var generation = UUID()
    @State private var requestTask: Task<Void, Never>?
    @State private var sharingFile: DriveFile?
    private var visible: [DriveFile] { files.filter { !videoOnly || $0.isFolder || $0.isVideo } }
    var body: some View {
        Group {
            if app.auth.accountID == nil { ScrollView { SetupPanel() }.background(CinemaTheme.canvas) }
            else {
                List {
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Array((parentNames + [folder.name]).enumerated()), id: \.offset) { index, name in
                                    if index > 0 { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                                    Text(name).lineLimit(1).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 4)
                        }
                        if !isAdded {
                            Button { app.addRoot(id: folder.id, name: folder.name, context: context) } label: {
                                Label("添加到影视库", systemImage: "plus.circle")
                            }.disabled(app.scanningRoots.contains((app.auth.accountID ?? "") + ":" + folder.id))
                        }
                    }
                    if let error { Section { Text(error).foregroundStyle(.red); Button("重试") { load(refresh: true) } } }
                    Section {
                        ForEach(visible) { file in
                            if file.isFolder {
                                NavigationLink {
                                    DriveBrowserView(folder: Folder(id: file.id, name: file.name), parentNames: parentNames + [folder.name])
                                } label: { fileRow(file) }
                            } else {
                                HStack {
                                    Button { open(file) } label: { fileRow(file) }.disabled(!file.isVideo)
                                    if file.isVideo {
                                        Button { sharingFile = file } label: { Image(systemName: "square.and.arrow.up") }
                                            .buttonStyle(.borderless).accessibilityLabel("公开与分享 \(file.name)")
                                    }
                                }
                            }
                        }
                        if loading { ProgressView().frame(maxWidth: .infinity) }
                        else if nextPage != nil { Button("加载更多") { load(more: true) }.frame(maxWidth: .infinity) }
                        else if files.isEmpty && error == nil { Text(search.isEmpty ? "此文件夹为空" : "未找到匹配文件").foregroundStyle(.secondary) }
                    }
                }.scrollContentBackground(.hidden).background(CinemaTheme.canvas)
            }
        }
        .navigationTitle(folder.id == "root" ? "文件" : folder.name).toolbarRole(.editor)
        .searchable(text: $search, prompt: "搜索文件")
        .onSubmit(of: .search) { load() }
        .onChange(of: search) { _, value in if value.isEmpty { load() } }
        .task(id: app.auth.accountID) { load() }
        .onDisappear { requestTask?.cancel() }
        .toolbar {
            Button { app.showSharedVideoImport = true } label: { Image(systemName: "link.badge.plus") }
                .accessibilityLabel("打开分享的视频")
            Button { refresh() } label: { Image(systemName: "arrow.clockwise") }.disabled(loading || app.auth.accountID == nil).accessibilityLabel("刷新文件列表")
        }
        .sheet(item: $sharingFile) { VideoSharingView(file: $0) }
    }
    private var isAdded: Bool { roots.contains { $0.accountID == app.auth.accountID && $0.folderID == folder.id } }
    private func fileRow(_ file: DriveFile) -> some View {
        HStack(spacing: 14) {
            Image(systemName: file.isFolder ? "folder.fill" : file.isVideo ? "play.rectangle.fill" : "doc.text")
                .font(.title2).foregroundStyle(file.isFolder ? CinemaTheme.orange : .secondary).frame(width: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(file.name).foregroundStyle(.primary).lineLimit(2)
                Text(file.isFolder ? "文件夹" : ByteCountFormatter.string(fromByteCount: file.byteCount, countStyle: .file)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding(.vertical, 4)
    }
    private func refresh() {
        load(refresh: true)
        if let root = roots.first(where: { $0.accountID == app.auth.accountID && $0.folderID == folder.id }) {
            app.scan(root, context: context)
        }
    }
    private func load(more: Bool = false, refresh: Bool = false) {
        requestTask?.cancel()
        guard let account = app.auth.accountID else { files = []; return }
        let id = UUID(); generation = id
        let parent = folder.id; let query = search; let page = more ? nextPage : nil
        if !more && !refresh { files = []; nextPage = nil }
        loading = true; error = nil
        requestTask = Task {
            do {
                let cache = app.drive.directoryCache
                let key = DriveDirectoryCache.Key(account: account, parent: parent, search: query, page: page)
                let cached = await cache.entry(for: key)
                try Task.checkCancellation()
                guard generation == id, app.auth.accountID == account else { return }
                if !refresh, let cached {
                    apply(cached.page, more: more)
                }
                let result = try await app.drive.directoryPage(account: account, parentID: parent, search: query, pageToken: page, refresh: refresh)
                try Task.checkCancellation()
                guard generation == id, app.auth.accountID == account else { return }
                apply(result, more: more)
                if result.incompleteSearch == true { error = "Drive 搜索结果不完整，请刷新后重试。" }
            } catch is CancellationError { }
            catch { if generation == id { self.error = (error as? CinemaError)?.localizedDescription ?? "文件读取失败，请检查 VPN、账号权限后重试。" } }
            if generation == id { loading = false }
        }
    }
    private func apply(_ page: DrivePage, more: Bool) {
        if !more { files = []; nextPage = nil }
        let existing = Set(files.map(\.id))
        files += page.files.filter { !existing.contains($0.id) }
        nextPage = page.nextPageToken
    }
    private func open(_ file: DriveFile) {
        guard let account = app.auth.accountID else { return }
        do {
            let key = account + ":" + file.id
            let parentName = folder.id != "root"
                && !LibraryPlacementResolver.isContainer(folder.name)
                && !LibraryPlacementResolver.isSupplementFolder(folder.name)
                ? folder.name : nil
            if let existing = indexed.first(where: { $0.key == key }) {
                try existing.update(file, rootID: folder.id, parentFolder: parentName)
                try context.save()
                app.playingFile = existing
            } else {
                let item = try IndexedFile(accountID: account, file: file, rootID: folder.id, parentFolder: parentName)
                context.insert(item); try context.save(); app.playingFile = item
            }
        } catch {
            context.rollback()
            app.report(error)
        }
    }
}

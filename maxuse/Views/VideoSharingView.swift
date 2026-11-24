import SwiftUI
import SwiftData

struct VideoSharingView: View {
    let file: DriveFile
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var state: DriveSharingState?
    @State private var loadedAccount: String?
    @State private var receipt: String?
    @State private var busy = false
    @State private var error: String?
    @State private var notice: String?

    private var managedPermission: String? {
        guard let receipt, state?.permissions.contains(where: { $0.id == receipt && $0.isPublic && $0.role == "reader" && !$0.isInherited }) == true else { return nil }
        return receipt
    }
    private func receiptKey(_ account: String) -> String { "drive.publicPermission.\(account).\(file.id)" }

    var body: some View {
        NavigationStack {
            Form {
                if app.isDemo {
                    Section { Text("本机模拟共享权限；不会公开 Google Drive 文件。演示链接只在本次体验中有效。").font(.footnote) }
                }
                Section {
                    Text(file.name).font(.headline).textSelection(.enabled)
                    if let state {
                        Label(state.isPublic ? "持链接的任何人可访问" : "未开启公开链接", systemImage: state.isPublic ? "link.circle.fill" : "lock.fill")
                        if state.file.copyRequiresWriterPermission == true {
                            Text("此视频禁止查看者下载，其他人可能无法在 App 播放。请在 Google Drive 允许查看者下载。").foregroundStyle(.red)
                        }
                    }
                    if busy { ProgressView("正在处理…") }
                    if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                    if let notice { Text(notice).foregroundStyle(.secondary) }
                }
                if let state, loadedAccount == app.auth.accountID {
                    if state.isPublic, let link = state.link {
                        Section {
                            ShareLink(item: link.appURL, subject: Text(file.name), message: Text(app.isDemo ? "DriveCinema 本机演示链接" : "安装 DriveCinema 后打开此链接，用自己的 Google 账号播放。")) {
                                Label("分享 App 播放链接", systemImage: "square.and.arrow.up")
                            }
                            Text(link.appURL.absoluteString).font(.footnote).textSelection(.enabled)
                            if !app.isDemo { ShareLink(item: link.driveURL) { Label("分享 Google Drive 链接", systemImage: "link") } }
                            if state.canPublish, let permissionID = managedPermission {
                                Button("停止本 App 开启的公开访问", role: .destructive) { changeSharing(revoke: permissionID) }
                            }
                        } footer: {
                            Text("链接可以被转发。App 播放需要允许读取原文件；公开视频也可能受 Google 下载限额影响。停止公开不会收回已下载的内容或其他人的独立访问权限。")
                        }
                        if managedPermission == nil {
                            Section { Text("此公开权限由原有设置、父目录或其他设备提供。如需停止公开，请在 Google Drive 中管理。").foregroundStyle(.secondary) }
                        }
                    } else if state.canPublish {
                        Section {
                            Button("公开此视频并生成链接") { changeSharing() }
                                .disabled(state.file.copyRequiresWriterPermission == true)
                        } footer: {
                            Text("仅公开当前视频，不公开父目录、其他视频或字幕。任何拿到链接的人都能读取和下载，Drive 可能显示所有者姓名及邮箱。首次公开时会请求管理 Drive 的额外权限；App 只修改你选择的视频。")
                        }
                    } else {
                        Section { Text("只有文件所有者可以在 App 内公开此视频。你可以在 Google Drive 检查现有共享设置。").foregroundStyle(.secondary) }
                    }
                }
                Section {
                    Button("刷新共享状态") { Task { await load() } }
                    if !app.isDemo, let link = try? SharedDriveLink(fileID: file.id, resourceKey: state?.file.resourceKey ?? file.resourceKey) {
                        Link("在 Google Drive 中管理", destination: link.driveURL)
                    }
                }
            }
            .disabled(busy)
            .cinemaForm().navigationTitle("公开与分享").cinemaInlineTitle()
            .toolbar { Button("完成") { dismiss() }.disabled(busy) }
        }
        .tint(CinemaTheme.orange).cinemaSheetSize().interactiveDismissDisabled(busy)
        .task(id: app.auth.accountID) { await load() }
    }

    private func load() async {
        guard !busy else { return }
        error = nil
        guard let account = app.auth.accountID else {
            state = nil; loadedAccount = nil; error = "请先连接 Google Drive。"
            return
        }
        if loadedAccount != account {
            state = nil; loadedAccount = nil
        }
        busy = true
        defer { busy = false }
        do {
            let value = try await app.driveClient(for: account).sharingState(id: file.id, resourceKey: file.resourceKey)
            try Task.checkCancellation()
            guard app.auth.accountID == account else { return }
            receipt = app.preferences.string(forKey: receiptKey(account))
            state = value; loadedAccount = account
        } catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }

    private func changeSharing(revoke permissionID: String? = nil) {
        guard !busy, let account = app.auth.accountID, account == loadedAccount, let currentState = state else { return }
        busy = true; error = nil; notice = nil
        Task {
            defer { busy = false }
            do {
                if !app.isDemo { try await app.auth.enableVideoSharing(account: account) }
            } catch {
                self.error = error.localizedDescription
                return
            }
            guard app.auth.accountID == account else {
                self.error = CinemaError.notSignedIn.localizedDescription
                return
            }
            let client = app.driveClient(for: account)
            if let permissionID {
                let previousState = currentState
                let previousReceipt = receipt
                let optimisticState = currentState.removing(permissionID: permissionID)
                withAnimation(.snappy) {
                    state = optimisticState
                    receipt = nil
                }
                do {
                    try await client.revokePublishedVideo(using: currentState, permissionID: permissionID)
                    guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
                    app.preferences.removeObject(forKey: receiptKey(account))
                    notice = optimisticState.isPublic
                        ? "已撤回本 App 创建的权限，但仍有其他公开权限，请到 Google Drive 检查。"
                        : "已停止公开访问。Google 权限更新可能需要一些时间。"
                } catch {
                    if app.auth.accountID == account {
                        withAnimation(.snappy) {
                            state = previousState
                            receipt = previousReceipt
                        }
                    }
                    self.error = error.localizedDescription + " 请刷新共享状态后检查结果。"
                }
            } else {
                do {
                    if let created = try await client.publishVideo(using: currentState) {
                        guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
                        app.preferences.set(created.id, forKey: receiptKey(account))
                        withAnimation(.snappy) {
                            receipt = created.id
                            state = currentState.adding(created)
                        }
                    }
                } catch {
                    self.error = error.localizedDescription + " 请刷新共享状态后检查结果。"
                }
            }
        }
    }
}

struct SharedVideoImportView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?
    @State private var imported: IndexedFile?
    @State private var work: Task<Void, Never>?
    @State private var generation = UUID()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("粘贴 DriveCinema 或 Google Drive 视频链接", text: $app.sharedVideoInput, axis: .vertical)
                        .lineLimit(3...6).autocorrectionDisabled()
                        .accessibilityLabel("视频分享链接")
                    if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                    if busy { ProgressView("正在验证视频读取…") }
                    if app.auth.accountID == nil {
                        Button("连接 Google Drive 后打开") { app.login() }
                    } else {
                        Button("添加到片库并播放") { open() }.disabled(busy || app.sharedVideoInput.isEmpty)
                    }
                    if app.isDemo {
                        Button("填入演示视频链接") { app.sharedVideoInput = "drivecinema://watch?file=demo-0-1" }
                    }
                } footer: {
                    Text("使用你自己的 Google 账号播放。只有公开视频或你已有权限的视频才能打开；对方的其他文件不会被导入。")
                }
            }
            .cinemaForm().navigationTitle("打开分享的视频").cinemaInlineTitle()
            .toolbar { Button("取消") { work?.cancel(); dismiss() } }
        }
        .tint(CinemaTheme.orange).cinemaSheetSize()
        .onChange(of: app.sharedVideoInput) { _, _ in
            generation = UUID(); work?.cancel(); busy = false; error = nil; imported = nil
        }
        .onDisappear {
            work?.cancel()
            if let imported, imported.accountID == app.auth.accountID { app.playingFile = imported }
        }
    }

    private func open() {
        let id = UUID(); generation = id
        busy = true; error = nil; imported = nil
        work = Task {
            defer { if generation == id { busy = false } }
            do {
                let file = try await app.importSharedVideo(context: context)
                guard generation == id, !Task.isCancelled else { return }
                imported = file
                app.tab = 0
                dismiss()
            } catch is CancellationError { }
            catch { if generation == id { self.error = error.localizedDescription } }
        }
    }
}

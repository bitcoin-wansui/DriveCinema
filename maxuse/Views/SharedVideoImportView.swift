import SwiftUI
import SwiftData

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

import SwiftUI

/// Personal access tokens that let external AI clients (Claude, ChatGPT, …) manage this
/// account's cloud downloads through the server's MCP endpoint.
struct AIAccessView: View {
    @EnvironmentObject private var app: AppModel
    @State private var tokens: [AIAccessToken] = []
    @State private var created: AIAccessToken?
    @State private var label = "AI 助手"
    @State private var creating = false
    @State private var error: String?
    @State private var revoking: AIAccessToken?
    @State private var mcpURL: URL?
    @State private var loadSeq = 0
    @State private var pendingRevokes: Set<String> = []
    @State private var revokedAtSeq: [String: Int] = [:]

    var body: some View {
        Form {
            Section {
                Text("让 Claude、ChatGPT 等支持 MCP 的 AI 查看、添加、暂停或删除你的云端下载。令牌只能操作云端下载，不能访问 Google Drive 或影视库，可随时撤销。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let mcpURL { CopyRow(title: "MCP 地址", value: mcpURL.absoluteString) }
            }
            if let created, let secret = created.token, let mcpURL {
                Section {
                    Text("令牌只显示这一次，请现在复制保存。").font(.footnote).foregroundStyle(.orange)
                    CopyRow(title: "访问令牌", value: secret)
                    CopyRow(title: "Claude Code", value: "claude mcp add --transport http drivecinema \(mcpURL.absoluteString) --header \"Authorization: Bearer \(secret)\"")
                    CopyRow(title: "JSON 配置", value: Self.jsonConfiguration(url: mcpURL, token: secret))
                } header: { Text("新令牌 · \(created.label)") }
                .id(created.id)
            }
            Section {
                TextField("名称", text: $label).cinemaTextInput()
                Button { Task { await create() } } label: {
                    if creating { ProgressView() } else { Label("新建访问令牌", systemImage: "key.fill") }
                }
                .disabled(creating || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Section {
                if tokens.isEmpty { Text("还没有访问令牌").foregroundStyle(.secondary) }
                ForEach(tokens) { token in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(token.label)
                        Text(Self.usage(token)).font(.caption).foregroundStyle(.secondary)
                    }
                    .swipeActions { Button("撤销", role: .destructive) { revoking = token } }
                    .contextMenu { Button("撤销", systemImage: "xmark.circle", role: .destructive) { revoking = token } }
                }
            } header: { Text("已创建的令牌") }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
        .cinemaForm().navigationTitle("MCP 接入").cinemaInlineTitle().tint(CinemaTheme.orange)
        .task { await load() }
        .confirmationDialog("撤销「\(revoking?.label ?? "")」？", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            titleVisibility: .visible) {
            if let revoking { Button("撤销令牌", role: .destructive) { revoke(revoking) } }
        } message: { Text("使用这个令牌的 AI 将立即无法访问你的云端下载。") }
    }

    private func load() async {
        loadSeq += 1
        let seq = loadSeq
        error = nil
        do {
            let (client, session) = try app.cloudDownloads.authorizedClient()
            mcpURL = await client.mcpURL
            let fetched = try await client.aiTokens(token: session)
            let filtered = fetched.filter { token in
                !pendingRevokes.contains(token.id) && (revokedAtSeq[token.id] ?? 0) <= seq
            }
            tokens = filtered
            let fetchedIDs = Set(fetched.map(\.id))
            for (id, commitSeq) in revokedAtSeq where seq >= commitSeq && !fetchedIDs.contains(id) {
                revokedAtSeq[id] = nil
            }
        } catch {
            self.error = (error as? CinemaError)?.localizedDescription ?? "云端服务暂时无法连接，请稍后重试。"
        }
    }

    private func create() async {
        guard !creating else { return }
        creating = true; error = nil
        defer { creating = false }
        do {
            let (client, session) = try app.cloudDownloads.authorizedClient()
            if mcpURL == nil { mcpURL = await client.mcpURL }
            let newToken = try await client.createAIToken(label: label.trimmingCharacters(in: .whitespacesAndNewlines), token: session)
            created = newToken
            withAnimation(.snappy) {
                tokens.removeAll { $0.id == newToken.id }
                tokens.insert(newToken, at: 0)
            }
        } catch {
            self.error = (error as? CinemaError)?.localizedDescription ?? "云端服务暂时无法连接，请稍后重试。"
        }
    }

    private func revoke(_ token: AIAccessToken) {
        revoking = nil
        guard !pendingRevokes.contains(token.id) else { return }
        let originalIndex = tokens.firstIndex { $0.id == token.id }
        let originalCreated = (created?.id == token.id) ? created : nil
        pendingRevokes.insert(token.id)
        error = nil
        withAnimation(.snappy) {
            tokens.removeAll { $0.id == token.id }
            if created?.id == token.id { created = nil }
        }
        let downloads = app.cloudDownloads
        Task { @MainActor in
            do {
                let (client, session) = try downloads.authorizedClient()
                try await client.revokeAIToken(id: token.id, token: session)
                loadSeq += 1
                revokedAtSeq[token.id] = loadSeq
                pendingRevokes.remove(token.id)
            } catch {
                if Self.isNotFound(error) {
                    loadSeq += 1
                    revokedAtSeq[token.id] = loadSeq
                    pendingRevokes.remove(token.id)
                    return
                }
                pendingRevokes.remove(token.id)
                withAnimation(.snappy) {
                    if !tokens.contains(where: { $0.id == token.id }) {
                        let insertAt = min(originalIndex ?? tokens.count, tokens.count)
                        tokens.insert(token, at: insertAt)
                    }
                    if let originalCreated, created == nil {
                        created = originalCreated
                    }
                }
                self.error = (error as? CinemaError)?.localizedDescription ?? "撤销「\(token.label)」失败，请稍后重试。"
            }
        }
    }

    private static func isNotFound(_ error: Error) -> Bool {
        if case CinemaError.http(404) = error { return true }
        if let cinema = error as? CinemaError, let detail = cinema.errorDescription {
            return detail.contains("HTTP 404") || detail.contains("不存在")
        }
        return false
    }

    private static func usage(_ token: AIAccessToken) -> String {
        let created = Date(timeIntervalSince1970: token.created).formatted(date: .abbreviated, time: .omitted)
        let used = token.lastUsed.map { "最近使用 " + Date(timeIntervalSince1970: $0).formatted(.relative(presentation: .named)) } ?? "尚未使用"
        return "创建于 \(created) · \(used)"
    }

    static func jsonConfiguration(url: URL, token: String) -> String {
        """
        {"mcpServers":{"drivecinema":{"type":"http","url":"\(url.absoluteString)","headers":{"Authorization":"Bearer \(token)"}}}}
        """
    }
}

private struct CopyRow: View {
    let title: String
    let value: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Button(copied ? "已复制" : "复制") {
                    CinemaPlatform.copy(value)
                    copied = true
                }
                .font(.subheadline).buttonStyle(.borderless)
            }
            Text(value).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(4)
        }
        .onChange(of: value) { _, _ in
            copied = false
        }
    }
}

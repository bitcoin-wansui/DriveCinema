import SwiftUI
import SwiftData

struct MetadataMatchView: View {
    let files: [IndexedFile]
    private let tmdbToken: () -> String
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var kind: MediaKind
    @State private var results: [MetadataCandidate] = []
    @State private var fallbackMetadataByID: [Int: MediaMetadata] = [:]
    @State private var loading = false
    @State private var searched = false
    @State private var error: String?
    @State private var autoStatus: String?
    @State private var job: Task<Void, Never>?
    init(files: [IndexedFile], tmdbToken: @escaping () -> String = { KeychainStore.read("tmdb") }) {
        self.files = files
        self.tmdbToken = tmdbToken
        let parsed = files.first.map { FilenameParser.parse($0.name) }
        _query = State(initialValue: parsed?.title ?? "")
        _kind = State(initialValue: files.first?.isEpisode == true || parsed?.isEpisode == true ? .tv : .movie)
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("片名", text: $query).onSubmit { search() }.disabled(loading)
                        .onChange(of: query) { _, _ in results = []; searched = false; error = nil; autoStatus = nil }
                    Picker("类型", selection: $kind) { Text("电影").tag(MediaKind.movie); Text("电视剧").tag(MediaKind.tv) }
                        .pickerStyle(.segmented).disabled(loading)
                        .onChange(of: kind) { _, _ in results = []; searched = false; error = nil; autoStatus = nil }
                    Button("搜索 TMDB", action: search).disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || loading)
                    Button("自动匹配", systemImage: "wand.and.stars", action: matchAutomatically)
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || loading)
                }
                if loading { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
                if let autoStatus { Text(autoStatus).font(.subheadline).foregroundStyle(.secondary) }
                if searched && !loading && error == nil && results.isEmpty {
                    Text("没有找到匹配结果，试试原文片名或切换类型。")
                        .font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("tmdb.search.empty")
                }
                ForEach(results) { candidate in
                    Button { select(candidate) } label: {
                        HStack(spacing: 14) {
                            Artwork(path: candidate.posterPath).frame(width: 48, height: 72).clipShape(RoundedRectangle(cornerRadius: 7))
                            VStack(alignment: .leading, spacing: 5) { Text(candidate.displayTitle).foregroundStyle(.primary); Text(candidate.year).font(.caption).foregroundStyle(.secondary) }
                        }
                    }.disabled(loading)
                }
            }.cinemaForm().navigationTitle("纠正匹配").cinemaInlineTitle().tint(CinemaTheme.orange).cinemaSheetSize()
                .toolbar { Button("取消") { job?.cancel(); dismiss() } }
                .onDisappear { job?.cancel() }
        }
    }
    private func search() {
        guard !loading else { return }
        let capturedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !capturedQuery.isEmpty else { return }
        job?.cancel(); loading = true; error = nil; autoStatus = nil; searched = false; results = []; fallbackMetadataByID = [:]
        let capturedKind = kind
        job = Task {
            defer { loading = false }
            let token = (app.isDemo ? app.tmdbAccessToken : tmdbToken()).trimmingCharacters(in: .whitespacesAndNewlines)
            var tmdbSucceeded = false
            if !token.isEmpty {
                do {
                    let candidates = try await app.tmdb.search(query: capturedQuery, kind: capturedKind, token: token)
                    try Task.checkCancellation()
                    tmdbSucceeded = true
                    if !candidates.isEmpty || app.isDemo {
                        results = candidates; searched = true
                        return
                    }
                } catch {
                    if Task.isCancelled { return }
                    if token == "invalid" || (error as? CinemaError)?.localizedDescription.contains("HTTP 401") == true {
                        self.error = (error as? CinemaError)?.localizedDescription ?? "TMDB 凭据无效。"
                        return
                    }
                }
            }
            // Fallback to the index's TMDB-enriched catalog when TMDB token is absent or returned no hits.
            guard app.episodeUpdates.isConfigured else {
                if tmdbSucceeded { results = []; searched = true }
                else { self.error = "请先在「设置 → TMDB」保存 Read Access Token。" }
                return
            }
            do {
                let remote = try await app.episodeUpdates.searchRemoteCatalog(query: capturedQuery)
                try Task.checkCancellation()
                var fallbackMap: [Int: MediaMetadata] = [:]
                var mapped: [MetadataCandidate] = []
                for item in remote where item.kind == capturedKind && item.posterPath != nil {
                    let cid = item.tmdbID ?? item.id
                    if let meta = item.toMediaMetadata() { fallbackMap[cid] = meta }
                    let dateStr = item.year.map { "\($0)-01-01" }
                    mapped.append(MetadataCandidate(
                        id: cid,
                        title: item.kind == .movie ? item.title : nil,
                        name: item.kind == .tv ? item.title : nil,
                        releaseDate: item.kind == .movie ? dateStr : nil,
                        firstAirDate: item.kind == .tv ? dateStr : nil,
                        posterPath: item.posterPath,
                        originalTitle: item.titleOriginal,
                        originalName: item.titleOriginal,
                        overview: item.overview
                    ))
                }
                fallbackMetadataByID = fallbackMap
                results = mapped
                searched = true
            } catch {
                if !Task.isCancelled {
                    if tmdbSucceeded {
                        results = []
                        searched = true
                    } else {
                        self.error = (error as? CinemaError)?.localizedDescription ?? "搜索暂时不可用，请检查网络。"
                    }
                }
            }
        }
    }
    private func matchAutomatically() {
        job?.cancel(); loading = true; error = nil; autoStatus = "自动匹配中…"
        let title = query; let type = kind
        let names = files.map(\.name)
        job = Task {
            defer { loading = false }
            do {
                let result = try await app.matchPoster(files: files, title: title, kind: type)
                try Task.checkCancellation()
                guard names == files.map(\.name), !files.contains(where: { $0.isDeleted || $0.missing }) else {
                    throw CinemaError.configuration("文件已发生变化，请关闭后重新匹配。")
                }
                if let metadata = result.metadata {
                    try app.match(metadata, files: files, context: context); dismiss()
                } else { autoStatus = result.reason }
            } catch {
                if !Task.isCancelled {
                    autoStatus = nil
                    self.error = (error as? CinemaError)?.localizedDescription ?? "自动匹配失败，请检查网络后重试。"
                }
            }
        }
    }
    private func select(_ candidate: MetadataCandidate) {
        guard !loading else { return }
        error = nil
        let capturedKind = kind
        let fallback = fallbackMetadataByID[candidate.id]
        let token = (app.isDemo ? app.tmdbAccessToken : tmdbToken()).trimmingCharacters(in: .whitespacesAndNewlines)

        if let fallback {
            do {
                try app.match(fallback, files: files, context: context)
                dismiss()
                if !token.isEmpty {
                    let app = self.app
                    let context = self.context
                    let targetFiles = self.files
                    let candidateID = candidate.id
                    let account = app.auth.accountID
                    let expectedKey = account.map { "\($0):\(fallback.kind.rawValue):\(fallback.id)" }
                    Task {
                        guard let rich = try? await app.tmdb.details(id: candidateID, kind: capturedKind, token: token),
                              app.auth.accountID == account else { return }
                        let eligible = targetFiles.filter { !$0.isDeleted && !$0.missing && $0.metadataKey == expectedKey }
                        guard !eligible.isEmpty else { return }
                        try? app.match(rich, files: eligible, context: context)
                    }
                }
            } catch {
                self.error = (error as? CinemaError)?.localizedDescription ?? "资料保存失败，请稍后重试。"
            }
            return
        }

        loading = true
        job?.cancel()
        job = Task {
            defer { loading = false }
            do {
                let metadata = try await app.tmdb.details(id: candidate.id, kind: capturedKind, token: token)
                try Task.checkCancellation()
                try app.match(metadata, files: files, context: context)
                dismiss()
            } catch {
                if !Task.isCancelled {
                    self.error = (error as? CinemaError)?.localizedDescription ?? "资料保存失败，请稍后重试。"
                }
            }
        }
    }
}

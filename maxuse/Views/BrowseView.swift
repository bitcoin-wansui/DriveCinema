import SwiftUI

/// Browsing needs a TorrentClaw-compatible index set by the user; DriveCinema ships without one.
struct BrowseView: View {
    @EnvironmentObject private var app: AppModel
    var body: some View { BrowseGate(updates: app.episodeUpdates) }
}

private struct BrowseGate: View {
    @ObservedObject var updates: EpisodeUpdateModel
    var body: some View {
        if updates.isConfigured {
            // A new address starts with fresh feeds.
            BrowseCatalogView().id(updates.baseURL)
        } else {
            ScrollView {
                ContentUnavailableView {
                    Label("未配置片源索引", systemImage: "antenna.radiowaves.left.and.right.slash")
                } description: {
                    Text("DriveCinema 不内置任何片源。在「设置 → 片源索引」填写兼容 TorrentClaw API 的服务地址后，可在这里浏览、搜索并提交到云端下载。")
                } actions: {
                    NavigationLink("前往设置") { SettingsView() }.buttonStyle(.bordered)
                }
                .padding(.top, 60)
            }
            .background(CinemaTheme.canvas)
            .navigationTitle("浏览")
        }
    }
}

/// Popular movies and shows from the configured index; a title opens the same download sheet as search.
private struct BrowseCatalogView: View {
    private enum Filter: Int, CaseIterable, Identifiable {
        case all, movie, tv
        var id: Int { rawValue }
        var title: String { ["全部", "电影", "剧集"][rawValue] }
        var kind: MediaKind? { self == .movie ? .movie : self == .tv ? .tv : nil }
    }

    private struct SearchKey: Equatable {
        let query: String
        let retryID: UUID
    }

    private struct FeedState {
        var items: [TorrentClawMediaItem] = []
        var page = 0
        var hasMore = true
        var loaded = false
    }

    @EnvironmentObject private var app: AppModel
    @State private var filter = Filter.all
    @State private var feeds: [Filter: FeedState] = [:]
    @State private var loadingFilters: Set<Filter> = []
    @State private var errorsByFilter: [Filter: String] = [:]
    /// Bumped on every explicit reload per filter, so stale pages are dropped.
    @State private var generationByFilter: [Filter: Int] = [:]
    @State private var search = ""
    @State private var results: [TorrentClawMediaItem] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var searchRetryID = UUID()
    @State private var skipSearchDebounce = false
    @State private var selected: TorrentClawMediaItem?

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var currentFeed: FeedState { feeds[filter] ?? FeedState() }
    private var isLoadingCurrentFilter: Bool { loadingFilters.contains(filter) }
    private var currentFilterError: String? { errorsByFilter[filter] }
    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 170), spacing: 12, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if query.isEmpty {
                    Picker("类型", selection: $filter) {
                        ForEach(Filter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    grid(currentFeed.items, paging: true)
                    footer
                } else if searching {
                    ProgressView("正在搜索…").frame(maxWidth: .infinity).padding(.top, 40)
                } else if let searchError {
                    VStack(spacing: 8) {
                        Text(searchError).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("重试") {
                            skipSearchDebounce = true
                            searchRetryID = UUID()
                        }
                    }
                    .frame(maxWidth: .infinity).padding(.top, 40)
                } else if results.isEmpty {
                    Text("片源索引中没有找到「\(query)」").font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else {
                    grid(results, paging: false)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(CinemaTheme.canvas)
        .navigationTitle("浏览")
        .searchable(text: $search, prompt: "搜索电影、剧集")
        .refreshable {
            if query.isEmpty {
                await reload(for: filter)
            } else {
                skipSearchDebounce = true
                searchRetryID = UUID()
            }
        }
        // Cached per filter so switching 全部/电影/剧集 is instant; only an unloaded/empty tab fetches.
        .task(id: filter) {
            let feed = feeds[filter] ?? FeedState()
            if !feed.loaded || (feed.items.isEmpty && errorsByFilter[filter] != nil) {
                await loadMore(for: filter)
            }
        }
        .task(id: SearchKey(query: query, retryID: searchRetryID)) {
            let currentQuery = query
            guard !currentQuery.isEmpty else {
                results = []
                searchError = nil
                searching = false
                skipSearchDebounce = false
                return
            }
            let immediate = skipSearchDebounce
            skipSearchDebounce = false
            results = []
            searchError = nil
            searching = true
            do {
                if !immediate {
                    try await Task.sleep(nanoseconds: 350_000_000)
                }
                try Task.checkCancellation()
                let found = try await app.episodeUpdates.searchRemoteCatalog(query: currentQuery)
                guard !Task.isCancelled, currentQuery == query else { return }
                results = found
                searchError = nil
                searching = false
            } catch {
                let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled
                guard !cancelled, currentQuery == query else { return }
                results = []
                searchError = (error as? CinemaError)?.localizedDescription ?? "无法连接片源索引，请稍后重试。"
                searching = false
            }
        }
        .sheet(item: $selected) { TorrentClawMediaSheet(item: $0) }
    }

    private func grid(_ list: [TorrentClawMediaItem], paging: Bool) -> some View {
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(list) { item in
                Button { selected = item } label: { BrowseCard(item: item) }
                    .buttonStyle(.plain)
                    .onAppear {
                        if paging, item.id == list.last?.id {
                            let targetFilter = filter
                            Task { await loadMore(for: targetFilter) }
                        }
                    }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if isLoadingCurrentFilter {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 16)
        } else if let error = currentFilterError {
            VStack(spacing: 8) {
                Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("重试") {
                    let targetFilter = filter
                    Task {
                        if (feeds[targetFilter]?.items.isEmpty ?? true) {
                            await reload(for: targetFilter)
                        } else {
                            await loadMore(for: targetFilter)
                        }
                    }
                }
            }.frame(maxWidth: .infinity).padding(.vertical, 16)
        } else if currentFeed.items.isEmpty {
            Text("暂无热门内容").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
        }
    }

    private func reload(for targetFilter: Filter) async {
        generationByFilter[targetFilter, default: 0] += 1
        feeds[targetFilter] = FeedState()
        errorsByFilter[targetFilter] = nil
        loadingFilters.remove(targetFilter)
        await loadMore(for: targetFilter)
    }

    private func loadMore(for targetFilter: Filter) async {
        let existing = feeds[targetFilter] ?? FeedState()
        guard !loadingFilters.contains(targetFilter), existing.hasMore else { return }
        let currentGen = generationByFilter[targetFilter, default: 0]
        let nextPage = existing.page + 1
        loadingFilters.insert(targetFilter)
        defer {
            if currentGen == generationByFilter[targetFilter, default: 0] {
                loadingFilters.remove(targetFilter)
            }
        }
        do {
            let next = try await app.episodeUpdates.catalogClient().popular(kind: targetFilter.kind, page: nextPage, apiKey: app.episodeUpdates.apiKey)
            guard currentGen == generationByFilter[targetFilter, default: 0] else { return }
            var updated = feeds[targetFilter] ?? FeedState()
            let known = Set(updated.items.map(\.id))
            updated.items += next.items.filter { !known.contains($0.id) }
            updated.page = nextPage
            updated.hasMore = next.hasMore
            updated.loaded = true
            feeds[targetFilter] = updated
            errorsByFilter[targetFilter] = nil
        } catch {
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            guard currentGen == generationByFilter[targetFilter, default: 0], !cancelled else { return }
            errorsByFilter[targetFilter] = (error as? CinemaError)?.localizedDescription ?? "无法连接片源索引，请稍后重试。"
        }
    }
}

private struct BrowseCard: View {
    let item: TorrentClawMediaItem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Artwork(path: item.posterPath, symbol: item.kind == .tv ? "tv" : "film", size: "w342")
                .aspectRatio(2 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topLeading) {
                    if item.kind == .tv {
                        Text("剧集").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule()).padding(6)
                    }
                }
            Text(item.title).font(.footnote.weight(.semibold)).lineLimit(1)
            Text([item.year.map(String.init), item.rating.map { "★ " + $0 }].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

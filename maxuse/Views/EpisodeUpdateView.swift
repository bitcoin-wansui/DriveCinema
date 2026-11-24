import SwiftUI
import SwiftData

struct EpisodeUpdateView: View {
    let entry: LibraryEntry
    var initialSeason: Int? = nil
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    private struct LoadKey: Equatable {
        let season: Int
        let episode: Int
        let reloadID: UUID?
    }

    @State private var selectedSeason: Int
    @State private var selectedEpisode: Int
    @State private var reloadID: UUID?
    @State private var loading = false
    @State private var queuedHashes: Set<String> = []
    @State private var candidates: [EpisodeTorrentCandidate] = []
    @State private var catalog: SeriesEpisodeCatalog?
    @State private var profile = ExistingEpisodeProfile()
    @State private var showAlternates = false
    @State private var errorMessage: String?

    init(entry: LibraryEntry, initialSeason: Int? = nil) {
        self.entry = entry
        self.initialSeason = initialSeason
        let season = initialSeason ?? entry.representative.season ?? 1
        _selectedSeason = State(initialValue: season)
        _selectedEpisode = State(initialValue: Self.latestEpisode(in: entry, season: season, catalog: nil) + 1)
    }

    /// The newest episode the library holds in a season, by the catalog's numbering once it is known.
    private static func latestEpisode(in entry: LibraryEntry, season: Int, catalog: SeriesEpisodeCatalog?) -> Int {
        entry.files.compactMap { EpisodeUpdateModel.place(of: $0, catalog: catalog) }
            .filter { $0.season == season }.map(\.episode).max() ?? 0
    }

    /// Files that keep counting across seasons ("- 31") open on a number their season does not have.
    /// Once the season lengths are known, move an untouched selection to the first episode still missing.
    private func alignSelection(with catalog: SeriesEpisodeCatalog) {
        let season = initialSeason ?? entry.representative.season ?? 1
        guard selectedSeason == season,
              selectedEpisode == Self.latestEpisode(in: entry, season: season, catalog: nil) + 1 else { return }
        let places = entry.files.compactMap { EpisodeUpdateModel.place(of: $0, catalog: catalog) }
        guard let newest = entry.files.filter({ ($0.season ?? 1) == season })
            .compactMap({ EpisodeUpdateModel.place(of: $0, catalog: catalog) })
            .max(by: { ($0.season, $0.episode) < ($1.season, $1.episode) }) else { return }
        var next = TorrentClawClient.nextTarget(afterSeason: newest.season, episode: newest.episode, catalog: catalog)
        while places.contains(where: { $0 == next }) {
            next = TorrentClawClient.nextTarget(afterSeason: next.season, episode: next.episode, catalog: catalog)
        }
        guard next != (selectedSeason, selectedEpisode) else { return }
        selectedSeason = next.season
        selectedEpisode = next.episode
        reloadID = nil
    }

    private var updates: EpisodeUpdateModel { app.episodeUpdates }
    private var downloads: CloudDownloadModel { app.cloudDownloads }
    private var account: String { entry.representative.accountID }
    private var seriesID: String { EpisodeUpdateModel.seriesID(for: entry) }

    private var availableSeasons: [Int] {
        let fromFiles = Set(entry.files.compactMap(\.season))
        let fromCatalog = Set((catalog?.seasons ?? []).map(\.season).filter { $0 > 0 })
        let combined = fromFiles.union(fromCatalog)
        return combined.isEmpty ? [selectedSeason] : combined.sorted()
    }

    private var currentAvailability: EpisodeAvailability {
        updates.availability(
            season: selectedSeason,
            episode: selectedEpisode,
            seriesFiles: entry.files,
            metadata: entry.metadata,
            account: account,
            downloads: downloads
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                episodeSection
                autoUpdateSection
                if candidates.count > 1 {
                    alternatesSection
                }
            }
            .cinemaForm()
            .navigationTitle("追加剧集")
            .cinemaInlineTitle()
            .tint(CinemaTheme.orange)
            .cinemaSheetSize()
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        reloadID = UUID()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                    .accessibilityLabel("刷新片源")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                if !app.isDemo, downloads.session == nil {
                    let endpoint = app.preferences.string(forKey: "cloudDownload.baseURL") ?? CloudDownloadClient.defaultBaseURL
                    downloads.restore(account: account, endpoint: endpoint)
                }
                if let known = updates.catalogsBySeries[seriesID] { alignSelection(with: known) }
                _ = applyCached(season: selectedSeason, episode: selectedEpisode)
            }
            .task(id: LoadKey(season: selectedSeason, episode: selectedEpisode, reloadID: reloadID)) {
                await loadCandidates(season: selectedSeason, episode: selectedEpisode, forceRefresh: reloadID != nil)
            }
        }
    }

    private var episodeSection: some View {
        Section {
            HStack(spacing: 12) {
                if availableSeasons.count > 1 {
                    Menu {
                        ForEach(availableSeasons, id: \.self) { s in
                            Button("第 \(s) 季") { switchSeason(s) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("第 \(selectedSeason) 季").fontWeight(.semibold)
                            Image(systemName: "chevron.up.chevron.down").font(.caption2)
                        }.foregroundStyle(CinemaTheme.orange)
                    }
                } else {
                    Text("第 \(selectedSeason) 季").foregroundStyle(.secondary)
                }
                Text("第 \(selectedEpisode) 集").font(.headline).monospacedDigit()
                Spacer()
                Stepper("集数", value: $selectedEpisode, in: 1...500)
                    .labelsHidden()
                    .onChange(of: selectedEpisode) { _, _ in
                        reloadID = nil
                    }
            }

            if loading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在匹配第 \(selectedEpisode) 集片源…").font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    Button("重试") {
                        reloadID = UUID()
                    }
                }
            } else if let best = candidates.first {
                VStack(alignment: .leading, spacing: 8) {
                    Text(best.rawTitle)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                    Text(summaryLine(for: best))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    actionView(for: best)
                }
                .padding(.vertical, 4)
            } else {
                Text("暂未找到第 \(selectedEpisode) 集的可用片源。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
        } header: {
            Text(entry.title)
        }
    }

    private var autoUpdateSection: some View {
        Section {
            Toggle("看完自动下载下一集", isOn: Binding(
                get: { updates.isFollowing(seriesID: seriesID, account: account) },
                set: { enabled in
                    updates.setFollowing(enabled, seriesID: seriesID, account: account)
                }
            ))
        }
    }

    private var alternatesSection: some View {
        Section {
            DisclosureGroup(
                isExpanded: $showAlternates,
                content: {
                    ForEach(Array(candidates.dropFirst())) { candidate in
                        Button {
                            Task { await download(candidate) }
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(candidate.rawTitle)
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text(summaryLine(for: candidate))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if queuedHashes.contains(candidate.infoHash) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(CinemaTheme.orange)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .disabled(queuedHashes.contains(candidate.infoHash))
                    }
                },
                label: {
                    Text("更换其他片源（\(candidates.count - 1) 个）")
                        .font(.subheadline)
                }
            )
        }
    }

    @ViewBuilder
    private func actionView(for candidate: EpisodeTorrentCandidate) -> some View {
        if queuedHashes.contains(candidate.infoHash) {
            Label("已加入云端下载队列", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(CinemaTheme.orange)
        } else {
            switch currentAvailability {
            case .inLibrary(_, let watched):
                Label(watched ? "已在片库 · 已看" : "已在片库", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.green)
            case .inCloudDownload(_, let state):
                Label(state == "uploaded" ? "云端下载已完成" : "已在云端下载队列", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CinemaTheme.orange)
            case .missing:
                Button {
                    Task { await download(candidate) }
                } label: {
                    Label(candidate.isPack ? "下载合集（含第 \(selectedEpisode) 集）" : "下载第 \(selectedEpisode) 集", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func summaryLine(for candidate: EpisodeTorrentCandidate) -> String {
        var parts: [String] = []
        if candidate.isPack {
            parts.append("合集 \(candidate.packEpisodes?.count ?? 0) 集")
        }
        if candidate.hasChineseSubtitles {
            parts.append("中文字幕")
        }
        let reasons = EpisodeTorrentMatcher.matchReasons(candidate, for: profile)
        if let firstGroup = reasons.first(where: { $0.hasPrefix("同发布组") }) {
            parts.append(firstGroup)
        } else if let group = candidate.releaseGroup, !group.isEmpty {
            parts.append(group)
        }
        if let quality = candidate.quality {
            parts.append(quality.uppercased())
        }
        if let size = candidate.sizeBytes, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        parts.append("\(candidate.seeders) 做种")
        return parts.joined(separator: " · ")
    }

    private func switchSeason(_ newSeason: Int) {
        selectedSeason = newSeason
        selectedEpisode = Self.latestEpisode(in: entry, season: newSeason, catalog: catalog) + 1
        reloadID = nil
    }

    @discardableResult
    private func applyCached(season: Int, episode: Int) -> Bool {
        guard let cached = updates.cachedCandidates(seriesID: seriesID, season: season, episode: episode) else {
            return false
        }
        profile = cached.profile
        candidates = cached.ranked
        catalog = updates.catalogsBySeries[seriesID]
        errorMessage = nil
        loading = false
        return true
    }

    private func loadCandidates(season: Int, episode: Int, forceRefresh: Bool = false) async {
        if !forceRefresh, applyCached(season: season, episode: episode) { return }
        loading = true
        errorMessage = nil
        candidates = []
        do {
            let result = try await updates.fetchCandidates(
                for: entry.files,
                metadata: entry.metadata,
                referenceFile: entry.representative,
                season: season,
                episode: episode,
                downloads: downloads,
                forceRefresh: forceRefresh
            )
            guard !Task.isCancelled, season == selectedSeason, episode == selectedEpisode else { return }
            let firstCatalog = catalog == nil
            catalog = result.catalog
            profile = result.profile
            candidates = result.ranked
            loading = false
            if firstCatalog, let known = result.catalog {
                alignSelection(with: known)
            }
        } catch is CancellationError {
            if season == selectedSeason && episode == selectedEpisode { loading = false }
        } catch {
            if season == selectedSeason && episode == selectedEpisode { loading = false }
            guard !Task.isCancelled, (error as? URLError)?.code != .cancelled,
                  season == selectedSeason, episode == selectedEpisode else { return }
            errorMessage = (error as? CinemaError)?.localizedDescription ?? "无法连接片源索引，请稍后重试。"
        }
    }

    private func download(_ candidate: EpisodeTorrentCandidate) async {
        guard !queuedHashes.contains(candidate.infoHash) else { return }
        errorMessage = nil
        let hash = candidate.infoHash
        withAnimation(.snappy) { _ = queuedHashes.insert(hash) }
        let files = entry.files
        let metadata = entry.metadata
        let currentCatalog = catalog
        let updatesModel = updates
        let downloadsModel = downloads
        let appModel = app
        let modelContext = context
        Task { @MainActor in
            if let err = await updatesModel.queueCandidate(
                candidate,
                seriesFiles: files,
                metadata: metadata,
                catalog: currentCatalog,
                downloads: downloadsModel,
                auth: appModel.auth
            ) {
                withAnimation(.snappy) { _ = queuedHashes.remove(hash) }
                errorMessage = err
            } else {
                appModel.monitorCloudDownloads(context: modelContext)
            }
        }
    }
}

// MARK: - Global TorrentClaw Search Result Download Sheet

struct TorrentClawMediaSheet: View {
    private struct TorrentLoadKey: Equatable {
        let season: Int
        let episode: Int
        let reloadID: UUID?
    }

    let item: TorrentClawMediaItem
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSeason: Int
    @State private var selectedEpisode: Int = 1
    @State private var reloadID: UUID?
    @State private var loading = false
    @State private var queuedHashes: Set<String> = []
    @State private var candidates: [EpisodeTorrentCandidate] = []
    /// Browse results arrive without seasons; they are looked up when the sheet opens.
    @State private var seasons: [SeriesEpisodeCatalog.SeasonInfo]?
    @State private var errorMessage: String?

    init(item: TorrentClawMediaItem) {
        self.item = item
        let firstSeason = item.seasons.map(\.season).filter { $0 > 0 }.sorted().first ?? 1
        _selectedSeason = State(initialValue: firstSeason)
    }

    private var updates: EpisodeUpdateModel { app.episodeUpdates }
    private var downloads: CloudDownloadModel { app.cloudDownloads }
    private var account: String { app.auth.accountID ?? "" }

    private var availableSeasons: [Int] {
        let numbers = (seasons ?? item.seasons).map(\.season).filter { $0 > 0 }.sorted()
        return numbers.isEmpty ? [1] : numbers
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { overviewHeader }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                Section {
                    if item.kind == .tv {
                        HStack(spacing: 12) {
                            if availableSeasons.count > 1 {
                                Menu {
                                    ForEach(availableSeasons, id: \.self) { s in
                                        Button("第 \(s) 季") {
                                            selectedSeason = s
                                            selectedEpisode = 1
                                            reloadID = nil
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text("第 \(selectedSeason) 季").fontWeight(.semibold)
                                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                                    }.foregroundStyle(CinemaTheme.orange)
                                }
                            } else {
                                Text("第 \(selectedSeason) 季").foregroundStyle(.secondary)
                            }
                            Text("第 \(selectedEpisode) 集").font(.headline).monospacedDigit()
                            Spacer()
                            Stepper("集数", value: $selectedEpisode, in: 1...500)
                                .labelsHidden()
                                .onChange(of: selectedEpisode) { _, _ in
                                    reloadID = nil
                                }
                        }
                    }

                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在筛选优质片源…").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else if let errorMessage {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(errorMessage).font(.footnote).foregroundStyle(.red)
                            Button("重试") { reloadID = UUID() }
                        }
                    } else if let best = candidates.first {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(best.rawTitle)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            Text(summaryLine(for: best))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            if queuedHashes.contains(best.infoHash) {
                                Label("已加入云端下载队列", systemImage: "checkmark.circle.fill")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(CinemaTheme.orange)
                            } else {
                                Button {
                                    Task { await download(best) }
                                } label: {
                                    Label(
                                        item.kind != .tv ? "下载到云端片库"
                                            : best.isPack ? "下载合集到片库（含第 \(selectedEpisode) 集）" : "下载第 \(selectedEpisode) 集到片库",
                                        systemImage: "arrow.down.circle.fill"
                                    )
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        Text("暂未找到可用片源。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    }
                } header: {
                    Text("推荐片源")
                }

                if !loading, errorMessage == nil, candidates.count > 1 {
                    Section {
                        ForEach(Array(candidates.dropFirst())) { candidate in
                            alternateRow(candidate)
                        }
                    } header: {
                        Text("其他片源（\(candidates.count - 1) 个）")
                    }
                }
            }
            .cinemaForm()
            .navigationTitle(item.kind == .tv ? "剧集下载" : "影片下载")
            .cinemaInlineTitle()
            .tint(CinemaTheme.orange)
            .cinemaSheetSize()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                if !app.isDemo, downloads.session == nil, !account.isEmpty {
                    let endpoint = app.preferences.string(forKey: "cloudDownload.baseURL") ?? CloudDownloadClient.defaultBaseURL
                    downloads.restore(account: account, endpoint: endpoint)
                }
            }
            .task(id: item.id) {
                guard item.kind == .tv, item.seasons.isEmpty, seasons == nil else { return }
                var titles = [item.title]
                if let original = item.titleOriginal, !original.isEmpty { titles.append(original) }
                let catalog = try? await updates.catalogClient().fetchSeriesCatalog(
                    tmdbID: item.tmdbID, imdbID: item.imdbID, titles: titles, apiKey: updates.apiKey)
                guard !Task.isCancelled else { return }
                seasons = catalog?.seasons ?? []
                if let first = availableSeasons.first, !availableSeasons.contains(selectedSeason) {
                    selectedSeason = first
                }
            }
            .task(id: TorrentLoadKey(season: selectedSeason, episode: selectedEpisode, reloadID: reloadID)) {
                await loadTorrents(season: selectedSeason, episode: selectedEpisode)
            }
        }
    }

    private var overviewHeader: some View {
        HStack(alignment: .top, spacing: 14) {
            Artwork(path: item.posterPath, symbol: item.kind == .tv ? "tv" : "film", size: "w342")
                .frame(width: 92, height: 138)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title).font(.headline).lineLimit(2)
                if let original = item.titleOriginal, !original.isEmpty, original != item.title {
                    Text(original).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                let facts = [item.year.map(String.init), item.rating.map { "★ " + $0 }, item.genres.prefix(2).joined(separator: " / ")]
                    .compactMap { $0 }.filter { !$0.isEmpty }
                if !facts.isEmpty {
                    Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let overview = item.overview, !overview.isEmpty {
                    Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Alternates stay visible under the recommendation, but quieter than it.
    private func alternateRow(_ candidate: EpisodeTorrentCandidate) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.rawTitle)
                    .font(.footnote)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(2)
                Text(summaryLine(for: candidate))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if queuedHashes.contains(candidate.infoHash) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(CinemaTheme.orange)
                    .accessibilityLabel("已加入云端下载队列")
            } else {
                Button {
                    Task { await download(candidate) }
                } label: {
                    Image(systemName: "arrow.down.circle").font(.title3)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("下载此片源")
            }
        }
        .padding(.vertical, 2)
    }

    private func summaryLine(for candidate: EpisodeTorrentCandidate) -> String {
        var parts: [String] = []
        if candidate.isPack {
            parts.append("合集 \(candidate.packEpisodes?.count ?? 0) 集")
        }
        if candidate.hasChineseSubtitles {
            parts.append("中文字幕")
        }
        if let group = candidate.releaseGroup, !group.isEmpty {
            parts.append(group)
        }
        if let quality = candidate.quality {
            parts.append(quality.uppercased())
        }
        if let size = candidate.sizeBytes, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        parts.append("\(candidate.seeders) 做种")
        return parts.joined(separator: " · ")
    }

    private func loadTorrents(season: Int, episode: Int) async {
        loading = true
        errorMessage = nil
        candidates = []
        do {
            let list = try await updates.fetchRemoteItemTorrents(
                item: item,
                season: season,
                episode: episode,
                downloads: downloads
            )
            guard !Task.isCancelled, season == selectedSeason, episode == selectedEpisode else { return }
            candidates = list
            loading = false
        } catch is CancellationError {
            if season == selectedSeason && episode == selectedEpisode { loading = false }
        } catch {
            if season == selectedSeason && episode == selectedEpisode { loading = false }
            guard !Task.isCancelled, (error as? URLError)?.code != .cancelled,
                  season == selectedSeason, episode == selectedEpisode else { return }
            errorMessage = (error as? CinemaError)?.localizedDescription ?? "无法连接片源索引，请稍后重试。"
        }
    }

    private func download(_ candidate: EpisodeTorrentCandidate) async {
        guard !queuedHashes.contains(candidate.infoHash) else { return }
        errorMessage = nil
        let hash = candidate.infoHash
        withAnimation(.snappy) { _ = queuedHashes.insert(hash) }
        if !account.isEmpty, let metadata = item.toMediaMetadata() {
            let targetKey = "\(account):\(metadata.kind.rawValue):\(metadata.id)"
            var descriptor = FetchDescriptor<MediaItem>(predicate: #Predicate { $0.key == targetKey })
            descriptor.fetchLimit = 1
            if (try? context.fetch(descriptor).first) == nil,
               let mediaItem = try? MediaItem(accountID: account, metadata: metadata) {
                context.insert(mediaItem)
                try? context.save()
            }
        }
        let updatesModel = updates
        let downloadsModel = downloads
        let appModel = app
        let modelContext = context
        let currentItem = item
        let currentAccount = account
        Task { @MainActor in
            if let err = await updatesModel.queueRemoteItemCandidate(
                candidate,
                item: currentItem,
                account: currentAccount,
                downloads: downloadsModel,
                auth: appModel.auth
            ) {
                withAnimation(.snappy) { _ = queuedHashes.remove(hash) }
                errorMessage = err
            } else {
                appModel.monitorCloudDownloads(context: modelContext)
            }
        }
    }
}

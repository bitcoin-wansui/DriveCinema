import SwiftUI
import SwiftData

struct MediaDetailView: View {
    let entry: LibraryEntry
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var items: [MediaItem]
    @Query private var allFiles: [IndexedFile]
    @State private var selectedKey: String
    @State private var season: Int
    @State private var expanded = false
    @State private var matching = false
    @State private var fileInfo = false
    @State private var sharingFile: DriveFile?
    @State private var caching = false
    @State private var updatingEpisodes = false
    @State private var refreshing = false
    @State private var headerFade = HeaderFade()
    @State private var deletion: LibraryDeletionPlan?
    @State private var authorizingDeletion = false

    init(entry: LibraryEntry) {
        self.entry = entry
        _selectedKey = State(initialValue: entry.representative.key)
        _season = State(initialValue: entry.representative.season ?? 1)
    }
    private var selected: IndexedFile { entry.files.first { $0.key == selectedKey } ?? entry.representative }
    private var metadata: MediaMetadata? { if entry.isCollection { return entry.metadata }; return items.first { $0.key == selected.metadataKey }?.metadata ?? entry.metadata }
    private var title: String { entry.isCollection ? entry.title : metadata?.title ?? entry.title }
    private var episodes: [IndexedFile] { entry.files.filter { $0.season == season } }
    private var runtime: String? {
        var minutes = 0
        if selected.duration > 0 { minutes = Int(selected.duration / 60) }
        else if let milliseconds = selected.driveFile?.videoMediaMetadata?.durationMillis, let duration = Double(milliseconds) { minutes = Int(duration / 60_000) }
        else if let runtime = metadata?.runtime { minutes = runtime }
        guard minutes > 0 else { return nil }
        return minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分" : "\(minutes) 分钟"
    }
    private var resolution: String? {
        guard let width = selected.driveFile?.videoMediaMetadata?.width, let height = selected.driveFile?.videoMediaMetadata?.height else { return nil }
        if width >= 3800 || height >= 2100 { return "4K" }
        if width >= 1900 || height >= 1060 { return "1080P" }
        if width >= 1270 || height >= 710 { return "720P" }
        return "\(height)P"
    }
    private var year: String? {
        if let year = metadata?.year, !year.isEmpty { return year }
        return selected.year.map(String.init)
    }
    private func heroHeight(_ width: CGFloat) -> CGFloat { width < 700 ? min(width * 1.2, 560) : min(width * 0.5, 600) }

    var body: some View {
      GeometryReader { geometry in
        let width = geometry.size.width
        let compact = width < 700
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                ZStack(alignment: compact ? .bottom : .bottomLeading) {
                    Artwork(path: metadata?.backdropPath, symbol: entry.isSeries ? "tv" : "film", size: "w1280",
                            localFile: selected.localArtwork?.backdrop ?? entry.localBackdrop ?? entry.localPoster, accountID: selected.accountID, videoFile: selected.driveFile)
                        .frame(width: width, height: heroHeight(width))
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom).frame(height: 140)
                        Spacer()
                        LinearGradient(colors: [.clear, CinemaTheme.canvas.opacity(0.8), CinemaTheme.canvas], startPoint: .top, endPoint: .bottom).frame(height: heroHeight(width) * 0.55)
                    }
                    VStack(alignment: compact ? .center : .leading, spacing: 12) {
                        TitleArt(metadata: metadata, title: title, maxWidth: compact ? 260 : 380, alignment: compact ? .center : .leading)
                        facts
                        if let genres = metadata?.genres, !genres.isEmpty {
                            Text(genres.prefix(3).joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, compact ? 22 : 40).padding(.bottom, 4)
                }.frame(width: width, height: heroHeight(width)).clipped()

                VStack(alignment: .leading, spacing: 22) {
                    VStack(spacing: 10) {
                        Button { app.playingFile = selected } label: {
                            Label(playTitle, systemImage: "play.fill")
                                .font(.headline).frame(maxWidth: .infinity).frame(height: 50)
                                .foregroundStyle(.black).background(.white, in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain)
                        if selected.position > 0 {
                            Button { selected.position = 0; app.saveWatchState(selected, context: context); app.playingFile = selected } label: {
                                Label("从头播放", systemImage: "arrow.counterclockwise")
                                    .font(.headline).frame(maxWidth: .infinity).frame(height: 50)
                                    .foregroundStyle(.white).background(CinemaTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                            }.buttonStyle(.plain)
                        }
                    }.frame(maxWidth: compact ? .infinity : 360)

                    HStack(spacing: 0) {
                        action(selected.watched ? "已看" : "未看", icon: selected.watched ? "checkmark.circle.fill" : "checkmark.circle", active: selected.watched) {
                            let becomingWatched = Self.toggleWatched(selected)
                            app.saveWatchState(selected, context: context)
                            if becomingWatched {
                                app.triggerAutoEpisodeUpdateIfNeeded(for: selected, context: context)
                            }
                        }
                        action("收藏", icon: selected.isFavorite ? "bookmark.fill" : "bookmark", active: selected.isFavorite) {
                            selected.isFavorite.toggle(); app.saveWatchState(selected, context: context)
                        }
                        Menu {
                            Button("清除评分") { selected.personalRating = 0; app.saveWatchState(selected, context: context) }
                            ForEach(1...5, id: \.self) { rating in Button("\(rating) 星") { selected.personalRating = rating; app.saveWatchState(selected, context: context) } }
                        } label: {
                            actionLabel(selected.personalRating > 0 ? "\(selected.personalRating) 星" : "评分", icon: selected.personalRating > 0 ? "star.fill" : "star", active: selected.personalRating > 0)
                        }.accessibilityLabel("个人评分")
                        if let trailer = metadata?.trailer {
                            Link(destination: trailer) { actionLabel("预告片", icon: "play.rectangle", active: false) }
                        }
                    }.buttonStyle(.plain).frame(maxWidth: compact ? .infinity : 420)

                    if let overview = metadata?.overview, !overview.isEmpty {
                        Text(overview).font(.subheadline).foregroundStyle(.white.opacity(0.85)).lineSpacing(4)
                            .lineLimit(expanded ? nil : 4).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 760, alignment: .leading)
                            .contentShape(Rectangle()).onTapGesture { withAnimation { expanded.toggle() } }
                    } else if metadata == nil {
                        Button("匹配影片资料", systemImage: "magnifyingglass") { matching = true }.buttonStyle(.bordered)
                    }
                }.frame(width: max(0, width - (compact ? 44 : 80)), alignment: .leading).padding(.horizontal, compact ? 22 : 40)

                if entry.isSeries {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            Text("剧集").font(.title3.bold()); Spacer()
                            if app.episodeUpdates.isConfigured {
                                Button { updatingEpisodes = true } label: {
                                    Label("追加剧集", systemImage: "plus.circle.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(CinemaTheme.orange)
                                }.buttonStyle(.plain)
                            }
                            let seasons = Array(Set(entry.files.compactMap(\.season))).sorted()
                            if seasons.count > 1 {
                                Picker("季", selection: $season) { ForEach(seasons, id: \.self) { Text("第 \($0) 季").tag($0) } }.pickerStyle(.menu)
                            } else { Text("第 \(season) 季").font(.subheadline).foregroundStyle(.secondary) }
                        }.padding(.horizontal, compact ? 22 : 40)
                        if let updateStatus = app.episodeUpdates.statusBySeries[EpisodeUpdateModel.seriesID(for: entry)] {
                            Text(updateStatus)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(CinemaTheme.orange)
                                .padding(.horizontal, compact ? 22 : 40)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(episodes) { episode in
                                    Button { selectedKey = episode.key } label: { episodeCard(episode) }.buttonStyle(.plain)
                                }
                                if app.episodeUpdates.isConfigured {
                                    let nextEp = (episodes.compactMap(\.episode).max() ?? 0) + 1
                                    Button { updatingEpisodes = true } label: { appendEpisodeCard(nextEp) }.buttonStyle(.plain)
                                }
                            }.padding(.horizontal, compact ? 22 : 40)
                        }
                    }
                } else if entry.files.count > 1 {
                    Picker(entry.isCollection ? "视频" : "版本", selection: $selectedKey) { ForEach(entry.files) { Text($0.name).tag($0.key) } }
                        .pickerStyle(.menu).padding(.horizontal, compact ? 22 : 40)
                }

                if let cast = metadata?.cast, !cast.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("演职员").font(.title3.bold()).padding(.horizontal, compact ? 22 : 40)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 16) { ForEach(cast) { person in
                                VStack(spacing: 6) {
                                    Artwork(path: person.profilePath, symbol: "person.fill", size: "w185").frame(width: 76, height: 76).clipShape(Circle())
                                    Text(person.name).font(.caption.weight(.medium)).lineLimit(1)
                                    Text(person.role).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }.frame(width: 84)
                            } }.padding(.horizontal, compact ? 22 : 40)
                        }
                    }
                }
            }.frame(width: width).padding(.bottom, 40)
        }
        .ignoresSafeArea(.container, edges: .top)
        .heroHeaderFade(headerFade, heroHeight: heroHeight(geometry.size.width), barHeight: geometry.safeAreaInsets.top)
      }
        .background(CinemaTheme.canvas).tint(CinemaTheme.orange).cinemaInlineTitle().toolbarRole(.editor)
        #if os(iOS)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .toolbar {
          ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                if refreshing {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .frame(width: 28, height: 28)
                        .background(.black.opacity(0.35), in: Circle())
                        .accessibilityLabel("正在重新刮削影片资料")
                }
                Menu {
                    if entry.isSeries, app.episodeUpdates.isConfigured {
                        Button("追加剧集", systemImage: "plus.circle") { updatingEpisodes = true }
                    }
                    Button("公开与分享", systemImage: "square.and.arrow.up") { sharingFile = selected.driveFile }.disabled(selected.driveFile == nil)
                    Button("提前缓存", systemImage: "arrow.down.circle") { caching = true }.disabled(selected.driveFile == nil)
                    Button("纠正匹配", systemImage: "magnifyingglass") { matching = true }
                    Button(refreshing ? "正在重新刮削…" : "重新刮削", systemImage: "arrow.clockwise") { refreshMetadata() }.disabled(metadata == nil || refreshing)
                    Button("文件信息", systemImage: "info.circle") { fileInfo = true }
                    Divider()
                    Button(entry.isSeries ? "删除整部剧" : "删除", systemImage: "trash", role: .destructive) { prepareDeletion() }
                        .disabled(authorizingDeletion)
                } label: { Image(systemName: "ellipsis").font(.headline).foregroundStyle(.white).frame(width: 36, height: 36).background(.black.opacity(0.35), in: Circle()) }.accessibilityLabel("影片更多操作")
            }
          }
        }
        .confirmationDialog(deletionTitle, isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), titleVisibility: .visible) {
            if let deletion { Button("删除", role: .destructive) { delete(deletion) } }
        } message: { Text(deletionMessage) }
        .sheet(isPresented: $matching) { MetadataMatchView(files: entry.files) }
        .sheet(isPresented: $updatingEpisodes) { EpisodeUpdateView(entry: entry, initialSeason: season) }
        .sheet(isPresented: $fileInfo) { FileInfoView(file: selected) }
        .task(id: selected.accountID) {
            if app.cloudDownloads.session != nil && app.cloudDownloads.jobs.isEmpty {
                await app.cloudDownloads.refresh()
            }
        }
        .task(id: "\(entry.id)|\(season)") {
            guard entry.isSeries else { return }
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            let nextEp = (episodes.compactMap(\.episode).max() ?? 0) + 1
            _ = try? await app.episodeUpdates.fetchCandidates(
                for: entry.files,
                metadata: metadata,
                referenceFile: selected,
                season: season,
                episode: nextEp,
                downloads: app.cloudDownloads
            )
        }
        .sheet(item: $sharingFile) { VideoSharingView(file: $0) }
        .sheet(isPresented: $caching) {
            OfflineCacheView(
                files: entry.files,
                selectedKey: selectedKey,
                subtitles: Self.matchingSubtitles(for: entry.files, in: allFiles, accountID: selected.accountID)
            )
        }
    }
    @discardableResult
    static func toggleWatched(_ file: IndexedFile) -> Bool {
        let becomingWatched = !file.watched
        file.watchedOverride = becomingWatched ? 1 : 0
        if !becomingWatched {
            file.position = 0
        }
        return becomingWatched
    }
    static func shouldDismissAfterDeletion(entryFiles: [IndexedFile], removed: [IndexedFile]) -> Bool {
        guard !removed.isEmpty else { return false }
        let removedKeys = Set(removed.map(\.key))
        return entryFiles.allSatisfy { $0.missing || removedKeys.contains($0.key) }
    }
    static func matchingSubtitles(for videos: [IndexedFile], in allFiles: [IndexedFile], accountID: String) -> [IndexedFile] {
        let activeVideos = videos.filter { $0.accountID == accountID && !$0.missing }
        return allFiles.filter { subtitle in
            guard subtitle.accountID == accountID, subtitle.isSubtitle, !subtitle.missing,
                  let subParent = subtitle.driveFile?.parents?.first else { return false }
            let subBase = LibraryDeletionPlan.baseName(subtitle.name).lowercased()
            return activeVideos.contains { video in
                guard video.driveFile?.parents?.first == subParent else { return false }
                let videoBase = LibraryDeletionPlan.baseName(video.name).lowercased()
                return subBase == videoBase || subBase.hasPrefix(videoBase + ".")
            }
        }
    }
    private var deletionTitle: String { "删除「\(title)」？" }
    private var deletionMessage: String { deletion?.summary ?? "" }
    private func prepareDeletion() {
        guard !authorizingDeletion else { return }
        let hashes = entry.isSeries ? app.episodeUpdates.submittedHashes(seriesID: EpisodeUpdateModel.seriesID(for: entry), account: selected.accountID) : []
        deletion = LibraryDeletionPlan(entry: entry, allFiles: allFiles, downloads: app.cloudDownloads, submittedHashes: hashes)
    }
    private func delete(_ plan: LibraryDeletionPlan) {
        deletion = nil
        if app.isDemo || app.auth.canManageSharing {
            app.deleteOptimistically(plan, context: context)
            dismiss()
            return
        }
        authorizingDeletion = true
        Task {
            defer { authorizingDeletion = false }
            do {
                try await app.auth.enableDriveDeletion(account: plan.account)
                guard !Task.isCancelled else { return }
                app.deleteOptimistically(plan, context: context)
                dismiss()
            } catch is CancellationError {
            } catch { app.report(error) }
        }
    }
    private var playTitle: String {
        let episode = selected.isEpisode ? "第 \(selected.season ?? 1) 季第 \(selected.episode ?? 1) 集 · " : ""
        if selected.position > 0 && !selected.watched { return "继续 " + episode + ProgressPolicy.timestamp(selected.position) }
        return selected.isEpisode ? "播放 " + episode.dropLast(3) : "播放"
    }
    private var facts: some View {
        HStack(spacing: 8) {
            if let rating = metadata?.rating {
                Label { Text(rating, format: .number.precision(.fractionLength(1))) } icon: { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                    .labelStyle(.titleAndIcon).accessibilityLabel("TMDB 评分 \(rating, specifier: "%.1f")")
            }
            Text([year, runtime].compactMap { $0 }.joined(separator: " · "))
            if let rating = metadata?.certification { badge(rating) }
            if let resolution { badge(resolution) }
        }.font(.footnote.weight(.medium)).foregroundStyle(.white.opacity(0.85)).lineLimit(1).minimumScaleFactor(0.8)
    }
    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(.white.opacity(0.6), lineWidth: 1))
    }
    private func episodeCard(_ episode: IndexedFile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Artwork(path: metadata?.backdropPath, symbol: "play.rectangle", size: "w780", localFile: episode.localArtwork?.backdrop ?? entry.localBackdrop, accountID: episode.accountID, videoFile: episode.driveFile)
                .frame(width: 220, height: 124)
                .overlay(alignment: .bottom) { if episode.fraction > 0 && !episode.watched { ProgressBar(value: episode.fraction).padding(8) } }
                .overlay(alignment: .topTrailing) { if episode.watched { Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, CinemaTheme.orange).padding(8) } }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(episode.key == selected.key ? CinemaTheme.orange : .clear, lineWidth: 2))
            Text("第 \(episode.episode ?? 0) 集").font(.subheadline.weight(.semibold))
                .foregroundStyle(episode.key == selected.key ? CinemaTheme.orange : .primary)
        }.frame(width: 220, alignment: .leading)
    }
    private func appendEpisodeCard(_ nextEpisode: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(CinemaTheme.surface)
                VStack(spacing: 8) {
                    Image(systemName: "plus.circle.fill").font(.title).foregroundStyle(CinemaTheme.orange)
                    Text("自动匹配新剧集").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 220, height: 124)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(CinemaTheme.orange.opacity(0.45), lineWidth: 1))
            Text("追加第 \(nextEpisode) 集").font(.subheadline.weight(.semibold)).foregroundStyle(CinemaTheme.orange)
        }.frame(width: 220, alignment: .leading)
    }
    private func action(_ title: String, icon: String, active: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { actionLabel(title, icon: icon, active: active) }
    }
    private func actionLabel(_ title: String, icon: String, active: Bool) -> some View {
        VStack(spacing: 6) { Image(systemName: icon).font(.title3); Text(title).font(.caption) }
            .frame(maxWidth: .infinity).foregroundStyle(active ? CinemaTheme.orange : .white.opacity(0.85))
    }
    private func refreshMetadata() {
        guard let metadata else { return }; refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let refreshed = try await app.tmdb.details(id: metadata.id, kind: metadata.kind, token: app.tmdbAccessToken)
                try app.match(refreshed, files: entry.files, context: context)
            } catch { app.report(error) }
        }
    }
}

struct FileInfoView: View {
    let file: IndexedFile
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("文件名", value: file.name)
                LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: file.driveFile?.byteCount ?? 0, countStyle: .file))
                LabeledContent("MIME", value: file.driveFile?.mimeType ?? "未知")
                LabeledContent("首次发现", value: file.discoveredAt.formatted())
                LabeledContent("Drive 修改时间", value: file.driveFile?.modifiedTime ?? "未知")
                LabeledContent("观看位置", value: ProgressPolicy.timestamp(file.position))
            }.cinemaForm().navigationTitle("文件信息").cinemaInlineTitle().toolbar { Button("完成") { dismiss() } }
        }
        .tint(CinemaTheme.orange).cinemaSheetSize()
    }
}

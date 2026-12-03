import SwiftUI
import SwiftData

struct LibraryView: View {
    var collection: Int? = nil
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Query private var files: [IndexedFile]
    @Query private var items: [MediaItem]
    @Query private var roots: [LibraryRoot]
    @State private var search = ""
    @State private var alphabetical = false
    @State private var heroID: String?
    @State private var headerFade = HeaderFade()
    @State private var remoteResults: [TorrentClawMediaItem] = []
    @State private var searchingRemote = false
    @State private var selectedRemoteItem: TorrentClawMediaItem?
    private static let titles = ["影视库", "电影", "电视剧", "我的收藏", "全部影片"]
    init(collection: Int? = nil) { self.collection = collection }
    private var videos: [IndexedFile] { files.filter { $0.accountID == app.auth.accountID && !$0.isSubtitle && !$0.missing } }
    private var currentRoots: [LibraryRoot] { roots.filter { $0.accountID == app.auth.accountID } }
    private func filtered(_ all: [LibraryEntry], _ filter: Int) -> [LibraryEntry] {
        all.filter { entry in
            filter == 4 || (filter == 1 && !entry.isSeries) || (filter == 2 && entry.isSeries) || (filter == 3 && entry.files.contains(where: \.isFavorite))
        }
    }

    var body: some View {
        Group {
            if let collection { grid(collection) } else { home }
        }
        .background(CinemaTheme.canvas)
        .task(id: app.auth.accountID) { if collection == nil { app.ensureLibrary(context: context) } }
    }

    // MARK: Home

    private var home: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let all = LibraryEntry.group(files: videos, items: items, defaults: app.preferences)
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    if app.auth.accountID == nil {
                        SetupPanel().padding(.top, geometry.safeAreaInsets.top + 80)
                    } else if all.isEmpty {
                        VStack(spacing: 16) {
                            EmptyPanel(symbol: "film.stack", title: app.scanningRoots.isEmpty ? "片库还是空的" : "正在扫描 Drive…")
                            status
                            if app.scanningRoots.isEmpty {
                                Button("扫描整个云端硬盘") { app.addRoot(id: "root", name: "我的云端硬盘", context: context) }
                                    .buttonStyle(.borderedProminent)
                                Button("选择影视目录") { app.tab = 1 }
                            }
                        }.frame(maxWidth: .infinity).padding(.top, geometry.safeAreaInsets.top + 80)
                    } else {
                        hero(Array(all.prefix(6)), width: width, topInset: geometry.safeAreaInsets.top)
                        status.padding(.horizontal, 20)
                        let continued = all.filter { $0.latest.position > 0 && !$0.latest.watched }
                            .sorted { ($0.latest.progressUpdatedAt ?? .distantPast) > ($1.latest.progressUpdatedAt ?? .distantPast) }
                        if !continued.isEmpty {
                            row("继续观看", destination: nil) {
                                ForEach(continued) { entry in
                                    NavigationLink { MediaDetailView(entry: entry) } label: { ContinueCard(entry: entry, width: width < 700 ? 260 : 320) }
                                        .buttonStyle(.plain)
                                }
                            }
                        }
                        posterRow("最近添加", Array(all.prefix(20)), destination: 4, width: width)
                        posterRow("电影", filtered(all, 1), destination: 1, width: width)
                        posterRow("电视剧", filtered(all, 2), destination: 2, width: width)
                        posterRow("我的收藏", filtered(all, 3), destination: 3, width: width)
                    }
                }.padding(.bottom, 32)
            }
            .ignoresSafeArea(.container, edges: .top)
            .heroHeaderFade(headerFade, heroHeight: heroHeight(width), barHeight: geometry.safeAreaInsets.top)
        }
        .navigationTitle("影视库").cinemaInlineTitle().toolbarRole(.editor)
        .navigationDestination(isPresented: $app.showSettings) { AppSettingsView() }
        #if os(iOS)
        .toolbarBackground(.hidden, for: .navigationBar)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .principal) { Text("") }
            ToolbarItem(placement: .topBarLeading) {
                Image("BrandLogo").resizable().scaledToFit().frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 7)).accessibilityLabel("DriveCinema")
            }
            #endif
            #if os(iOS)
            ToolbarItem(placement: .primaryAction) {
                Button { app.showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("设置")
            }
            #endif
            ToolbarItemGroup(placement: .primaryAction) {
                NavigationLink { LibraryView(collection: 4) } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("搜索").disabled(app.auth.accountID == nil)
                Menu {
                    Button("打开分享的视频", systemImage: "link.badge.plus") { app.showSharedVideoImport = true }
                    Button("刷新影视库", systemImage: "arrow.clockwise") { refresh() }
                        .disabled(!app.scanningRoots.isEmpty)
                    Button("扫描整个云端硬盘", systemImage: "externaldrive") { app.addRoot(id: "root", name: "我的云端硬盘", context: context) }
                        .disabled(!app.scanningRoots.isEmpty)
                    Button("选择影视目录", systemImage: "folder.badge.plus") { app.tab = 1 }
                    Button("刮削缺失资料", systemImage: "sparkles") { app.autoMatchPosters(context: context, force: true) }
                        .disabled(app.matchingPosters)
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("影视库操作").disabled(app.auth.accountID == nil)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if !app.scanningRoots.isEmpty {
            let progress = app.scanProgress.values.reduce(LibraryScanProgress()) { result, value in
                LibraryScanProgress(folders: result.folders + value.folders, videos: result.videos + value.videos)
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("扫描中 · \(progress.folders) 个文件夹 · \(progress.videos) 个视频").font(.footnote).foregroundStyle(.secondary)
            }
        } else if app.matchingPosters {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(app.posterMatchProgress ?? "正在刮削…").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("停止") { app.cancelPosterMatching() }.font(.footnote)
            }
        }
    }

    private func heroHeight(_ width: CGFloat) -> CGFloat { width < 700 ? min(width * 1.42, 620) : min(width * 0.5, 600) }

    private func hero(_ featured: [LibraryEntry], width: CGFloat, topInset: CGFloat) -> some View {
        let height = heroHeight(width)
        return ZStack(alignment: .bottom) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(featured) { entry in
                        HeroCard(entry: entry, compact: width < 700).frame(width: width, height: height)
                    }
                }.scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging).scrollIndicators(.hidden).scrollPosition(id: $heroID)
            if featured.count > 1 {
                HStack(spacing: 6) {
                    ForEach(featured) { entry in
                        Circle().fill(.white.opacity(entry.id == (heroID ?? featured.first?.id) ? 0.9 : 0.3)).frame(width: 6, height: 6)
                    }
                }.padding(.bottom, 2)
            }
        }.frame(width: width, height: height)
    }

    private func posterRow(_ title: String, _ entries: [LibraryEntry], destination: Int, width: CGFloat) -> some View {
        Group {
            if !entries.isEmpty {
                row(title, destination: destination) {
                    ForEach(entries.prefix(20)) { entry in posterLink(entry).frame(width: width < 700 ? 116 : 150) }
                }
            }
        }
    }

    private func row<Content: View>(_ title: String, destination: Int?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                if let destination {
                    NavigationLink { LibraryView(collection: destination) } label: {
                        HStack(spacing: 6) {
                            Text(title)
                            Image(systemName: "chevron.right").font(.subheadline.weight(.bold)).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                } else { Text(title) }
            }.font(.title3.bold()).padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) { content() }.padding(.horizontal, 20)
            }
        }
    }

    private func refresh() {
        if currentRoots.isEmpty { app.addRoot(id: "root", name: "我的云端硬盘", context: context) }
        else { for root in currentRoots { app.scan(root, context: context) } }
    }

    // MARK: Grid

    private func grid(_ filter: Int) -> some View {
        let trimmedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var entries = filtered(LibraryEntry.group(files: videos, items: items, defaults: app.preferences), filter)
            .filter { trimmedSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(trimmedSearch) }
        if alphabetical { entries.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
        let columns = [GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 10)]
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !entries.isEmpty {
                    if !trimmedSearch.isEmpty {
                        Text("我的片库").font(.headline).padding(.horizontal, 16).padding(.top, 8)
                    }
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 6) {
                                posterLink(entry)
                                Text(entry.title).font(.footnote).lineLimit(1)
                            }
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 8)
                } else if trimmedSearch.isEmpty {
                    EmptyPanel(symbol: "film.stack", title: "这里还没有影片")
                }

                if !trimmedSearch.isEmpty, app.episodeUpdates.isConfigured {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Text("片源索引").font(.headline)
                            if searchingRemote { ProgressView().controlSize(.small) }
                            Spacer()
                        }.padding(.horizontal, 16)

                        if !remoteResults.isEmpty {
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                                ForEach(remoteResults) { item in
                                    Button {
                                        selectedRemoteItem = item
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            RemotePosterCard(item: item)
                                            Text(item.title).font(.footnote.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                                            Text([item.kind == .tv ? "剧集" : "电影", item.year.map(String.init), item.rating.map { "★ \($0)" }]
                                                .compactMap { $0 }.joined(separator: " · "))
                                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }.buttonStyle(.plain)
                                }
                            }.padding(.horizontal, 16)
                        } else if !searchingRemote {
                            Text("片源索引中没有找到「\(trimmedSearch)」")
                                .font(.footnote).foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                        }
                    }
                    .padding(.top, entries.isEmpty ? 12 : 4)
                    .padding(.bottom, 16)
                }
            }
        }
        .navigationTitle(Self.titles[filter]).toolbarRole(.editor)
        .searchable(text: $search, prompt: app.episodeUpdates.isConfigured ? "搜索片库与片源索引" : "搜索片库")
        .task(id: trimmedSearch) {
            guard !trimmedSearch.isEmpty, app.episodeUpdates.isConfigured else {
                remoteResults = []
                searchingRemote = false
                return
            }
            searchingRemote = true
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            let found = (try? await app.episodeUpdates.searchRemoteCatalog(query: trimmedSearch)) ?? []
            guard !Task.isCancelled else { return }
            remoteResults = found
            searchingRemote = false
        }
        .sheet(item: $selectedRemoteItem) { item in
            TorrentClawMediaSheet(item: item)
        }
        .toolbar {
            Menu {
                Picker("排序", selection: $alphabetical) {
                    Text("最近添加").tag(false)
                    Text("片名").tag(true)
                }
            } label: { Image(systemName: "arrow.up.arrow.down") }.accessibilityLabel("排序")
        }
    }

    private func posterLink(_ entry: LibraryEntry) -> some View {
        NavigationLink { MediaDetailView(entry: entry) } label: { PosterCard(entry: entry) }.buttonStyle(.plain)
    }
}

struct PosterCard: View {
    let entry: LibraryEntry
    @State private var artworkDisplay = ArtworkDisplay.placeholder
    var body: some View {
        Artwork(path: entry.metadata?.posterPath, symbol: entry.isSeries ? "tv" : "film", localFile: entry.localPoster, accountID: entry.representative.accountID, videoFile: entry.representative.driveFile, onDisplayChange: { artworkDisplay = $0 })
            .aspectRatio(2.0 / 3, contentMode: .fit)
            .overlay(alignment: .bottom) {
                if artworkDisplay != .poster {
                    Text(entry.title).font(.footnote.bold()).foregroundStyle(.white)
                        .multilineTextAlignment(.center).lineLimit(3).padding(10).frame(maxWidth: .infinity)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
                }
            }
            .overlay(alignment: .bottom) {
                if entry.representative.fraction > 0 && !entry.representative.watched { ProgressBar(value: entry.representative.fraction).padding(6) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel(entry.title)
    }
}

private struct RemotePosterCard: View {
    let item: TorrentClawMediaItem
    @EnvironmentObject private var app: AppModel
    @State private var image: CinemaImage?
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LinearGradient(colors: [Color(white: 0.17), Color(white: 0.10)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: item.kind == .tv ? "tv" : "film")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.white.opacity(0.25))
                if let image {
                    Image(cinemaImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                } else {
                    VStack {
                        Spacer()
                        Text(item.title).font(.footnote.bold()).foregroundStyle(.white)
                            .multilineTextAlignment(.center).lineLimit(3).padding(10).frame(maxWidth: .infinity)
                            .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
                    }
                }
            }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .aspectRatio(2.0 / 3, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .task(id: item.posterURL) {
            image = nil
            guard let url = item.posterURL else { return }
            image = try? await app.artwork.image(url: url)
        }
    }
}


struct ProgressBar: View {
    let value: Double
    var color = CinemaTheme.orange
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3))
                Capsule().fill(color).frame(width: geometry.size.width * min(max(value, 0), 1))
            }
        }.frame(height: 3)
    }
}

private struct HeroCard: View {
    let entry: LibraryEntry
    let compact: Bool
    @EnvironmentObject private var app: AppModel
    var body: some View {
        ZStack(alignment: compact ? .bottom : .bottomLeading) {
            NavigationLink { MediaDetailView(entry: entry) } label: {
                Group {
                    if compact {
                        Artwork(path: entry.metadata?.posterPath, symbol: entry.isSeries ? "tv" : "film", size: "w780", localFile: entry.localPoster, accountID: entry.representative.accountID, videoFile: entry.representative.driveFile)
                    } else {
                        Artwork(path: entry.metadata?.backdropPath, symbol: entry.isSeries ? "tv" : "film", size: "w1280", localFile: entry.localBackdrop ?? entry.localPoster, accountID: entry.representative.accountID, videoFile: entry.representative.driveFile)
                    }
                }
                .overlay {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom).frame(height: 140)
                        Spacer()
                        LinearGradient(colors: [.clear, CinemaTheme.canvas.opacity(0.75), CinemaTheme.canvas], startPoint: .top, endPoint: .bottom).frame(height: 260)
                    }
                }
            }.buttonStyle(.plain)
            VStack(alignment: compact ? .center : .leading, spacing: 12) {
                // Phone heroes show the poster, which already carries the title.
                if !compact || entry.metadata?.posterPath?.hasPrefix("demo:") == true || (entry.metadata?.posterPath == nil && entry.localPoster == nil) {
                    TitleArt(metadata: entry.metadata, title: entry.title, maxWidth: compact ? 260 : 360, alignment: compact ? .center : .leading)
                }
                if let genres = entry.metadata?.genres, !genres.isEmpty {
                    Text(genres.prefix(3).joined(separator: " · ")).font(.footnote.weight(.medium)).foregroundStyle(.white.opacity(0.8))
                }
                HStack(spacing: 12) {
                    Button { app.playingFile = entry.representative } label: {
                        Label(entry.representative.position > 0 && !entry.representative.watched ? "继续" : "播放", systemImage: "play.fill")
                            .font(.headline).frame(width: 128, height: 42)
                            .foregroundStyle(.black).background(.white, in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                    NavigationLink { MediaDetailView(entry: entry) } label: {
                        Label("详情", systemImage: "info.circle")
                            .font(.headline).frame(width: 128, height: 42)
                            .foregroundStyle(.white).background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, compact ? 20 : 40).padding(.bottom, 26)
        }
    }
}

struct TitleArt: View {
    let metadata: MediaMetadata?
    let title: String
    var maxWidth: CGFloat = 260
    var alignment: HorizontalAlignment = .center
    private var textAlignment: TextAlignment { alignment == .leading ? .leading : .center }
    private var frameAlignment: Alignment { alignment == .leading ? .leading : .center }
    var body: some View {
        if let logo = TMDBClient.imageURL(metadata?.logoPath) {
            CachedRemoteImage(url: logo) { titleText }.frame(maxWidth: maxWidth, maxHeight: 96, alignment: frameAlignment)
        } else { titleText }
    }
    private var titleText: some View {
        Text(title).font(.system(size: 32, weight: .heavy)).foregroundStyle(.white)
            .multilineTextAlignment(textAlignment).lineLimit(2).minimumScaleFactor(0.6)
            .shadow(color: .black.opacity(0.4), radius: 8)
    }
}

private struct ContinueCard: View {
    let entry: LibraryEntry
    let width: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Artwork(path: entry.metadata?.backdropPath, symbol: "play.circle", size: "w780", localFile: entry.localBackdrop ?? entry.localPoster, accountID: entry.representative.accountID, videoFile: entry.representative.driveFile)
                .frame(width: width, height: width * 9 / 16)
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom)
                    Image(systemName: "play.fill").font(.title2).foregroundStyle(.white)
                        .frame(width: 48, height: 48).background(.black.opacity(0.45), in: Circle())
                }
                .overlay(alignment: .bottom) { ProgressBar(value: entry.latest.fraction).padding(10) }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 6) {
                Text(entry.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if entry.latest.isEpisode { Text(entry.latest.episodeLabel).font(.subheadline).foregroundStyle(.secondary) }
            }
        }.frame(width: width, alignment: .leading)
    }
}

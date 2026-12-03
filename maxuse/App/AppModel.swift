import Foundation
import SwiftData
import Combine

@MainActor final class AppModel: ObservableObject {
    let auth = GoogleAuthService()
    let isDemo: Bool
    let demoServices: DemoServices?
    var preferences: UserDefaults { demoServices?.defaults ?? .standard }
    var tmdbAccessToken: String { isDemo ? "offline-demo-only" : KeychainStore.read("tmdb") }
    func driveClient(for account: String) -> DriveClient { isDemo ? drive : auth.client(for: account) }
    let drive: DriveClient
    let mediaSource: MediaDataSource
    let offlineDownloads: OfflineDownloadModel
    let indexer: LibraryIndexer
    let artwork: DriveArtworkLoader
    let tmdb: TMDBClient
    let autoMatcher = TMDBAutoMatcher()
    let cloudDownloads: CloudDownloadModel
    let episodeUpdates: EpisodeUpdateModel
    let sync: AccountSync
    @Published var matchingPosters = false
    @Published var posterMatchProgress: String?
    @Published var posterMatchSummary: String?
    @Published var message: String?
    @Published var scanningRoots: Set<String> = []
    @Published var scanProgress: [String: LibraryScanProgress] = [:]
    /// 0 影视库, 1 文件, 2 云端下载, 3 浏览; macOS also lists 4 设置 in its sidebar.
    @Published var tab = 0
    /// iOS opens settings from the library's toolbar instead of a tab.
    @Published var showSettings = false
    static let settingsTab = 4
    func openSettings() {
        #if os(macOS)
        tab = Self.settingsTab
        #else
        tab = 0
        showSettings = true
        #endif
    }
    @Published var playingFile: IndexedFile?
    @Published var showSharedVideoImport = false
    @Published var sharedVideoInput = ""
    private var pendingSharedVideoImport = false
    #if os(macOS)
    private final class SecurityScopedAccess {
        let url: URL
        private let stop: (URL) -> Void
        private var active = true
        init(_ url: URL, stop: @escaping (URL) -> Void) {
            self.url = url
            self.stop = stop
        }
        func release() {
            guard active else { return }
            active = false
            stop(url)
        }
        deinit { release() }
    }
    var startSecurityScopedAccess: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    var stopSecurityScopedAccess: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    private var localPlaybackScope: SecurityScopedAccess?
    @Published var localPlaybackURL: URL? {
        didSet {
            guard oldValue != localPlaybackURL else { return }
            if let scope = localPlaybackScope, scope.url == oldValue {
                scope.release()
                localPlaybackScope = nil
            } else if let oldValue {
                stopSecurityScopedAccess(oldValue)
            }
        }
    }

    func openLocalPlayback(_ url: URL) throws {
        if localPlaybackURL == url, localPlaybackScope?.url == url { return }
        guard startSecurityScopedAccess(url) else {
            throw CinemaError.configuration("无法访问所选文件，请重新选择。")
        }
        localPlaybackURL = url
        localPlaybackScope = SecurityScopedAccess(url, stop: stopSecurityScopedAccess)
    }
    #endif
    struct InFlightDeletion {
        let token: UUID
        let accountID: String
        let fileID: String
        let previousRootIDs: [String]
    }
    var inFlightDeletions: [String: InFlightDeletion] = [:]
    var deletionTasks: [UUID: Task<Void, Never>] = [:]
    func inFlightDeletedFileIDs(for account: String) -> Set<String> {
        Set(inFlightDeletions.values.filter { $0.accountID == account }.map(\.fileID))
    }
    private var scanJobs: [String: Task<Void, Never>] = [:]
    private var observers: Set<AnyCancellable> = []
    private var posterJob: Task<Void, Never>?
    private var posterRescanRequested = false
    private var cloudDownloadMonitor: Task<Void, Never>?

    /// `session` carries this model's web-service requests (TMDB, the source index and the cloud
    /// downloads); the demo always uses its own offline session instead.
    init(session: URLSession? = nil, demo: Bool = false, artwork: DriveArtworkLoader? = nil, offlineCache: OfflineMediaCache? = nil) {
        isDemo = demo
        let services = demo ? DemoServices() : nil
        demoServices = services
        if demo { auth.signInForDemo() }
        let network = services?.session ?? session
        tmdb = TMDBClient(session: network ?? .shared)
        cloudDownloads = CloudDownloadModel(session: network, cacheDirectory: demo ? nil : CloudDownloadModel.defaultCacheDirectory, demo: demo)
        episodeUpdates = EpisodeUpdateModel(session: network, defaults: services?.defaults ?? .standard, demo: demo)
        drive = DriveClient(tokens: demo ? DemoAccessTokens() : auth, session: services?.session,
                            directoryCache: DriveDirectoryCache(directory: demo ? nil : DriveDirectoryCache.defaultDirectory))
        auth.registerSharedDirectoryCache(drive.directoryCache)
        let offline = offlineCache ?? OfflineMediaCache(directory: demo ? FileManager.default.temporaryDirectory.appendingPathComponent("DemoOffline-"+UUID().uuidString) : OfflineMediaCache.defaultDirectory)
        offlineDownloads = OfflineDownloadModel(cache: offline)
        mediaSource = MediaDataSource(drive: drive,offline: offline)
        indexer = LibraryIndexer(drive: drive)
        self.artwork = artwork ?? DriveArtworkLoader(drive: drive, source: mediaSource, directory: demo ? nil : ArtworkDiskCache.defaultDirectory,
                                                    session: services?.session ?? .shared)
        sync = AccountSync(auth: auth, store: services.map { DriveAppDataStore(tokens: DemoAccessTokens(), session: $0.session) })
        sync.app = self
        auth.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        cloudDownloads.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        episodeUpdates.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        sync.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        offlineDownloads.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        auth.$accountID.removeDuplicates().dropFirst().sink { [weak self] account in
            self?.offlineDownloads.cancelAll()
            if let self, let account { self.restoreCloudDownloads(account: account) }
        }.store(in: &observers)
        if !demo {
            _ = CloudDownloadClient.endpoint(in: preferences)
            Self.removeLegacyAISettings()
        }
        if let account = auth.accountID { restoreCloudDownloads(account: account) }
    }

    func login() {
        guard !isDemo else { return }
        // The saved identity is shown while Google restores the session; never start a second sign-in meanwhile.
        guard !cloudDownloads.busy, !auth.isRestoring, !auth.isConnecting else { return }
        Task {
            do { try await auth.connectDrive() }
            catch { report(error) }
        }
    }

    private func restoreCloudDownloads(account: String?) {
        cloudDownloads.restore(account: account, endpoint: isDemo ? DemoServices.endpoint : CloudDownloadClient.endpoint(in: preferences))
    }

    /// Separately opt into the optional service that uploads downloads to the user's Drive.
    func connectCloudDownloads() {
        connectCloudDownloads(force: false)
    }

    func connectCloudDownloads(force: Bool) {
        guard !isDemo, !cloudDownloads.busy, !auth.isRestoring, !auth.isConnecting else { return }
        let endpoint = CloudDownloadClient.endpoint(in: preferences)
        cloudDownloads.restore(account: auth.accountID, endpoint: endpoint)
        if !force, cloudDownloads.session != nil {
            Task { await cloudDownloads.refresh() }
            return
        }
        Task {
            do { try await cloudDownloads.authorize(auth: auth) }
            catch { report(error) }
        }
    }

    func handleURL(_ url: URL) {
        guard url.scheme?.lowercased() == "drivecinema" else { auth.handle(url); return }
        do {
            let link = try SharedDriveLink(url.absoluteString)
            guard !isDemo else { return }
            sharedVideoInput = link.appURL.absoluteString
            #if os(iOS)
            if playingFile != nil || pendingSharedVideoImport {
                // Wait for fullScreenCover to finish dismissing before presenting the importer.
                pendingSharedVideoImport = true
                playingFile = nil
                return
            }
            #endif
            playingFile = nil
            #if os(macOS)
            localPlaybackURL = nil
            #endif
            showSharedVideoImport = true
        } catch { report(error) }
    }

    func presentPendingSharedVideo() {
        guard pendingSharedVideoImport else { return }
        pendingSharedVideoImport = false
        showSharedVideoImport = true
    }

    func importSharedVideo(context: ModelContext, using suppliedClient: DriveClient? = nil) async throws -> IndexedFile {
        guard let account = auth.accountID else { throw CinemaError.notSignedIn }
        let link = try SharedDriveLink(sharedVideoInput)
        let client = suppliedClient ?? driveClient(for: account)
        let file = try await client.file(id: link.fileID, resourceKey: link.resourceKey)
        guard file.isVideo else { throw CinemaError.configuration("此链接不是单个视频，请分享具体的视频文件。") }
        guard file.capabilities?.canDownload != false else { throw CinemaError.permission("所有者禁止下载，无法在 App 中读取原视频。") }
        try await PlaybackReadProbe.verify(source: MediaDataSource(drive: client), account: account, file: file)
        try Task.checkCancellation()
        guard auth.accountID == account else { throw CinemaError.notSignedIn }
        do {
            let all = try context.fetch(FetchDescriptor<IndexedFile>())
            let indexed: IndexedFile
            if let existing = all.first(where: { $0.accountID == account && $0.fileID == file.id }) {
                try existing.update(file, rootID: "shared-links"); indexed = existing
            } else {
                indexed = try IndexedFile(accountID: account, file: file, rootID: "shared-links")
                context.insert(indexed)
            }
            _ = try LibraryIndexer.reconcileSeriesMetadata(account: account, context: context, defaults: preferences)
            try context.save()
            return indexed
        } catch { context.rollback(); throw error }
    }

    func signOut() {
        cloudDownloadMonitor?.cancel(); cloudDownloadMonitor = nil; downloadIndexRetries.removeAll()
        offlineDownloads.cancelAll()
        playingFile = nil
        cancelPosterMatching()
        posterMatchSummary = nil
        artwork.clear()
        scanJobs.values.forEach { $0.cancel() }; scanJobs.removeAll(); scanningRoots.removeAll(); scanProgress.removeAll()
        deletionTasks.values.forEach { $0.cancel() }; deletionTasks.removeAll(); inFlightDeletions.removeAll()
        auth.signOut()
        cloudDownloads.restore(account: nil, endpoint: CloudDownloadClient.endpoint(in: preferences))
        cloudDownloads.clearCache()
        Task { await mediaSource.clear(); await drive.directoryCache.clear() }
    }

    func deleteDemoData(context: ModelContext) async throws {
        guard let demoServices, auth.accountID == DemoLibrary.account else { return }
        do {
            for file in try context.fetch(FetchDescriptor<IndexedFile>()) { context.delete(file) }
            for item in try context.fetch(FetchDescriptor<MediaItem>()) { context.delete(item) }
            for root in try context.fetch(FetchDescriptor<LibraryRoot>()) { context.delete(root) }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        demoServices.store.deleteAccount()
        signOut()
        await drive.directoryCache.clear()
        try await offlineDownloads.removeAccount(DemoLibrary.account)
    }

    /// `quiet` scans run on their own and fail without an alert.
    func scan(_ root: LibraryRoot, context: ModelContext, quiet: Bool = false) {
        guard !scanningRoots.contains(root.key), auth.accountID == root.accountID else { return }
        scanningRoots.insert(root.key)
        let key = root.key
        let account = root.accountID
        // Tasks the server finished before this scan lists the download folder are in the library once it lists them.
        let finishedDownloads = root.folderID == cloudDownloads.session?.driveRootID ? self.finishedDownloads : nil
        keepStore(of: context)
        scanProgress[key] = LibraryScanProgress()
        scanJobs[key] = Task {
            defer { scanningRoots.remove(key); scanJobs[key] = nil; scanProgress[key] = nil }
            do {
                let files = try await indexer.snapshot(root: root.folderID, account: account) { [weak self] progress in
                    await self?.recordScanProgress(progress, key: key, account: account)
                }
                try Task.checkCancellation()
                guard auth.accountID == root.accountID else { return }
                try indexer.apply(
                    files,
                    root: root,
                    context: context,
                    defaults: preferences,
                    excludingFileIDs: inFlightDeletedFileIDs(for: root.accountID)
                )
                if let finishedDownloads { recordIndexedDownloads(finishedDownloads, in: files, root: root.folderID, account: account) }
                autoMatchPosters(context: context)
                checkFollowedSeries(context: context)
                // Newly indexed files can receive watch history saved on another device.
                sync.request(context: context, delay: 1)
            } catch {
                // A scan that fails, e.g. offline, is retried a minute later rather than on every poll.
                for job in finishedDownloads ?? [] {
                    downloadIndexRetries[job.id] = (downloadIndexRetries[job.id]?.misses ?? 0, Date().addingTimeInterval(60))
                }
                if !quiet { report(error) }
            }
        }
    }

    private static let indexedDownloadsKey = "cloudDownload.indexedJobs."
    /// Finished tasks that scans have not listed yet: how many scans missed each, and when to look again.
    private var downloadIndexRetries: [String: (misses: Int, next: Date)] = [:]
    /// Waits before scanning again for a task the last scan missed; after the last one it counts as indexed.
    private static let downloadIndexDelays: [TimeInterval] = [10, 30, 90, 300]
    private var finishedDownloads: [CloudDownloadJob] { cloudDownloads.jobs.filter { $0.state == "uploaded" } }

    private func unindexedDownloads(account: String) -> [CloudDownloadJob] {
        let indexed = Set(preferences.stringArray(forKey: Self.indexedDownloadsKey + account) ?? [])
        return finishedDownloads.filter { !indexed.contains($0.id) }
    }

    /// Scans the download folder when the server has finished tasks this device has not indexed yet,
    /// so they reach the library from any screen and after a relaunch, not only while the downloads
    /// tab is open.
    func indexFinishedDownloads(context: ModelContext) {
        guard let account = auth.accountID, let session = cloudDownloads.session, session.userID == account else { return }
        let now = Date()
        // A scan already under way leaves the task due, so the next poll scans again once it is done.
        guard unindexedDownloads(account: account).contains(where: { (downloadIndexRetries[$0.id]?.next ?? .distantPast) <= now }) else { return }
        addRoot(id: session.driveRootID, name: "DriveCinema 下载", context: context, quiet: true)
    }

    /// A task counts as indexed once the scan listed its video, or after the last retry.
    private func recordIndexedDownloads(_ jobs: [CloudDownloadJob], in snapshot: DriveLibrarySnapshot, root: String, account: String) {
        let key = Self.indexedDownloadsKey + account
        // Only tasks the server still lists need remembering.
        var indexed = Set(preferences.stringArray(forKey: key) ?? []).intersection(cloudDownloads.jobs.map(\.id))
        for job in jobs where !indexed.contains(job.id) {
            let misses = (downloadIndexRetries[job.id]?.misses ?? 0) + 1
            if job.isListed(in: snapshot, root: root) || misses > Self.downloadIndexDelays.count {
                indexed.insert(job.id); downloadIndexRetries[job.id] = nil
            } else {
                downloadIndexRetries[job.id] = (misses, Date().addingTimeInterval(Self.downloadIndexDelays[misses - 1]))
            }
        }
        preferences.set(indexed.sorted(), forKey: key)
    }

    /// A context does not keep its container alive, and fetching through one whose container is
    /// gone traps. Work that outlives the view that started it (a scan, a poll, a queued episode)
    /// holds this model, so the model holds the store, e.g. after the demo is closed mid-scan.
    private var store: ModelContainer?
    func keepStore(of context: ModelContext) {
        if store !== context.container { store = context.container }
    }

    private func recordScanProgress(_ progress: LibraryScanProgress, key: String, account: String) {
        guard auth.accountID == account else { return }
        scanProgress[key] = progress
    }

    func ensureLibrary(context: ModelContext) {
        guard let account = auth.accountID else { return }
        if cloudDownloads.session == nil { restoreCloudDownloads(account: account) }
        do {
            let roots = try context.fetch(FetchDescriptor<LibraryRoot>()).filter { $0.accountID == account }
            if roots.isEmpty { addRoot(id: "root", name: "我的云端硬盘", context: context) }
            else {
                let allFiles = try context.fetch(FetchDescriptor<IndexedFile>()).filter { $0.accountID == account && !$0.missing }
                var changed = false
                for file in allFiles where !file.isSubtitle {
                    if file.refreshParsedMetadata() { changed = true }
                }
                if try LibraryIndexer.reconcileSeriesMetadata(account: account, context: context, defaults: preferences) { changed = true }
                if changed { try context.save() }
                // One migration scan supplies directory context for previously indexed files.
                let legacy = allFiles.filter { $0.encodedLibraryPlacement == nil }
                for root in roots where root.lastScannedAt == nil || legacy.contains(where: { $0.rootIDs.contains(root.folderID) }) {
                    scan(root, context: context)
                }
            }
            if scanningRoots.isEmpty { autoMatchPosters(context: context) }
        } catch { report(error) }
    }

    func addRoot(id: String, name: String, context: ModelContext, quiet: Bool = false) {
        guard let account = auth.accountID else { return }
        do {
            let key = account + ":" + id
            if let existing = try context.fetch(FetchDescriptor<LibraryRoot>()).first(where: { $0.key == key }) {
                scan(existing, context: context, quiet: quiet); return
            }
            let root = LibraryRoot(accountID: account, folderID: id, name: name)
            context.insert(root); try context.save(); scan(root, context: context, quiet: quiet)
            sync.request(context: context)
        } catch { context.rollback(); report(error) }
    }

    /// Saves a progress, watched, favorite or rating change and shares it with the account's other devices.
    func saveWatchState(_ file: IndexedFile, context: ModelContext, syncDelay: TimeInterval = 3) {
        file.stateUpdatedAt = .now
        save(context)
        sync.request(context: context, delay: syncDelay)
    }

    func triggerAutoEpisodeUpdateIfNeeded(for file: IndexedFile, context: ModelContext, force: Bool = false) {
        guard file.isEpisode, episodeUpdates.isConfigured, let account = auth.accountID, file.accountID == account else { return }
        keepStore(of: context)
        if cloudDownloads.session == nil { restoreCloudDownloads(account: account) }
        Task {
            do {
                let allFiles = try context.fetch(FetchDescriptor<IndexedFile>())
                let items = try context.fetch(FetchDescriptor<MediaItem>())
                if await episodeUpdates.autoQueueNextEpisodeIfNeeded(
                    after: file,
                    allFiles: allFiles,
                    items: items,
                    downloads: cloudDownloads,
                    force: force
                ) != nil {
                    monitorCloudDownloads(context: context)
                }
            } catch {
                report(error)
            }
        }
    }

    func checkFollowedSeries(context: ModelContext) {
        guard let account = auth.accountID else { return }
        keepStore(of: context)
        if cloudDownloads.session == nil { restoreCloudDownloads(account: account) }
        guard cloudDownloads.session != nil else { return }
        Task {
            do {
                let allFiles = try context.fetch(FetchDescriptor<IndexedFile>())
                let items = try context.fetch(FetchDescriptor<MediaItem>())
                await episodeUpdates.checkFollowedSeries(
                    account: account,
                    allFiles: allFiles,
                    items: items,
                    downloads: cloudDownloads
                )
            } catch {
                report(error)
            }
        }
    }

    /// Follows the account's cloud downloads from any screen until none is active, indexing what
    /// finishes. Also called at launch and on returning to the app, to catch up on what the server
    /// finished meanwhile.
    func monitorCloudDownloads(context: ModelContext) {
        guard cloudDownloadMonitor == nil, let account = auth.accountID, cloudDownloads.session != nil else { return }
        keepStore(of: context)
        cloudDownloadMonitor = Task { [weak self] in
            defer { self?.cloudDownloadMonitor = nil }
            while !Task.isCancelled {
                // Held only for the poll, not across the wait, so a closed demo's model can go.
                guard await self?.pollCloudDownloads(account: account, context: context) == true else { return }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            }
        }
    }

    /// One round of the monitor; false once nothing is left to follow.
    private func pollCloudDownloads(account: String, context: ModelContext) async -> Bool {
        guard auth.accountID == account, cloudDownloads.session != nil else { return false }
        await cloudDownloads.refresh()
        guard !Task.isCancelled, auth.accountID == account else { return false }
        indexFinishedDownloads(context: context)
        return cloudDownloads.jobs.contains { ["queued", "adding", "downloading", "uploading"].contains($0.state) }
            || !unindexedDownloads(account: account).isEmpty
    }

    func save(_ context: ModelContext) {
        do { try context.save() }
        catch { report(error) }
    }

    func match(_ metadata: MediaMetadata, files: [IndexedFile], context: ModelContext) throws {
        guard let account = auth.accountID, !files.isEmpty,
              files.allSatisfy({ $0.accountID == account && !$0.isDeleted }) else { throw CinemaError.notSignedIn }
        let key = account + ":" + metadata.kind.rawValue + ":" + String(metadata.id)
        do {
            if let item = try context.fetch(FetchDescriptor<MediaItem>()).first(where: { $0.key == key }) {
                item.encodedMetadata = try JSONEncoder().encode(metadata)
            } else { context.insert(try MediaItem(accountID: account, metadata: metadata)) }
            for file in files { file.metadataKey = key; file.matchLocked = true }
            if metadata.kind == .tv { _ = try LibraryIndexer.reconcileSeriesMetadata(account: account, context: context, defaults: preferences) }
            try context.save()
        } catch { context.rollback(); throw error }
    }

    /// The in-app AI features are gone; drop the DeepSeek key and endpoint they left on this device.
    /// The copies in the sync file stay for devices that have not updated yet.
    private static func removeLegacyAISettings() {
        try? KeychainStore.write("", key: "deepseek")
        for key in ["deepseekBaseURL", "deepseekModel"] { UserDefaults.standard.removeObject(forKey: key) }
    }

    func matchPoster(files: [IndexedFile], title: String? = nil, kind: MediaKind? = nil) async throws -> PosterMatchResult {
        guard let first = files.first else { throw CinemaError.invalidResponse }
        if isDemo {
            let index = DemoLibrary.titles.firstIndex(where: { first.name.contains($0) || title == $0 }) ?? 0
            return PosterMatchResult(metadata: DemoLibrary.metadata(index: index, kind: kind), reason: "本机模拟匹配。")
        }
        let input = PosterMatchInput(
            title: title ?? first.title, filenames: Array(files.prefix(3).map(\.name)),
            year: first.year, kind: kind ?? (first.isEpisode ? .tv : .movie)
        )
        return try await resolvePoster(input)
    }

    private func scrapePoster(files: [IndexedFile]) async throws -> PosterMatchResult {
        guard let first = files.first else { throw CinemaError.invalidResponse }
        return try await resolvePoster(PosterMatchInput(title: first.title, filenames: Array(files.prefix(3).map(\.name)),
                                                        year: first.year, kind: first.isEpisode ? .tv : .movie))
    }

    /// A unique TMDB title-and-year match, else a unique TorrentClaw match.
    private func resolvePoster(_ input: PosterMatchInput) async throws -> PosterMatchResult {
        let tmdbToken = KeychainStore.read("tmdb").trimmingCharacters(in: .whitespacesAndNewlines)
        if !tmdbToken.isEmpty {
            if let result = try? await autoMatcher.match(input, token: tmdbToken), result.metadata != nil {
                return result
            }
        }
        return try await episodeUpdates.matchPosterViaTorrentClaw(input: input, tmdb: tmdb, tmdbToken: tmdbToken)
    }

    func autoMatchPosters(context: ModelContext, force: Bool = false) {
        if isDemo {
            do {
                let files = try context.fetch(FetchDescriptor<IndexedFile>()).filter { $0.accountID == DemoLibrary.account && !$0.isSubtitle && !$0.missing }
                for file in files where force || file.metadataKey == nil {
                    let index = DemoLibrary.titles.firstIndex(where: { file.name.contains($0) }) ?? 0
                    try match(DemoLibrary.metadata(index: index), files: [file], context: context)
                }
                posterMatchSummary = "本机模拟匹配完成 · 未调用 TMDB 服务"
            } catch { report(error) }
            return
        }
        guard let account = auth.accountID else { return }
        let enabled = preferences.object(forKey: "aiPosterAutoMatch") as? Bool ?? true
        guard force || enabled else { return }
        keepStore(of: context)
        if posterJob != nil { posterRescanRequested = true; return }
        matchingPosters = true; posterMatchSummary = nil
        posterJob = Task {
            defer { matchingPosters = false; posterMatchProgress = nil; posterJob = nil }
            var attempted: Set<String> = []
            var matched = 0
            var uncertain = 0
            do {
                repeat {
                    posterRescanRequested = false
                    let files = try context.fetch(FetchDescriptor<IndexedFile>()).filter {
                        $0.accountID == account && !$0.isSubtitle && !$0.missing && !$0.matchLocked && $0.metadataKey == nil
                    }
                    let groups = LibraryEntry.group(files: files, items: [], defaults: preferences).filter {
                        !$0.isCollection && !attempted.contains($0.id) &&
                        (force || !$0.hasAttemptedPosterMatch)
                    }
                    let total = attempted.count + groups.count
                    for entry in groups {
                        try Task.checkCancellation()
                        guard auth.accountID == account else { return }
                        attempted.insert(entry.id)
                        posterMatchProgress = "自动刮削 \(attempted.count) / \(total) · \(entry.title)"
                        let originals = Dictionary(uniqueKeysWithValues: entry.files.map { ($0.key, $0.name) })
                        let result = try await scrapePoster(files: entry.files)
                        try Task.checkCancellation()
                        guard auth.accountID == account else { return }
                        // A manual match, rename, deletion or account change while awaiting wins.
                        let eligible = entry.files.filter {
                            !$0.isDeleted && !$0.missing && !$0.matchLocked && $0.metadataKey == nil && originals[$0.key] == $0.name
                        }
                        guard !eligible.isEmpty else { continue }
                        if let metadata = result.metadata {
                            try match(metadata, files: eligible, context: context)
                            matched += 1
                        } else {
                            // Persist negative results too: reopening the library must not repeat the same search.
                            let signature = entry.posterSignature
                            for file in eligible { file.posterAttemptSignature = signature }
                            try context.save()
                            uncertain += 1
                        }
                    }
                } while posterRescanRequested
                posterMatchSummary = attempted.isEmpty ? "没有待匹配的影片" : "已刮削 \(matched) 部 · \(uncertain) 部待手动确认"
            } catch {
                if !Task.isCancelled {
                    posterMatchSummary = "已匹配 \(matched) 部，匹配中断，可稍后重试"
                    report(error)
                }
            }
        }
    }

    func cancelPosterMatching() {
        posterJob?.cancel()
        posterRescanRequested = false
    }

    func reloadPosterConfiguration(context: ModelContext) {
        keepStore(of: context)
        let previous = posterJob
        cancelPosterMatching()
        Task {
            await previous?.value
            do {
                for file in try context.fetch(FetchDescriptor<IndexedFile>()) where file.accountID == auth.accountID {
                    file.posterAttemptSignature = nil
                }
                try context.save()
                autoMatchPosters(context: context)
            } catch { report(error) }
        }
    }

    func report(_ error: Error) {
        if error is CancellationError { return }
        if let ns = error as NSError?, ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if let known = error as? CinemaError { message = known.localizedDescription }
        else if let ns = error as NSError?, ns.domain == NSURLErrorDomain {
            message = "网络请求失败（\(ns.code)），请检查网络与 VPN 后重试。"
        } else { message = "操作失败（\((error as NSError).code)），请重试并检查配置。" }
    }
}

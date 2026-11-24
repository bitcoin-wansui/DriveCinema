import Foundation
import Combine
import CryptoKit

struct SubmittedEpisodeRecord: Codable, Equatable, Sendable {
    let seriesID: String
    let season: Int
    let episode: Int
    let infoHash: String
    let rawTitle: String
    let requestID: UUID
    let submittedAt: Date
}

enum EpisodeAvailability: Equatable, Sendable {
    case inLibrary(fileID: String, watched: Bool)
    case inCloudDownload(jobName: String, state: String)
    case missing

    var isAvailableOrQueued: Bool {
        if case .missing = self { return false }
        return true
    }
}

enum EpisodeAutoQueueOutcome: Equatable, Sendable {
    case queued(EpisodeTorrentCandidate)
    case alreadyAvailable(String)
    case skipped(String)
    case failed(String)
}

@MainActor final class EpisodeUpdateModel: ObservableObject {
    static let autoNextDefaultsKey = "episodeUpdate.autoNext"
    private static let followedKeyPrefix = "episodeUpdate.followed."
    private static let unfollowedKeyPrefix = "episodeUpdate.unfollowed."
    private static let submittedKeyPrefix = "episodeUpdate.submitted."

    static let baseURLDefaultsKey = "torrentClaw.baseURL"

    let defaults: UserDefaults
    private let demo: Bool
    private let session: URLSession?
    private var cachedClient: (url: String, client: TorrentClawClient)?

    @Published private(set) var busySeries: Set<String> = []
    @Published private(set) var statusBySeries: [String: String] = [:]
    @Published private(set) var latestQueuedBySeries: [String: EpisodeTorrentCandidate] = [:]
    @Published private(set) var catalogsBySeries: [String: SeriesEpisodeCatalog] = [:]

    private var submittedCache: [String: [String: SubmittedEpisodeRecord]] = [:]
    private var candidatesCache: [String: (profile: ExistingEpisodeProfile, ranked: [EpisodeTorrentCandidate])] = [:]

    init(session: URLSession? = nil, defaults: UserDefaults = .standard, demo: Bool = false) {
        self.session = session
        self.defaults = defaults
        self.demo = demo
    }

    var autoNextEnabled: Bool {
        get { defaults.object(forKey: Self.autoNextDefaultsKey) as? Bool ?? true }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.autoNextDefaultsKey)
        }
    }

    /// Address of a TorrentClaw-compatible index. There is no built-in one: it comes from Settings
    /// or `TORRENTCLAW_SERVER`, and browsing, source search and auto-download stay off while it is empty.
    var baseURL: String {
        if demo { return TorrentClawClient.defaultBaseURL }
        return defaults.string(forKey: Self.baseURLDefaultsKey) ?? TorrentClawClient.configuredBaseURL
    }

    var isConfigured: Bool { !baseURL.isEmpty }

    /// Saves the index address; an empty value turns the feature off.
    func setBaseURL(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { _ = try TorrentClawClient(baseURL: trimmed) }
        objectWillChange.send()
        defaults.set(trimmed, forKey: Self.baseURLDefaultsKey)
    }

    func catalogClient() throws -> TorrentClawClient {
        let url = baseURL
        guard !url.isEmpty else {
            throw CinemaError.configuration("尚未配置片源索引。请在「设置 → 片源索引」填写服务地址。")
        }
        if let cachedClient, cachedClient.url == url { return cachedClient.client }
        let fresh = try TorrentClawClient(baseURL: url, session: session)
        cachedClient = (url, fresh)
        return fresh
    }

    var apiKey: String {
        demo ? "" : KeychainStore.read("torrentclaw")
    }

    static func seriesID(for files: [IndexedFile], metadata: MediaMetadata? = nil) -> String {
        if let matchedKey = files.compactMap(\.metadataKey).first {
            return matchedKey
        }
        if let metadata, metadata.kind == .tv, let account = files.first?.accountID {
            return "\(account):tv:\(metadata.id)"
        }
        let raw = files.first?.title ?? metadata?.title ?? ""
        return "tv:" + FilenameParser.seriesKey(raw)
    }

    static func seriesID(for entry: LibraryEntry) -> String {
        seriesID(for: entry.files, metadata: entry.metadata)
    }

    static func episodeLabel(season: Int, episode: Int) -> String {
        String(format: "S%02dE%02d", season, episode)
    }

    private static func cacheKey(seriesID: String, season: Int, episode: Int) -> String {
        "\(seriesID)|\(episodeLabel(season: season, episode: episode))"
    }

    func cachedCandidates(seriesID: String, season: Int, episode: Int) -> (profile: ExistingEpisodeProfile, ranked: [EpisodeTorrentCandidate])? {
        candidatesCache[Self.cacheKey(seriesID: seriesID, season: season, episode: episode)]
    }

    // MARK: - Follow & Submitted State

    /// Per-series explicit follow / opt-out overrides:
    /// - Series in `unfollowed` explicitly opt OUT even when global `autoNextEnabled == true`.
    /// - Series in `followed` explicitly opt IN even when global `autoNextEnabled == false`.
    /// - Series in neither set inherit global `autoNextEnabled`.
    func followedSeries(account: String) -> Set<String> {
        guard !account.isEmpty,
              let list = defaults.stringArray(forKey: Self.followedKeyPrefix + account) else {
            return []
        }
        return Set(list)
    }

    func unfollowedSeries(account: String) -> Set<String> {
        guard !account.isEmpty,
              let list = defaults.stringArray(forKey: Self.unfollowedKeyPrefix + account) else {
            return []
        }
        return Set(list)
    }

    func isFollowing(seriesID: String, account: String) -> Bool {
        guard !account.isEmpty, !seriesID.isEmpty else { return false }
        if unfollowedSeries(account: account).contains(seriesID) { return false }
        if followedSeries(account: account).contains(seriesID) { return true }
        return autoNextEnabled
    }

    func setFollowing(_ enabled: Bool, seriesID: String, account: String) {
        guard !account.isEmpty, !seriesID.isEmpty else { return }
        objectWillChange.send()
        var followed = followedSeries(account: account)
        var unfollowed = unfollowedSeries(account: account)
        if enabled {
            followed.insert(seriesID)
            unfollowed.remove(seriesID)
        } else {
            followed.remove(seriesID)
            unfollowed.insert(seriesID)
        }
        defaults.set(Array(followed).sorted(), forKey: Self.followedKeyPrefix + account)
        defaults.set(Array(unfollowed).sorted(), forKey: Self.unfollowedKeyPrefix + account)
    }

    func submittedRecords(account: String) -> [String: SubmittedEpisodeRecord] {
        guard !account.isEmpty else { return [:] }
        if let cached = submittedCache[account] { return cached }
        guard let data = defaults.data(forKey: Self.submittedKeyPrefix + account),
              let decoded = try? JSONDecoder().decode([String: SubmittedEpisodeRecord].self, from: data) else {
            submittedCache[account] = [:]
            return [:]
        }
        submittedCache[account] = decoded
        return decoded
    }

    /// Records every episode a candidate covers, so a season pack also counts for its other episodes.
    private func saveSubmittedRecords(for candidate: EpisodeTorrentCandidate, seriesID: String, requestID: UUID, account: String) {
        guard !account.isEmpty else { return }
        var map = submittedRecords(account: account)
        for episode in Set([candidate.episode] + (candidate.packEpisodes ?? [])) {
            map[Self.cacheKey(seriesID: seriesID, season: candidate.season, episode: episode)] = SubmittedEpisodeRecord(
                seriesID: seriesID,
                season: candidate.season,
                episode: episode,
                infoHash: candidate.infoHash,
                rawTitle: candidate.rawTitle,
                requestID: requestID,
                submittedAt: .now
            )
        }
        submittedCache[account] = map
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: Self.submittedKeyPrefix + account)
        }
    }

    /// Where an episode sits by the catalog's numbering. Files and releases that keep counting
    /// across seasons ("- 31") fold into their season, so they compare with the episode asked for.
    static func place(season: Int?, episode: Int?, catalog: SeriesEpisodeCatalog?) -> (season: Int, episode: Int)? {
        guard let episode else { return nil }
        return catalog?.seasonal(season: season ?? 1, episode: episode) ?? (season ?? 1, episode)
    }

    static func place(of file: IndexedFile, catalog: SeriesEpisodeCatalog?) -> (season: Int, episode: Int)? {
        place(season: file.season, episode: file.episode, catalog: catalog)
    }

    /// The series' season list, fetched once per session.
    func seriesCatalog(seriesID: String, seriesFiles: [IndexedFile], metadata: MediaMetadata?) async -> SeriesEpisodeCatalog? {
        if let cached = catalogsBySeries[seriesID] { return cached }
        let catalog = try? await catalogClient().fetchSeriesCatalog(
            tmdbID: metadata?.kind == .tv ? metadata?.id : nil,
            titles: searchTitles(seriesFiles: seriesFiles, metadata: metadata),
            apiKey: apiKey
        )
        if let catalog { catalogsBySeries[seriesID] = catalog }
        return catalog
    }

    static func activeJob(withHash infoHash: String, in downloads: CloudDownloadModel) -> CloudDownloadJob? {
        let hash = infoHash.lowercased()
        return downloads.jobs.first { !["failed", "cancelled"].contains($0.state) && $0.infoHash?.lowercased() == hash }
    }

    /// Info hashes this app queued for a series, e.g. to find its downloads before deleting it.
    func submittedHashes(seriesID: String, account: String) -> Set<String> {
        Set(submittedRecords(account: account).values.filter { $0.seriesID == seriesID }.map { $0.infoHash.lowercased() })
    }

    /// Stops following a deleted series and forgets what was queued for it, so it is not downloaded again.
    func forgetSeries(_ seriesID: String, account: String) {
        guard !account.isEmpty else { return }
        setFollowing(false, seriesID: seriesID, account: account)
        let kept = submittedRecords(account: account).filter { $0.value.seriesID != seriesID }
        submittedCache[account] = kept
        if let data = try? JSONEncoder().encode(kept) {
            defaults.set(data, forKey: Self.submittedKeyPrefix + account)
        }
        statusBySeries[seriesID] = nil
        latestQueuedBySeries[seriesID] = nil
    }

    func clearAccount(_ account: String) {
        guard !account.isEmpty else { return }
        defaults.removeObject(forKey: Self.followedKeyPrefix + account)
        defaults.removeObject(forKey: Self.unfollowedKeyPrefix + account)
        defaults.removeObject(forKey: Self.submittedKeyPrefix + account)
        submittedCache[account] = nil
        candidatesCache.removeAll()
        EpisodeSeriesAliasStore.clear(account: account, defaults: defaults)
        statusBySeries.removeAll()
        latestQueuedBySeries.removeAll()
        catalogsBySeries.removeAll()
    }

    // MARK: - Profile & Availability

    func profile(
        for files: [IndexedFile],
        metadata: MediaMetadata?,
        referenceFile: IndexedFile? = nil,
        downloads: CloudDownloadModel
    ) -> ExistingEpisodeProfile {
        let sorted = files.sorted { ($0.season ?? 0, $0.episode ?? 0, $0.name) > ($1.season ?? 0, $1.episode ?? 0, $1.name) }
        let ordered = (referenceFile.map { [$0] } ?? []) + sorted.filter { $0.key != referenceFile?.key }
        let filenames = ordered.prefix(4).map(\.name)
        let primary = ordered.first
        let width = primary?.driveFile?.videoMediaMetadata?.width
        let height = primary?.driveFile?.videoMediaMetadata?.height
        let maxBytes = downloads.quota?.taskLimitBytes ?? downloads.configuration?.maxTaskBytes
        return EpisodeReleaseParser.profile(
            from: Array(filenames),
            seriesTitle: primary?.title ?? metadata?.title,
            width: width,
            height: height,
            maxSizeBytes: maxBytes
        )
    }

    func knownSeriesKeys(
        seriesFiles: [IndexedFile],
        metadata: MediaMetadata?,
        catalog: SeriesEpisodeCatalog?,
        account: String
    ) -> Set<String> {
        var keys: Set<String> = []
        for file in seriesFiles.prefix(6) {
            let k = FilenameParser.seriesKey(file.title)
            if !k.isEmpty { keys.insert(k) }
        }
        if let title = metadata?.title {
            let k = FilenameParser.seriesKey(title)
            if !k.isEmpty { keys.insert(k) }
        }
        if let title = catalog?.title {
            let k = FilenameParser.seriesKey(title)
            if !k.isEmpty { keys.insert(k) }
        }
        if let original = catalog?.titleOriginal {
            let k = FilenameParser.seriesKey(original)
            if !k.isEmpty { keys.insert(k) }
        }
        let sid = Self.seriesID(for: seriesFiles, metadata: metadata)
        let aliases = EpisodeSeriesAliasStore.aliases(account: account, defaults: defaults)
        for (aliasKey, target) in aliases where target == sid || keys.contains(target) {
            keys.insert(aliasKey)
        }
        return keys
    }

    func availability(
        season: Int,
        episode: Int,
        seriesFiles: [IndexedFile],
        metadata: MediaMetadata?,
        account: String,
        downloads: CloudDownloadModel
    ) -> EpisodeAvailability {
        let sid = Self.seriesID(for: seriesFiles, metadata: metadata)
        let catalog = catalogsBySeries[sid]
        func isTarget(_ place: (season: Int, episode: Int)?) -> Bool { place?.season == season && place?.episode == episode }
        if let existing = seriesFiles.first(where: { !$0.missing && !$0.isSubtitle && isTarget(Self.place(of: $0, catalog: catalog)) }) {
            return .inLibrary(fileID: existing.fileID, watched: existing.watched)
        }
        let recordKey = Self.cacheKey(seriesID: sid, season: season, episode: episode)
        let record = submittedRecords(account: account)[recordKey]
        let activeJobs = downloads.jobs.filter { !["failed", "cancelled"].contains($0.state) }

        if let record {
            // The server job ID differs from the client request ID; the info hash identifies the
            // torrent even before its name is known, including a season pack covering this episode.
            if let matchedJob = activeJobs.first(where: {
                $0.infoHash?.lowercased() == record.infoHash.lowercased() || $0.name == record.rawTitle
            }) {
                return .inCloudDownload(jobName: matchedJob.name, state: matchedJob.state)
            }
        }

        guard !activeJobs.isEmpty else { return .missing }
        let seriesKeys = knownSeriesKeys(
            seriesFiles: seriesFiles,
            metadata: metadata,
            catalog: catalog,
            account: account
        )
        // Another series' task for the same episode number is not this episode: the name must belong here.
        for job in activeJobs {
            let parsed = FilenameParser.parse(job.name)
            guard isTarget(Self.place(season: parsed.season, episode: parsed.episode, catalog: catalog)) else { continue }
            let jobKey = FilenameParser.seriesKey(parsed.title)
            if !jobKey.isEmpty, seriesKeys.contains(jobKey) {
                return .inCloudDownload(jobName: job.name, state: job.state)
            }
        }
        return .missing
    }

    func searchTitles(seriesFiles: [IndexedFile], metadata: MediaMetadata?) -> [String] {
        var titles: [String] = []
        var seen: Set<String> = []
        func add(_ raw: String?) {
            guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return }
            if seen.insert(clean.lowercased()).inserted { titles.append(clean) }
        }
        for file in seriesFiles.prefix(4) {
            add(file.title)
        }
        add(metadata?.title)
        return titles
    }

    func sameSeriesFiles(for file: IndexedFile, in allFiles: [IndexedFile], items: [MediaItem]) -> (files: [IndexedFile], metadata: MediaMetadata?) {
        let account = file.accountID
        let visible = allFiles.filter {
            $0.accountID == account && !$0.isSubtitle && !$0.missing && !$0.isLibrarySupplement
        }
        let accountItems = items.filter { $0.accountID == account }
        let metadataByKey = Dictionary(uniqueKeysWithValues: accountItems.map { ($0.key, $0.metadata) })

        var seriesKeysToMetadata: [String: Set<String>] = [:]
        for candidate in visible where candidate.isEpisode {
            guard let key = candidate.metadataKey else { continue }
            let fileSeries = FilenameParser.seriesKey(candidate.title)
            if !fileSeries.isEmpty { seriesKeysToMetadata[fileSeries, default: []].insert(key) }
            if let meta = metadataByKey[key] ?? nil {
                let metaSeries = FilenameParser.seriesKey(meta.title)
                if !metaSeries.isEmpty { seriesKeysToMetadata[metaSeries, default: []].insert(key) }
            }
        }
        let aliases = EpisodeSeriesAliasStore.aliases(account: account, defaults: defaults)
        for (aliasSeriesKey, target) in aliases {
            if metadataByKey[target] != nil {
                seriesKeysToMetadata[aliasSeriesKey, default: []].insert(target)
            } else if let linked = seriesKeysToMetadata[target] {
                seriesKeysToMetadata[aliasSeriesKey, default: []].formUnion(linked)
            }
        }

        func groupID(for candidate: IndexedFile) -> String {
            if let collection = candidate.libraryPlacement?.collectionID {
                return candidate.accountID + ":folder:" + collection
            }
            if let key = candidate.metadataKey { return key }
            if candidate.isEpisode {
                let series = FilenameParser.seriesKey(candidate.title)
                if !candidate.matchLocked,
                   let candidates = seriesKeysToMetadata[series],
                   candidates.count == 1,
                   let matchedKey = candidates.first {
                    return matchedKey
                }
                if let canonical = aliases[series], !canonical.contains(":tv:") {
                    return "tv:\(canonical)"
                }
                return "tv:\(series)"
            }
            return "movie:\(candidate.title.lowercased()):\(candidate.year ?? 0)"
        }

        let targetGroup = groupID(for: file)
        let matched = visible.filter { groupID(for: $0) == targetGroup }
        let sorted = (matched.isEmpty ? [file] : matched).sorted {
            ($0.season ?? 0, $0.episode ?? 0, $0.name) < ($1.season ?? 0, $1.episode ?? 0, $1.name)
        }
        let keys = Set(sorted.compactMap(\.metadataKey))
        let consistent = sorted[0].libraryPlacement?.collectionID == nil
            ? keys.count == 1
            : (keys.count == 1 && sorted.allSatisfy { $0.metadataKey != nil })
        let matchedKey = consistent ? keys.first : (metadataByKey[targetGroup] != nil ? targetGroup : nil)
        let meta = matchedKey.flatMap { metadataByKey[$0] ?? nil }
        return (sorted, meta)
    }

    // MARK: - Discovery & Queueing

    func fetchCandidates(
        for seriesFiles: [IndexedFile],
        metadata: MediaMetadata?,
        referenceFile: IndexedFile? = nil,
        season: Int,
        episode: Int,
        downloads: CloudDownloadModel,
        forceRefresh: Bool = false
    ) async throws -> (catalog: SeriesEpisodeCatalog?, profile: ExistingEpisodeProfile, ranked: [EpisodeTorrentCandidate]) {
        let sid = Self.seriesID(for: seriesFiles, metadata: metadata)
        let cKey = Self.cacheKey(seriesID: sid, season: season, episode: episode)
        if !forceRefresh, let cached = candidatesCache[cKey], !cached.ranked.isEmpty {
            return (catalogsBySeries[sid], cached.profile, cached.ranked)
        }
        let tmdbID = (metadata?.kind == .tv) ? metadata?.id : nil
        let titles = searchTitles(seriesFiles: seriesFiles, metadata: metadata)
        let cachedIMDb = catalogsBySeries[sid]?.imdbID
        let (catalog, candidates) = try await catalogClient().fetchEpisodeTorrents(
            tmdbID: tmdbID,
            imdbID: cachedIMDb,
            titles: titles,
            season: season,
            episode: episode,
            apiKey: apiKey
        )
        if let catalog {
            catalogsBySeries[sid] = catalog
        }
        let epProfile = profile(for: seriesFiles, metadata: metadata, referenceFile: referenceFile, downloads: downloads)
        let ranked = EpisodeTorrentMatcher.rank(candidates, for: epProfile, targetSeason: season, targetEpisode: episode,
                                                catalog: catalog ?? catalogsBySeries[sid])
        candidatesCache[cKey] = (epProfile, ranked)
        return (catalog ?? catalogsBySeries[sid], epProfile, ranked)
    }

    func queueCandidate(
        _ candidate: EpisodeTorrentCandidate,
        seriesFiles: [IndexedFile],
        metadata: MediaMetadata?,
        catalog: SeriesEpisodeCatalog?,
        downloads: CloudDownloadModel,
        auth: (any CloudDownloadAuthorizing)? = nil
    ) async -> String? {
        guard let account = seriesFiles.first?.accountID else { return "请先连接 Google Drive。" }
        if !demo, downloads.session == nil {
            let endpoint = defaults.string(forKey: "cloudDownload.baseURL") ?? CloudDownloadClient.defaultBaseURL
            downloads.restore(account: account, endpoint: endpoint)
        }
        if downloads.session == nil, let auth {
            do {
                try await downloads.authorize(auth: auth)
            } catch {
                return (error as? CinemaError)?.localizedDescription ?? "云端下载连接失败，请稍后重试。"
            }
        }
        guard downloads.session != nil else { return "请先在「云端下载」中完成授权。" }
        let sid = Self.seriesID(for: seriesFiles, metadata: metadata)
        let label = Self.episodeLabel(season: candidate.season, episode: candidate.episode)
        // Rely on cached jobs + server atomic torrent_hash duplicate check instead of a blocking pre-refresh.
        if let existing = Self.activeJob(withHash: candidate.infoHash, in: downloads) {
            // Remember what the task covers, so its other episodes are not looked up again.
            saveSubmittedRecords(for: candidate, seriesID: sid, requestID: UUID(), account: account)
            statusBySeries[sid] = "\(label) 已在云端下载列表中：\(existing.name)"
            return nil
        }
        var aliases = [candidate.rawTitle]
        if let title = catalog?.title { aliases.append(title) }
        if let orig = catalog?.titleOriginal { aliases.append(orig) }
        for file in seriesFiles.prefix(4) { aliases.append(file.title) }
        if let metaTitle = metadata?.title { aliases.append(metaTitle) }
        let aliasTarget = seriesFiles.compactMap(\.metadataKey).first
            ?? (metadata?.kind == .tv ? "\(account):tv:\(metadata!.id)" : FilenameParser.seriesKey(seriesFiles.first?.title ?? ""))
        EpisodeSeriesAliasStore.record(aliases: aliases, targetKey: aliasTarget, account: account, defaults: defaults)

        let (requestID, error) = await submit(candidate, purpose: "\(account)|\(sid)|\(label)", downloads: downloads)
        if let error {
            statusBySeries[sid] = "追加 \(label) 失败：\(error)"
            return error
        }
        saveSubmittedRecords(for: candidate, seriesID: sid, requestID: requestID, account: account)
        latestQueuedBySeries[sid] = candidate
        let packBadge = candidate.isPack ? "（合集，共 \(candidate.packEpisodes?.count ?? 0) 集）" : ""
        let groupBadge = candidate.releaseGroup.map { " · \($0)" } ?? ""
        let qualityBadge = candidate.quality.map { " · \($0.uppercased())" } ?? ""
        statusBySeries[sid] = "已追加 \(label)\(packBadge) 到云端下载\(groupBadge)\(qualityBadge)"
        return nil
    }

    /// Queues a candidate under a request ID derived from what it is for, so repeating the request
    /// cannot queue it twice. Returns that ID with the message to show when it failed.
    private func submit(_ candidate: EpisodeTorrentCandidate, purpose: String, downloads: CloudDownloadModel) async -> (requestID: UUID, error: String?) {
        let digest = Array(SHA256.hash(data: Data("\(purpose)|\(candidate.infoHash)".utf8)))
        let requestID = UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], (digest[6] & 0x0F) | 0x40, digest[7],
            (digest[8] & 0x3F) | 0x80, digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
        do {
            let job = try await downloads.submit(kind: "magnet", source: candidate.magnetURL, requestID: requestID)
            // The server answers a repeated request with its earlier task; one that failed starts again.
            if job.state == "failed" { try await downloads.perform("retry", jobID: job.id) }
            return (requestID, nil)
        } catch {
            return (requestID, (error as? CinemaError)?.localizedDescription ?? "提交失败，请稍后重试。")
        }
    }

    @discardableResult
    func autoQueueNextEpisodeIfNeeded(
        after watchedFile: IndexedFile,
        allFiles: [IndexedFile],
        items: [MediaItem],
        downloads: CloudDownloadModel,
        force: Bool = false
    ) async -> EpisodeTorrentCandidate? {
        if case .queued(let candidate) = await queueNextEpisodeOutcome(
            after: watchedFile,
            allFiles: allFiles,
            items: items,
            downloads: downloads,
            force: force
        ) {
            return candidate
        }
        return nil
    }

    func queueNextEpisodeOutcome(
        after watchedFile: IndexedFile,
        allFiles: [IndexedFile],
        items: [MediaItem],
        downloads: CloudDownloadModel,
        force: Bool = false
    ) async -> EpisodeAutoQueueOutcome {
        guard watchedFile.isEpisode,
              let watchedSeason = watchedFile.season,
              let watchedEpisode = watchedFile.episode else {
            return .failed("没有识别到这部剧的集数，无法确定下一集。")
        }
        let account = watchedFile.accountID
        if !demo, downloads.session == nil {
            let endpoint = defaults.string(forKey: "cloudDownload.baseURL") ?? CloudDownloadClient.defaultBaseURL
            downloads.restore(account: account, endpoint: endpoint)
        }
        let (seriesFiles, metadata) = sameSeriesFiles(for: watchedFile, in: allFiles, items: items)
        let sid = Self.seriesID(for: seriesFiles, metadata: metadata)

        guard force || isFollowing(seriesID: sid, account: account) else {
            return .skipped("")
        }
        guard !busySeries.contains(sid) else {
            return .failed("这部剧正在查找下一集，请稍后再试。")
        }
        busySeries.insert(sid)
        defer { busySeries.remove(sid) }

        // Season lengths say where a season ends and place files that keep counting across seasons,
        // so the next episode is neither one already here under another number nor one that cannot exist.
        let known = await seriesCatalog(seriesID: sid, seriesFiles: seriesFiles, metadata: metadata)
        let watched = Self.place(season: watchedSeason, episode: watchedEpisode, catalog: known) ?? (watchedSeason, watchedEpisode)
        let hasNewerInLibrary = seriesFiles.contains { file in
            guard !file.missing, !file.isSubtitle, let place = Self.place(of: file, catalog: known) else { return false }
            return (place.season, place.episode) > (watched.season, watched.episode)
        }
        if hasNewerInLibrary && !force {
            return .skipped("")
        }

        var target = TorrentClawClient.nextTarget(afterSeason: watched.season, episode: watched.episode, catalog: known)
        // Only hit the network on launch if we have never populated the job list yet.
        if downloads.session != nil, downloads.jobs.isEmpty { await downloads.refresh() }
        let initialAvailability = availability(
            season: target.season,
            episode: target.episode,
            seriesFiles: seriesFiles,
            metadata: metadata,
            account: account,
            downloads: downloads
        )
        if initialAvailability.isAvailableOrQueued {
            let label = Self.episodeLabel(season: target.season, episode: target.episode)
            switch initialAvailability {
            case .inLibrary:
                return .alreadyAvailable("下一集 \(label) 已在片库中。")
            case .inCloudDownload(_, let state):
                let message = state == "uploaded" ? "下一集 \(label) 已完成云端下载，正在同步片库" : "下一集 \(label) 已在云端下载队列中"
                statusBySeries[sid] = message
                return .alreadyAvailable(message)
            case .missing:
                break
            }
        }

        guard downloads.session != nil else {
            return .failed("云端下载尚未授权，请先在「云端下载」页开启。")
        }

        let initialLabel = Self.episodeLabel(season: target.season, episode: target.episode)
        statusBySeries[sid] = "正在自动查找下一集 \(initialLabel)…"

        do {
            var (catalog, _, ranked) = try await fetchCandidates(
                for: seriesFiles,
                metadata: metadata,
                referenceFile: watchedFile,
                season: target.season,
                episode: target.episode,
                downloads: downloads
            )
            // The season list may only have arrived with the candidates.
            if ranked.isEmpty, known == nil, let catalog {
                let seen = Self.place(season: watchedSeason, episode: watchedEpisode, catalog: catalog) ?? watched
                let adjusted = TorrentClawClient.nextTarget(afterSeason: seen.season, episode: seen.episode, catalog: catalog)
                if adjusted != target {
                    target = adjusted
                    let nextAvailability = availability(
                        season: target.season,
                        episode: target.episode,
                        seriesFiles: seriesFiles,
                        metadata: metadata,
                        account: account,
                        downloads: downloads
                    )
                    if nextAvailability.isAvailableOrQueued {
                        let nextLabel = Self.episodeLabel(season: target.season, episode: target.episode)
                        let message: String
                        switch nextAvailability {
                        case .inLibrary:
                            message = "下一集 \(nextLabel) 已在片库中"
                        case .inCloudDownload(_, let state):
                            message = state == "uploaded" ? "下一集 \(nextLabel) 已完成云端下载，正在同步片库" : "下一集 \(nextLabel) 已在云端下载队列中"
                        case .missing:
                            message = "下一集 \(nextLabel) 已存在"
                        }
                        statusBySeries[sid] = message
                        return .alreadyAvailable(message)
                    }
                    (_, _, ranked) = try await fetchCandidates(
                        for: seriesFiles,
                        metadata: metadata,
                        referenceFile: watchedFile,
                        season: target.season,
                        episode: target.episode,
                        downloads: downloads
                    )
                }
            }

            let targetLabel = Self.episodeLabel(season: target.season, episode: target.episode)
            guard let best = ranked.first else {
                if !force {
                    setFollowing(true, seriesID: sid, account: account)
                    let message = "暂未发现 \(targetLabel) 片源，已开启自动追更"
                    statusBySeries[sid] = message
                    return .failed(message)
                } else {
                    let message = "暂未发现 \(targetLabel) 的可用片源。"
                    statusBySeries[sid] = message
                    return .failed(message)
                }
            }
            if let error = await queueCandidate(
                best,
                seriesFiles: seriesFiles,
                metadata: metadata,
                catalog: catalog,
                downloads: downloads
            ) {
                return .failed(statusBySeries[sid] ?? "追加 \(targetLabel) 失败：\(error)")
            }
            return .queued(best)
        } catch is CancellationError {
            statusBySeries[sid] = nil
            return .skipped("已取消")
        } catch {
            let label = Self.episodeLabel(season: target.season, episode: target.episode)
            let message = "查找 \(label) 失败：\((error as? CinemaError)?.localizedDescription ?? "请检查网络后重试。")"
            statusBySeries[sid] = message
            return .failed(message)
        }
    }

    func checkFollowedSeries(
        account: String,
        allFiles: [IndexedFile],
        items: [MediaItem],
        downloads: CloudDownloadModel
    ) async {
        guard !account.isEmpty, isConfigured else { return }
        if !demo, downloads.session == nil {
            let endpoint = defaults.string(forKey: "cloudDownload.baseURL") ?? CloudDownloadClient.defaultBaseURL
            downloads.restore(account: account, endpoint: endpoint)
        }
        guard downloads.session != nil else { return }
        let followed = followedSeries(account: account).subtracting(unfollowedSeries(account: account))
        guard !followed.isEmpty else { return }
        let visible = allFiles.filter { $0.accountID == account && !$0.isSubtitle && !$0.missing }
        let entries = LibraryEntry.group(files: visible, items: items.filter { $0.accountID == account }, defaults: defaults).filter(\.isSeries)

        for entry in entries {
            let sid = Self.seriesID(for: entry)
            guard followed.contains(sid), isFollowing(seriesID: sid, account: account) else { continue }
            let catalog = catalogsBySeries[sid]
            func order(_ file: IndexedFile) -> (Int, Int) {
                Self.place(of: file, catalog: catalog).map { ($0.season, $0.episode) } ?? (0, 0)
            }
            guard let latest = entry.files.filter(\.isEpisode).max(by: { order($0) < order($1) }), latest.watched else { continue }
            _ = await autoQueueNextEpisodeIfNeeded(
                after: latest,
                allFiles: allFiles,
                items: items,
                downloads: downloads
            )
        }
    }

    // MARK: - Remote Search

    func searchRemoteCatalog(query: String) async throws -> [TorrentClawMediaItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try await catalogClient().searchCatalog(query: trimmed, apiKey: apiKey)
    }

    func fetchRemoteItemTorrents(
        item: TorrentClawMediaItem,
        season: Int,
        episode: Int,
        downloads: CloudDownloadModel
    ) async throws -> [EpisodeTorrentCandidate] {
        let maxBytes = downloads.quota?.taskLimitBytes ?? downloads.configuration?.maxTaskBytes
        if item.kind == .movie {
            let titles = [item.title, item.titleOriginal].compactMap { $0 }
            let raw = try await catalogClient().fetchMovieTorrents(
                tmdbID: item.tmdbID,
                imdbID: item.imdbID,
                titles: titles,
                apiKey: apiKey
            )
            return EpisodeTorrentMatcher.rankMovies(raw, maxSizeBytes: maxBytes)
        } else {
            var titles = [item.title]
            if let orig = item.titleOriginal, !orig.isEmpty { titles.append(orig) }
            let (catalog, raw) = try await catalogClient().fetchEpisodeTorrents(
                tmdbID: item.tmdbID,
                imdbID: item.imdbID,
                titles: titles,
                season: season,
                episode: episode,
                apiKey: apiKey
            )
            let profile = ExistingEpisodeProfile(prefersChinese: true, maxSizeBytes: maxBytes)
            return EpisodeTorrentMatcher.rank(raw, for: profile, targetSeason: season, targetEpisode: episode, catalog: catalog)
        }
    }

    func queueRemoteItemCandidate(
        _ candidate: EpisodeTorrentCandidate,
        item: TorrentClawMediaItem,
        account: String,
        downloads: CloudDownloadModel,
        auth: (any CloudDownloadAuthorizing)? = nil
    ) async -> String? {
        guard !account.isEmpty else { return "请先连接 Google Drive。" }
        if !demo, downloads.session == nil {
            let endpoint = defaults.string(forKey: "cloudDownload.baseURL") ?? CloudDownloadClient.defaultBaseURL
            downloads.restore(account: account, endpoint: endpoint)
        }
        if downloads.session == nil, let auth {
            do {
                try await downloads.authorize(auth: auth)
            } catch {
                return (error as? CinemaError)?.localizedDescription ?? "云端下载连接失败，请稍后重试。"
            }
        }
        guard downloads.session != nil else { return "请先在「云端下载」中完成授权。" }

        let sid = item.tmdbID.map { "\(account):\(item.kind.rawValue):\($0)" } ?? "tc:\(item.id)"
        let epPart = item.kind == .tv ? Self.episodeLabel(season: candidate.season, episode: candidate.episode) : "movie"

        if let tmdbID = item.tmdbID {
            var aliases = [candidate.rawTitle, item.title]
            if let orig = item.titleOriginal { aliases.append(orig) }
            EpisodeSeriesAliasStore.record(
                aliases: aliases,
                targetKey: "\(account):\(item.kind.rawValue):\(tmdbID)",
                account: account,
                defaults: defaults
            )
        }

        // Rely on cached jobs + server atomic torrent_hash duplicate check instead of a blocking pre-refresh.
        if let existing = Self.activeJob(withHash: candidate.infoHash, in: downloads) {
            return "此片源已在云端下载列表中：\(existing.name)"
        }
        let (requestID, error) = await submit(candidate, purpose: "\(account)|\(sid)|\(epPart)", downloads: downloads)
        if let error { return error }
        if item.kind == .tv {
            saveSubmittedRecords(for: candidate, seriesID: sid, requestID: requestID, account: account)
        }
        return nil
    }

    func matchPosterViaTorrentClaw(
        input: PosterMatchInput,
        tmdb: TMDBClient,
        tmdbToken: String
    ) async throws -> PosterMatchResult {
        let candidates = (try? await catalogClient().searchCatalog(query: input.title, apiKey: apiKey)) ?? []
        let normTitle = TMDBAutoMatcher.normalized(input.title)

        func exactMatch(in list: [TorrentClawMediaItem]) -> TorrentClawMediaItem? {
            let kindFiltered = list.filter { $0.kind == input.kind && $0.posterPath != nil }
            let pool = kindFiltered.isEmpty ? list.filter { $0.posterPath != nil } : kindFiltered
            let exact = pool.filter { item in
                let names = [item.title, item.titleOriginal].compactMap { $0 }
                let nameMatch = !normTitle.isEmpty && names.contains { TMDBAutoMatcher.normalized($0) == normTitle }
                let yearMatch = input.kind == .tv || input.year == nil || item.year == input.year
                return nameMatch && yearMatch
            }
            if exact.count == 1 { return exact.first }
            return nil
        }

        var matched = exactMatch(in: candidates)
        if matched == nil {
            let kindFiltered = candidates.filter { $0.kind == input.kind && $0.posterPath != nil }
            let pool = kindFiltered.isEmpty ? candidates.filter { $0.posterPath != nil } : kindFiltered
            if pool.count == 1, (input.kind == .tv || input.year == nil || pool[0].year == input.year) {
                matched = pool[0]
            }
        }

        guard let chosen = matched else {
            return PosterMatchResult(metadata: nil, reason: candidates.isEmpty ? "未找到对应海报资料。" : "存在多个同名候选，请手动确认。")
        }
        let trimmedTMDB = tmdbToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTMDB.isEmpty, let tmdbID = chosen.tmdbID {
            if let rich = try? await tmdb.details(id: tmdbID, kind: chosen.kind, token: trimmedTMDB),
               TMDBClient.imageURL(rich.posterPath) != nil {
                return PosterMatchResult(metadata: rich, reason: "TorrentClaw 匹配 TMDB 资料")
            }
        }
        if let meta = chosen.toMediaMetadata() {
            return PosterMatchResult(metadata: meta, reason: "TorrentClaw 自动刮削海报")
        }
        return PosterMatchResult(metadata: nil, reason: "条目缺少可用海报。")
    }
}

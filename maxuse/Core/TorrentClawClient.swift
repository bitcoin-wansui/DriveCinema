import Foundation

public struct EpisodeTorrentCandidate: Codable, Identifiable, Equatable, Sendable {
    public var id: String { infoHash }
    public let infoHash: String
    public let rawTitle: String
    public let magnetURL: String
    public let season: Int
    public let episode: Int
    public var quality: String?
    public var codec: String?
    public var sourceType: String?
    public var sizeBytes: Int64?
    public var seeders: Int
    public var leechers: Int
    public var qualityScore: Int?
    public var releaseGroup: String?
    public var languages: [String]
    public var subtitleLanguages: [String]
    public var hasChineseSubtitles: Bool
    public var verified: Bool
    public var packEpisodes: [Int]?

    public init(
        infoHash: String,
        rawTitle: String,
        magnetURL: String,
        season: Int,
        episode: Int,
        quality: String? = nil,
        codec: String? = nil,
        sourceType: String? = nil,
        sizeBytes: Int64? = nil,
        seeders: Int = 0,
        leechers: Int = 0,
        qualityScore: Int? = nil,
        releaseGroup: String? = nil,
        languages: [String] = [],
        subtitleLanguages: [String] = [],
        hasChineseSubtitles: Bool? = nil,
        verified: Bool = false,
        packEpisodes: [Int]? = nil
    ) {
        self.infoHash = infoHash.lowercased()
        self.rawTitle = rawTitle
        self.magnetURL = magnetURL
        self.season = season
        self.episode = episode
        self.quality = quality
        self.codec = codec
        self.sourceType = sourceType
        self.sizeBytes = sizeBytes
        self.seeders = seeders
        self.leechers = leechers
        self.qualityScore = qualityScore
        self.releaseGroup = releaseGroup
        self.languages = languages
        self.subtitleLanguages = subtitleLanguages
        self.hasChineseSubtitles = hasChineseSubtitles
            ?? (subtitleLanguages.contains(where: { EpisodeReleaseParser.isChineseLanguageCode($0) })
                || EpisodeReleaseParser.extractPrefersChinese(from: rawTitle))
        self.verified = verified
        self.packEpisodes = packEpisodes
    }

    /// A batch or season pack rather than one episode.
    public var isPack: Bool { (packEpisodes?.count ?? 0) > 1 }
}

struct TorrentClawMediaItem: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    var tmdbID: Int?
    var imdbID: String?
    var kind: MediaKind
    var title: String
    var titleOriginal: String?
    var year: Int?
    var overview: String?
    var posterURL: URL?
    var posterPath: String?
    var backdropPath: String?
    var genres: [String]
    var rating: String?
    var seasons: [SeriesEpisodeCatalog.SeasonInfo]

    init(
        id: Int,
        tmdbID: Int? = nil,
        imdbID: String? = nil,
        kind: MediaKind,
        title: String,
        titleOriginal: String? = nil,
        year: Int? = nil,
        overview: String? = nil,
        posterURL: URL? = nil,
        posterPath: String? = nil,
        backdropPath: String? = nil,
        genres: [String] = [],
        rating: String? = nil,
        seasons: [SeriesEpisodeCatalog.SeasonInfo] = []
    ) {
        self.id = id
        self.tmdbID = tmdbID
        self.imdbID = imdbID
        self.kind = kind
        self.title = title
        self.titleOriginal = titleOriginal
        self.year = year
        self.overview = overview
        self.posterURL = posterURL
        self.posterPath = posterPath ?? Self.extractTMDBPath(from: posterURL?.absoluteString)
        self.backdropPath = backdropPath
        self.genres = genres
        self.rating = rating
        self.seasons = seasons
    }

    static func extractTMDBPath(from urlString: String?) -> String? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        let last = url.lastPathComponent
        guard !last.isEmpty, last.contains(".") else { return nil }
        return "/" + last
    }

    func toMediaMetadata() -> MediaMetadata? {
        guard let poster = posterPath, TMDBClient.imageURL(poster) != nil else { return nil }
        let numericRating = rating.flatMap(Double.init)
        return MediaMetadata(
            id: tmdbID ?? id,
            kind: kind,
            title: title,
            overview: overview ?? "",
            year: year.map(String.init) ?? "",
            posterPath: poster,
            backdropPath: backdropPath,
            logoPath: nil,
            runtime: nil,
            genres: genres,
            rating: (numericRating ?? 0) > 0 ? numericRating : nil,
            certification: nil,
            cast: [],
            trailer: nil,
            fetchedAt: .now
        )
    }
}

public struct SeriesEpisodeCatalog: Codable, Equatable, Sendable {
    public struct EpisodeMeta: Codable, Identifiable, Equatable, Sendable {
        public var id: Int { episode }
        public let episode: Int
        public let name: String
        public var airDate: String?
        public var overview: String?
        public var runtime: Int?

        public init(episode: Int, name: String, airDate: String? = nil, overview: String? = nil, runtime: Int? = nil) {
            self.episode = episode
            self.name = name
            self.airDate = airDate
            self.overview = overview
            self.runtime = runtime
        }
    }

    public struct SeasonInfo: Codable, Identifiable, Equatable, Sendable {
        public var id: Int { season }
        public let season: Int
        public let episodeCount: Int
        public var posterURL: String?
        public var episodes: [EpisodeMeta]

        public init(season: Int, episodeCount: Int, posterURL: String? = nil, episodes: [EpisodeMeta] = []) {
            self.season = season
            self.episodeCount = episodeCount
            self.posterURL = posterURL
            self.episodes = episodes
        }
    }

    public var tmdbID: Int?
    public var imdbID: String?
    public var title: String
    public var titleOriginal: String?
    public var seasons: [SeasonInfo]

    public init(tmdbID: Int? = nil, imdbID: String? = nil, title: String, titleOriginal: String? = nil, seasons: [SeasonInfo] = []) {
        self.tmdbID = tmdbID
        self.imdbID = imdbID
        self.title = title
        self.titleOriginal = titleOriginal
        self.seasons = seasons
    }

    public func seasonInfo(_ number: Int) -> SeasonInfo? {
        seasons.first { $0.season == number }
    }

    public func episodeMeta(season: Int, episode: Int) -> EpisodeMeta? {
        seasonInfo(season)?.episodes.first { $0.episode == episode }
    }

    /// Episodes in the seasons before `season`: what releases that keep counting across seasons
    /// add to an episode number ("- 31" is S02E03 after a 28-episode season). nil when a length is unknown.
    public func episodesBefore(season: Int) -> Int? {
        var total = 0
        for earlier in 1..<max(1, season) {
            guard let count = seasonInfo(earlier)?.episodeCount, count > 0 else { return nil }
            total += count
        }
        return total
    }

    /// The seasonal place of an episode numbered past the end of its season, as releases and
    /// library files that keep counting across seasons are.
    public func seasonal(season: Int, episode: Int) -> (season: Int, episode: Int) {
        guard season >= 1 else { return (season, episode) }
        var season = season, episode = episode
        while let count = seasonInfo(season)?.episodeCount, count > 0, episode > count, seasonInfo(season + 1) != nil {
            episode -= count
            season += 1
        }
        return (season, episode)
    }
}

public struct ExistingEpisodeProfile: Equatable, Sendable {
    public var releaseGroup: String?
    public var quality: String?
    public var codec: String?
    public var seriesTitle: String?
    public var prefersChinese: Bool
    public var maxSizeBytes: Int64?

    public init(
        releaseGroup: String? = nil,
        quality: String? = nil,
        codec: String? = nil,
        seriesTitle: String? = nil,
        prefersChinese: Bool = false,
        maxSizeBytes: Int64? = nil
    ) {
        self.releaseGroup = releaseGroup
        self.quality = quality
        self.codec = codec
        self.seriesTitle = seriesTitle
        self.prefersChinese = prefersChinese
        self.maxSizeBytes = maxSizeBytes
    }
}

public enum EpisodeReleaseParser {
    private static let ignoredGroups: Set<String> = [
        "2160p", "1080p", "720p", "480p", "4k", "x264", "x265", "h264", "h265", "hevc", "avc", "av1",
        "aac", "flac", "eac3", "ac3", "ddp", "dts", "opus", "web-dl", "webrip", "web", "bdrip", "bluray",
        "remux", "hdtv", "10bit", "8bit", "hdr", "hdr10", "dv", "sdr", "gb", "big5", "chs", "cht",
        "mp4", "mkv", "baha", "bilibili", "cr", "nf", "amzn", "dsnp", "dual", "multi", "msubs", "vostfr",
        "eng", "jpn", "chs_jpn", "cht_jpn", "end", "完", "新番", "连载", "完结"
    ]

    public static func extractReleaseGroups(from filename: String) -> [String] {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        var groups: [String] = []
        if let regex = try? NSRegularExpression(pattern: #"^\s*(?:\[([^\]]+)\]|【([^】]+)】)"#),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) {
            let ns = trimmed as NSString
            let r1 = match.range(at: 1)
            let r2 = match.range(at: 2)
            let raw = (r1.location != NSNotFound ? ns.substring(with: r1) : ns.substring(with: r2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidGroupName(raw) { groups.append(raw) }
        }
        let stem = (trimmed as NSString).deletingPathExtension
        if let regex = try? NSRegularExpression(pattern: #"-([A-Za-z0-9_]{2,20})(?:\s*\([A-Za-z0-9]{1,6}\))?\s*$"#),
           let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) {
            let raw = (stem as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidGroupName(raw), !groups.contains(where: { $0.caseInsensitiveCompare(raw) == .orderedSame }) {
                groups.append(raw)
            }
        }
        return groups
    }

    public static func extractReleaseGroup(from filename: String) -> String? {
        extractReleaseGroups(from: filename).first
    }

    private static func isValidGroupName(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 32 else { return false }
        let lower = value.lowercased()
        if ignoredGroups.contains(lower) { return false }
        if lower.range(of: #"^(?:s\d{1,2}e\d{1,4}|ep?\d{1,4}|\d{1,4}|[0-9a-f]{8}|(?:19|20)\d{2}.*)$"#, options: .regularExpression) != nil {
            return false
        }
        return true
    }

    public static func extractQuality(from filename: String, width: Int? = nil, height: Int? = nil) -> String? {
        let lower = filename.lowercased()
        if lower.range(of: #"(?:^|[^0-9])(?:2160p|4k|3840x2160)(?:$|[^0-9a-z])"#, options: .regularExpression) != nil { return "2160p" }
        if lower.range(of: #"(?:^|[^0-9])(?:1080p|1920x1080)(?:$|[^0-9a-z])"#, options: .regularExpression) != nil { return "1080p" }
        if lower.range(of: #"(?:^|[^0-9])(?:720p|1280x720)(?:$|[^0-9a-z])"#, options: .regularExpression) != nil { return "720p" }
        if lower.range(of: #"(?:^|[^0-9])(?:480p|854x480|640x480)(?:$|[^0-9a-z])"#, options: .regularExpression) != nil { return "480p" }
        if let width, let height {
            if width >= 3800 || height >= 2100 { return "2160p" }
            if width >= 1900 || height >= 1060 { return "1080p" }
            if width >= 1270 || height >= 710 { return "720p" }
            if height > 0 { return "480p" }
        }
        return nil
    }

    public static func normalizeQuality(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return extractQuality(from: raw) ?? raw.lowercased()
    }

    public static func extractCodec(from text: String) -> String? {
        let lower = text.lowercased()
        if lower.range(of: #"(?:^|[^a-z0-9])(?:x265|h\.?265|hevc)(?:$|[^a-z0-9])"#, options: .regularExpression) != nil { return "hevc" }
        if lower.range(of: #"(?:^|[^a-z0-9])(?:x264|h\.?264|avc)(?:$|[^a-z0-9])"#, options: .regularExpression) != nil { return "h264" }
        if lower.range(of: #"(?:^|[^a-z0-9])av1(?:$|[^a-z0-9])"#, options: .regularExpression) != nil { return "av1" }
        return nil
    }

    public static func normalizeCodec(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return extractCodec(from: raw) ?? raw.lowercased()
    }

    public static func isChineseLanguageCode(_ code: String) -> Bool {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["zh", "zho", "chi", "chs", "cht", "cmn", "yue", "zh-cn", "zh-tw", "zh-hk", "zh-hans", "zh-hant"].contains(lower) {
            return true
        }
        return lower.hasPrefix("zh-") || lower.contains("chinese") || lower.contains("简") || lower.contains("繁")
    }

    public static func extractPrefersChinese(from text: String) -> Bool {
        if text.range(of: #"[\u4e00-\u9fff]"#, options: .regularExpression) != nil { return true }
        return text.range(of: #"(?:^|[^a-z0-9])(?:chs|cht|gb|big5|zh|zho|chi|chinese)(?:$|[^a-z0-9])"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// What a release holds, read from its name.
    public enum Contents: Equatable, Sendable {
        /// One episode; `season` is nil when the name carries no season marker.
        case episode(season: Int?, number: Int)
        /// A batch such as "01-12" or "S01E01-E12".
        case episodes(season: Int?, numbers: ClosedRange<Int>)
        /// Whole seasons such as "S02" or "S01-S03"; nil for a complete series.
        case seasons(ClosedRange<Int>?)
        case unknown
    }

    public static func contents(of title: String) -> Contents {
        if let batch = episodeRange(in: title) { return .episodes(season: statedSeason(in: title), numbers: batch) }
        let parsed = FilenameParser.parse(title)
        // Releases without a leading group tag also write "Title S2 - 03".
        let number = parsed.episode ?? captures(#"\s-\s(\d{1,3})(?:v\d+)?(?=\s*$|\s*[\[\(（【]|\.[A-Za-z0-9]{2,4}$)"#, in: title).first?[0].flatMap { Int($0) }
        if let number {
            return .episode(season: parsed.season.flatMap { $0 == 1 ? nil : $0 } ?? statedSeason(in: title), number: number)
        }
        let seasonRanges = [
            #"(?<![A-Za-z0-9])S(\d{1,2})-(\d{1,2})(?![0-9A-Za-z])"#,
            #"(?<![A-Za-z0-9])S(\d{1,2})\s*[-~]\s*S(\d{1,2})(?![0-9A-Za-z])"#,
            #"Seasons?[ ._]*(\d{1,2})\s*[-~]\s*(\d{1,2})(?![0-9])"#,
            #"第\s*(\d{1,2})\s*[-~]\s*(\d{1,2})\s*季"#
        ]
        for pattern in seasonRanges {
            if let groups = captures(pattern, in: title).first,
               let first = groups[0].flatMap({ Int($0) }), let last = groups[1].flatMap({ Int($0) }), first < last {
                return .seasons(first...last)
            }
        }
        if let season = statedSeason(in: title) { return .seasons(season...season) }
        if title.range(of: #"complete|batch|box[ ._-]?set|bd[ ._-]?box|全集|合集|全\d*季"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return .seasons(nil)
        }
        return .unknown
    }

    /// The season a release name states: "S02", "2x05", "Season 2", "2nd Season" or "第二季".
    static func statedSeason(in title: String) -> Int? {
        let patterns = [
            #"(?<![A-Za-z0-9])S(\d{1,2})(?=$|[^A-Za-z0-9]|E(?:P)?\d)"#,
            #"(?<![A-Za-z0-9])(\d{1,2})x\d{1,3}(?![A-Za-z0-9])"#,
            #"Season[ ._-]*(\d{1,2})(?![0-9])"#,
            #"(?<![0-9])(\d{1,2})(?:st|nd|rd|th)[ ._-]*Season"#,
            #"第\s*([0-9零〇一二两三四五六七八九十]{1,3})\s*季"#
        ]
        for pattern in patterns {
            if let season = captures(pattern, in: title).first?[0].flatMap({ FilenameParser.chineseInt($0) }) { return season }
        }
        return nil
    }

    private static func episodeRange(in title: String) -> ClosedRange<Int>? {
        let patterns = [
            #"S\d{1,2}[ ._-]*E(?:P)?(\d{1,4})\s*[-~]\s*(?:S\d{1,2}[ ._-]*)?(?:E(?:P)?)?(\d{1,4})(?![0-9A-Za-z])"#,
            #"(?<![A-Za-z0-9])E(?:P)?[ ._]*(\d{1,4})\s*[-~]\s*(?:E(?:P)?[ ._]*)?(\d{1,4})(?![0-9A-Za-z])"#,
            #"[\[\(（【]\s*第?\s*(\d{1,4})\s*[-~—]\s*(\d{1,4})\s*(?:[集话話]|END|Fin|完)?\s*[\]\)）】]"#,
            #"第?\s*(\d{1,4})\s*[-~—]\s*(\d{1,4})\s*[集话話]"#,
            #"(?<![0-9A-Za-z.])(?<!\d[-~])(\d{2,4})[-~](\d{2,4})(?![0-9A-Za-z]|[-~]\d)"#
        ]
        for pattern in patterns {
            for groups in captures(pattern, in: title) {
                guard let first = groups[0].flatMap({ Int($0) }), let last = groups[1].flatMap({ Int($0) }),
                      first < last, last - first < 2000 else { continue }
                // "2011-2019" is a run of years, not of episodes.
                if (1900...2100).contains(first), (1900...2100).contains(last) { continue }
                return first...last
            }
        }
        if let total = captures(#"全\s*(\d{1,4})\s*[集话話]"#, in: title).first?[0].flatMap({ Int($0) }), total > 1 {
            return 1...total
        }
        return nil
    }

    /// Capture groups of every match; nil where a group did not take part.
    private static func captures(_ pattern: String, in text: String) -> [[String?]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            (1..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? nil : source.substring(with: match.range(at: $0)) }
        }
    }

    public static func profile(
        from filenames: [String],
        seriesTitle: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        maxSizeBytes: Int64? = nil
    ) -> ExistingEpisodeProfile {
        let primary = filenames.first ?? ""
        let group = filenames.lazy.compactMap { extractReleaseGroup(from: $0) }.first
        let quality = filenames.lazy.compactMap { extractQuality(from: $0) }.first ?? extractQuality(from: primary, width: width, height: height)
        let codec = filenames.lazy.compactMap { extractCodec(from: $0) }.first
        let chinese = filenames.contains { extractPrefersChinese(from: $0) }
        let title = seriesTitle ?? (primary.isEmpty ? nil : FilenameParser.parse(primary).title)
        return ExistingEpisodeProfile(
            releaseGroup: group,
            quality: quality,
            codec: codec,
            seriesTitle: title,
            prefersChinese: chinese,
            maxSizeBytes: maxSizeBytes
        )
    }
}

public enum EpisodeTorrentMatcher {
    /// The target season's episodes a release holds when it includes the target episode: one for a
    /// single episode, several for a batch or season pack. nil when its name places it elsewhere,
    /// or says nothing and the index did not tag it (`tagged`) as this episode either.
    public static func coveredEpisodes(
        title: String,
        targetSeason: Int,
        targetEpisode: Int,
        catalog: SeriesEpisodeCatalog? = nil,
        tagged: Bool = true
    ) -> [Int]? {
        // Releases that keep counting across seasons number the target `offset + targetEpisode`.
        let offset = catalog?.episodesBefore(season: targetSeason)
        let continued = offset.flatMap { $0 > 0 ? $0 + targetEpisode : nil }
        switch EpisodeReleaseParser.contents(of: title) {
        case .episode(let season, let number):
            if number == continued, season == nil || season == targetSeason { return [targetEpisode] }
            if let season {
                if season == targetSeason { return number == targetEpisode ? [targetEpisode] : nil }
                // "S01E31" also counts on from an earlier season.
                guard let place = catalog?.seasonal(season: season, episode: number) else { return nil }
                return place == (targetSeason, targetEpisode) ? [targetEpisode] : nil
            }
            if number == targetEpisode { return [targetEpisode] }
            // Without season lengths a later number in a later season may still be this episode.
            return offset == nil && targetSeason > 1 && number > targetEpisode ? [targetEpisode] : nil
        case .episodes(let season, let numbers):
            if let season, season != targetSeason { return nil }
            if let offset, let continued, numbers.contains(continued) {
                return Array(max(1, numbers.lowerBound - offset)...(numbers.upperBound - offset))
            }
            return numbers.contains(targetEpisode) ? Array(max(1, numbers.lowerBound)...numbers.upperBound) : nil
        case .seasons(let seasons):
            if let seasons, !seasons.contains(targetSeason) { return nil }
            // A season pack ends with its season, so it cannot hold an episode that is not out yet.
            if let count = catalog?.seasonInfo(targetSeason)?.episodeCount, count > 0 {
                return targetEpisode <= count ? Array(1...max(count, 2)) : nil
            }
            return Array(1...max(targetEpisode, 2))
        case .unknown:
            return tagged ? [targetEpisode] : nil
        }
    }

    public static func isCompatible(
        _ candidate: EpisodeTorrentCandidate,
        targetSeason: Int,
        targetEpisode: Int,
        maxSizeBytes: Int64?,
        catalog: SeriesEpisodeCatalog? = nil
    ) -> Bool {
        if let maxSizeBytes, maxSizeBytes > 0, let size = candidate.sizeBytes, size > maxSizeBytes {
            return false
        }
        if let pack = candidate.packEpisodes, !pack.isEmpty {
            return candidate.season == targetSeason && pack.contains(targetEpisode)
        }
        guard candidate.season == targetSeason, candidate.episode == targetEpisode else {
            return false
        }
        return coveredEpisodes(title: candidate.rawTitle, targetSeason: targetSeason, targetEpisode: targetEpisode, catalog: catalog) != nil
    }

    public static func score(
        _ candidate: EpisodeTorrentCandidate,
        for profile: ExistingEpisodeProfile,
        targetSeason: Int,
        targetEpisode: Int,
        catalog: SeriesEpisodeCatalog? = nil
    ) -> Int {
        guard isCompatible(candidate, targetSeason: targetSeason, targetEpisode: targetEpisode, maxSizeBytes: profile.maxSizeBytes, catalog: catalog) else {
            return Int.min
        }
        var total = 0
        let parsed = FilenameParser.parse(candidate.rawTitle)
        // A batch or season pack brings episodes the library already has, so one episode wins.
        if !candidate.isPack { total += 500 }

        var candidateGroups = EpisodeReleaseParser.extractReleaseGroups(from: candidate.rawTitle)
        if let explicit = candidate.releaseGroup,
           !explicit.isEmpty,
           !candidateGroups.contains(where: { $0.caseInsensitiveCompare(explicit) == .orderedSame }) {
            candidateGroups.append(explicit)
        }
        if let targetGroup = profile.releaseGroup?.lowercased(),
           !targetGroup.isEmpty,
           candidateGroups.contains(where: { $0.lowercased() == targetGroup }) {
            total += 1000
        }

        if let seriesTitle = profile.seriesTitle {
            let targetKey = FilenameParser.seriesKey(seriesTitle)
            let candidateKey = FilenameParser.seriesKey(parsed.title)
            if !targetKey.isEmpty, targetKey == candidateKey {
                total += 250
            }
        }

        let candidateQuality = EpisodeReleaseParser.normalizeQuality(candidate.quality) ?? EpisodeReleaseParser.extractQuality(from: candidate.rawTitle)
        if let targetQuality = EpisodeReleaseParser.normalizeQuality(profile.quality) {
            if candidateQuality == targetQuality { total += 300 }
            else if candidateQuality == "1080p" { total += 100 }
        } else {
            switch candidateQuality {
            case "1080p": total += 180
            case "2160p": total += 120
            case "720p": total += 90
            default: break
            }
        }

        let candidateCodec = EpisodeReleaseParser.normalizeCodec(candidate.codec) ?? EpisodeReleaseParser.extractCodec(from: candidate.rawTitle)
        if let targetCodec = EpisodeReleaseParser.normalizeCodec(profile.codec), candidateCodec == targetCodec {
            total += 120
        }

        let candidateChinese = candidate.hasChineseSubtitles
            || EpisodeReleaseParser.extractPrefersChinese(from: candidate.rawTitle)
            || candidate.languages.contains { EpisodeReleaseParser.isChineseLanguageCode($0) }
        if candidateChinese {
            total += profile.prefersChinese ? 450 : 320
        }

        if candidate.verified { total += 50 }
        if let qs = candidate.qualityScore { total += min(max(qs, 0), 100) }
        if candidate.seeders > 0 {
            total += min(candidate.seeders, 150)
        } else {
            total -= 400
        }
        return total
    }

    public static func matchReasons(_ candidate: EpisodeTorrentCandidate, for profile: ExistingEpisodeProfile) -> [String] {
        var reasons: [String] = []
        if candidate.hasChineseSubtitles {
            reasons.append("中文字幕")
        }
        var candidateGroups = EpisodeReleaseParser.extractReleaseGroups(from: candidate.rawTitle)
        if let explicit = candidate.releaseGroup,
           !explicit.isEmpty,
           !candidateGroups.contains(where: { $0.caseInsensitiveCompare(explicit) == .orderedSame }) {
            candidateGroups.append(explicit)
        }
        if let targetGroup = profile.releaseGroup,
           let matchedGroup = candidateGroups.first(where: { $0.caseInsensitiveCompare(targetGroup) == .orderedSame }) {
            reasons.append("同发布组 \(matchedGroup)")
        } else if let firstGroup = candidateGroups.first, !firstGroup.isEmpty {
            reasons.append(firstGroup)
        }
        let candidateQuality = EpisodeReleaseParser.normalizeQuality(candidate.quality) ?? EpisodeReleaseParser.extractQuality(from: candidate.rawTitle)
        if let candidateQuality {
            if let targetQuality = EpisodeReleaseParser.normalizeQuality(profile.quality), targetQuality == candidateQuality {
                reasons.append("同分辨率 \(candidateQuality.uppercased())")
            } else {
                reasons.append(candidateQuality.uppercased())
            }
        }
        let candidateCodec = EpisodeReleaseParser.normalizeCodec(candidate.codec) ?? EpisodeReleaseParser.extractCodec(from: candidate.rawTitle)
        if let candidateCodec {
            if let targetCodec = EpisodeReleaseParser.normalizeCodec(profile.codec), targetCodec == candidateCodec {
                reasons.append("同编码 \(candidateCodec.uppercased())")
            } else {
                reasons.append(candidateCodec.uppercased())
            }
        }
        if candidate.verified {
            reasons.append("TrueSpec 校验")
        }
        return reasons
    }

    public static func rank(
        _ candidates: [EpisodeTorrentCandidate],
        for profile: ExistingEpisodeProfile,
        targetSeason: Int,
        targetEpisode: Int,
        catalog: SeriesEpisodeCatalog? = nil
    ) -> [EpisodeTorrentCandidate] {
        candidates
            .map { ($0, score($0, for: profile, targetSeason: targetSeason, targetEpisode: targetEpisode, catalog: catalog)) }
            .filter { $0.1 > Int.min }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                if lhs.0.seeders != rhs.0.seeders { return lhs.0.seeders > rhs.0.seeders }
                return (lhs.0.qualityScore ?? 0) > (rhs.0.qualityScore ?? 0)
            }
            .map(\.0)
    }

    public static func bestCandidate(
        from candidates: [EpisodeTorrentCandidate],
        for profile: ExistingEpisodeProfile,
        targetSeason: Int,
        targetEpisode: Int,
        catalog: SeriesEpisodeCatalog? = nil
    ) -> EpisodeTorrentCandidate? {
        rank(candidates, for: profile, targetSeason: targetSeason, targetEpisode: targetEpisode, catalog: catalog).first
    }

    public static func rankMovies(
        _ candidates: [EpisodeTorrentCandidate],
        maxSizeBytes: Int64? = nil
    ) -> [EpisodeTorrentCandidate] {
        candidates
            .filter { candidate in
                if let maxSizeBytes, maxSizeBytes > 0, let size = candidate.sizeBytes, size > maxSizeBytes {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                let lhsScore = movieScore(lhs)
                let rhsScore = movieScore(rhs)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                return lhs.seeders > rhs.seeders
            }
    }

    private static func movieScore(_ candidate: EpisodeTorrentCandidate) -> Int {
        var total = 0
        if candidate.hasChineseSubtitles { total += 500 }
        switch EpisodeReleaseParser.normalizeQuality(candidate.quality) {
        case "1080p": total += 260
        case "2160p": total += 240
        case "720p": total += 120
        default: break
        }
        if candidate.verified { total += 60 }
        if let qs = candidate.qualityScore { total += min(max(qs, 0), 100) }
        if candidate.seeders > 0 { total += min(candidate.seeders, 180) }
        else { total -= 400 }
        return total
    }
}

/// Persists title aliases discovered when queueing episode downloads so newly uploaded Drive files
/// with English/Romaji/Original titles reconcile to the same series entry.
public enum EpisodeSeriesAliasStore {
    private static let keyPrefix = "episodeUpdate.seriesAliases."
    private static let lock = NSLock()
    private static var standardCache: [String: [String: String]] = [:]

    public static func aliases(account: String, defaults: UserDefaults = .standard) -> [String: String] {
        guard !account.isEmpty else { return [:] }
        if defaults === UserDefaults.standard {
            lock.lock()
            if let cached = standardCache[account] {
                lock.unlock()
                return cached
            }
            lock.unlock()
        }
        let decoded: [String: String]
        if let data = defaults.data(forKey: keyPrefix + account),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            decoded = map
        } else {
            decoded = [:]
        }
        if defaults === UserDefaults.standard {
            lock.lock()
            standardCache[account] = decoded
            lock.unlock()
        }
        return decoded
    }

    public static func record(
        aliases: [String],
        targetKey: String,
        account: String,
        defaults: UserDefaults = .standard
    ) {
        guard !account.isEmpty, !targetKey.isEmpty else { return }
        var map = self.aliases(account: account, defaults: defaults)
        var changed = false
        for raw in aliases {
            let parsedTitle = FilenameParser.parse(raw).title
            for candidate in [raw, parsedTitle] {
                let series = FilenameParser.seriesKey(candidate)
                guard !series.isEmpty else { continue }
                if map[series] != targetKey {
                    map[series] = targetKey
                    changed = true
                }
            }
        }
        if changed, let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: keyPrefix + account)
            if defaults === UserDefaults.standard {
                lock.lock()
                standardCache[account] = map
                lock.unlock()
            }
        }
    }

    public static func clear(account: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: keyPrefix + account)
        if defaults === UserDefaults.standard {
            lock.lock()
            standardCache[account] = nil
            lock.unlock()
        }
    }
}

public actor TorrentClawClient {
    /// Host the offline demo intercepts; real use has no built-in index (see `configuredBaseURL`).
    public static let defaultBaseURL = "https://torrentclaw.com"
    /// Index preset at build time through `TORRENTCLAW_SERVER` in Config/Local.xcconfig; empty when unset.
    public static let configuredBaseURL = CloudDownloadClient.serverURL(
        fromBuildSetting: Bundle.main.object(forInfoDictionaryKey: "DriveCinemaTorrentClawServer") as? String)
    public static let defaultTrackers = [
        "http://tracker.torrentclaw.com:6969/announce",
        "udp://tracker.torrentclaw.com:1337/announce",
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://tracker.torrent.eu.org:451/announce"
    ]

    private let baseURL: URL
    private let session: URLSession

    public init(baseURL: String = TorrentClawClient.defaultBaseURL, session: URLSession? = nil) throws {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", let host = url.host, !host.isEmpty else {
            throw CinemaError.configuration("TorrentClaw 服务地址无效。")
        }
        self.baseURL = url
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            self.session = URLSession(configuration: config)
        }
    }

    public static func nextTarget(
        afterSeason season: Int,
        episode: Int,
        catalog: SeriesEpisodeCatalog?
    ) -> (season: Int, episode: Int) {
        let safeSeason = max(1, season)
        let safeEpisode = max(0, episode)
        if let catalog,
           let current = catalog.seasonInfo(safeSeason),
           current.episodeCount > 0,
           safeEpisode >= current.episodeCount,
           let nextSeason = catalog.seasonInfo(safeSeason + 1),
           nextSeason.episodeCount > 0 {
            return (safeSeason + 1, 1)
        }
        return (safeSeason, safeEpisode + 1)
    }

    public static func buildMagnetURL(infoHash: String, title: String, sources: [String] = []) -> String {
        let cleanHash = infoHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = ["magnet:?xt=urn:btih:\(cleanHash)"]
        if !cleanTitle.isEmpty, let encodedTitle = cleanTitle.addingPercentEncoding(withAllowedCharacters: allowed) {
            parts.append("dn=\(encodedTitle)")
        }
        var trackers: [String] = []
        var seen = Set<String>()
        for source in sources {
            let tracker: String
            if source.hasPrefix("tracker:") {
                tracker = String(source.dropFirst("tracker:".count))
            } else if source.hasPrefix("udp://") || source.hasPrefix("http://") || source.hasPrefix("https://") {
                tracker = source
            } else {
                continue
            }
            if seen.insert(tracker).inserted {
                trackers.append(tracker)
            }
        }
        for fallback in defaultTrackers where seen.insert(fallback).inserted {
            trackers.append(fallback)
        }
        for tracker in trackers.prefix(16) {
            if let encoded = tracker.addingPercentEncoding(withAllowedCharacters: allowed) {
                parts.append("tr=\(encoded)")
            }
        }
        return parts.joined(separator: "&")
    }

    func searchCatalog(
        query: String,
        apiKey: String = ""
    ) async throws -> [TorrentClawMediaItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let items: [URLQueryItem] = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "include", value: "seasons"),
            URLQueryItem(name: "locale", value: "zh"),
            URLQueryItem(name: "limit", value: "20")
        ]
        let response: SearchResponseDTO = try await get(path: "/api/v1/search", query: items, apiKey: apiKey)
        return response.results.map(Self.makeItem)
    }

    static let popularPageSize = 24

    /// Popular movies and shows by seeders (the same list as TorrentClaw's MCP `get_popular`).
    /// Items carry no seasons; the download sheet loads them when needed.
    func popular(kind: MediaKind? = nil, page: Int = 1, apiKey: String = "") async throws -> (items: [TorrentClawMediaItem], hasMore: Bool) {
        var query = [URLQueryItem(name: "limit", value: String(Self.popularPageSize)),
                     URLQueryItem(name: "page", value: String(max(1, page))),
                     URLQueryItem(name: "locale", value: "zh")]
        if let kind { query.append(URLQueryItem(name: "type", value: kind == .tv ? "show" : "movie")) }
        let response: PopularResponseDTO = try await get(path: "/api/v1/popular", query: query, apiKey: apiKey)
        let hasMore = response.total.map { page * Self.popularPageSize < $0 } ?? (response.items.count == Self.popularPageSize)
        return (response.items.map(Self.makeItem), hasMore)
    }

    private static func makeItem(_ dto: SearchResultDTO) -> TorrentClawMediaItem {
        let catalog = Self.makeCatalog(from: dto)
        return TorrentClawMediaItem(
            id: dto.id,
            tmdbID: dto.tmdbId?.value,
            imdbID: dto.imdbId,
            kind: dto.contentType == "show" ? .tv : .movie,
            title: dto.title,
            titleOriginal: dto.titleOriginal,
            year: dto.year,
            overview: dto.overview,
            posterURL: dto.posterUrl.flatMap(URL.init(string:)),
            posterPath: TorrentClawMediaItem.extractTMDBPath(from: dto.posterUrl),
            backdropPath: TorrentClawMediaItem.extractTMDBPath(from: dto.backdropUrl),
            genres: dto.genres ?? [],
            rating: dto.rating ?? dto.ratingTmdb ?? dto.ratingImdb,
            seasons: catalog.seasons
        )
    }

    public func fetchMovieTorrents(
        tmdbID: Int? = nil,
        imdbID: String? = nil,
        title: String,
        apiKey: String = ""
    ) async throws -> [EpisodeTorrentCandidate] {
        try await fetchMovieTorrents(tmdbID: tmdbID, imdbID: imdbID, titles: [title], apiKey: apiKey)
    }

    public func fetchMovieTorrents(
        tmdbID: Int? = nil,
        imdbID: String? = nil,
        titles: [String],
        apiKey: String = ""
    ) async throws -> [EpisodeTorrentCandidate] {
        var queries: [[URLQueryItem]] = []
        let baseFilter = [URLQueryItem(name: "type", value: "movie")]
        if let tmdbID, tmdbID > 0 {
            queries.append([URLQueryItem(name: "tmdbid", value: String(tmdbID))] + baseFilter)
        }
        if let imdbID = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines), !imdbID.isEmpty {
            queries.append([URLQueryItem(name: "imdbid", value: imdbID)] + baseFilter)
        }
        var seenTitles = Set<String>()
        var cleanTitles: [String] = []
        for raw in titles {
            let cleanTitle = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty, seenTitles.insert(cleanTitle.lowercased()).inserted else { continue }
            cleanTitles.append(cleanTitle)
            queries.append([URLQueryItem(name: "q", value: cleanTitle)] + baseFilter)
        }
        var matched: SearchResultDTO?
        for q in queries {
            let response: SearchResponseDTO = try await get(path: "/api/v1/search", query: q, apiKey: apiKey)
            if let first = response.results.first(where: { $0.contentType == "movie" }) ?? response.results.first {
                matched = first
                break
            }
        }
        let searchTorrents = matched?.torrents ?? []
        var candidatesByHash: [String: EpisodeTorrentCandidate] = [:]
        var orderedHashes: [String] = []

        for item in searchTorrents {
            guard let hash = item.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  hash.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil else {
                continue
            }
            let magnet = (item.magnetUrl?.hasPrefix("magnet:?") == true)
                ? item.magnetUrl!
                : Self.buildMagnetURL(infoHash: hash, title: item.rawTitle)
            let subLangs = item.allSubtitleLanguages
            let candidate = EpisodeTorrentCandidate(
                infoHash: hash,
                rawTitle: item.rawTitle,
                magnetURL: magnet,
                season: 0,
                episode: 0,
                quality: EpisodeReleaseParser.normalizeQuality(item.quality) ?? EpisodeReleaseParser.extractQuality(from: item.rawTitle),
                codec: EpisodeReleaseParser.normalizeCodec(item.codec) ?? EpisodeReleaseParser.extractCodec(from: item.rawTitle),
                sourceType: item.sourceType,
                sizeBytes: item.sizeBytes?.value,
                seeders: item.seeders ?? 0,
                leechers: item.leechers ?? 0,
                qualityScore: item.qualityScore,
                releaseGroup: item.releaseGroup ?? EpisodeReleaseParser.extractReleaseGroup(from: item.rawTitle),
                languages: item.languages ?? [],
                subtitleLanguages: subLangs,
                hasChineseSubtitles: item.hasVerifiedChineseSubtitles || EpisodeReleaseParser.extractPrefersChinese(from: item.rawTitle),
                verified: item.verified ?? (item.scanStatus == "success")
            )
            if candidatesByHash[hash] == nil { orderedHashes.append(hash) }
            candidatesByHash[hash] = candidate
        }

        let resolvedIMDb = matched?.imdbId ?? imdbID
        if let resolvedIMDb, !resolvedIMDb.isEmpty, (candidatesByHash.isEmpty || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            let normalizedIMDb = resolvedIMDb.hasPrefix("tt") ? resolvedIMDb : "tt" + resolvedIMDb
            if let response: StremioResponseDTO = try? await get(path: "/api/stremio/stream/movie/\(normalizedIMDb).json", query: [], apiKey: apiKey) {
                for stream in response.streams {
                    guard let rawHash = stream.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                          rawHash.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil else {
                        continue
                    }
                    let parsedMeta = Self.parseStremioTitle(stream.title ?? "", streamName: stream.name ?? "")
                    let filename = stream.behaviorHints?.filename?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sizeBytes = stream.behaviorHints?.videoSize?.value
                    let matchedSearch = Self.searchEntry(named: filename, size: sizeBytes, in: searchTorrents)
                    let rawTitle = (filename?.isEmpty == false ? filename! : nil)
                        ?? matchedSearch?.rawTitle
                        ?? (matched?.title ?? cleanTitles.first ?? "Movie")
                    let magnet = Self.buildMagnetURL(infoHash: rawHash, title: rawTitle, sources: stream.sources ?? [])
                    let subLangs = matchedSearch?.allSubtitleLanguages ?? []
                    let hasZh = (matchedSearch?.hasVerifiedChineseSubtitles == true)
                        || parsedMeta.hasChineseSubtitles
                        || EpisodeReleaseParser.extractPrefersChinese(from: rawTitle)
                    let candidate = EpisodeTorrentCandidate(
                        infoHash: rawHash,
                        rawTitle: rawTitle,
                        magnetURL: magnet,
                        season: 0,
                        episode: 0,
                        quality: EpisodeReleaseParser.normalizeQuality(matchedSearch?.quality)
                            ?? parsedMeta.quality
                            ?? EpisodeReleaseParser.extractQuality(from: rawTitle),
                        codec: EpisodeReleaseParser.normalizeCodec(matchedSearch?.codec)
                            ?? parsedMeta.codec
                            ?? EpisodeReleaseParser.extractCodec(from: rawTitle),
                        sourceType: matchedSearch?.sourceType,
                        sizeBytes: matchedSearch?.sizeBytes?.value ?? sizeBytes,
                        seeders: matchedSearch?.seeders ?? parsedMeta.seeders ?? 0,
                        leechers: matchedSearch?.leechers ?? 0,
                        qualityScore: matchedSearch?.qualityScore ?? parsedMeta.qualityScore,
                        releaseGroup: matchedSearch?.releaseGroup
                            ?? EpisodeReleaseParser.extractReleaseGroup(from: rawTitle)
                            ?? parsedMeta.releaseGroup,
                        languages: matchedSearch?.languages ?? [],
                        subtitleLanguages: subLangs,
                        hasChineseSubtitles: hasZh,
                        verified: matchedSearch?.verified ?? (matchedSearch?.scanStatus == "success") || parsedMeta.verified
                    )
                    if candidatesByHash[rawHash] == nil {
                        orderedHashes.append(rawHash)
                        candidatesByHash[rawHash] = candidate
                    }
                }
            }
        }
        return orderedHashes.compactMap { candidatesByHash[$0] }
    }

    public func fetchSeriesCatalog(
        tmdbID: Int? = nil,
        imdbID: String? = nil,
        titles: [String],
        apiKey: String = ""
    ) async throws -> SeriesEpisodeCatalog? {
        let response = try await findShow(tmdbID: tmdbID, imdbID: imdbID, titles: titles, season: nil, episode: nil, apiKey: apiKey)
        return response?.catalog
    }

    public func fetchEpisodeTorrents(
        tmdbID: Int? = nil,
        imdbID: String? = nil,
        titles: [String],
        season: Int,
        episode: Int,
        apiKey: String = ""
    ) async throws -> (catalog: SeriesEpisodeCatalog?, candidates: [EpisodeTorrentCandidate]) {
        guard season >= 0, episode >= 1 else { return (nil, []) }
        let knownIMDb = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAnon = apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let matched: (result: SearchResultDTO, catalog: SeriesEpisodeCatalog)?
        var prefetchedStreams: [StremioStreamDTO]?
        if let knownIMDb, !knownIMDb.isEmpty, isAnon {
            async let showTask = findShow(tmdbID: tmdbID, imdbID: knownIMDb, titles: titles, season: season, episode: episode, apiKey: apiKey)
            async let streamTask = try? fetchStremioStreams(imdbID: knownIMDb, season: season, episode: episode, apiKey: apiKey)
            matched = try await showTask
            prefetchedStreams = await streamTask
        } else {
            matched = try await findShow(tmdbID: tmdbID, imdbID: imdbID, titles: titles, season: season, episode: episode, apiKey: apiKey)
        }
        var catalog = matched?.catalog
        let searchTorrents = matched?.result.torrents ?? []

        // If episode-filtered search returned no show metadata, look up the show catalog without episode filters.
        if catalog == nil {
            catalog = try await findShow(tmdbID: tmdbID, imdbID: imdbID, titles: titles, season: nil, episode: nil, apiKey: apiKey)?.catalog
        }

        var candidatesByHash: [String: EpisodeTorrentCandidate] = [:]
        var OrderedHashes: [String] = []

        for item in searchTorrents {
            guard let hash = item.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  hash.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil else {
                continue
            }
            guard let covered = item.coveredEpisodes(season: season, episode: episode, catalog: catalog) else { continue }
            let magnet = (item.magnetUrl?.hasPrefix("magnet:?") == true)
                ? item.magnetUrl!
                : Self.buildMagnetURL(infoHash: hash, title: item.rawTitle)
            let subLangs = item.allSubtitleLanguages
            let candidate = EpisodeTorrentCandidate(
                infoHash: hash,
                rawTitle: item.rawTitle,
                magnetURL: magnet,
                season: item.season ?? season,
                episode: item.episode ?? episode,
                quality: EpisodeReleaseParser.normalizeQuality(item.quality) ?? EpisodeReleaseParser.extractQuality(from: item.rawTitle),
                codec: EpisodeReleaseParser.normalizeCodec(item.codec) ?? EpisodeReleaseParser.extractCodec(from: item.rawTitle),
                sourceType: item.sourceType,
                sizeBytes: item.sizeBytes?.value,
                seeders: item.seeders ?? 0,
                leechers: item.leechers ?? 0,
                qualityScore: item.qualityScore,
                releaseGroup: item.releaseGroup ?? EpisodeReleaseParser.extractReleaseGroup(from: item.rawTitle),
                languages: item.languages ?? [],
                subtitleLanguages: subLangs,
                hasChineseSubtitles: item.hasVerifiedChineseSubtitles || EpisodeReleaseParser.extractPrefersChinese(from: item.rawTitle),
                verified: item.verified ?? (item.scanStatus == "success"),
                packEpisodes: covered.count > 1 ? covered : nil
            )
            if candidatesByHash[hash] == nil { OrderedHashes.append(hash) }
            candidatesByHash[hash] = candidate
        }

        let resolvedIMDb = catalog?.imdbID ?? imdbID
        if let resolvedIMDb, !resolvedIMDb.isEmpty, (candidatesByHash.isEmpty || isAnon) {
            let loadedStreams: [StremioStreamDTO]?
            if let prefetchedStreams {
                loadedStreams = prefetchedStreams
            } else {
                loadedStreams = try? await fetchStremioStreams(imdbID: resolvedIMDb, season: season, episode: episode, apiKey: apiKey)
            }
            if let streams = loadedStreams {
                for stream in streams {
                    guard let rawHash = stream.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                          rawHash.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil else {
                        continue
                    }
                    let parsedMeta = Self.parseStremioTitle(stream.title ?? "", streamName: stream.name ?? "")
                    let filename = stream.behaviorHints?.filename?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sizeBytes = stream.behaviorHints?.videoSize?.value
                    let matchedSearch = Self.searchEntry(named: filename, size: sizeBytes, in: searchTorrents)
                    // Asked for an episode it does not have, Stremio answers with the season's packs and
                    // other episodes, so a stream counts only when its name or the index places it here.
                    guard let rawTitle = (filename?.isEmpty == false ? filename : nil) ?? matchedSearch?.rawTitle,
                          let covered = matchedSearch?.coveredEpisodes(season: season, episode: episode, catalog: catalog)
                            ?? EpisodeTorrentMatcher.coveredEpisodes(title: rawTitle, targetSeason: season, targetEpisode: episode,
                                                                     catalog: catalog, tagged: false) else {
                        continue
                    }
                    let magnet = Self.buildMagnetURL(infoHash: rawHash, title: rawTitle, sources: stream.sources ?? [])
                    let subLangs = matchedSearch?.allSubtitleLanguages ?? []
                    let hasZh = (matchedSearch?.hasVerifiedChineseSubtitles == true)
                        || parsedMeta.hasChineseSubtitles
                        || EpisodeReleaseParser.extractPrefersChinese(from: rawTitle)
                    let candidate = EpisodeTorrentCandidate(
                        infoHash: rawHash,
                        rawTitle: rawTitle,
                        magnetURL: magnet,
                        season: matchedSearch?.season ?? season,
                        episode: matchedSearch?.episode ?? episode,
                        quality: EpisodeReleaseParser.normalizeQuality(matchedSearch?.quality)
                            ?? parsedMeta.quality
                            ?? EpisodeReleaseParser.extractQuality(from: rawTitle),
                        codec: EpisodeReleaseParser.normalizeCodec(matchedSearch?.codec)
                            ?? parsedMeta.codec
                            ?? EpisodeReleaseParser.extractCodec(from: rawTitle),
                        sourceType: matchedSearch?.sourceType,
                        sizeBytes: matchedSearch?.sizeBytes?.value ?? sizeBytes,
                        seeders: matchedSearch?.seeders ?? parsedMeta.seeders ?? 0,
                        leechers: matchedSearch?.leechers ?? 0,
                        qualityScore: matchedSearch?.qualityScore ?? parsedMeta.qualityScore,
                        releaseGroup: matchedSearch?.releaseGroup
                            ?? EpisodeReleaseParser.extractReleaseGroup(from: rawTitle)
                            ?? parsedMeta.releaseGroup,
                        languages: matchedSearch?.languages ?? [],
                        subtitleLanguages: subLangs,
                        hasChineseSubtitles: hasZh,
                        verified: matchedSearch?.verified ?? (matchedSearch?.scanStatus == "success") || parsedMeta.verified,
                        packEpisodes: covered.count > 1 ? covered : nil
                    )
                    if candidatesByHash[rawHash] == nil {
                        OrderedHashes.append(rawHash)
                        candidatesByHash[rawHash] = candidate
                    }
                }
            }
        }

        let candidates = OrderedHashes.compactMap { candidatesByHash[$0] }
        return (catalog, candidates)
    }

    private func findShow(
        tmdbID: Int?,
        imdbID: String?,
        titles: [String],
        season: Int?,
        episode: Int?,
        apiKey: String
    ) async throws -> (result: SearchResultDTO, catalog: SeriesEpisodeCatalog)? {
        var queries: [[URLQueryItem]] = []
        var baseFilter: [URLQueryItem] = [URLQueryItem(name: "type", value: "show")]
        if let season { baseFilter.append(URLQueryItem(name: "season", value: String(season))) }
        if let episode { baseFilter.append(URLQueryItem(name: "episode", value: String(episode))) }

        if let tmdbID, tmdbID > 0 {
            queries.append([URLQueryItem(name: "tmdbid", value: String(tmdbID)),
                            URLQueryItem(name: "include", value: "seasons")] + baseFilter)
        }
        if let imdbID = imdbID?.trimmingCharacters(in: .whitespacesAndNewlines), !imdbID.isEmpty {
            queries.append([URLQueryItem(name: "imdbid", value: imdbID),
                            URLQueryItem(name: "include", value: "seasons")] + baseFilter)
        }
        var seenTitles = Set<String>()
        for raw in titles {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, seenTitles.insert(cleaned.lowercased()).inserted else { continue }
            queries.append([URLQueryItem(name: "q", value: cleaned),
                            URLQueryItem(name: "include", value: "seasons")] + baseFilter)
        }

        for queryItems in queries {
            let response: SearchResponseDTO = try await get(path: "/api/v1/search", query: queryItems, apiKey: apiKey)
            if let first = response.results.first(where: { $0.contentType == "show" }) ?? response.results.first {
                return (first, Self.makeCatalog(from: first))
            }
        }
        return nil
    }

    /// The search entry describing a stream: the one with its name, else the only one of its size.
    /// Sizes are rounded, so several releases of an episode often share one.
    private static func searchEntry(named filename: String?, size: Int64?, in torrents: [TorrentInfoDTO]) -> TorrentInfoDTO? {
        if let filename, !filename.isEmpty, let named = torrents.first(where: { $0.rawTitle == filename }) { return named }
        guard let size, size > 0 else { return nil }
        let sized = torrents.filter { $0.sizeBytes?.value == size }
        return sized.count == 1 ? sized[0] : nil
    }

    private func fetchStremioStreams(imdbID: String, season: Int, episode: Int, apiKey: String) async throws -> [StremioStreamDTO] {
        let normalizedIMDb = imdbID.hasPrefix("tt") ? imdbID : "tt" + imdbID
        let path = "/api/stremio/stream/series/\(normalizedIMDb):\(season):\(episode).json"
        let response: StremioResponseDTO = try await get(path: path, query: [], apiKey: apiKey)
        return response.streams
    }

    private func get<Response: Decodable>(path: String, query: [URLQueryItem], apiKey: String) async throws -> Response {
        try Task.checkCancellation()
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = (components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        if !components.path.hasPrefix("/") { components.path = "/" + components.path }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw CinemaError.invalidResponse }

        var request = URLRequest(url: url)
        request.setValue("DriveCinema/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        let (data, rawResponse) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = rawResponse as? HTTPURLResponse else { throw CinemaError.invalidResponse }
        if http.statusCode == 429 { throw CinemaError.rateLimited }
        guard (200...299).contains(http.statusCode) else { throw CinemaError.http(http.statusCode) }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private static func makeCatalog(from dto: SearchResultDTO) -> SeriesEpisodeCatalog {
        let seasons = (dto.seasons ?? []).map { season in
            SeriesEpisodeCatalog.SeasonInfo(
                season: season.season,
                episodeCount: season.episodeCount,
                posterURL: season.posterUrl,
                episodes: (season.episodes ?? []).map { ep in
                    SeriesEpisodeCatalog.EpisodeMeta(
                        episode: ep.episode,
                        name: ep.name,
                        airDate: ep.airDate,
                        overview: ep.overview,
                        runtime: ep.runtime
                    )
                }
            )
        }
        return SeriesEpisodeCatalog(
            tmdbID: dto.tmdbId?.value,
            imdbID: dto.imdbId,
            title: dto.title,
            titleOriginal: dto.titleOriginal,
            seasons: seasons
        )
    }

    private struct ParsedStremioMeta {
        var quality: String?
        var codec: String?
        var qualityScore: Int?
        var seeders: Int?
        var releaseGroup: String?
        var verified: Bool = false
        var hasChineseSubtitles: Bool = false
    }

    private static func parseStremioTitle(_ title: String, streamName: String) -> ParsedStremioMeta {
        var meta = ParsedStremioMeta()
        meta.quality = EpisodeReleaseParser.extractQuality(from: streamName) ?? EpisodeReleaseParser.extractQuality(from: title)
        meta.verified = title.localizedCaseInsensitiveContains("TrueSpec Verified")
        if let subLine = title.split(whereSeparator: \.isNewline).first(where: { $0.contains("💬") }) {
            meta.hasChineseSubtitles = subLine.contains("🇨🇳") || subLine.contains("🇹🇼") || subLine.contains("🇭🇰") || subLine.localizedCaseInsensitiveContains("zh")
        }
        let ns = title as NSString
        if let regex = try? NSRegularExpression(pattern: #"(\d{1,3})/100"#),
           let m = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) {
            meta.qualityScore = Int(ns.substring(with: m.range(at: 1)))
        }
        if let regex = try? NSRegularExpression(pattern: #"👤\s*(\d+)"#),
           let m = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) {
            meta.seeders = Int(ns.substring(with: m.range(at: 1)))
        }
        if let regex = try? NSRegularExpression(pattern: #"🎞️\s*([A-Za-z0-9._-]+)"#),
           let m = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) {
            meta.codec = EpisodeReleaseParser.normalizeCodec(ns.substring(with: m.range(at: 1)))
        }
        if let regex = try? NSRegularExpression(pattern: #"🏷️\s*([^\n\r]+)"#),
           let m = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) {
            let group = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if group.range(of: #"^S\d{1,2}E\d{1,4}$"#, options: [.regularExpression, .caseInsensitive]) == nil {
                meta.releaseGroup = group
            }
        }
        return meta
    }
}

// MARK: - DTOs

private struct FlexibleInt: Decodable, Sendable {
    let value: Int
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int.self) {
            value = intVal
        } else if let strVal = try? container.decode(String.self), let parsed = Int(strVal.trimmingCharacters(in: .whitespacesAndNewlines)) {
            value = parsed
        } else {
            throw DecodingError.typeMismatch(Int.self, .init(codingPath: decoder.codingPath, debugDescription: "Expected Int or numeric String"))
        }
    }
}

private struct FlexibleInt64: Decodable, Sendable {
    let value: Int64
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int64.self) {
            value = intVal
        } else if let dblVal = try? container.decode(Double.self) {
            value = Int64(dblVal)
        } else if let strVal = try? container.decode(String.self), let parsed = Int64(strVal.trimmingCharacters(in: .whitespacesAndNewlines)) {
            value = parsed
        } else {
            throw DecodingError.typeMismatch(Int64.self, .init(codingPath: decoder.codingPath, debugDescription: "Expected Int64 or numeric String"))
        }
    }
}

private struct SearchResponseDTO: Decodable, Sendable {
    let total: Int?
    let results: [SearchResultDTO]
}

private struct PopularResponseDTO: Decodable, Sendable {
    let items: [SearchResultDTO]
    let total: Int?
}

private struct SearchResultDTO: Decodable, Sendable {
    let id: Int
    let imdbId: String?
    let tmdbId: FlexibleInt?
    let contentType: String?
    let title: String
    let titleOriginal: String?
    let year: Int?
    let overview: String?
    let posterUrl: String?
    let backdropUrl: String?
    let genres: [String]?
    let rating: String?
    let ratingTmdb: String?
    let ratingImdb: String?
    let seasons: [SeasonSummaryDTO]?
    let torrents: [TorrentInfoDTO]?
}

private struct SeasonSummaryDTO: Decodable, Sendable {
    let season: Int
    let episodeCount: Int
    let posterUrl: String?
    let episodes: [EpisodeInfoDTO]?
}

private struct EpisodeInfoDTO: Decodable, Sendable {
    let episode: Int
    let name: String
    let airDate: String?
    let overview: String?
    let runtime: Int?
}

private struct TorrentInfoDTO: Decodable, Sendable {
    struct SubtitleTrackDTO: Decodable, Sendable {
        let lang: String?
        let title: String?
    }
    struct TrueSpecDTO: Decodable, Sendable {
        let subtitleTracks: [SubtitleTrackDTO]?
    }
    let infoHash: String?
    let rawTitle: String
    let quality: String?
    let codec: String?
    let sourceType: String?
    let sizeBytes: FlexibleInt64?
    let seeders: Int?
    let leechers: Int?
    let magnetUrl: String?
    let qualityScore: Int?
    let languages: [String]?
    let subtitleTracks: [SubtitleTrackDTO]?
    let trueSpec: TrueSpecDTO?
    let releaseGroup: String?
    let season: Int?
    let episode: Int?
    let packEpisodes: [Int]?
    let verified: Bool?
    let scanStatus: String?

    var allSubtitleTracks: [SubtitleTrackDTO] {
        (subtitleTracks ?? []) + (trueSpec?.subtitleTracks ?? [])
    }

    /// The episodes this torrent adds for a target, by the index's own pack list or else its name.
    func coveredEpisodes(season: Int, episode: Int, catalog: SeriesEpisodeCatalog?) -> [Int]? {
        if let packEpisodes, !packEpisodes.isEmpty { return packEpisodes.contains(episode) ? packEpisodes : nil }
        return EpisodeTorrentMatcher.coveredEpisodes(title: rawTitle, targetSeason: season, targetEpisode: episode,
                                                     catalog: catalog, tagged: self.episode != nil)
    }

    var allSubtitleLanguages: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for track in allSubtitleTracks {
            if let lang = track.lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !lang.isEmpty, seen.insert(lang).inserted {
                result.append(lang)
            }
        }
        return result
    }

    var hasVerifiedChineseSubtitles: Bool {
        for track in allSubtitleTracks {
            if let lang = track.lang, EpisodeReleaseParser.isChineseLanguageCode(lang) { return true }
            if let title = track.title,
               (EpisodeReleaseParser.isChineseLanguageCode(title) || title.localizedCaseInsensitiveContains("Simplified") || title.localizedCaseInsensitiveContains("Traditional")) {
                return true
            }
        }
        return false
    }
}

private struct StremioResponseDTO: Decodable, Sendable {
    let streams: [StremioStreamDTO]
}

private struct StremioStreamDTO: Decodable, Sendable {
    struct BehaviorHintsDTO: Decodable, Sendable {
        let filename: String?
        let videoSize: FlexibleInt64?
    }
    let name: String?
    let title: String?
    let infoHash: String?
    let sources: [String]?
    let behaviorHints: BehaviorHintsDTO?
}

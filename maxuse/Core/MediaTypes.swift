import Foundation

struct DriveFile: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let mimeType: String
    var size: String?
    var modifiedTime: String?
    var md5Checksum: String?
    var parents: [String]?
    var capabilities: Capabilities?
    var videoMediaMetadata: VideoMetadata?
    var resourceKey: String?
    var ownedByMe: Bool?
    var copyRequiresWriterPermission: Bool?

    struct Capabilities: Codable, Hashable, Sendable { var canDownload: Bool?; var canShare: Bool? }
    struct VideoMetadata: Codable, Hashable, Sendable {
        var width: Int?
        var height: Int?
        var durationMillis: String?
    }
    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
    var isVideo: Bool {
        guard !mimeType.hasPrefix("application/vnd.google-apps.") else { return false }
        return mimeType.hasPrefix("video/") || ["mp4", "mkv", "avi", "mov", "m4v", "ts", "m2ts", "mts", "webm", "wmv", "flv", "mpg", "mpeg", "vob", "3gp", "ogv"].contains(fileExtension)
    }
    var isSubtitle: Bool { ["srt", "ass", "ssa", "vtt"].contains(fileExtension) }
    var isImage: Bool { ["jpg", "jpeg", "png", "webp"].contains(fileExtension) }
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    var byteCount: Int64 { Int64(size ?? "") ?? 0 }
    var version: String { [modifiedTime ?? "", size ?? "", md5Checksum ?? ""].joined(separator: "|") }
}

struct DrivePage: Codable, Sendable {
    let files: [DriveFile]
    let nextPageToken: String?
    var incompleteSearch: Bool?
}

enum CinemaError: LocalizedError {
    case configuration(String), notSignedIn, permission(String), rateLimited, http(Int)
    case invalidResponse, invalidRange, incompleteRange, fileChanged, cancelled
    var errorDescription: String? {
        switch self {
        case .configuration(let message): return message
        case .notSignedIn: return "请先连接 Google Drive。"
        case .permission(let reason):
            let messages = ["downloadQuotaExceeded": "此视频已达到 Google Drive 下载或播放限额，请稍后重试。",
                            "insufficientFilePermissions": "当前账号没有足够的文件权限，请检查 Google Drive 共享设置。",
                            "domainPolicy": "此账号所在组织不允许这种共享方式，请联系组织管理员。",
                            "cannotModifyInheritedTeamDrivePermission": "此权限来自父目录，请到 Google Drive 管理。"]
            return messages[reason] ?? "Drive 拒绝访问：\(reason)"
        case .rateLimited: return "请求过于频繁，请稍后重试。"
        case .http(let status): return "请求失败（HTTP \(status)）。"
        case .invalidResponse: return "服务器返回了无法识别的响应。"
        case .invalidRange: return "读取范围无效。"
        case .incompleteRange: return "服务器未正确返回请求的字节范围，已停止读取。"
        case .fileChanged: return "文件版本已改变，请刷新目录后重试。"
        case .cancelled: return "操作已取消。"
        }
    }
}

struct ParsedFilename: Equatable, Sendable {
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var isEpisode: Bool { season != nil && episode != nil }
}

enum FilenameParser {
    static func chineseInt(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        var result = 0
        var current = 0
        for ch in text {
            if let d = digits[ch] { current = d }
            else if ch == "十" { result += (current == 0 ? 1 : current) * 10; current = 0 }
            else if ch == "百" { result += (current == 0 ? 1 : current) * 100; current = 0 }
            else { return nil }
        }
        result += current
        return result > 0 ? result : nil
    }

    private static func isMetadataBracket(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespaces)
        let patterns = [
            #"^(?:19|20)\d{2}(?:[年.\-_/\s]*\d{1,2}月?(?:新?番)?)?$"#,
            #"^\d{1,2}月新?番$"#,
            #"^(?:国漫|日漫|美剧|日剧|韩剧|国产剧|英剧|番剧|动画|劇場版|剧场版|电影|连载|完结)$"#,
            #"^(?:2160p|1080p|720p|480p|4k|x264|x265|hevc|avc|aac|flac|web-?dl|webrip|bdrip|bluray|remux|10bit|8bit|hdr|dv|gb|big5|chs|cht|mp4|mkv|baha|bilibili|cr|nf|amzn|dsnp|简繁.*|简日.*|双语.*|内封.*|内嵌.*|中字.*|国语.*|粤语.*|GB_.*|BIG5_.*|\d{3,4}[xX]\d{3,4})$"#
        ]
        return patterns.contains { trimmed.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static func isEpisodeBracket(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespaces)
        if trimmed.range(of: #"^(?:S\d{1,2}[ ._-]*)?E(?:P)?[ ._-]*\d{1,4}(?:v\d+)?$"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        if trimmed.range(of: #"^第\s*[0-9零〇一二两三四五六七八九十百]{1,6}\s*[集话話期回]$"#, options: .regularExpression) != nil { return true }
        if let m = trimmed.range(of: #"^\d{1,3}(?:v\d+)?(?:[ _.-]*(?:END|完))?$"#, options: [.regularExpression, .caseInsensitive]) {
            let digits = String(trimmed[m]).prefix(while: \.isNumber)
            if let ep = Int(digits), (1...500).contains(ep), ![264, 265, 420, 444, 480, 720].contains(ep) { return true }
        }
        return false
    }

    private static let cacheLock = NSLock()
    private static var parseCache: [String: ParsedFilename] = [:]
    private static var seriesKeyCache: [String: String] = [:]

    static func parse(_ filename: String, parentFolder: String? = nil) -> ParsedFilename {
        let cacheKey = parentFolder.map { filename + "\u{0000}" + $0 } ?? filename
        cacheLock.lock()
        if let cached = parseCache[cacheKey] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let result = computeParse(filename, parentFolder: parentFolder)
        cacheLock.lock()
        if parseCache.count >= 4096 { parseCache.removeAll(keepingCapacity: true) }
        parseCache[cacheKey] = result
        cacheLock.unlock()
        return result
    }

    private static func computeParse(_ filename: String, parentFolder: String? = nil) -> ParsedFilename {
        let parsed = parseSingle(filename)
        if let folder = parentFolder?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
            let cleanStem = (filename as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            let titleIsBareMarker = parsed.isEpisode && (
                parsed.title.caseInsensitiveCompare(cleanStem) == .orderedSame ||
                parsed.title.range(of: #"^(?:S\d{1,2}[ ._-]*E(?:P)?\d{1,4}|\d{1,2}x\d{1,3}|EP?[ ._-]*\d{1,4}|第\s*[0-9零〇一二两三四五六七八九十百]+\s*[集话話期回]|\d{1,4})$"#, options: [.regularExpression, .caseInsensitive]) != nil
            )
            let bareNumber = !parsed.isEpisode ? Int(cleanStem) : nil
            let folderParsed = parseSingle(folder)
            let folderTitle = folderParsed.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let folderHasSeriesContext = folderParsed.isEpisode || folderParsed.season != nil ||
                folder.range(of: #"(?:第\s*[0-9零〇一二两三四五六七八九十]+\s*季|(?:^|[._\s-])(?:Season[ ._-]*\d{1,2}|S\d{1,2})(?:$|[._\s-]))"#, options: [.regularExpression, .caseInsensitive]) != nil
            if !folderTitle.isEmpty, folderTitle.range(of: #"^\d+$"#, options: .regularExpression) == nil {
                if titleIsBareMarker {
                    return ParsedFilename(
                        title: folderTitle,
                        year: parsed.year ?? folderParsed.year,
                        season: folderParsed.season ?? parsed.season ?? 1,
                        episode: parsed.episode
                    )
                }
                if let ep = bareNumber, (1...500).contains(ep), folderHasSeriesContext {
                    return ParsedFilename(
                        title: folderTitle,
                        year: parsed.year ?? folderParsed.year,
                        season: folderParsed.season ?? 1,
                        episode: ep
                    )
                }
            }
        }
        return parsed
    }

    private static func parseSingle(_ filename: String) -> ParsedFilename {
        let original = (filename as NSString).deletingPathExtension
        var title = original
        var season: Int?
        var episode: Int?
        func match(_ pattern: String, _ source: String) -> (NSTextCheckingResult, NSString)? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let result = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) else { return nil }
            return (result, source as NSString)
        }
        let leadingBracketPattern = #"^\s*(?:\[([^\]]+)\]|【([^】]+)】)\s*(?:★[^★]+★\s*)?"#
        var hasReleaseGroup = false
        var extractedBrackets: [String] = []
        while let (result, source) = match(leadingBracketPattern, title) {
            let r1 = result.range(at: 1)
            let r2 = result.range(at: 2)
            let inside = r1.location != NSNotFound ? source.substring(with: r1) : source.substring(with: r2)
            let remainder = source.substring(from: result.range.location + result.range.length)
            if !hasReleaseGroup {
                hasReleaseGroup = true
                title = remainder
                continue
            }
            if isEpisodeBracket(inside) { break }
            if isMetadataBracket(inside) {
                title = remainder
                continue
            }
            if remainder.trimmingCharacters(in: .whitespaces).hasPrefix("[") || remainder.trimmingCharacters(in: .whitespaces).hasPrefix("【") {
                extractedBrackets.append(inside)
                title = remainder
                continue
            }
            break
        }
        if !extractedBrackets.isEmpty {
            let chosen = extractedBrackets.first { !isMetadataBracket($0) } ?? extractedBrackets[0]
            title = chosen + " " + title
        }
        let padded = " " + title + " "
        if let (result, source) = match(#"(?:^|[._\s\[\(（-]|(?<=[^A-Za-z0-9]))S(\d{1,2})[ ._-]*E(?:P)?(\d{1,4})(?:v\d+)?(?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))"#, padded) {
            season = Int(source.substring(with: result.range(at: 1)))
            episode = Int(source.substring(with: result.range(at: 2)))
            title = source.substring(to: result.range.location)
        } else if let (result, source) = match(#"(?:\b|[._\s-])(\d{1,2})x(\d{1,3})(?:v\d+)?(?:\b|[._\s-])"#, padded) {
            season = Int(source.substring(with: result.range(at: 1)))
            episode = Int(source.substring(with: result.range(at: 2)))
            title = source.substring(to: result.range.location)
        } else if let (result, source) = match(#"[._\s\[\(（-]*第\s*([0-9]{1,4}|[零〇一二两三四五六七八九十百]{1,6})\s*[集话話期回](?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))"#, padded) {
            season = 1
            episode = chineseInt(source.substring(with: result.range(at: 1)))
            title = source.substring(to: result.range.location)
        } else if let (result, source) = match(#"(?:^|[._\s\[\(（-]|(?<=[^A-Za-z0-9]))(?:EP[ ._-]*(\d{1,4})|E(\d{2,3}))(?:v\d+)?(?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))"#, padded) {
            season = 1
            let r1 = result.range(at: 1)
            let r2 = result.range(at: 2)
            episode = Int(source.substring(with: r1.location != NSNotFound ? r1 : r2))
            title = source.substring(to: result.range.location)
        } else if hasReleaseGroup, let (result, source) = match(#"\s+-\s+(\d{1,4})(?:v\d+)?(?=\s|$|\[|【|\()"#, title) {
            season = 1
            episode = Int(source.substring(with: result.range(at: 1)))
            title = source.substring(to: result.range.location)
        } else if let (result, source) = match(#"\s*(?:\[|【)(\d{1,3})(?:v\d+)?(?:[ _.-]*(?:END|完))?(?:\]|】)(?=\s*(?:\[|【|\(|$))"#, title),
                  hasReleaseGroup || result.range.location > 0 {
            if let ep = Int(source.substring(with: result.range(at: 1))), (1...500).contains(ep), ![264, 265, 420, 444, 480, 720].contains(ep) {
                season = 1
                episode = ep
                title = source.substring(to: result.range.location)
            }
        }
        if let (result, source) = match(#"[._\s\[\(（-]*第\s*([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})\s*季(?=$|[._\s\]\)）-]|(?=[^A-Za-z0-9]))"#, title) {
            let prefix = source.substring(to: result.range.location)
            if !prefix.trimmingCharacters(in: CharacterSet(charactersIn: " ._[]()（）-")).isEmpty,
               let s = chineseInt(source.substring(with: result.range(at: 1))) {
                season = s
                if episode != nil { title = prefix }
            }
        } else if episode != nil, let (result, source) = match(#"(?:^|[._\s\[\(（-])(?:Season[ ._-]*(\d{1,2})|S(\d{1,2})|(\d{1,2})(?:st|nd|rd|th)[ ._-]*Season)(?=$|[._\s\]\)）-])"#, title) {
            let prefix = source.substring(to: result.range.location)
            if !prefix.trimmingCharacters(in: CharacterSet(charactersIn: " ._[]()（）-")).isEmpty {
                let stated = (1...3).map { result.range(at: $0) }.first { $0.location != NSNotFound }
                if let stated, let s = Int(source.substring(with: stated)) {
                    season = s
                    title = prefix
                }
            }
        }
        var year: Int?
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[ ._\[(（-])((?:19|20)\d{2})(?=$|[ ._\])）-])"#) {
            let source = title as NSString
            let matches = regex.matches(in: title, range: NSRange(title.startIndex..., in: title))
            if let result = matches.first(where: { !source.substring(to: $0.range.location).trimmingCharacters(in: CharacterSet(charactersIn: " ._[]()（）-")).isEmpty }) {
                year = Int(source.substring(with: result.range(at: 1)))
                title = source.substring(to: result.range.location)
            }
        }
        if let (result, source) = match(#"(?:^|[ ._\[-])(?:2160p|1080p|720p|480p|4k|bluray|blu-ray|bdrip|brrip|webrip|web-dl|hdtv|x264|x265|h[ .]?264|h[ .]?265|hevc|avc|remux|aac|dts)(?:$|[ ._\]-])"#, title) {
            title = source.substring(to: result.range.location)
        }
        if let slash = title.range(of: #"\s+/\s+"#, options: .regularExpression) {
            let primary = String(title[..<slash.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !primary.isEmpty { title = primary }
        }
        title = title.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " []()（）【】-"))
        title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if episode != nil, let (result, source) = match(#"^([\u4e00-\u9fff]{2,})\s*([2-9])$"#, title),
           let trailingSeason = Int(source.substring(with: result.range(at: 2))),
           (season == nil || season == 1 || season == trailingSeason) {
            title = source.substring(with: result.range(at: 1))
            season = trailingSeason
        }
        return ParsedFilename(title: title.isEmpty ? original : title, year: year, season: season, episode: episode)
    }

    static func seriesKey(_ rawTitle: String) -> String {
        cacheLock.lock()
        if let cached = seriesKeyCache[rawTitle] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var value = rawTitle
        if let slash = value.range(of: #"\s+/\s+"#, options: .regularExpression) {
            let primary = String(value[..<slash.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !primary.isEmpty { value = primary }
        }
        value = value.replacingOccurrences(
            of: #"(?:[._\s\[\(（-]*第\s*[0-9零〇一二两三四五六七八九十]{1,3}\s*季|(?:\b|[._\s-])(?:Season[ ._-]*\d{1,2}|S\d{1,2}|\d{1,2}(?:st|nd|rd|th)[ ._-]*Season)|(?<=[\u4e00-\u9fff]{2})\s*[2-9])\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        let folded = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        let result = folded.isEmpty ? rawTitle.lowercased() : folded

        cacheLock.lock()
        if seriesKeyCache.count >= 4096 { seriesKeyCache.removeAll(keepingCapacity: true) }
        seriesKeyCache[rawTitle] = result
        cacheLock.unlock()
        return result
    }
}

enum ProgressPolicy {
    static func fraction(position: Double, duration: Double) -> Double {
        guard position.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }
    static func isWatched(position: Double, duration: Double, override: Bool?) -> Bool {
        override ?? (duration > 0 && fraction(position: position, duration: duration) >= 0.95)
    }
    static func timestamp(_ seconds: Double) -> String {
        let value = seconds.isFinite ? Int(max(0, min(seconds, Double(Int32.max)))) : 0
        return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }
}

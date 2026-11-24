import Foundation

struct DirectoryArtwork: Codable, Sendable {
    var poster: DriveFile?
    var backdrop: DriveFile?
}

struct DirectoryArtworkResolver {
    private let images: [String: [DriveFile]]
    private let videos: [String: [DriveFile]]
    private let folders: [String: DriveFile]

    init(snapshot: DriveLibrarySnapshot) {
        images = Self.byParent(snapshot.artwork)
        videos = Self.byParent(snapshot.files.filter(\.isVideo))
        folders = Dictionary(snapshot.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func resolve(_ video: DriveFile) -> DirectoryArtwork? {
        guard video.isVideo else { return nil }
        let parsed = FilenameParser.parse(video.name)
        let stem = (video.name as NSString).deletingPathExtension.lowercased()
        var poster: DriveFile?
        var backdrop: DriveFile?
        for parent in (video.parents ?? []).sorted() {
            let local = (images[parent] ?? []).sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
            poster = poster ?? find([stem, stem + "-poster", stem + ".poster", parsed.title.lowercased()], in: local)
            backdrop = backdrop ?? find([stem + "-fanart", stem + ".fanart", stem + "-backdrop"], in: local)
            let titles = Set((videos[parent] ?? []).map { file in
                let name = FilenameParser.parse(file.name)
                return (name.isEpisode ? "tv:" : "movie:") + TMDBAutoMatcher.normalized(name.title) +
                    (name.isEpisode ? "" : ":\(name.year ?? 0)")
            })
            if titles.count == 1 {
                poster = poster ?? find(["poster", "folder", "cover", "season-all-poster"], in: local)
                backdrop = backdrop ?? find(["fanart", "backdrop", "background"], in: local)
                if poster == nil, local.count == 1,
                   backdrop?.id != local[0].id,
                   !["fanart", "backdrop", "background", "logo", "clearlogo"].contains(
                    (local[0].name as NSString).deletingPathExtension.lowercased()
                        .components(separatedBy: CharacterSet(charactersIn: ".-_ ")).last ?? "") {
                    poster = local.first
                }
            }
            // Series artwork may live one level above a season folder. Never inherit root art indiscriminately.
            if parsed.isEpisode, let folder = folders[parent], Self.isSeasonFolder(folder.name) {
                for series in (folder.parents ?? []).sorted() {
                    let inherited = (images[series] ?? []).sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
                    poster = poster ?? find(["poster", "season-all-poster", "folder", "cover"], in: inherited)
                    backdrop = backdrop ?? find(["fanart", "backdrop", "background"], in: inherited)
                }
            }
        }
        return poster == nil && backdrop == nil ? nil : DirectoryArtwork(poster: poster, backdrop: backdrop)
    }

    private func find(_ stems: [String], in images: [DriveFile]) -> DriveFile? {
        for stem in stems {
            if let file = images.first(where: { ($0.name as NSString).deletingPathExtension.lowercased() == stem }) { return file }
        }
        return nil
    }
    private static func byParent(_ files: [DriveFile]) -> [String: [DriveFile]] {
        var result: [String: [DriveFile]] = [:]
        for file in files { for parent in file.parents ?? [] { result[parent, default: []].append(file) } }
        return result
    }
    private static func isSeasonFolder(_ name: String) -> Bool {
        name.range(of: #"^(?:season[ ._-]*\d+|s\d{1,2}|第\s*[\d一二三四五六七八九十]+\s*季)$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }
}

import Foundation

/// Directory context supplements filenames without guessing that every folder is one movie.
struct LibraryPlacement: Codable, Equatable, Sendable {
    var collectionID: String?
    var collectionTitle: String?
    var isSupplement = false
}

struct LibraryPlacementResolver {
    private let folders: [String: DriveFile]
    private let collections: Set<String>

    init(snapshot: DriveLibrarySnapshot) {
        let folders = Dictionary(snapshot.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.folders = folders
        let grouped = Dictionary(grouping: snapshot.files.filter(\.isVideo)) { $0.parents?.sorted().first ?? "" }
        collections = Set(grouped.compactMap { parent, files in
            guard let folder = folders[parent], files.count > 1,
                  !Self.isContainer(folder.name), !Self.isSupplementFolder(folder.name),
                  files.allSatisfy({ let parsed = FilenameParser.parse($0.name, parentFolder: folder.name); return !parsed.isEpisode && parsed.year == nil }) else { return nil }
            return parent
        })
    }

    func resolve(_ file: DriveFile) -> LibraryPlacement {
        var pending = file.parents ?? []
        var seen: Set<String> = []
        while let id = pending.popLast() {
            guard seen.insert(id).inserted else { continue }
            guard let folder = folders[id] else { continue }
            if Self.isSupplementFolder(folder.name) { return LibraryPlacement(isSupplement: true) }
            pending += folder.parents ?? []
        }
        if Self.isSupplementFilename(file.name) { return LibraryPlacement(isSupplement: true) }
        if let parent = file.parents?.sorted().first(where: { collections.contains($0) }) {
            return LibraryPlacement(collectionID: parent, collectionTitle: folders[parent]?.name)
        }
        return LibraryPlacement()
    }

    static func isSupplementFolder(_ name: String) -> Bool {
        name.range(of: #"^(?:featurettes?|extras?|bonus(?:[ ._-]+features)?|special[ ._-]+features|samples?|trailers?|deleted[ ._-]+scenes|interviews?|behind[ ._-]+the[ ._-]+scenes|花絮|幕后花絮|特典|预告片|预告|样片)$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }
    static func isSupplementFilename(_ name: String) -> Bool {
        name.range(of: #"(?:^|[ ._\-])(?:sample|trailer|featurette|bonus[ ._-]+(?:musical|performance|feature)|deleted[ ._-]+scenes)(?:$|[ ._\-])"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }
    static func isContainer(_ name: String) -> Bool {
        ["我的云端硬盘", "drivecinema 下载", "movies", "电影", "tv", "电视剧", "downloads", "下载", "videos", "视频"].contains(name.lowercased())
    }
}

import Foundation
import SwiftData

@Model final class LibraryRoot {
    @Attribute(.unique) var key: String
    var accountID: String
    var folderID: String
    var name: String
    var lastScannedAt: Date?
    init(accountID: String, folderID: String, name: String) {
        key = accountID + ":" + folderID
        self.accountID = accountID; self.folderID = folderID; self.name = name
    }
}

@Model final class IndexedFile {
    @Attribute(.unique) var key: String
    var accountID: String
    var fileID: String
    var rootIDs: [String]
    var encodedFile: Data
    var encodedLocalArtwork: Data?
    var encodedLibraryPlacement: Data?
    var posterAttemptSignature: String?
    var name: String
    var parentFolder: String?
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var isSubtitle: Bool
    var discoveredAt: Date
    var missing: Bool
    var position: Double
    var duration: Double
    var watchedOverride: Int
    var isFavorite: Bool
    var progressUpdatedAt: Date?
    var metadataKey: String?
    var matchLocked: Bool = false
    var personalRating: Int = 0
    /// Last local edit of progress, watched mark, favorite or rating; used to merge with other devices.
    var stateUpdatedAt: Date?

    init(accountID: String, file: DriveFile, rootID: String, parentFolder: String? = nil) throws {
        key = accountID + ":" + file.id
        self.accountID = accountID; fileID = file.id; rootIDs = [rootID]
        encodedFile = try JSONEncoder().encode(file); name = file.name
        self.parentFolder = parentFolder
        let parsed = FilenameParser.parse(file.name, parentFolder: parentFolder)
        title = parsed.title; year = parsed.year; season = parsed.season; episode = parsed.episode
        isSubtitle = file.isSubtitle; discoveredAt = .now; missing = false
        position = 0; duration = 0; watchedOverride = -1; isFavorite = false
    }

    private static let decodeLock = NSLock()
    private static var driveFileCache: [Data: DriveFile] = [:]
    private static var artworkCache: [Data: DirectoryArtwork] = [:]
    private static var placementCache: [Data: LibraryPlacement] = [:]

    var driveFile: DriveFile? {
        let data = encodedFile
        Self.decodeLock.lock()
        if let cached = Self.driveFileCache[data] {
            Self.decodeLock.unlock()
            return cached
        }
        Self.decodeLock.unlock()
        guard let decoded = try? JSONDecoder().decode(DriveFile.self, from: data) else { return nil }
        Self.decodeLock.lock()
        if Self.driveFileCache.count >= 4096 { Self.driveFileCache.removeAll(keepingCapacity: true) }
        Self.driveFileCache[data] = decoded
        Self.decodeLock.unlock()
        return decoded
    }
    var localArtwork: DirectoryArtwork? {
        guard let data = encodedLocalArtwork else { return nil }
        Self.decodeLock.lock()
        if let cached = Self.artworkCache[data] {
            Self.decodeLock.unlock()
            return cached
        }
        Self.decodeLock.unlock()
        guard let decoded = try? JSONDecoder().decode(DirectoryArtwork.self, from: data) else { return nil }
        Self.decodeLock.lock()
        if Self.artworkCache.count >= 2048 { Self.artworkCache.removeAll(keepingCapacity: true) }
        Self.artworkCache[data] = decoded
        Self.decodeLock.unlock()
        return decoded
    }
    var libraryPlacement: LibraryPlacement? {
        guard let data = encodedLibraryPlacement else { return nil }
        Self.decodeLock.lock()
        if let cached = Self.placementCache[data] {
            Self.decodeLock.unlock()
            return cached
        }
        Self.decodeLock.unlock()
        guard let decoded = try? JSONDecoder().decode(LibraryPlacement.self, from: data) else { return nil }
        Self.decodeLock.lock()
        if Self.placementCache.count >= 4096 { Self.placementCache.removeAll(keepingCapacity: true) }
        Self.placementCache[data] = decoded
        Self.decodeLock.unlock()
        return decoded
    }
    var isLibrarySupplement: Bool { libraryPlacement?.isSupplement == true || LibraryPlacementResolver.isSupplementFilename(name) }
    var isEpisode: Bool { season != nil && episode != nil }
    var watched: Bool {
        ProgressPolicy.isWatched(position: position, duration: duration, override: watchedOverride < 0 ? nil : watchedOverride == 1)
    }
    var fraction: Double { ProgressPolicy.fraction(position: position, duration: duration) }
    var episodeLabel: String {
        guard let season, let episode else { return "电影" }
        return String(format: "S%02dE%02d", season, episode)
    }

    func update(_ file: DriveFile, rootID: String, parentFolder: String? = nil, updateParentFolder: Bool = false) throws {
        let previous = driveFile
        var updated = file
        if updated.resourceKey == nil { updated.resourceKey = previous?.resourceKey }
        encodedFile = try JSONEncoder().encode(updated); name = file.name
        if updateParentFolder {
            self.parentFolder = parentFolder
        } else if let parentFolder {
            self.parentFolder = parentFolder
        } else if previous?.parents != file.parents {
            self.parentFolder = nil
        }
        let parsed = FilenameParser.parse(file.name, parentFolder: self.parentFolder)
        title = parsed.title; year = parsed.year; season = parsed.season; episode = parsed.episode
        if !rootIDs.contains(rootID) { rootIDs.append(rootID) }
        missing = false
        // Renames retain history; replaced content cannot reuse the old duration/position.
        if let previous, previous.md5Checksum != file.md5Checksum || previous.size != file.size {
            position = 0; duration = 0; watchedOverride = -1; stateUpdatedAt = .now
        }
    }

    @discardableResult
    func refreshParsedMetadata(parentFolder: String? = nil) -> Bool {
        if let parentFolder { self.parentFolder = parentFolder }
        let effectiveParent = parentFolder ?? self.parentFolder
        let parsed = FilenameParser.parse(name, parentFolder: effectiveParent)
        if effectiveParent == nil, isEpisode {
            let cleanStem = (name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            let isBareNumber = Int(cleanStem) != nil
            let isBareMarker = cleanStem.range(of: #"^(?:S\d{1,2}[ ._-]*E(?:P)?\d{1,4}|\d{1,2}x\d{1,3}|EP?[ ._-]*\d{1,4}|第\s*[0-9零〇一二两三四五六七八九十百]+\s*[集话話期回]|\d{1,4})$"#, options: [.regularExpression, .caseInsensitive]) != nil
            if (isBareNumber && !parsed.isEpisode) || (isBareMarker && title.caseInsensitiveCompare(cleanStem) != .orderedSame) {
                return false
            }
        }
        guard title != parsed.title || year != parsed.year || season != parsed.season || episode != parsed.episode else { return false }
        title = parsed.title; year = parsed.year; season = parsed.season; episode = parsed.episode
        if metadataKey == nil && !matchLocked { posterAttemptSignature = nil }
        return true
    }

    /// Identifies the file content a watch record belongs to across devices.
    var syncFingerprint: String {
        guard let file = driveFile else { return "" }
        return file.md5Checksum ?? file.size ?? ""
    }
    var hasWatchState: Bool { stateUpdatedAt != nil || position > 0 || watchedOverride >= 0 || isFavorite || personalRating > 0 }
}

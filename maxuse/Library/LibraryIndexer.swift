import Foundation
import SwiftData

@MainActor final class LibraryIndexer {
    private let drive: DriveClient
    init(drive: DriveClient) { self.drive = drive }

    // Build a complete snapshot before changing membership or marking anything missing.
    func snapshot(root: String, account: String? = nil, onProgress: @Sendable (LibraryScanProgress) async -> Void = { _ in }) async throws -> DriveLibrarySnapshot {
        try await DriveLibraryScanner(drive: drive, cacheAccount: account).scanSnapshot(root: root, onProgress: onProgress)
    }

    func apply(_ snapshot: DriveLibrarySnapshot, root: LibraryRoot, context: ModelContext,
               defaults: UserDefaults = .standard, excludingFileIDs: Set<String> = []) throws {
        let all = try context.fetch(FetchDescriptor<IndexedFile>()).filter { $0.accountID == root.accountID }
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.fileID, $0) })
        let activeFiles = excludingFileIDs.isEmpty ? snapshot.files : snapshot.files.filter { !excludingFileIDs.contains($0.id) }
        let found = Set(activeFiles.map(\.id))
        let artwork = DirectoryArtworkResolver(snapshot: snapshot)
        var placementSnapshot = snapshot
        if !placementSnapshot.folders.contains(where: { $0.id == root.folderID }) {
            placementSnapshot.folders.append(DriveFile(id: root.folderID, name: root.name, mimeType: "application/vnd.google-apps.folder"))
        }
        let placement = LibraryPlacementResolver(snapshot: placementSnapshot)
        let folderNames = Dictionary(placementSnapshot.folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        do {
            for file in activeFiles {
                let parentName = file.parents?.compactMap { folderNames[$0] }.first {
                    !LibraryPlacementResolver.isContainer($0) && !LibraryPlacementResolver.isSupplementFolder($0)
                }
                let indexed: IndexedFile
                if let existing = byID[file.id] { try existing.update(file, rootID: root.folderID, parentFolder: parentName, updateParentFolder: true); indexed = existing }
                else { indexed = try IndexedFile(accountID: root.accountID, file: file, rootID: root.folderID, parentFolder: parentName); context.insert(indexed) }
                indexed.encodedLibraryPlacement = try JSONEncoder().encode(placement.resolve(file))
                indexed.encodedLocalArtwork = try artwork.resolve(file).map { try JSONEncoder().encode($0) }
            }
            for file in all where file.rootIDs.contains(root.folderID) && !found.contains(file.fileID) {
                file.rootIDs.removeAll { $0 == root.folderID }
                file.missing = file.rootIDs.isEmpty
            }
            _ = try Self.reconcileSeriesMetadata(account: root.accountID, context: context, defaults: defaults)
            root.lastScannedAt = .now
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    @discardableResult
    static func reconcileSeriesMetadata(account: String, context: ModelContext, defaults: UserDefaults = .standard) throws -> Bool {
        let all = try context.fetch(FetchDescriptor<IndexedFile>()).filter {
            $0.accountID == account && !$0.isSubtitle && !$0.missing
        }
        let items = try context.fetch(FetchDescriptor<MediaItem>()).filter { $0.accountID == account }
        let metadataByKey = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0.metadata) })
        var seriesKeysToMetadata: [String: Set<String>] = [:]
        for file in all where file.isEpisode && !file.isLibrarySupplement {
            guard let key = file.metadataKey else { continue }
            let fileSeries = FilenameParser.seriesKey(file.title)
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
        var changed = false
        for file in all where file.metadataKey == nil && !file.matchLocked && file.isEpisode && !file.isLibrarySupplement {
            let series = FilenameParser.seriesKey(file.title)
            if let candidates = seriesKeysToMetadata[series], candidates.count == 1, let matchedKey = candidates.first {
                file.metadataKey = matchedKey
                changed = true
            } else if let target = aliases[series], metadataByKey[target] != nil {
                file.metadataKey = target
                changed = true
            }
        }
        return changed
    }
}

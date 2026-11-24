import Foundation

struct LibraryScanProgress: Equatable, Sendable {
    var folders = 0
    var videos = 0
}

struct DriveLibrarySnapshot: Sendable {
    var files: [DriveFile]
    var artwork: [DriveFile]
    var folders: [DriveFile]
}

struct DriveLibraryScanner: Sendable {
    let drive: DriveClient
    var cacheAccount: String? = nil
    func snapshot(root: String, onProgress: @Sendable (LibraryScanProgress) async -> Void = { _ in }) async throws -> [DriveFile] {
        try await scanSnapshot(root: root, onProgress: onProgress).files
    }

    func scanSnapshot(root: String, onProgress: @Sendable (LibraryScanProgress) async -> Void = { _ in }) async throws -> DriveLibrarySnapshot {
        var queue = [root]
        var seen: Set<String> = []
        var files: [String: DriveFile] = [:]
        var artwork: [String: DriveFile] = [:]
        var folders: [String: DriveFile] = [:]
        var progress = LibraryScanProgress()
        while let folder = queue.popLast() {
            try Task.checkCancellation()
            guard seen.insert(folder).inserted else { continue }
            let children = try await drive.allChildren(parentID: folder)
            try Task.checkCancellation()
            if let cacheAccount { await drive.directoryCache.replaceDirectory(children, account: cacheAccount, parent: folder) }
            for var file in children {
                if file.parents?.isEmpty != false { file.parents = [folder] }
                if file.isFolder { queue.append(file.id); folders[file.id] = file }
                else if file.isImage { artwork[file.id] = file }
                else if file.isVideo || file.isSubtitle {
                    if file.isVideo && files[file.id] == nil { progress.videos += 1 }
                    files[file.id] = file
                }
            }
            progress.folders += 1
            await onProgress(progress)
        }
        return DriveLibrarySnapshot(files: Array(files.values), artwork: Array(artwork.values), folders: Array(folders.values))
    }
}

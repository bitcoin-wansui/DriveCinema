import Foundation
import SwiftData

extension DriveClient {
    /// Moves a file or folder to the Drive trash, where Google keeps it for 30 days.
    func trash(id: String, resourceKey: String? = nil) async throws {
        guard SharedDriveLink.isValidComponent(id) else { throw CinemaError.invalidResponse }
        do {
            _ = try await perform(path: "files/\(id)", query: [URLQueryItem(name: "fields", value: "id,trashed")],
                                  resourceKey: resourceKey, method: "PATCH", body: Data(#"{"trashed":true}"#.utf8))
        } catch CinemaError.http(404) {
            // Already gone from Drive.
        }
    }
}

/// Everything that belongs to one library entry: its videos, their subtitles and the cloud
/// downloads that produced or are still producing them.
struct LibraryDeletionPlan {
    let title: String
    let isSeries: Bool
    let account: String
    let videos: [IndexedFile]
    let subtitles: [IndexedFile]
    let parents: Set<String>
    let seriesID: String?
    let jobs: [CloudDownloadJob]
    let submittedHashes: Set<String>

    var files: [IndexedFile] { videos + subtitles }
    var totalBytes: Int64 { files.compactMap(\.driveFile?.byteCount).reduce(0, +) }

    /// What will happen, for the confirmation shown before deleting.
    var summary: String {
        var parts = ["「\(title)」的 \(videos.count) 个视频" + (subtitles.isEmpty ? "" : "和 \(subtitles.count) 个字幕")
                     + "（\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))）将移到 Google Drive 回收站，30 天内可在 Drive 中恢复"]
        if !jobs.isEmpty { parts.append("相关的 \(jobs.count) 个云端下载任务一并删除") }
        parts.append("离线缓存与片库记录也会移除" + (isSeries ? "，并停止自动追更" : ""))
        return parts.joined(separator: "；") + "。"
    }

    static func baseName(_ name: String) -> String {
        let value = name as NSString
        return value.pathExtension.isEmpty ? name : value.deletingPathExtension
    }

    /// Folders the downloads created; trashed too once nothing playable is left in them.
    var downloadFolders: Set<String> { Set(jobs.compactMap(\.driveFolderID)) }

    static func matchingJobs(in jobs: [CloudDownloadJob], parents: Set<String>, submittedHashes: Set<String>) -> [CloudDownloadJob] {
        jobs.filter { job in
            job.driveFolderID.map(parents.contains) == true
                || job.infoHash.map { submittedHashes.contains($0.lowercased()) } == true
        }
    }

    func matchingJobs(in jobs: [CloudDownloadJob]) -> [CloudDownloadJob] {
        Self.matchingJobs(in: jobs, parents: parents, submittedHashes: submittedHashes)
    }

    @MainActor init(entry: LibraryEntry, allFiles: [IndexedFile], downloads: CloudDownloadModel, submittedHashes: Set<String>) {
        let account = entry.representative.accountID
        let videos = entry.files.filter { $0.accountID == account && !$0.missing }
        let parents = Set(videos.compactMap { $0.driveFile?.parents?.first })
        let normalizedHashes = Set(submittedHashes.map { $0.lowercased() })
        self.account = account
        self.videos = videos
        self.parents = parents
        self.submittedHashes = normalizedHashes
        title = entry.title
        isSeries = entry.isSeries
        seriesID = entry.isSeries ? EpisodeUpdateModel.seriesID(for: entry) : nil
        subtitles = Self.subtitles(of: videos, in: allFiles, account: account)
        jobs = Self.matchingJobs(in: downloads.jobs, parents: parents, submittedHashes: normalizedHashes)
    }

    private static func subtitles(of videos: [IndexedFile], in allFiles: [IndexedFile], account: String) -> [IndexedFile] {
        // A subtitle belongs to a video when it sits next to it and is named after it
        // ("Movie.srt", "Movie.zh.srt"), not merely sharing a prefix ("Up" and "Upgrade.srt").
        allFiles.filter { file in
            guard file.accountID == account, file.isSubtitle, !file.missing,
                  let subParent = file.driveFile?.parents?.first else { return false }
            let subBase = Self.baseName(file.name).lowercased()
            return videos.contains { video in
                guard video.driveFile?.parents?.first == subParent else { return false }
                let videoBase = Self.baseName(video.name).lowercased()
                return subBase == videoBase || subBase.hasPrefix(videoBase + ".")
            }
        }
    }
}

extension AppModel {
    private nonisolated static func trashSingle(
        _ item: (index: Int, file: DriveFile?),
        using drive: DriveClient
    ) async -> (Int, Error?) {
        guard !Task.isCancelled else { return (item.index, CancellationError()) }
        guard let remote = item.file else { return (item.index, nil) }
        do {
            try await drive.trash(id: remote.id, resourceKey: remote.resourceKey)
            return (item.index, nil)
        } catch let error as URLError where error.code == .cancelled {
            return (item.index, CancellationError())
        } catch {
            return (item.index, error)
        }
    }

    /// Trashes remote Drive files with bounded concurrency (default max 4 concurrent requests).
    /// Returns a map from item index to the error for files that were NOT confirmed trashed.
    nonisolated static func trashFilesConcurrently(
        _ items: [(index: Int, file: DriveFile?)],
        using drive: DriveClient,
        maxConcurrency: Int = 4
    ) async -> [Int: Error] {
        let limit = max(1, maxConcurrency)
        var failures: [Int: Error] = [:]
        await withTaskGroup(of: (Int, Error?).self) { group in
            var next = 0
            while next < items.count && next < limit {
                let item = items[next]
                next += 1
                group.addTask { await Self.trashSingle(item, using: drive) }
            }
            for await (index, error) in group {
                if let error { failures[index] = error }
                if next < items.count {
                    let item = items[next]
                    next += 1
                    group.addTask { await Self.trashSingle(item, using: drive) }
                }
            }
        }
        return failures
    }

    private func deleteCloudJobs(_ jobs: [CloudDownloadJob]) async -> Error? {
        guard !jobs.isEmpty else { return nil }
        var firstError: Error?
        var cancelled = false
        await withTaskGroup(of: Error?.self) { group in
            for job in jobs {
                group.addTask { @MainActor [weak self] in
                    guard let self else { return nil }
                    guard !Task.isCancelled else { return CancellationError() }
                    do {
                        try await self.cloudDownloads.perform("delete", jobID: job.id)
                        return nil
                    } catch let error as URLError where error.code == .cancelled {
                        return CancellationError()
                    } catch {
                        return error
                    }
                }
            }
            for await error in group {
                guard let error else { continue }
                if error is CancellationError { cancelled = true }
                else if firstError == nil { firstError = error }
            }
        }
        return cancelled ? CancellationError() : firstError
    }

    private func evictDirectoryCaches(account: String, parents: Set<String>, client: DriveClient) async {
        let sameCache = client.directoryCache === drive.directoryCache
        for parent in parents {
            await drive.directoryCache.removeDirectory(account: account, parent: parent)
            if !sameCache {
                await client.directoryCache.removeDirectory(account: account, parent: parent)
            }
        }
    }

    private func rollbackFailedDeletions(_ files: [IndexedFile], savedRootIDs: [String: [String]], context: ModelContext) {
        let restorable = files.filter { !$0.isDeleted }
        guard !restorable.isEmpty else { return }
        for file in restorable {
            file.rootIDs = savedRootIDs[file.key] ?? file.rootIDs
            file.missing = false
        }
        save(context)
    }

    /// Optimistically hides the planned files from the library immediately and runs remote Drive/cloud
    /// deletion in an `AppModel`-owned background task with bounded concurrency (max 4).
    /// Any file whose remote Drive trash fails (non-404) is rolled back into the library and reported.
    @discardableResult
    func deleteOptimistically(_ plan: LibraryDeletionPlan, context: ModelContext) -> Task<Void, Never> {
        keepStore(of: context)
        let account = plan.account
        let files = plan.files
        let taskID = UUID()
        var savedRootIDs: [String: [String]] = [:]
        for file in files {
            savedRootIDs[file.key] = file.rootIDs
            inFlightDeletions[file.key] = InFlightDeletion(
                token: taskID,
                accountID: account,
                fileID: file.fileID,
                previousRootIDs: file.rootIDs
            )
            if let remote = file.driveFile {
                offlineDownloads.pause(account: account, file: remote)
            }
        }
        if let playing = playingFile, savedRootIDs[playing.key] != nil {
            playingFile = nil
        }
        removeFromLibrary(files, context: context)

        let drive = driveClient(for: account)
        let initialParents = Set(files.compactMap { $0.driveFile?.parents?.first }).union(plan.downloadFolders)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.deletionTasks[taskID] = nil
                for file in files where self.inFlightDeletions[file.key]?.token == taskID {
                    self.inFlightDeletions[file.key] = nil
                }
            }
            await self.evictDirectoryCaches(account: account, parents: initialParents, client: drive)

            guard self.auth.accountID == account else {
                self.rollbackFailedDeletions(files, savedRootIDs: savedRootIDs, context: context)
                self.report(CinemaError.notSignedIn)
                return
            }

            if !self.isDemo {
                do {
                    try await self.auth.enableDriveDeletion(account: account)
                } catch {
                    self.rollbackFailedDeletions(files, savedRootIDs: savedRootIDs, context: context)
                    self.report(error)
                    return
                }
            }

            var firstFailure: Error?
            var attemptedJobIDs = Set<String>()
            var allMatchedJobs = plan.jobs
            // Optimistically remove known jobs immediately before waiting for a refresh round-trip.
            if !plan.jobs.isEmpty {
                attemptedJobIDs.formUnion(plan.jobs.map(\.id))
                if let jobError = await self.deleteCloudJobs(plan.jobs) {
                    if jobError is CancellationError {
                        self.rollbackFailedDeletions(files, savedRootIDs: savedRootIDs, context: context)
                        return
                    }
                    firstFailure = firstFailure ?? jobError
                }
            }
            if self.cloudDownloads.session != nil {
                await self.cloudDownloads.refresh()
                if Task.isCancelled {
                    self.rollbackFailedDeletions(files, savedRootIDs: savedRootIDs, context: context)
                    return
                }
                if self.cloudDownloads.lastRefreshError == nil {
                    let newlyDiscovered = plan.matchingJobs(in: self.cloudDownloads.jobs)
                        .filter { !attemptedJobIDs.contains($0.id) }
                    allMatchedJobs += newlyDiscovered
                    if let jobError = await self.deleteCloudJobs(newlyDiscovered) {
                        if jobError is CancellationError {
                            self.rollbackFailedDeletions(files, savedRootIDs: savedRootIDs, context: context)
                            return
                        }
                        firstFailure = firstFailure ?? jobError
                    }
                }
            }

            let indexedRemotes: [(index: Int, file: IndexedFile, remote: DriveFile?)] =
                files.enumerated().map { ($0.offset, $0.element, $0.element.driveFile) }
            let outcomes = await Self.trashFilesConcurrently(
                indexedRemotes.map { ($0.index, $0.remote) },
                using: drive,
                maxConcurrency: 4
            )
            var succeeded: [IndexedFile] = []
            var failed: [IndexedFile] = []
            for item in indexedRemotes {
                if let error = outcomes[item.index] {
                    failed.append(item.file)
                    if !(error is CancellationError) {
                        firstFailure = firstFailure ?? error
                    }
                } else {
                    succeeded.append(item.file)
                }
            }

            let downloadFolders = Set(allMatchedJobs.compactMap(\.driveFolderID)).union(plan.downloadFolders)
            if !self.isDemo && !Task.isCancelled {
                for folder in downloadFolders {
                    guard !Task.isCancelled else { break }
                    guard let children = try? await drive.allChildren(parentID: folder),
                          !children.contains(where: { $0.isVideo || $0.isFolder }) else { continue }
                    try? await drive.trash(id: folder)
                }
            }
            let allParents = initialParents.union(downloadFolders)

            if !succeeded.isEmpty {
                await Task { @MainActor [weak self] in
                    guard let self else { return }
                    for file in succeeded {
                        if let remote = file.driveFile {
                            try? await self.offlineDownloads.remove(account: account, file: remote)
                        }
                        await self.mediaSource.invalidate(account: account, fileID: file.fileID)
                    }
                    await self.evictDirectoryCaches(account: account, parents: allParents, client: drive)
                }.value
            }

            if !failed.isEmpty {
                self.rollbackFailedDeletions(failed, savedRootIDs: savedRootIDs, context: context)
            }
            if let seriesID = plan.seriesID, firstFailure == nil, failed.isEmpty, !Task.isCancelled {
                self.episodeUpdates.forgetSeries(seriesID, account: account)
            }
            if let firstFailure, !Task.isCancelled {
                self.report(firstFailure)
            }
        }
        deletionTasks[taskID] = task
        return task
    }

    /// Deletes the entry's cloud downloads, trashes its files in Drive and drops their offline
    /// copies. Returns the files that are gone from Drive, for `removeFromLibrary` once no view
    /// shows them anymore, and the first error for files Drive refused (those stay).
    func trashRemotely(_ plan: LibraryDeletionPlan, context: ModelContext? = nil) async throws -> (removed: [IndexedFile], failure: Error?) {
        guard auth.accountID == plan.account else { throw CinemaError.notSignedIn }
        if !isDemo { try await auth.enableDriveDeletion(account: plan.account) }
        let files = plan.files
        let token = UUID()
        for file in files {
            inFlightDeletions[file.key] = InFlightDeletion(
                token: token,
                accountID: plan.account,
                fileID: file.fileID,
                previousRootIDs: file.rootIDs
            )
        }
        defer {
            for file in files where inFlightDeletions[file.key]?.token == token {
                inFlightDeletions[file.key] = nil
            }
        }
        var failure: Error?
        let jobsToDelete: [CloudDownloadJob]
        if cloudDownloads.session != nil {
            await cloudDownloads.refresh()
            try Task.checkCancellation()
            jobsToDelete = cloudDownloads.lastRefreshError == nil ? plan.matchingJobs(in: cloudDownloads.jobs) : plan.jobs
        } else {
            jobsToDelete = plan.jobs
        }
        // Deleting the tasks first stops any upload still writing into these folders.
        if let jobError = await deleteCloudJobs(jobsToDelete) {
            if jobError is CancellationError { throw CancellationError() }
            failure = failure ?? jobError
        }
        let drive = driveClient(for: plan.account)
        let indexedRemotes: [(index: Int, file: IndexedFile, remote: DriveFile?)] =
            files.enumerated().map { ($0.offset, $0.element, $0.element.driveFile) }
        let outcomes = await Self.trashFilesConcurrently(
            indexedRemotes.map { ($0.index, $0.remote) },
            using: drive,
            maxConcurrency: 4
        )
        var removed: [IndexedFile] = []
        var cancelled = Task.isCancelled
        for item in indexedRemotes {
            if let error = outcomes[item.index] {
                if error is CancellationError { cancelled = true }
                else { failure = failure ?? error }
            } else {
                removed.append(item.file)
            }
        }
        let downloadFolders = Set(jobsToDelete.compactMap(\.driveFolderID)).union(plan.downloadFolders)
        if !isDemo && !cancelled {
            for folder in downloadFolders {
                guard !Task.isCancelled else { cancelled = true; break }
                // Shared series folders keep other episodes; only an emptied folder goes.
                guard let children = try? await drive.allChildren(parentID: folder),
                      !children.contains(where: { $0.isVideo || $0.isFolder }) else { continue }
                try? await drive.trash(id: folder)
            }
        }
        if !removed.isEmpty {
            let removedKeys = Set(removed.map(\.key))
            if let playing = playingFile, removedKeys.contains(playing.key) {
                playingFile = nil
            }
            let account = plan.account
            let parentsToInvalidate = Set(removed.compactMap { $0.driveFile?.parents?.first })
                .union(cancelled ? [] : downloadFolders)
            // Run local cleanup in an uncancelled task so already-trashed Drive files stay consistent even on cancellation.
            await Task { @MainActor [weak self] in
                guard let self else { return }
                for file in removed {
                    if let remote = file.driveFile { try? await self.offlineDownloads.remove(account: account, file: remote) }
                    await self.mediaSource.invalidate(account: account, fileID: file.fileID)
                }
                await self.evictDirectoryCaches(account: account, parents: parentsToInvalidate, client: drive)
            }.value
            if let ctx = context ?? removed.first?.modelContext {
                removeFromLibrary(removed, context: ctx)
            } else {
                for file in removed {
                    file.rootIDs = []
                    file.missing = true
                }
            }
        } else if !cancelled && !downloadFolders.isEmpty {
            await evictDirectoryCaches(account: plan.account, parents: downloadFolders, client: drive)
        }
        if cancelled { throw CancellationError() }
        if let seriesID = plan.seriesID, failure == nil { episodeUpdates.forgetSeries(seriesID, account: plan.account) }
        return (removed, failure)
    }

    /// Marks trashed files as gone from Drive, the state a rescan would give them. Rows are kept,
    /// so no open view ever renders a deleted model.
    func removeFromLibrary(_ files: [IndexedFile], context: ModelContext) {
        for file in files {
            file.rootIDs = []
            file.missing = true
        }
        save(context)
    }
}

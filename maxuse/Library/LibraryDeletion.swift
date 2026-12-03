import Foundation
import SwiftData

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

    /// What will happen, for the confirmation shown before removing.
    var summary: String {
        var parts = ["「\(title)」的 \(videos.count) 个视频" + (subtitles.isEmpty ? "" : "和 \(subtitles.count) 个字幕")
                     + "将从影视库移除，原文件（\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))）保留在 Google Drive，以后扫描也不会再加入"]
        if !jobs.isEmpty { parts.append("相关的 \(jobs.count) 个云端下载任务一并删除") }
        parts.append("离线缓存也会删除" + (isSeries ? "，并停止自动追更" : ""))
        return parts.joined(separator: "；") + "。"
    }

    static func baseName(_ name: String) -> String {
        let value = name as NSString
        return value.pathExtension.isEmpty ? name : value.deletingPathExtension
    }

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
    /// Takes an entry out of this device's library. Drive keeps the files; later scans and sync
    /// skip them. Cloud downloads that produced them are deleted on the server.
    @discardableResult
    func removeFromLibrary(_ plan: LibraryDeletionPlan, context: ModelContext) -> Task<Void, Never> {
        keepStore(of: context)
        let account = plan.account
        let files = plan.files
        preferences.set(removedFileIDs(for: account).union(files.map(\.fileID)).sorted(), forKey: Self.removedFilesKey + account)
        if let playing = playingFile, files.contains(where: { $0.key == playing.key }) { playingFile = nil }
        for file in files { if let remote = file.driveFile { offlineDownloads.pause(account: account, file: remote) } }
        removeFromLibrary(files, context: context)
        sync.request(context: context, delay: 1)
        return Task { @MainActor [weak self] in
            guard let self else { return }
            for file in files {
                if let remote = file.driveFile { try? await self.offlineDownloads.remove(account: account, file: remote) }
                await self.mediaSource.invalidate(account: account, fileID: file.fileID)
            }
            var jobs = plan.jobs
            if self.cloudDownloads.session != nil {
                await self.cloudDownloads.refresh()
                if self.cloudDownloads.lastRefreshError == nil {
                    jobs += plan.matchingJobs(in: self.cloudDownloads.jobs).filter { job in !jobs.contains { $0.id == job.id } }
                }
            }
            if let error = await self.deleteCloudJobs(jobs), !(error is CancellationError) { self.report(error) }
            if let seriesID = plan.seriesID { self.episodeUpdates.forgetSeries(seriesID, account: account) }
        }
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

    /// Marks files as gone from the library, the state a rescan would give them. Rows are kept,
    /// so no open view ever renders a deleted model.
    func removeFromLibrary(_ files: [IndexedFile], context: ModelContext) {
        for file in files {
            file.rootIDs = []
            file.missing = true
        }
        save(context)
    }
}

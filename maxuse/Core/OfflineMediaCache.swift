import Foundation
import CryptoKit

/// Explicit offline copies live in Application Support, outside purgeable streaming caches.
actor OfflineMediaCache {
    static let defaultDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DriveCinema/Offline", isDirectory: true)
    private let directory: URL
    nonisolated var cacheDirectory: URL { directory }
    private var active: [String: UUID] = [:]
    private struct Receipt: Codable { let account: String; let file: DriveFile }

    init(directory: URL = OfflineMediaCache.defaultDirectory) { self.directory = directory }

    private func accountKey(_ account: String) -> String {
        SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x",$0) }.joined()
    }

    private func key(account: String, file: DriveFile) -> String {
        key(account: account, fileID: file.id)
    }

    private func key(account: String, fileID: String) -> String {
        accountKey(account) + "/" + SHA256.hash(data: Data(fileID.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func legacyKey(account: String, file: DriveFile) -> String {
        accountKey(account) + "/" + SHA256.hash(data: Data([file.id, file.version].joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func path(_ key: String, _ suffix: String) -> URL { directory.appendingPathComponent(key + suffix) }
    private func size(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func receiptMatches(at url: URL, account: String, file: DriveFile) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return false }
        return receipt.account == account && receipt.file.id == file.id && receipt.file.version == file.version
    }

    private func stageForRemoval(_ urls: [URL]) -> [URL] {
        let fm = FileManager.default
        var staged: [URL] = []
        for url in urls where fm.fileExists(atPath: url.path) {
            let renamed = url.deletingLastPathComponent()
                .appendingPathComponent(".removing-\(UUID().uuidString)")
            if (try? fm.moveItem(at: url, to: renamed)) != nil {
                staged.append(renamed)
            } else {
                staged.append(url)
            }
        }
        return staged
    }

    private nonisolated static func removeFilesOffActor(_ urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var firstError: Error?
            for url in urls where fm.fileExists(atPath: url.path) {
                do { try fm.removeItem(at: url) }
                catch { firstError = firstError ?? error }
            }
            if let firstError { throw firstError }
        }.value
    }

    private nonisolated static func writeChunkOffActor(to url: URL, offset: Int64, data: Data) async throws {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            try handle.synchronize()
        }.value
    }

    private nonisolated static func md5ChecksumOffActor(of url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var digest = Insecure.MD5()
            while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                digest.update(data: data)
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    private nonisolated static func truncateFile(_ url: URL) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: 0)
    }

    private func legacyRemovalURLs(account: String, file: DriveFile, keeping currentKey: String?) -> [URL] {
        let fm = FileManager.default
        let accountFolder = directory.appendingPathComponent(accountKey(account), isDirectory: true)
        let keepStem = currentKey.map { ($0 as NSString).lastPathComponent }
        var targets: [URL] = []
        var seen: Set<URL> = []
        func appendIfPresent(_ url: URL) {
            let normalized = url.standardizedFileURL
            if seen.insert(normalized).inserted, fm.fileExists(atPath: url.path) {
                targets.append(url)
            }
        }
        if let urls = try? fm.contentsOfDirectory(at: accountFolder, includingPropertiesForKeys: nil) {
            for url in urls where url.pathExtension == "json" {
                let stem = url.deletingPathExtension().lastPathComponent
                if stem == keepStem || stem.hasPrefix(".removing-") { continue }
                guard let data = try? Data(contentsOf: url),
                      let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                      receipt.account == account, receipt.file.id == file.id else { continue }
                let legacy = accountKey(account) + "/" + stem
                active[legacy] = nil
                for suffix in [".part", ".part.meta", ".media", ".json"] {
                    appendIfPresent(path(legacy, suffix))
                }
            }
        }
        let versioned = legacyKey(account: account, file: file)
        if versioned != currentKey {
            active[versioned] = nil
            for suffix in [".part", ".part.meta", ".media", ".json"] {
                appendIfPresent(path(versioned, suffix))
            }
        }
        return targets
    }

    func contains(account: String, file: DriveFile) -> Bool {
        let id = key(account: account, file: file)
        guard file.byteCount > 0, size(path(id, ".media")) == file.byteCount else { return false }
        return receiptMatches(at: path(id, ".json"), account: account, file: file)
    }

    func downloaded(account: String, file: DriveFile) -> Int64 {
        status(account: account, file: file).downloaded
    }

    func status(account: String, file: DriveFile) -> (complete: Bool, downloaded: Int64) {
        if contains(account: account, file: file) { return (true, file.byteCount) }
        let id = key(account: account, file: file)
        guard receiptMatches(at: path(id, ".part.meta"), account: account, file: file) else { return (false, 0) }
        return (false, min(file.byteCount, size(path(id, ".part"))))
    }

    func cachedMediaURL(account: String, file: DriveFile) -> URL? {
        contains(account: account, file: file) ? path(key(account: account, file: file), ".media") : nil
    }

    func read(account: String, file: DriveFile, range: ByteRange) throws -> Data? {
        guard contains(account: account, file: file) else { return nil }
        guard range.upper < file.byteCount else { throw CinemaError.invalidRange }
        let handle = try FileHandle(forReadingFrom: path(key(account: account, file: file), ".media"))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lower))
        let data = try handle.read(upToCount: Int(range.count)) ?? Data()
        guard data.count == range.count else { throw CinemaError.incompleteRange }
        return data
    }

    func download(account: String, file: DriveFile, drive: DriveClient,
                  progress: @Sendable (Int64) async -> Void) async throws {
        guard file.byteCount > 0 else { throw CinemaError.configuration("无法读取文件大小，请刷新片库后重试。") }
        guard file.capabilities?.canDownload != false else { throw CinemaError.permission("文件所有者禁止下载") }
        let id = key(account: account, file: file)
        guard active[id] == nil else { throw CinemaError.configuration("此文件正在缓存。") }
        if contains(account: account, file: file) {
            let legacyStaged = stageForRemoval(legacyRemovalURLs(account: account, file: file, keeping: id))
            try? await Self.removeFilesOffActor(legacyStaged)
            await progress(file.byteCount)
            return
        }
        let token = UUID(); active[id] = token
        defer { if active[id] == token { active[id] = nil } }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var excluded = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        try fm.createDirectory(at: path(id, ".part").deletingLastPathComponent(), withIntermediateDirectories: true)
        // Remove any stale completed copy for an older version and any legacy version-keyed files off-actor
        // so free-space checks reflect reclaimed bytes and other files are not stalled behind disk I/O.
        var staleURLs = [".media", ".json"].map { path(id, $0) }
        staleURLs.append(contentsOf: legacyRemovalURLs(account: account, file: file, keeping: id))
        let stagedStale = stageForRemoval(staleURLs)
        try? await Self.removeFilesOffActor(stagedStale)
        try Task.checkCancellation()
        guard active[id] == token else { throw CancellationError() }
        let partial = path(id, ".part")
        let partMeta = path(id, ".part.meta")
        let canResumePartial = fm.fileExists(atPath: partial.path)
            && receiptMatches(at: partMeta, account: account, file: file)
        if !canResumePartial {
            let stagedPartial = stageForRemoval([partial])
            try? await Self.removeFilesOffActor(stagedPartial)
            try Task.checkCancellation()
            guard active[id] == token else { throw CancellationError() }
            guard fm.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            try JSONEncoder().encode(Receipt(account: account, file: file)).write(to: partMeta, options: .atomic)
        }
        var offset = size(partial)
        if offset > file.byteCount { Self.truncateFile(partial); offset = 0 }
        let free = (try fm.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        let reserve: Int64 = 128*1024*1024
        guard free >= reserve, file.byteCount-offset <= free-reserve else {
            throw CinemaError.configuration("本机空间不足，无法缓存完整视频。请清理空间后重试。")
        }
        await progress(offset)
        while offset < file.byteCount {
            try Task.checkCancellation()
            let range = try ByteRange(lower: offset, upper: min(offset+4*1024*1024, file.byteCount)-1)
            let data = try await drive.read(file: file, range: range)
            try Task.checkCancellation()
            guard active[id] == token else { throw CancellationError() }
            do {
                try await Self.writeChunkOffActor(to: partial, offset: offset, data: data)
            } catch {
                guard active[id] == token else { throw CancellationError() }
                throw error
            }
            guard active[id] == token else { throw CancellationError() }
            offset += Int64(data.count)
            await progress(offset)
        }
        if let expected = file.md5Checksum {
            let checksum: String
            do {
                checksum = try await Self.md5ChecksumOffActor(of: partial)
            } catch {
                guard active[id] == token else { throw CancellationError() }
                throw error
            }
            try Task.checkCancellation()
            guard active[id] == token else { throw CancellationError() }
            guard checksum == expected.lowercased() else {
                Self.truncateFile(partial)
                throw CinemaError.configuration("缓存校验失败，请重新缓存。")
            }
        }
        // Check the remote version again before making the copy available offline.
        let fresh = try await drive.file(id: file.id, resourceKey: file.resourceKey)
        try Task.checkCancellation()
        guard active[id] == token else { throw CancellationError() }
        guard fresh.version == file.version else {
            Self.truncateFile(partial); throw CinemaError.fileChanged
        }
        let final = path(id, ".media")
        if fm.fileExists(atPath: final.path) {
            let stagedExisting = stageForRemoval([final])
            try await Self.removeFilesOffActor(stagedExisting)
            try Task.checkCancellation()
            guard active[id] == token else { throw CancellationError() }
        }
        try fm.moveItem(at: partial, to: final)
        try JSONEncoder().encode(Receipt(account: account, file: file)).write(to: path(id, ".json"), options: .atomic)
        if fm.fileExists(atPath: partMeta.path) { try? fm.removeItem(at: partMeta) }
    }

    func remove(account: String, file: DriveFile) async throws {
        let id = key(account: account, file: file); active[id] = nil
        var targets = [".part", ".part.meta", ".media", ".json"].map { path(id, $0) }
        targets.append(contentsOf: legacyRemovalURLs(account: account, file: file, keeping: nil))
        let staged = stageForRemoval(targets)
        try await Self.removeFilesOffActor(staged)
    }

    func removeAccount(_ account: String) async throws {
        let prefix = accountKey(account)
        active = active.filter { !$0.key.hasPrefix(prefix+"/") }
        let folder = directory.appendingPathComponent(prefix, isDirectory: true)
        let staged = stageForRemoval([folder])
        try await Self.removeFilesOffActor(staged)
    }
}

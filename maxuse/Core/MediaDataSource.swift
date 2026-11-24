import Foundation
import CryptoKit

struct RangeCoverage: Sendable, Equatable {
    private(set) var ranges: [ByteRange] = []

    var totalBytes: Int64 { ranges.reduce(0) { $0 + $1.count } }

    mutating func insert(_ range: ByteRange) {
        var lower = range.lower
        var upper = range.upper
        var result: [ByteRange] = []
        result.reserveCapacity(ranges.count + 1)
        var inserted = false
        for existing in ranges {
            if existing.upper < lower - 1 {
                result.append(existing)
            } else if existing.lower > upper + 1 {
                if !inserted {
                    if let merged = try? ByteRange(lower: lower, upper: upper) { result.append(merged) }
                    inserted = true
                }
                result.append(existing)
            } else {
                lower = min(lower, existing.lower)
                upper = max(upper, existing.upper)
            }
        }
        if !inserted, let merged = try? ByteRange(lower: lower, upper: upper) {
            result.append(merged)
        }
        ranges = result
    }

    mutating func remove(_ range: ByteRange) {
        var result: [ByteRange] = []
        for existing in ranges {
            if existing.upper < range.lower || existing.lower > range.upper {
                result.append(existing)
            } else {
                if existing.lower < range.lower, let left = try? ByteRange(lower: existing.lower, upper: range.lower - 1) {
                    result.append(left)
                }
                if existing.upper > range.upper, let right = try? ByteRange(lower: range.upper + 1, upper: existing.upper) {
                    result.append(right)
                }
            }
        }
        ranges = result
    }

    func contains(_ range: ByteRange) -> Bool {
        ranges.contains { $0.lower <= range.lower && $0.upper >= range.upper }
    }

    func contains(offset: Int64, length: Int64 = 1) -> Bool {
        guard offset >= 0, length > 0 else { return false }
        let upper = offset.addingReportingOverflow(length - 1)
        let targetUpper = upper.overflow ? Int64.max - 1 : min(upper.partialValue, Int64.max - 1)
        guard let target = try? ByteRange(lower: offset, upper: targetUpper) else { return false }
        return contains(target)
    }

    func contiguousEnd(from offset: Int64) -> Int64 {
        for range in ranges {
            if range.lower <= offset && offset <= range.upper + 1 {
                return range.upper + 1
            }
            if range.lower > offset { break }
        }
        return offset
    }

    func uncoveredSubranges(in range: ByteRange) -> [ByteRange] {
        var cursor = range.lower
        var missing: [ByteRange] = []
        for existing in ranges {
            if existing.upper < cursor { continue }
            if existing.lower > range.upper { break }
            if existing.lower > cursor, let gap = try? ByteRange(lower: cursor, upper: existing.lower - 1) {
                missing.append(gap)
            }
            cursor = min(range.upper + 1, existing.upper + 1)
            if cursor > range.upper { break }
        }
        if cursor <= range.upper, let tail = try? ByteRange(lower: cursor, upper: range.upper) {
            missing.append(tail)
        }
        return missing
    }
}

enum StreamCacheOutcome: Sendable, Equatable {
    case stored
    case skippedLowDiskSpace
    case skippedQuotaFull
    case unavailable
}

private final class StreamDiskCache {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DriveCinema/StreamCache-v1", isDirectory: true)
    }

    private struct FileID: Hashable {
        let accountHash: String
        let fileHash: String
    }

    private struct Segment {
        let url: URL
        let range: ByteRange
        var lastAccessed: Date
        var isPinned: Bool
        var byteLength: Int64 { range.count }
    }

    private struct FileEntry {
        var fileByteCount: Int64 = 0
        var segments: [Segment] = []
        var coverage = RangeCoverage()
    }

    private let directory: URL
    private let capacity: Int64
    private let minimumFreeDiskBytes: Int64
    private let freeDiskSpaceProvider: (@Sendable () -> Int64?)?
    private var loaded = false
    private var excludedBackup = false
    private var files: [FileID: FileEntry] = [:]
    private var totalBytes: Int64 = 0

    init(directory: URL,
         capacity: Int64,
         minimumFreeDiskBytes: Int64,
         freeDiskSpaceProvider: (@Sendable () -> Int64?)? = nil) {
        self.directory = directory
        self.capacity = max(0, capacity)
        self.minimumFreeDiskBytes = max(0, minimumFreeDiskBytes)
        self.freeDiskSpaceProvider = freeDiskSpaceProvider
    }

    private func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileID(account: String, file: DriveFile) -> FileID {
        FileID(accountHash: hash(account), fileHash: hash(file.id) + "-" + hash(file.version))
    }

    private func fileIDPrefix(fileID: String) -> String {
        hash(fileID) + "-"
    }

    private func folderURL(for id: FileID) -> URL {
        directory.appendingPathComponent(id.accountHash, isDirectory: true)
            .appendingPathComponent(id.fileHash, isDirectory: true)
    }

    private func isPinned(range: ByteRange, fileByteCount: Int64) -> Bool {
        if range.lower == 0 && range.count <= 4 * 1024 * 1024 { return true }
        if fileByteCount > 0 && range.upper >= max(0, fileByteCount - 4 * 1024 * 1024) && range.count <= 4 * 1024 * 1024 {
            return true
        }
        return false
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        files.removeAll()
        totalBytes = 0
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              let accountURLs = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for accountURL in accountURLs {
            let accountHash = accountURL.lastPathComponent
            guard let fileURLs = try? fm.contentsOfDirectory(at: accountURL, includingPropertiesForKeys: nil) else { continue }
            for fileURL in fileURLs {
                let fileHash = fileURL.lastPathComponent
                let id = FileID(accountHash: accountHash, fileHash: fileHash)
                guard let segURLs = try? fm.contentsOfDirectory(at: fileURL, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                var entry = FileEntry()
                for segURL in segURLs {
                    let name = segURL.lastPathComponent
                    if name.hasPrefix(".tmp-") {
                        try? fm.removeItem(at: segURL)
                        continue
                    }
                    guard segURL.pathExtension == "seg",
                          let range = parseSegmentName(segURL.deletingPathExtension().lastPathComponent),
                          let values = try? segURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                          Int64(values.fileSize ?? -1) == range.count else {
                        try? fm.removeItem(at: segURL)
                        continue
                    }
                    let date = values.contentModificationDate ?? .distantPast
                    let pinned = isPinned(range: range, fileByteCount: 0)
                    entry.segments.append(Segment(url: segURL, range: range, lastAccessed: date, isPinned: pinned))
                    entry.coverage.insert(range)
                    totalBytes += range.count
                }
                if entry.segments.isEmpty {
                    try? fm.removeItem(at: fileURL)
                } else {
                    entry.segments.sort { $0.range.lower < $1.range.lower }
                    files[id] = entry
                }
            }
        }
    }

    private func parseSegmentName(_ stem: String) -> ByteRange? {
        let parts = stem.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let lower = Int64(parts[0]), let upper = Int64(parts[1]) else { return nil }
        return try? ByteRange(lower: lower, upper: upper)
    }

    private func freeDiskBytes() -> Int64? {
        if let freeDiskSpaceProvider { return freeDiskSpaceProvider() }
        var probe = directory
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        guard let values = try? fm.attributesOfFileSystem(forPath: probe.path),
              let size = values[.systemFreeSize] as? NSNumber else { return nil }
        return size.int64Value
    }

    func usage() -> Int64 {
        ensureLoaded()
        return totalBytes
    }

    func coverage(account: String, file: DriveFile) -> RangeCoverage {
        ensureLoaded()
        let id = fileID(account: account, file: file)
        return files[id]?.coverage ?? RangeCoverage()
    }

    func containsAndTouch(account: String, file: DriveFile, range: ByteRange) -> Bool {
        ensureLoaded()
        let id = fileID(account: account, file: file)
        guard var entry = files[id], entry.coverage.contains(range) else { return false }
        updateFileMetadata(&entry, byteCount: file.byteCount)
        let fm = FileManager.default
        let now = Date()
        var removedCorrupt = false
        var remaining: [Segment] = []
        remaining.reserveCapacity(entry.segments.count)
        for var segment in entry.segments {
            if segment.range.upper >= range.lower && segment.range.lower <= range.upper {
                let size = (try? fm.attributesOfItem(atPath: segment.url.path)[.size] as? NSNumber)?.int64Value
                if size != segment.byteLength {
                    try? fm.removeItem(at: segment.url)
                    totalBytes -= segment.byteLength
                    removedCorrupt = true
                    continue
                }
                segment.lastAccessed = now
            }
            remaining.append(segment)
        }
        if removedCorrupt {
            entry.segments = remaining
            rebuildCoverage(&entry)
        } else {
            entry.segments = remaining
        }
        files[id] = entry.segments.isEmpty ? nil : entry
        return files[id]?.coverage.contains(range) == true
    }

    func read(account: String, file: DriveFile, range: ByteRange) -> Data? {
        ensureLoaded()
        let id = fileID(account: account, file: file)
        guard var entry = files[id], entry.coverage.contains(range) else { return nil }
        updateFileMetadata(&entry, byteCount: file.byteCount)
        files[id] = entry

        var cursor = range.lower
        var output = Data()
        output.reserveCapacity(Int(range.count))
        let now = Date()
        var touchedRanges: [ByteRange] = []

        while cursor <= range.upper {
            guard let segment = files[id]?.segments
                .filter({ $0.range.lower <= cursor && $0.range.upper >= cursor })
                .max(by: { $0.range.upper < $1.range.upper }) else {
                return nil
            }
            let pieceEnd = min(segment.range.upper, range.upper)
            let count = Int(pieceEnd - cursor + 1)
            let offsetInFile = UInt64(cursor - segment.range.lower)
            do {
                let handle = try FileHandle(forReadingFrom: segment.url)
                defer { try? handle.close() }
                try handle.seek(toOffset: offsetInFile)
                let chunk = try handle.read(upToCount: count) ?? Data()
                guard chunk.count == count else {
                    removeSegment(segment.range, for: id)
                    return nil
                }
                output.append(chunk)
                touchedRanges.append(segment.range)
                cursor = pieceEnd + 1
            } catch {
                removeSegment(segment.range, for: id)
                return nil
            }
        }

        if var updated = files[id] {
            for index in updated.segments.indices where touchedRanges.contains(updated.segments[index].range) {
                updated.segments[index].lastAccessed = now
            }
            files[id] = updated
        }
        return output.count == Int(range.count) ? output : nil
    }

    func store(_ data: Data, account: String, file: DriveFile, range: ByteRange, protectedFrom: Int64?) -> StreamCacheOutcome {
        guard data.count == Int(range.count), capacity > 0 else {
            return capacity == 0 ? .skippedQuotaFull : .unavailable
        }
        ensureLoaded()
        let id = fileID(account: account, file: file)
        // Drop any stale-version folders for this same (account, file.id) so replaced files don't linger.
        let prefix = fileIDPrefix(fileID: file.id)
        for existingID in Array(files.keys) where existingID.accountHash == id.accountHash && existingID.fileHash.hasPrefix(prefix) && existingID != id {
            removeFile(existingID)
        }
        var entry = files[id] ?? FileEntry()
        updateFileMetadata(&entry, byteCount: file.byteCount)

        let alreadyCoveredBySingleSegment = entry.segments.contains {
            $0.range.lower <= range.lower && $0.range.upper >= range.upper
        }
        let subsumed = entry.segments.filter { $0.range.lower >= range.lower && $0.range.upper <= range.upper }
        let subsumedBytes = subsumed.reduce(Int64(0)) { $0 + $1.byteLength }
        let hasPartialOverlap = entry.segments.contains { seg in
            seg.range.upper >= range.lower && seg.range.lower <= range.upper &&
            !(seg.range.lower >= range.lower && seg.range.upper <= range.upper)
        }
        if entry.coverage.contains(range) {
            // Coalesce multiple smaller segments into one super-segment only when they cleanly partition `range`.
            if alreadyCoveredBySingleSegment || hasPartialOverlap || subsumed.count <= 1 || subsumedBytes != Int64(data.count) {
                let now = Date()
                for index in entry.segments.indices where entry.segments[index].range.upper >= range.lower && entry.segments[index].range.lower <= range.upper {
                    entry.segments[index].lastAccessed = now
                }
                files[id] = entry
                return .stored
            }
        }

        let needed = max(0, Int64(data.count) - subsumedBytes)
        guard needed <= capacity else { return .skippedQuotaFull }
        files[id] = entry

        let outcome = makeRoom(needed: needed, currentFileID: id, storingRange: range, protectedFrom: protectedFrom)
        if outcome != .stored { return outcome }

        let folder = folderURL(for: id)
        let fm = FileManager.default
        do {
            if !excludedBackup {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                var excluded = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? excluded.setResourceValues(values)
                excludedBackup = true
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let tempURL = folder.appendingPathComponent(".tmp-\(UUID().uuidString)")
            try data.write(to: tempURL, options: .atomic)
            let finalURL = folder.appendingPathComponent("\(range.lower)-\(range.upper).seg")
            if fm.fileExists(atPath: finalURL.path) {
                try? fm.removeItem(at: finalURL)
            }
            try fm.moveItem(at: tempURL, to: finalURL)

            var latest = files[id] ?? FileEntry(fileByteCount: file.byteCount)
            for old in subsumed {
                if let idx = latest.segments.firstIndex(where: { $0.range == old.range }) {
                    latest.segments.remove(at: idx)
                    totalBytes = max(0, totalBytes - old.byteLength)
                    if old.url != finalURL { try? fm.removeItem(at: old.url) }
                }
            }
            let newSegment = Segment(
                url: finalURL,
                range: range,
                lastAccessed: .now,
                isPinned: isPinned(range: range, fileByteCount: file.byteCount)
            )
            latest.segments.append(newSegment)
            latest.segments.sort { $0.range.lower < $1.range.lower }
            rebuildCoverage(&latest)
            totalBytes += newSegment.byteLength
            files[id] = latest
            return .stored
        } catch {
            if let ns = error as NSError?, ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError {
                return .skippedLowDiskSpace
            }
            if let ns = error as NSError?, ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) {
                return .skippedLowDiskSpace
            }
            return .unavailable
        }
    }

    private func makeRoom(needed: Int64, currentFileID: FileID, storingRange: ByteRange, protectedFrom: Int64?) -> StreamCacheOutcome {
        var reclaimedMock: Int64 = 0
        func needsEviction() -> (quota: Bool, disk: Bool) {
            let quotaExceeded = totalBytes + needed > capacity
            let diskLow: Bool
            if let free = freeDiskBytes() {
                let effectiveFree = freeDiskSpaceProvider == nil ? free : free + reclaimedMock
                diskLow = effectiveFree - needed < minimumFreeDiskBytes
            } else {
                diskLow = false
            }
            return (quotaExceeded, diskLow)
        }

        var check = needsEviction()
        if !check.quota && !check.disk { return .stored }

        let protectedFloor = protectedFrom.map { $0 - 16 * 1024 * 1024 }
        let farAheadFloor = protectedFrom.map { max($0, storingRange.upper) }
        var candidates: [(fileID: FileID, segment: Segment, tier: Int)] = []
        for (fid, entry) in files {
            for seg in entry.segments {
                if fid != currentFileID {
                    candidates.append((fid, seg, seg.isPinned ? 2 : 1))
                } else if let protectedFloor, !seg.isPinned && seg.range.upper < protectedFloor {
                    candidates.append((fid, seg, 3))
                } else if let farAheadFloor, !seg.isPinned && seg.range.lower > farAheadFloor {
                    candidates.append((fid, seg, 4))
                }
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.tier == 4, lhs.segment.range.lower != rhs.segment.range.lower {
                return lhs.segment.range.lower > rhs.segment.range.lower
            }
            if lhs.segment.lastAccessed != rhs.segment.lastAccessed {
                return lhs.segment.lastAccessed < rhs.segment.lastAccessed
            }
            return lhs.segment.range.lower < rhs.segment.range.lower
        }

        for candidate in candidates {
            check = needsEviction()
            if !check.quota && !check.disk { return .stored }
            removeSegment(candidate.segment.range, for: candidate.fileID)
            reclaimedMock += candidate.segment.byteLength
        }

        check = needsEviction()
        if check.disk { return .skippedLowDiskSpace }
        if check.quota { return .skippedQuotaFull }
        return .stored
    }

    private func updateFileMetadata(_ entry: inout FileEntry, byteCount: Int64) {
        guard byteCount > 0, entry.fileByteCount != byteCount else { return }
        entry.fileByteCount = byteCount
        for index in entry.segments.indices {
            entry.segments[index].isPinned = isPinned(range: entry.segments[index].range, fileByteCount: byteCount)
        }
    }

    private func rebuildCoverage(_ entry: inout FileEntry) {
        var coverage = RangeCoverage()
        for segment in entry.segments { coverage.insert(segment.range) }
        entry.coverage = coverage
    }

    private func removeSegment(_ range: ByteRange, for id: FileID) {
        guard var entry = files[id] else { return }
        if let index = entry.segments.firstIndex(where: { $0.range == range }) {
            let removed = entry.segments.remove(at: index)
            totalBytes = max(0, totalBytes - removed.byteLength)
            try? FileManager.default.removeItem(at: removed.url)
        }
        if entry.segments.isEmpty {
            files[id] = nil
            try? FileManager.default.removeItem(at: folderURL(for: id))
        } else {
            rebuildCoverage(&entry)
            files[id] = entry
        }
    }

    private func removeFile(_ id: FileID) {
        if let entry = files.removeValue(forKey: id) {
            let removedBytes = entry.segments.reduce(Int64(0)) { $0 + $1.byteLength }
            totalBytes = max(0, totalBytes - removedBytes)
        }
        try? FileManager.default.removeItem(at: folderURL(for: id))
    }

    func remove(account: String, fileID: String) {
        ensureLoaded()
        let accountHash = hash(account)
        let prefix = fileIDPrefix(fileID: fileID)
        for id in Array(files.keys) where id.accountHash == accountHash && id.fileHash.hasPrefix(prefix) {
            removeFile(id)
        }
    }

    func clear() {
        files.removeAll()
        totalBytes = 0
        loaded = true
        excludedBackup = false
        try? FileManager.default.removeItem(at: directory)
    }
}

actor MediaDataSource {
    struct ReadResult: Sendable {
        let data: Data
        let outcome: StreamCacheOutcome
        let networkBytes: Int64
    }

    enum AheadResult: Sendable {
        case offline
        case cached(Data?)
        case downloaded(Data, StreamCacheOutcome, networkBytes: Int64)
    }

    private struct Key: Hashable { let account: String; let file: String; let version: String; let range: ByteRange }
    private struct FileIdentity: Hashable { let account: String; let fileID: String }
    private let drive: DriveClient
    let offline: OfflineMediaCache?
    private var cache: [Key: Data] = [:]
    private var order: [Key] = []
    private var cacheBytes = 0
    private var pinnedCache: [Key: Data] = [:]
    private var pinnedOrder: [Key] = []
    private var pinnedBytes = 0
    private struct Pending { let id: UUID; let task: Task<Data, Error>; var readers: Set<UUID> }
    private var pending: [Key: Pending] = [:]
    private var generation = 0
    private var fileGenerations: [FileIdentity: Int] = [:]
    let capacity: Int
    private let pinnedCapacity = 32 * 1024 * 1024
    private let streamCache: StreamDiskCache?
    nonisolated let hasDiskCache: Bool

    init(drive: DriveClient,
         offline: OfflineMediaCache? = nil,
         streamCacheDirectory: URL? = nil,
         streamCacheCapacity: Int64 = 4 * 1024 * 1024 * 1024,
         minimumFreeDiskBytes: Int64 = 512 * 1024 * 1024,
         memoryCapacity: Int = 96 * 1024 * 1024,
         freeDiskSpaceProvider: (@Sendable () -> Int64?)? = nil) {
        self.drive = drive
        self.offline = offline
        self.capacity = max(0, memoryCapacity)
        let resolvedDir: URL?
        if let streamCacheDirectory {
            resolvedDir = streamCacheDirectory
        } else if let offline {
            let offlineDir = offline.cacheDirectory
            if offlineDir.standardizedFileURL == OfflineMediaCache.defaultDirectory.standardizedFileURL {
                resolvedDir = StreamDiskCache.defaultDirectory
            } else {
                resolvedDir = offlineDir.appendingPathComponent(".stream-cache", isDirectory: true)
            }
        } else {
            resolvedDir = nil
        }
        self.streamCache = resolvedDir.map {
            StreamDiskCache(
                directory: $0,
                capacity: streamCacheCapacity,
                minimumFreeDiskBytes: minimumFreeDiskBytes,
                freeDiskSpaceProvider: freeDiskSpaceProvider
            )
        }
        self.hasDiskCache = resolvedDir != nil
    }

    func playbackFile(account: String, file: DriveFile) async throws -> DriveFile {
        if await offline?.contains(account: account, file: file) == true { return file }
        return try await drive.file(id: file.id, resourceKey: file.resourceKey)
    }

    func cachedMediaURL(account: String, file: DriveFile) async -> URL? {
        await offline?.cachedMediaURL(account: account, file: file)
    }

    func cachedRanges(account: String, file: DriveFile) async -> [ByteRange] {
        if await offline?.contains(account: account, file: file) == true, file.byteCount > 0,
           let whole = try? ByteRange(lower: 0, upper: file.byteCount - 1) {
            return [whole]
        }
        return combinedCoverage(account: account, file: file).ranges
    }

    func isCached(account: String, file: DriveFile, offset: Int64, length: Int64 = 1) async -> Bool {
        guard file.byteCount > 0, offset >= 0, offset < file.byteCount, length > 0 else { return false }
        let upper = min(file.byteCount - 1, offset.addingReportingOverflow(length - 1).overflow ? file.byteCount - 1 : offset + length - 1)
        guard let range = try? ByteRange(lower: offset, upper: upper) else { return false }
        return await isCached(account: account, file: file, range: range)
    }

    func isCached(account: String, file: DriveFile, range: ByteRange) async -> Bool {
        if await offline?.contains(account: account, file: file) == true { return range.upper < file.byteCount }
        return combinedCoverage(account: account, file: file).contains(range)
    }

    func read(account: String, file: DriveFile, range: ByteRange, protectedFrom: Int64? = nil) async throws -> Data {
        let result = try await readWithOutcome(account: account, file: file, range: range, protectedFrom: protectedFrom)
        return result.data
    }

    func readWithOutcome(account: String, file: DriveFile, range: ByteRange, protectedFrom: Int64? = nil) async throws -> ReadResult {
        try Task.checkCancellation()
        if let data = try await offline?.read(account: account, file: file, range: range) {
            return ReadResult(data: data, outcome: .stored, networkBytes: 0)
        }
        if let data = readFromMemoryOrDisk(account: account, file: file, range: range, warmMemory: true) {
            let outcome: StreamCacheOutcome = streamCache?.containsAndTouch(account: account, file: file, range: range) == true ? .stored : .unavailable
            return ReadResult(data: data, outcome: outcome, networkBytes: 0)
        }
        return try await fetchAndCache(account: account, file: file, range: range, protectedFrom: protectedFrom)
    }

    /// Best-effort read-ahead helper used during playback and paused buffering.
    /// Avoids hydrating RAM when `returnData == false`, while persisting to the disk cache.
    func cacheAhead(account: String, file: DriveFile, range: ByteRange, protectedFrom: Int64, returnData: Bool) async throws -> AheadResult {
        try Task.checkCancellation()
        if await offline?.contains(account: account, file: file) == true { return .offline }
        if let data = readFromMemory(account: account, file: file, range: range) {
            if let streamCache {
                _ = streamCache.store(data, account: account, file: file, range: range, protectedFrom: protectedFrom)
            }
            return .cached(returnData ? data : nil)
        }
        if let streamCache {
            if returnData {
                if let data = streamCache.read(account: account, file: file, range: range) {
                    insertIntoRAM(Key(account: account, file: file.id, version: file.version, range: range), data: data, file: file)
                    return .cached(data)
                }
            } else if streamCache.containsAndTouch(account: account, file: file, range: range) {
                return .cached(nil)
            }
        }
        let result = try await fetchAndCache(account: account, file: file, range: range, protectedFrom: protectedFrom)
        return .downloaded(result.data, result.outcome, networkBytes: result.networkBytes)
    }

    private func readFromMemoryOrDisk(account: String, file: DriveFile, range: ByteRange, warmMemory: Bool) -> Data? {
        if let data = readFromMemory(account: account, file: file, range: range) { return data }
        if let data = streamCache?.read(account: account, file: file, range: range) {
            if warmMemory {
                insertIntoRAM(Key(account: account, file: file.id, version: file.version, range: range), data: data, file: file)
            }
            return data
        }
        return nil
    }

    private func readFromMemory(account: String, file: DriveFile, range: ByteRange) -> Data? {
        let requested = Key(account: account, file: file.id, version: file.version, range: range)
        if let key = lookupKey(requested, in: pinnedCache) ?? lookupKey(requested, in: cache) {
            if let data = pinnedCache[key] {
                pinnedOrder.removeAll { $0 == key }; pinnedOrder.append(key)
                return slice(data, from: key.range, to: range)
            }
            if let data = cache[key] {
                order.removeAll { $0 == key }; order.append(key)
                return slice(data, from: key.range, to: range)
            }
        }
        return nil
    }

    private func lookupKey(_ requested: Key, in dictionary: [Key: Data]) -> Key? {
        if dictionary[requested] != nil { return requested }
        return dictionary.keys.first { contains($0, requested) }
    }

    private func contains(_ container: Key, _ target: Key) -> Bool {
        container.account == target.account && container.file == target.file && container.version == target.version &&
            container.range.lower <= target.range.lower && container.range.upper >= target.range.upper
    }

    private func slice(_ data: Data, from source: ByteRange, to target: ByteRange) -> Data {
        guard source != target else { return data }
        let lower = Int(target.lower - source.lower)
        return data.subdata(in: lower..<(lower + Int(target.count)))
    }

    private func combinedCoverage(account: String, file: DriveFile) -> RangeCoverage {
        var coverage = streamCache?.coverage(account: account, file: file) ?? RangeCoverage()
        for key in pinnedCache.keys where key.account == account && key.file == file.id && key.version == file.version {
            coverage.insert(key.range)
        }
        for key in cache.keys where key.account == account && key.file == file.id && key.version == file.version {
            coverage.insert(key.range)
        }
        return coverage
    }

    private func fetchAndCache(account: String, file: DriveFile, range: ByteRange, protectedFrom: Int64?) async throws -> ReadResult {
        let requested = Key(account: account, file: file.id, version: file.version, range: range)
        let currentGeneration = generation
        let identity = FileIdentity(account: account, fileID: file.id)
        let currentFileGeneration = fileGenerations[identity, default: 0]
        if pending[requested] != nil || pending.keys.contains(where: { contains($0, requested) }) {
            return try await fetchFromDriveWithCoalescing(account: account, file: file, range: range, protectedFrom: protectedFrom)
        }

        // Reuse cached subranges (e.g. a 1 MiB scrub block inside a 4 MiB playback block) without re-downloading.
        let coverage = combinedCoverage(account: account, file: file)
        let missing = coverage.uncoveredSubranges(in: range)
        let missingBytes = missing.reduce(Int64(0)) { $0 + $1.count }
        if !missing.isEmpty && missing.count <= 2 && missingBytes < range.count && (range.count - missingBytes) >= 64 * 1024 {
            var fetchedParts: [ByteRange: Data] = [:]
            var fetchedNetworkBytes: Int64 = 0
            for gap in missing {
                let gapResult = try await fetchFromDriveWithCoalescing(account: account, file: file, range: gap, protectedFrom: protectedFrom)
                fetchedParts[gap] = gapResult.data
                fetchedNetworkBytes += gapResult.networkBytes
            }
            try Task.checkCancellation()
            guard generation == currentGeneration, fileGenerations[identity, default: 0] == currentFileGeneration else {
                throw CancellationError()
            }
            var assembled = Data()
            assembled.reserveCapacity(Int(range.count))
            var cursor = range.lower
            var assemblyComplete = true
            for gap in missing {
                if cursor < gap.lower {
                    if let prefixRange = try? ByteRange(lower: cursor, upper: gap.lower - 1),
                       let cached = readFromMemoryOrDisk(account: account, file: file, range: prefixRange, warmMemory: false) {
                        assembled.append(cached)
                    } else {
                        assemblyComplete = false
                        break
                    }
                }
                if let piece = fetchedParts[gap] {
                    assembled.append(piece)
                    cursor = gap.upper + 1
                } else {
                    assemblyComplete = false
                    break
                }
            }
            if assemblyComplete && cursor <= range.upper {
                if let tailRange = try? ByteRange(lower: cursor, upper: range.upper),
                   let cached = readFromMemoryOrDisk(account: account, file: file, range: tailRange, warmMemory: false) {
                    assembled.append(cached)
                } else {
                    assemblyComplete = false
                }
            }
            if assemblyComplete && assembled.count == Int(range.count) {
                insertIntoRAM(requested, data: assembled, file: file)
                let outcome = streamCache?.store(assembled, account: account, file: file, range: range, protectedFrom: protectedFrom) ?? .unavailable
                return ReadResult(data: assembled, outcome: outcome, networkBytes: fetchedNetworkBytes)
            }
        }

        return try await fetchFromDriveWithCoalescing(account: account, file: file, range: range, protectedFrom: protectedFrom)
    }

    private func fetchFromDriveWithCoalescing(account: String, file: DriveFile, range: ByteRange, protectedFrom: Int64?) async throws -> ReadResult {
        let requested = Key(account: account, file: file.id, version: file.version, range: range)
        let key = pending[requested] == nil ? pending.keys.first(where: { contains($0, requested) }) ?? requested : requested
        let currentGeneration = generation
        let identity = FileIdentity(account: account, fileID: file.id)
        let currentFileGeneration = fileGenerations[identity, default: 0]
        let reader = UUID()
        let work: Pending
        if var existing = pending[key] {
            existing.readers.insert(reader); pending[key] = existing; work = existing
        } else {
            let fetchRange = key.range
            work = Pending(id: UUID(), task: Task { try await drive.read(file: file, range: fetchRange) }, readers: [reader])
            pending[key] = work
        }
        do {
            let data = try await withTaskCancellationHandler {
                try await work.task.value
            } onCancel: {
                Task { await self.release(key, reader: reader, workID: work.id) }
            }
            try Task.checkCancellation()
            guard generation == currentGeneration, fileGenerations[identity, default: 0] == currentFileGeneration else {
                throw CancellationError()
            }
            var outcome: StreamCacheOutcome = .unavailable
            if pending[key]?.id == work.id {
                pending[key] = nil
                insertIntoRAM(key, data: data, file: file)
                outcome = streamCache?.store(data, account: account, file: file, range: key.range, protectedFrom: protectedFrom) ?? .unavailable
            } else if let streamCache {
                outcome = streamCache.containsAndTouch(account: account, file: file, range: key.range)
                    ? .stored
                    : streamCache.store(data, account: account, file: file, range: key.range, protectedFrom: protectedFrom)
            }
            let sliced = slice(data, from: key.range, to: range)
            return ReadResult(data: sliced, outcome: outcome, networkBytes: Int64(sliced.count))
        } catch {
            release(key, reader: reader, workID: work.id)
            throw error
        }
    }

    private func isPinnedKey(_ key: Key, file: DriveFile) -> Bool {
        if key.range.lower == 0 && key.range.count <= 4 * 1024 * 1024 { return true }
        if file.byteCount > 0 && key.range.upper >= max(0, file.byteCount - 4 * 1024 * 1024) && key.range.count <= 4 * 1024 * 1024 {
            return true
        }
        return false
    }

    private func insertIntoRAM(_ key: Key, data: Data, file: DriveFile) {
        if isPinnedKey(key, file: file) {
            guard data.count <= pinnedCapacity else { return }
            let subsumedPinned = pinnedCache.keys.filter { contains(key, $0) }
            if !subsumedPinned.isEmpty {
                for old in subsumedPinned {
                    pinnedBytes -= pinnedCache.removeValue(forKey: old)?.count ?? 0
                }
                let subsumedSet = Set(subsumedPinned)
                pinnedOrder.removeAll { subsumedSet.contains($0) }
            }
            let subsumedRegular = cache.keys.filter { contains(key, $0) }
            if !subsumedRegular.isEmpty {
                for old in subsumedRegular {
                    cacheBytes -= cache.removeValue(forKey: old)?.count ?? 0
                }
                let subsumedSet = Set(subsumedRegular)
                order.removeAll { subsumedSet.contains($0) }
            }
            while pinnedBytes + data.count > pinnedCapacity, let first = pinnedOrder.first {
                pinnedOrder.removeFirst()
                pinnedBytes -= pinnedCache.removeValue(forKey: first)?.count ?? 0
            }
            pinnedCache[key] = data
            pinnedOrder.append(key)
            pinnedBytes += data.count
            return
        }
        guard data.count <= capacity else { return }
        let subsumed = cache.keys.filter { contains(key, $0) }
        if !subsumed.isEmpty {
            for old in subsumed {
                cacheBytes -= cache.removeValue(forKey: old)?.count ?? 0
            }
            let subsumedSet = Set(subsumed)
            order.removeAll { subsumedSet.contains($0) }
        }
        while cacheBytes + data.count > capacity, let first = order.first {
            order.removeFirst()
            cacheBytes -= cache.removeValue(forKey: first)?.count ?? 0
        }
        cache[key] = data
        order.append(key)
        cacheBytes += data.count
    }

    private func release(_ key: Key, reader: UUID, workID: UUID) {
        guard var work = pending[key], work.id == workID else { return }
        work.readers.remove(reader)
        if work.readers.isEmpty { work.task.cancel(); pending[key] = nil }
        else { pending[key] = work }
    }

    public func invalidate(account: String, fileID: String) {
        let identity = FileIdentity(account: account, fileID: fileID)
        fileGenerations[identity, default: 0] += 1
        for key in Array(pending.keys) where key.account == account && key.file == fileID {
            pending.removeValue(forKey: key)?.task.cancel()
        }
        for key in Array(cache.keys) where key.account == account && key.file == fileID {
            cacheBytes -= cache.removeValue(forKey: key)?.count ?? 0
        }
        order.removeAll { $0.account == account && $0.file == fileID }
        for key in Array(pinnedCache.keys) where key.account == account && key.file == fileID {
            pinnedBytes -= pinnedCache.removeValue(forKey: key)?.count ?? 0
        }
        pinnedOrder.removeAll { $0.account == account && $0.file == fileID }
        streamCache?.remove(account: account, fileID: fileID)
    }

    func clear() {
        generation += 1
        fileGenerations.removeAll()
        pending.values.forEach { $0.task.cancel() }
        pending.removeAll()
        cache.removeAll(); order.removeAll(); cacheBytes = 0
        pinnedCache.removeAll(); pinnedOrder.removeAll(); pinnedBytes = 0
        streamCache?.clear()
    }

    func usage() -> Int {
        let disk = streamCache?.usage() ?? 0
        return Int(clamping: Int64(cacheBytes + pinnedBytes) + disk)
    }
}

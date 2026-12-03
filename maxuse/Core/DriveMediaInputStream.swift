import Foundation

/// VLC calls these synchronous methods on its input thread. Drive reads remain async,
/// authenticated URLSession requests; no HTTP request to localhost enters a VPN proxy.
final class DriveMediaInputStream: InputStream, @unchecked Sendable {
    enum Buffering { case onDemand, playback }
    private let source: MediaDataSource
    private let account: String
    private let file: DriveFile
    private let condition = NSCondition()
    private var status: Stream.Status = .notOpen
    private var failure: Error?
    private var offset: Int64 = 0
    private var buffer = Data()
    private var bufferStart: Int64 = 0
    private var workID: UUID?
    private var work: Task<Void, Never>?
    private var result: Result<MediaDataSource.ReadResult, Error>?
    private var reads = 0
    private var delivered: Int64 = 0
    private var downloaded: Int64 = 0
    // Contiguous bytes fetched by the current sequential run; a seek starts a new run.
    private var runStart: Int64 = 0
    private var runEnd: Int64 = 0
    private var runID = 0
    private let timeout: TimeInterval
    private let buffering: Buffering
    private var readAheadEnabled = false
    private var readAheadGeneration = UUID()
    private var readAheadTasks: [Int64: Task<Void, Never>] = [:]
    private var backoffTask: Task<Void, Never>?
    private var deferredScheduleTask: Task<Void, Never>?
    private var coverageSyncTask: Task<Void, Never>?
    private var prefetched: [Int64: Data] = [:]
    private var countedRanges: Set<ByteRange> = []
    private var cachedCoverage = RangeCoverage()
    private let explicitReadAheadLimit: Int64?
    private let memoryWindowBytes: Int64
    private let ramOnlyReadAheadLimit: Int64 = 64 * 1024 * 1024
    private var isOfflineCopy = false
    private var diskCacheConstrained = false
    private var diskCacheConstrainedOffset: Int64 = 0
    private var consecutiveReadAheadFailures = 0
    private var loggedAheadEOF = false

    init(source: MediaDataSource, account: String, file: DriveFile, timeout: TimeInterval = 45, buffering: Buffering = .onDemand,
         readAheadBytes: Int64? = nil, memoryWindowBytes: Int64 = 32 * 1024 * 1024) {
        self.source = source
        self.account = account
        self.file = file
        self.timeout = timeout
        self.buffering = buffering
        self.explicitReadAheadLimit = readAheadBytes.map { max(0, $0) }
        self.memoryWindowBytes = max(4 * 1024 * 1024, memoryWindowBytes)
        super.init(data: Data())
    }

    deinit {
        work?.cancel()
        readAheadTasks.values.forEach { $0.cancel() }
        backoffTask?.cancel()
        deferredScheduleTask?.cancel()
        coverageSyncTask?.cancel()
    }

    var contentLength: UInt64 { UInt64(max(0, file.byteCount)) }

    override var streamStatus: Stream.Status { condition.lock(); defer { condition.unlock() }; return status }
    override var streamError: Error? { condition.lock(); defer { condition.unlock() }; return failure }
    override var hasBytesAvailable: Bool {
        condition.lock(); defer { condition.unlock() }
        return status == .open && offset < file.byteCount
    }

    override func open() {
        condition.lock()
        guard status == .notOpen else { condition.unlock(); return }
        status = .open
        let generation = readAheadGeneration
        coverageSyncTask = Task.detached(priority: .utility) { [weak self] in
            await self?.syncCachedCoverage(generation: generation)
        }
        condition.unlock()
        PlaybackDiagnostics.shared.record("MediaRead", "Direct stream opened bytes=\(file.byteCount)")
    }

    override func close() {
        condition.lock()
        status = .closed
        let pending = work
        let ahead = Array(readAheadTasks.values)
        let pendingBackoff = backoffTask
        let pendingDeferred = deferredScheduleTask
        let pendingSync = coverageSyncTask
        readAheadGeneration = UUID()
        readAheadTasks = [:]
        backoffTask = nil
        deferredScheduleTask = nil
        coverageSyncTask = nil
        prefetched = [:]
        work = nil; workID = nil; result = nil; buffer = Data()
        condition.broadcast(); condition.unlock()
        pending?.cancel()
        ahead.forEach { $0.cancel() }
        pendingBackoff?.cancel()
        pendingDeferred?.cancel()
        pendingSync?.cancel()
    }

    override func read(_ destination: UnsafeMutablePointer<UInt8>, maxLength length: Int) -> Int {
        // Blocking the UI while waiting for an async Drive request would deadlock OAuth refresh.
        guard !Thread.isMainThread else {
            PlaybackDiagnostics.shared.record("MediaRead", "Rejected stream read on main thread")
            return -1
        }
        guard length > 0 else { return 0 }
        condition.lock(); defer { condition.unlock() }
        guard status == .open || status == .atEnd else { return -1 }
        if offset >= file.byteCount { status = .atEnd; return 0 }

        if offset < bufferStart || offset >= bufferStart + Int64(buffer.count) {
            // Reuse the preflight's first 256 KiB, then use this stream's block policy.
            let range: ByteRange
            do { range = try block(containing: offset) }
            catch { failure = error; status = .error; return -1 }
            let start = range.lower
            if let data = prefetched.removeValue(forKey: start) {
                buffer = data; bufferStart = start
                extendRun(start: start, end: start + Int64(data.count))
            } else {
                let id = UUID()
                workID = id; result = nil; reads += 1
                PlaybackDiagnostics.shared.record("MediaRead", "Direct read range=\(range.lower)-\(range.upper)")
                let source = source, account = account, file = file
                let protectedFrom: Int64? = buffering == .playback ? offset : nil
                work = Task.detached(priority: .userInitiated) { [weak self] in
                    let response: Result<MediaDataSource.ReadResult, Error>
                    do { response = .success(try await source.readWithOutcome(account: account, file: file, range: range, protectedFrom: protectedFrom)) }
                    catch { response = .failure(error) }
                    self?.complete(id: id, range: range, result: response)
                }
                let deadline = Date().addingTimeInterval(timeout)
                while result == nil, workID == id, status == .open {
                    if !condition.wait(until: deadline) {
                        failure = CinemaError.configuration("视频字节读取超时，请检查 VPN 或网络后重试。")
                        status = .error; work?.cancel(); work = nil; workID = nil
                        PlaybackDiagnostics.shared.record("MediaRead", "Direct read timed out")
                        return -1
                    }
                }
                guard workID == id, status == .open, let response = result else { return -1 }
                workID = nil; work = nil; result = nil
                switch response {
                case .success(let readResult):
                    buffer = readResult.data; bufferStart = start
                    if readResult.outcome == .stored { cachedCoverage.insert(range) }
                    extendRun(start: start, end: start + Int64(readResult.data.count))
                case .failure(let error):
                    failure = error; status = .error
                    PlaybackDiagnostics.shared.record("MediaRead", "Direct read failed code=\((error as NSError).code)")
                    return -1
                }
            }
        }
        let index = Int(offset - bufferStart)
        let count = min(length, buffer.count - index)
        guard count > 0 else { status = .atEnd; return 0 }
        buffer.copyBytes(to: destination, from: index..<(index + count))
        offset += Int64(count); delivered += Int64(count)
        if diskCacheConstrained && (offset < diskCacheConstrainedOffset || offset - diskCacheConstrainedOffset >= 16 * 1024 * 1024) {
            diskCacheConstrained = false
        }
        consecutiveReadAheadFailures = 0
        backoffTask?.cancel(); backoffTask = nil
        scheduleReadAhead()
        return count
    }

    private func complete(id: UUID, range: ByteRange, result: Result<MediaDataSource.ReadResult, Error>) {
        condition.lock(); defer { condition.unlock() }
        guard workID == id, status == .open else { return }
        if case .success(let readResult) = result, readResult.networkBytes > 0, countedRanges.insert(range).inserted {
            downloaded += readResult.networkBytes
        }
        self.result = result; condition.broadcast()
    }

    private func block(containing position: Int64) throws -> ByteRange {
        let first: Int64 = 256 * 1024
        let size: Int64 = buffering == .playback ? 4 * 1024 * 1024 : 1024 * 1024
        let start = position < first ? 0 : first + (position - first) / size * size
        return try ByteRange(lower: start, upper: min(start + (start == 0 ? first : size), file.byteCount) - 1)
    }

    /// Wait until the main video has opened before spending bandwidth on sequential lookahead.
    /// Continues running while playback is paused unless explicitly disabled or closed.
    func setReadAheadEnabled(_ enabled: Bool) {
        condition.lock()
        guard buffering == .playback, readAheadEnabled != enabled else { condition.unlock(); return }
        readAheadEnabled = enabled
        if enabled {
            consecutiveReadAheadFailures = 0
            let pendingBackoff = backoffTask; backoffTask = nil
            let generation = readAheadGeneration
            if coverageSyncTask == nil && status == .open {
                coverageSyncTask = Task.detached(priority: .utility) { [weak self] in
                    await self?.syncCachedCoverage(generation: generation)
                }
            }
            let startOffset = offset
            scheduleReadAhead()
            condition.unlock()
            pendingBackoff?.cancel()
            PlaybackDiagnostics.shared.record("MediaRead", "Read-ahead enabled offset=\(startOffset) diskCache=\(source.hasDiskCache)")
        } else {
            let ahead = Array(readAheadTasks.values)
            let pendingBackoff = backoffTask
            let pendingDeferred = deferredScheduleTask
            readAheadGeneration = UUID()
            readAheadTasks = [:]
            backoffTask = nil
            deferredScheduleTask = nil
            prefetched = [:]
            condition.unlock()
            ahead.forEach { $0.cancel() }
            pendingBackoff?.cancel()
            pendingDeferred?.cancel()
        }
    }

    /// Nudges background buffering if read-ahead paused after transient network errors.
    func resumeReadAheadIfNeeded() {
        condition.lock()
        guard buffering == .playback, readAheadEnabled, status == .open, offset < file.byteCount else {
            condition.unlock()
            return
        }
        consecutiveReadAheadFailures = 0
        let pendingBackoff = backoffTask
        backoffTask = nil
        scheduleReadAhead()
        condition.unlock()
        pendingBackoff?.cancel()
    }

    /// Called only while holding the condition. Downloads sequential ahead blocks into memory and disk cache.
    private func scheduleReadAhead() {
        guard readAheadEnabled, status == .open, offset < file.byteCount else { return }
        guard !isOfflineCopy, backoffTask == nil else { return }

        let limit: Int64
        if let explicitReadAheadLimit {
            limit = min(file.byteCount, offset + explicitReadAheadLimit)
        } else if !source.hasDiskCache {
            limit = min(file.byteCount, offset + ramOnlyReadAheadLimit)
        } else if diskCacheConstrained {
            limit = min(file.byteCount, offset + memoryWindowBytes)
        } else {
            limit = file.byteCount
        }

        let memoryLimit = min(limit, offset + memoryWindowBytes)
        prefetched = prefetched.filter { start, data in
            start + Int64(data.count) > offset && start < memoryLimit
        }

        var position = offset
        while position < limit, let range = try? block(containing: position) {
            let maxConcurrency = range.lower < memoryLimit ? 3 : 2
            guard readAheadTasks.count < maxConcurrency else { break }
            position = range.upper + 1
            let start = range.lower
            if (start == bufferStart && !buffer.isEmpty) || prefetched[start] != nil || readAheadTasks[start] != nil {
                continue
            }
            let wantData = start < memoryLimit
            if !wantData && cachedCoverage.contains(range) {
                position = max(position, cachedCoverage.contiguousEnd(from: start))
                continue
            }
            let generation = readAheadGeneration
            let source = source, account = account, file = file, protectedFrom = offset
            readAheadTasks[start] = Task.detached(priority: .utility) { [weak self] in
                let response: Result<MediaDataSource.AheadResult, Error>
                do {
                    response = .success(try await source.cacheAhead(
                        account: account, file: file, range: range,
                        protectedFrom: protectedFrom, returnData: wantData
                    ))
                } catch {
                    response = .failure(error)
                }
                self?.completeReadAhead(range: range, generation: generation, response: response)
            }
        }
        if file.byteCount > 0, runEnd >= file.byteCount, !loggedAheadEOF {
            loggedAheadEOF = true
            PlaybackDiagnostics.shared.record("MediaRead", "Read-ahead buffered to EOF bytes=\(file.byteCount)")
        }
    }

    private func completeReadAhead(range: ByteRange, generation: UUID, response: Result<MediaDataSource.AheadResult, Error>) {
        condition.lock()
        guard generation == readAheadGeneration, status == .open, readAheadEnabled else {
            condition.unlock()
            return
        }
        readAheadTasks[range.lower] = nil
        switch response {
        case .success(.offline):
            isOfflineCopy = true
            if file.byteCount > 0, let whole = try? ByteRange(lower: 0, upper: file.byteCount - 1) {
                cachedCoverage.insert(whole)
            }
            extendAvailableRun()
            condition.unlock()
        case .success(.cached(let data)):
            consecutiveReadAheadFailures = 0
            cachedCoverage.insert(range)
            let memoryLimit = offset + memoryWindowBytes
            if let data, range.upper >= offset, range.lower < memoryLimit {
                prefetched[range.lower] = data
            }
            extendAvailableRun()
            scheduleReadAhead()
            condition.unlock()
        case .success(.downloaded(let data, let outcome, let networkBytes)):
            consecutiveReadAheadFailures = 0
            if outcome == .stored { cachedCoverage.insert(range) }
            if networkBytes > 0, countedRanges.insert(range).inserted { downloaded += networkBytes }
            let memoryLimit = offset + memoryWindowBytes
            if range.upper >= offset, range.lower < memoryLimit {
                prefetched[range.lower] = data
            }
            extendAvailableRun()
            if outcome == .skippedLowDiskSpace || outcome == .skippedQuotaFull {
                let firstNotice = !diskCacheConstrained
                diskCacheConstrained = true
                diskCacheConstrainedOffset = offset
                if firstNotice {
                    let reason = outcome == .skippedLowDiskSpace ? "low-disk-space" : "quota-full"
                    PlaybackDiagnostics.shared.record("MediaRead", "Ahead disk cache paused offset=\(range.lower) reason=\(reason)")
                }
            }
            scheduleReadAhead()
            condition.unlock()
        case .failure(let error):
            guard Self.isRetryableReadAheadError(error) else {
                condition.unlock()
                return
            }
            consecutiveReadAheadFailures += 1
            let attempt = consecutiveReadAheadFailures
            if attempt <= 5 && backoffTask == nil {
                let delaySeconds = min(30.0, pow(2.0, Double(attempt - 1)))
                backoffTask = Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.finishBackoff(generation: generation)
                }
                condition.unlock()
                PlaybackDiagnostics.shared.record("MediaRead", "Read-ahead backoff retry=\(attempt) delay=\(Int(delaySeconds))s code=\((error as NSError).code)")
            } else {
                condition.unlock()
                if attempt == 6 {
                    PlaybackDiagnostics.shared.record("MediaRead", "Read-ahead paused after repeated errors code=\((error as NSError).code)")
                }
            }
        }
    }

    private func finishBackoff(generation: UUID) {
        condition.lock(); defer { condition.unlock() }
        guard generation == readAheadGeneration, status == .open, readAheadEnabled else { return }
        backoffTask = nil
        scheduleReadAhead()
    }

    private func syncCachedCoverage(generation: UUID) async {
        let offlineURL = await source.cachedMediaURL(account: account, file: file)
        let ranges = await source.cachedRanges(account: account, file: file)
        applySyncedCoverage(generation: generation, isOffline: offlineURL != nil, ranges: ranges)
    }

    private func applySyncedCoverage(generation: UUID, isOffline: Bool, ranges: [ByteRange]) {
        condition.lock(); defer { condition.unlock() }
        guard generation == readAheadGeneration else { return }
        coverageSyncTask = nil
        guard status == .open else { return }
        cachedCoverage = RangeCoverage()
        if isOffline {
            isOfflineCopy = true
            if file.byteCount > 0, let whole = try? ByteRange(lower: 0, upper: file.byteCount - 1) {
                cachedCoverage.insert(whole)
            }
        } else {
            isOfflineCopy = false
            for range in ranges { cachedCoverage.insert(range) }
            if !buffer.isEmpty, let bufRange = try? ByteRange(lower: bufferStart, upper: bufferStart + Int64(buffer.count) - 1) {
                cachedCoverage.insert(bufRange)
            }
            for (start, data) in prefetched where !data.isEmpty {
                if let prefRange = try? ByteRange(lower: start, upper: start + Int64(data.count) - 1) {
                    cachedCoverage.insert(prefRange)
                }
            }
        }
        runEnd = max(runStart, offset)
        loggedAheadEOF = false
        extendAvailableRun()
        if readAheadEnabled {
            scheduleReadAhead()
        }
    }

    private func triggerDeferredSchedule(generation: UUID) async {
        await syncCachedCoverage(generation: generation)
        finishDeferredSchedule(generation: generation)
    }

    private func finishDeferredSchedule(generation: UUID) {
        condition.lock(); defer { condition.unlock() }
        guard generation == readAheadGeneration, status == .open else { return }
        deferredScheduleTask = nil
        if readAheadEnabled {
            scheduleReadAhead()
        }
    }

    private static func isRetryableReadAheadError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let cinema = error as? CinemaError {
            switch cinema {
            case .rateLimited, .incompleteRange: return true
            case .http(let status): return status >= 500 || status == 429
            case .configuration, .notSignedIn, .permission, .invalidResponse, .invalidRange, .fileChanged, .cancelled:
                return false
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return false }
        return true
    }

    private func extendRun(start: Int64, end: Int64) {
        if start > runEnd || end < runStart { runStart = start; runEnd = start; runID += 1; loggedAheadEOF = false }
        runEnd = max(runEnd, end)
        extendAvailableRun()
    }

    private func extendAvailableRun() {
        var end = runEnd
        repeat {
            let previous = end
            if bufferStart <= end, bufferStart + Int64(buffer.count) > end { end = bufferStart + Int64(buffer.count) }
            for (start, data) in prefetched where start <= end { end = max(end, start + Int64(data.count)) }
            end = max(end, cachedCoverage.contiguousEnd(from: end))
            if previous == end { break }
        } while true
        runEnd = end
    }

    override func property(forKey key: Stream.PropertyKey) -> Any? {
        guard key == .fileCurrentOffsetKey else { return nil }
        condition.lock(); defer { condition.unlock() }
        return NSNumber(value: offset)
    }

    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool {
        guard key == .fileCurrentOffsetKey, let value = property as? NSNumber else { return false }
        let position = value.int64Value
        condition.lock()
        guard position >= 0, position <= file.byteCount, status != .closed, status != .error else {
            condition.unlock(); return false
        }
        let pending = work
        let ahead = Array(readAheadTasks.values)
        let pendingBackoff = backoffTask
        let pendingDeferred = deferredScheduleTask
        let pendingSync = coverageSyncTask
        readAheadGeneration = UUID()
        readAheadTasks = [:]
        backoffTask = nil
        deferredScheduleTask = nil
        coverageSyncTask = nil
        consecutiveReadAheadFailures = 0
        loggedAheadEOF = false
        if diskCacheConstrained && (position < diskCacheConstrainedOffset || position - diskCacheConstrainedOffset >= 16 * 1024 * 1024) {
            diskCacheConstrained = false
        }
        work = nil; workID = nil; result = nil; offset = position
        runID += 1; runStart = position; runEnd = position; extendAvailableRun()
        if status == .atEnd { status = .open }
        let generation = readAheadGeneration
        if readAheadEnabled && offset < file.byteCount {
            deferredScheduleTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
                await self?.triggerDeferredSchedule(generation: generation)
            }
        } else if status == .open && source.hasDiskCache {
            coverageSyncTask = Task.detached(priority: .utility) { [weak self] in
                await self?.syncCachedCoverage(generation: generation)
            }
        }
        condition.broadcast(); condition.unlock()
        pending?.cancel()
        ahead.forEach { $0.cancel() }
        pendingBackoff?.cancel()
        pendingDeferred?.cancel()
        pendingSync?.cancel()
        PlaybackDiagnostics.shared.record("MediaRead", "Direct seek offset=\(position)")
        return true
    }

    override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length: UnsafeMutablePointer<Int>) -> Bool { false }
    override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) { }
    override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) { }

    var byteCount: Int64 { file.byteCount }
    var currentOffset: Int64 { condition.lock(); defer { condition.unlock() }; return offset }
    /// Bytes fetched since the reader last jumped. `id` changes with every jump (VLC seeking),
    /// so the player can anchor the run to the playback time at which it began.
    var currentRun: (id: Int, bytes: Int64) {
        condition.lock(); defer { condition.unlock() }
        return (runID, runEnd - runStart)
    }
    var isCurrentRunBufferedToEnd: Bool {
        condition.lock(); defer { condition.unlock() }
        return file.byteCount > 0 && runEnd >= file.byteCount
    }
    var isReadAheadActive: Bool {
        condition.lock(); defer { condition.unlock() }
        return status == .open && readAheadEnabled && (!readAheadTasks.isEmpty || backoffTask != nil || deferredScheduleTask != nil)
    }
    var cachedByteCount: Int64 {
        condition.lock(); defer { condition.unlock() }
        return cachedCoverage.totalBytes
    }
    /// Bytes received from Drive so far; sampled by the player to show network speed while buffering.
    var downloadedBytes: Int64 { condition.lock(); defer { condition.unlock() }; return downloaded }

    func cachedMediaURL() async -> URL? { await source.cachedMediaURL(account: account, file: file) }
    func cachedRanges() async -> [ByteRange] { await source.cachedRanges(account: account, file: file) }
    func isCached(offset: Int64, length: Int64 = 1) async -> Bool {
        await source.isCached(account: account, file: file, offset: offset, length: length)
    }
    func isOffsetBuffered(_ position: Int64) -> Bool {
        guard position >= 0, position < file.byteCount else { return false }
        condition.lock(); defer { condition.unlock() }
        if isOfflineCopy { return true }
        if position >= bufferStart && position < bufferStart + Int64(buffer.count) { return true }
        if prefetched.contains(where: { position >= $0.key && position < $0.key + Int64($0.value.count) }) { return true }
        return cachedCoverage.contains(offset: position, length: 1)
    }

    var diagnosticSummary: String {
        condition.lock(); defer { condition.unlock() }
        let message = failure.map { ($0 as? CinemaError)?.localizedDescription ?? "读取错误（\(($0 as NSError).code)）" } ?? "无"
        return "直读请求：\(reads)；交给 VLC：\(delivered) 字节；已缓冲：\(cachedCoverage.totalBytes) 字节；读取错误：\(message)"
    }
}

/// How far ahead of playback the stream has downloaded, in seconds. A run of contiguous bytes starts where
/// VLC last moved its reader, which is where playback then resumed; its bytes at the file's average bitrate
/// say how far past that point the data reaches. Mapping absolute byte offsets to time instead drifts by
/// minutes in variable-bitrate files.
struct BufferedPlaybackMark: Sendable {
    private var anchor: (run: Int, time: Double)?
    private var seek: (time: Double, at: Date)?

    mutating func reset() { anchor = nil; seek = nil }

    /// VLC serves a skip from its own buffer, keeping the run, or moves the reader and starts a new one.
    mutating func seeked(to time: Double, at date: Date = .now) { seek = (time, date) }

    /// Seconds since a skip whose effect on the reader is not known yet.
    func secondsSinceSeek(now: Date = .now) -> TimeInterval? { seek.map { now.timeIntervalSince($0.at) } }

    mutating func end(run: (id: Int, bytes: Int64), bufferedToEnd: Bool, position: Double, duration: Double,
                      byteCount: Int64, now: Date = .now) -> Double? {
        if anchor?.run != run.id {
            anchor = (run.id, seek?.time ?? position); seek = nil
        } else if let seek, now.timeIntervalSince(seek.at) > 3 {
            // The reader never moved: the skip stayed inside what VLC had read, and the run still applies.
            self.seek = nil
        }
        // Until the reader moves, the current run still describes the bytes: a skip inside it keeps the mark,
        // and one past it finds no buffered data until the new run starts there.
        guard let anchor, duration > 0, byteCount > 0 else { return nil }
        let end = bufferedToEnd ? duration : min(duration, anchor.time + Double(run.bytes) / (Double(byteCount) / duration))
        return end > position ? end : nil
    }
}

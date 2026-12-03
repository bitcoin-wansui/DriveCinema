import XCTest
@testable import DriveCinemaCore

final class DirectStreamTests: XCTestCase {
    func testReadSeekAndEOFWithAuthorizedRanges() async throws {
        let bytes = Data((0..<(2 * 1024 * 1024)).map { UInt8($0 % 251) })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-old")
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(bytes.count))
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(bytes.count)"], bytes.subdata(in: Int(range.lower)..<Int(range.upper + 1)))
        }
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)))
        let file = DriveFile(id: "fixture", name: "fixture.mkv", mimeType: "video/x-matroska", size: String(bytes.count))
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file)
        stream.open()
        await Task.detached {
            var output = [UInt8](repeating: 0, count: 64)
            XCTAssertEqual(stream.read(&output, maxLength: output.count), 64)
            XCTAssertEqual(Data(output), bytes.prefix(64))
            XCTAssertTrue(stream.setProperty(NSNumber(value: 1_500_000), forKey: .fileCurrentOffsetKey))
            XCTAssertEqual(stream.read(&output, maxLength: output.count), 64)
            XCTAssertEqual(Data(output), bytes.subdata(in: 1_500_000..<1_500_064))
            XCTAssertFalse(stream.setProperty(NSNumber(value: -1), forKey: .fileCurrentOffsetKey))
            XCTAssertTrue(stream.setProperty(NSNumber(value: bytes.count), forKey: .fileCurrentOffsetKey))
            XCTAssertEqual(stream.read(&output, maxLength: 64), 0)
            XCTAssertTrue(stream.setProperty(NSNumber(value: 0), forKey: .fileCurrentOffsetKey))
            XCTAssertEqual(stream.read(&output, maxLength: 64), 64)
            stream.close()
            XCTAssertEqual(stream.read(&output, maxLength: 64), -1)
            XCTAssertFalse(stream.setProperty(NSNumber(value: 0), forKey: .fileCurrentOffsetKey))
        }.value
        await source.clear()
    }

    func testSequentialReadsExtendOneRunAndJumpsStartANewOne() async throws {
        let bytes = Data((0..<(4 * 1024 * 1024)).map { UInt8($0 % 251) })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.install { request in
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(bytes.count))
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(bytes.count)"], bytes.subdata(in: Int(range.lower)..<Int(range.upper + 1)))
        }
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)))
        let file = DriveFile(id: "fixture", name: "fixture.mkv", mimeType: "video/x-matroska", size: String(bytes.count))
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file)
        stream.open()
        await Task.detached {
            var output = [UInt8](repeating: 0, count: 300 * 1024)
            XCTAssertEqual(stream.read(&output, maxLength: output.count), 256 * 1024)
            let first = stream.currentRun
            XCTAssertEqual(first.bytes, 256 * 1024)
            XCTAssertGreaterThan(stream.read(&output, maxLength: output.count), 0)
            XCTAssertEqual(stream.currentRun.id, first.id)
            XCTAssertEqual(stream.currentRun.bytes, (256 + 1024) * 1024)
            // Like VLC seeking: the next block is not adjacent, so a new run begins there.
            XCTAssertTrue(stream.setProperty(NSNumber(value: 3 * 1024 * 1024), forKey: .fileCurrentOffsetKey))
            XCTAssertGreaterThan(stream.read(&output, maxLength: output.count), 0)
            XCTAssertNotEqual(stream.currentRun.id, first.id)
            // The seek lands 768 KiB into this block: only its remaining bytes are buffered ahead.
            XCTAssertEqual(stream.currentRun.bytes, 256 * 1024)
            stream.close()
        }.value
        XCTAssertEqual(stream.downloadedBytes, (256 + 2 * 1024) * 1024)
        await source.clear()
    }

    func testCloseInterruptsBlockedRead() async throws {
        let source = MediaDataSource(drive: DriveClient(tokens: DelayedStreamTokens()))
        let file = DriveFile(id: "fixture", name: "fixture.mkv", mimeType: "video/x-matroska", size: "1024")
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file)
        stream.open()
        let read = Task.detached {
            var byte: UInt8 = 0
            return stream.read(&byte, maxLength: 1)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        stream.close()
        let result = await read.value
        XCTAssertEqual(result, -1)
        XCTAssertEqual(stream.streamStatus, .closed)
        await source.clear()
    }

    func testSmallPreviewJoinsAndReusesLargerPlaybackDownload() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset()
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)))
        let file = DriveFile(id: "shared", name: "large.mkv", mimeType: "video/x-matroska", size: String(ReadAheadProtocol.length))
        let full = try ByteRange(lower: 256 * 1024, upper: 256 * 1024 + 4 * 1024 * 1024 - 1)
        let small = try ByteRange(lower: full.lower + 128, upper: full.lower + 1024)
        let playback = Task { try await source.read(account: "fixture", file: file, range: full) }
        while ReadAheadProtocol.ranges.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        let preview = try await source.read(account: "fixture", file: file, range: small)
        let downloaded = try await playback.value
        XCTAssertEqual(preview, downloaded.subdata(in: 128..<1025))
        XCTAssertEqual(ReadAheadProtocol.ranges.count, 1)
        let cached = try await source.read(account: "fixture", file: file, range: small)
        XCTAssertEqual(cached, preview)
        XCTAssertEqual(ReadAheadProtocol.ranges.count, 1, "A preview inside cached lookahead must not download again")
        await source.clear()
    }

    func testPlaybackPreloadsAheadWithoutConsumingAndCancelsOnClose() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset()
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)))
        let file = DriveFile(id: "ahead", name: "large.mkv", mimeType: "video/x-matroska", size: String(ReadAheadProtocol.length))
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file, buffering: .playback, readAheadBytes: 8 * 1024 * 1024)
        stream.open()
        _ = await Task.detached { var byte: UInt8 = 0; return stream.read(&byte, maxLength: 1) }.value
        XCTAssertEqual(ReadAheadProtocol.ranges.count, 1, "Opening must not compete with speculative downloads")
        stream.setReadAheadEnabled(true)
        let deadline = Date().addingTimeInterval(15)
        while stream.currentRun.bytes < 8 * 1024 * 1024, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(stream.currentRun.bytes, 8 * 1024 * 1024, "Lookahead must advance even though VLC consumed only one byte")
        XCTAssertLessThan(stream.currentRun.bytes, 13 * 1024 * 1024)
        XCTAssertGreaterThanOrEqual(ReadAheadProtocol.peak, 2)
        XCTAssertLessThanOrEqual(ReadAheadProtocol.peak, 3)
        let old = stream.currentRun.id
        let target = 80 * 1024 * 1024
        let value = await Task.detached {
            XCTAssertTrue(stream.setProperty(NSNumber(value: target), forKey: .fileCurrentOffsetKey))
            var byte: UInt8 = 0
            XCTAssertEqual(stream.read(&byte, maxLength: 1), 1)
            return byte
        }.value
        XCTAssertNotEqual(stream.currentRun.id, old)
        let aligned = 256 * 1024 + ((target - 256 * 1024) / (4 * 1024 * 1024)) * (4 * 1024 * 1024)
        XCTAssertEqual(value, UInt8(aligned / 1024 % 251))
        stream.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        let stopped = ReadAheadProtocol.ranges.count
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(ReadAheadProtocol.ranges.count, stopped, "No speculative requests may survive closing playback")
        await source.clear()
    }

    func testReadTimeoutIsAnError() async throws {
        let source = MediaDataSource(drive: DriveClient(tokens: DelayedStreamTokens()))
        let file = DriveFile(id: "fixture", name: "fixture.mkv", mimeType: "video/x-matroska", size: "1024")
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file, timeout: 0.05)
        stream.open()
        let result = await Task.detached {
            var byte: UInt8 = 0
            return stream.read(&byte, maxLength: 1)
        }.value
        XCTAssertEqual(result, -1)
        XCTAssertEqual(stream.streamStatus, .error)
        XCTAssertNotNil(stream.streamError)
        stream.close(); await source.clear()
    }

    func testDiagnosticRedactionAndBoundedHistory() {
        let text = PlaybackDiagnostics.redact("Bearer secret-token https://user:password@example.com/private?access_token=secret /private/var/mobile/movie.mkv 01234567-89AB-CDEF-0123-456789ABCDEF")
        for secret in ["secret-token", "password", "example.com", "movie.mkv", "01234567"] { XCTAssertFalse(text.contains(secret)) }
        let store = PlaybackDiagnostics(capacity: 2)
        store.record("Test", "first"); store.record("Test", "second"); store.record("Test", "third")
        XCTAssertFalse(store.report.contains("first"))
        XCTAssertTrue(store.report.contains("second"))
        XCTAssertTrue(store.report.contains("third"))
    }

    func testContinuousPausedBufferingCachesFullFileToDiskBeyondMemoryWindowAndReusesAcrossSeekAndReopen() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: 16 * 1024 * 1024, delay: 0.03)
        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 256 * 1024 * 1024,
            minimumFreeDiskBytes: 0
        )
        let file = DriveFile(id: "paused-full", name: "movie.mkv", mimeType: "video/x-matroska", size: String(ReadAheadProtocol.length))
        let stream = DriveMediaInputStream(
            source: source, account: "fixture", file: file,
            buffering: .playback, memoryWindowBytes: 8 * 1024 * 1024
        )
        stream.open()
        _ = await Task.detached { var byte: UInt8 = 0; return stream.read(&byte, maxLength: 1) }.value
        stream.setReadAheadEnabled(true)

        // Do not consume any further bytes (simulating VLC paused); full 16 MiB (> 8 MiB RAM window) should buffer to EOF.
        let deadline = Date().addingTimeInterval(15)
        while !stream.isCurrentRunBufferedToEnd, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(stream.isCurrentRunBufferedToEnd)
        XCTAssertEqual(stream.currentRun.bytes, ReadAheadProtocol.length)
        XCTAssertEqual(stream.cachedByteCount, ReadAheadProtocol.length)
        XCTAssertTrue(stream.isOffsetBuffered(14 * 1024 * 1024))
        let tailCached = await source.isCached(account: "fixture", file: file, offset: 14 * 1024 * 1024)
        XCTAssertTrue(tailCached)

        func alignedBlockStart(_ pos: Int64) -> Int64 {
            let first: Int64 = 256 * 1024
            let size: Int64 = 4 * 1024 * 1024
            return pos < first ? 0 : first + ((pos - first) / size) * size
        }

        // Seeking back into disk-cached region must immediately report buffered extent without hitting Drive again.
        let requestsAfterEOF = ReadAheadProtocol.ranges.count
        let seekTarget: Int64 = 5 * 1024 * 1024
        let lateTarget: Int64 = 13 * 1024 * 1024
        let readValues = await Task.detached { () -> (Bool, Int, UInt8, Int, UInt8) in
            let seeked = stream.setProperty(NSNumber(value: seekTarget), forKey: .fileCurrentOffsetKey)
            var b1: UInt8 = 0
            let r1 = stream.read(&b1, maxLength: 1)
            let seeked2 = stream.setProperty(NSNumber(value: lateTarget), forKey: .fileCurrentOffsetKey)
            var b2: UInt8 = 0
            let r2 = stream.read(&b2, maxLength: 1)
            return (seeked && seeked2, r1, b1, r2, b2)
        }.value
        XCTAssertTrue(readValues.0)
        XCTAssertEqual(readValues.1, 1)
        XCTAssertEqual(readValues.2, UInt8(alignedBlockStart(seekTarget) / 1024 % 251))
        XCTAssertEqual(readValues.3, 1)
        XCTAssertEqual(readValues.4, UInt8(alignedBlockStart(lateTarget) / 1024 % 251))
        XCTAssertEqual(stream.currentRun.bytes, ReadAheadProtocol.length - lateTarget)
        XCTAssertEqual(ReadAheadProtocol.ranges.count, requestsAfterEOF, "Reads inside disk cache must make zero extra Drive calls")
        stream.close()

        let usageBeforeClear = await source.usage()
        XCTAssertGreaterThanOrEqual(usageBeforeClear, Int(ReadAheadProtocol.length))

        // Reopen with a failing Drive client to verify persistent stream disk cache survives session teardown.
        let offlineConfig = URLSessionConfiguration.ephemeral
        offlineConfig.protocolClasses = [FailingProtocol.self]
        let reopened = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: offlineConfig)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 256 * 1024 * 1024,
            minimumFreeDiskBytes: 0
        )
        let reopenedStream = DriveMediaInputStream(source: reopened, account: "fixture", file: file, buffering: .playback)
        reopenedStream.open()
        let reopenedByte = await Task.detached { () -> UInt8 in
            XCTAssertTrue(reopenedStream.setProperty(NSNumber(value: lateTarget), forKey: .fileCurrentOffsetKey))
            var byte: UInt8 = 0
            XCTAssertEqual(reopenedStream.read(&byte, maxLength: 1), 1)
            return byte
        }.value
        XCTAssertEqual(reopenedByte, UInt8(alignedBlockStart(lateTarget) / 1024 % 251))
        reopenedStream.close()

        await reopened.clear()
        let usageAfterClear = await reopened.usage()
        XCTAssertEqual(usageAfterClear, 0)
    }

    func testPinnedHeadAndTailSurviveHeavySequentialPlaybackBuffering() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        let length: Int64 = 32 * 1024 * 1024
        ReadAheadProtocol.reset(length: length, delay: 0)
        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            memoryCapacity: 8 * 1024 * 1024
        )
        let file = DriveFile(id: "pinned-test", name: "big.mp4", mimeType: "video/mp4", size: String(length))

        let headRange = try ByteRange(lower: 0, upper: 256 * 1024 - 1)
        let tailRange = try ByteRange(lower: length - 1024 * 1024, upper: length - 1)
        _ = try await source.read(account: "fixture", file: file, range: headRange)
        _ = try await source.read(account: "fixture", file: file, range: tailRange)

        // Read > 8 MiB of sequential body blocks to force body LRU eviction.
        var offset: Int64 = 256 * 1024
        for _ in 0..<4 {
            let block = try ByteRange(lower: offset, upper: offset + 4 * 1024 * 1024 - 1)
            _ = try await source.read(account: "fixture", file: file, range: block)
            offset += 4 * 1024 * 1024
        }
        let countBefore = ReadAheadProtocol.ranges.count
        _ = try await source.read(account: "fixture", file: file, range: headRange)
        _ = try await source.read(account: "fixture", file: file, range: tailRange)
        XCTAssertEqual(ReadAheadProtocol.ranges.count, countBefore, "Pinned container head and tail must not be evicted by sequential reads")
        let headCached = await source.isCached(account: "fixture", file: file, offset: 0, length: 256 * 1024)
        let tailCached = await source.isCached(account: "fixture", file: file, offset: length - 512 * 1024, length: 512 * 1024)
        XCTAssertTrue(headCached)
        XCTAssertTrue(tailCached)
        await source.clear()
    }

    func testLowDiskSpaceAndQuotaBoundsStopAheadCachingCleanly() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: 24 * 1024 * 1024, delay: 0.03)

        // Quota cap test: 10 MiB disk cache cap on 24 MiB file must not evict active ahead blocks or fail stream.
        let quotaSource = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir.appendingPathComponent("quota"),
            streamCacheCapacity: 10 * 1024 * 1024,
            minimumFreeDiskBytes: 0
        )
        let file = DriveFile(id: "bounded", name: "bounded.mkv", mimeType: "video/x-matroska", size: String(ReadAheadProtocol.length))
        let quotaStream = DriveMediaInputStream(
            source: quotaSource, account: "fixture", file: file,
            buffering: .playback, memoryWindowBytes: 8 * 1024 * 1024
        )
        quotaStream.open()
        _ = await Task.detached { var b: UInt8 = 0; return quotaStream.read(&b, maxLength: 1) }.value
        quotaStream.setReadAheadEnabled(true)
        let quotaDeadline = Date().addingTimeInterval(15)
        while (quotaStream.currentRun.bytes < 8 * 1024 * 1024 || quotaStream.isReadAheadActive), Date() < quotaDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(quotaStream.streamStatus, .open)
        XCTAssertNil(quotaStream.streamError)
        XCTAssertGreaterThanOrEqual(quotaStream.currentRun.bytes, 8 * 1024 * 1024)
        XCTAssertLessThanOrEqual(quotaStream.currentRun.bytes, 18 * 1024 * 1024)
        XCTAssertFalse(quotaStream.isReadAheadActive)
        let firstCached = await quotaSource.isCached(account: "fixture", file: file, offset: 0, length: 256 * 1024)
        let tailCached = await quotaSource.isCached(account: "fixture", file: file, offset: 20 * 1024 * 1024)
        XCTAssertTrue(firstCached, "Active front blocks must remain cached when quota is reached")
        XCTAssertFalse(tailCached, "Ahead caching must stop once disk quota is reached")

        // Advancing sequentially >= 16 MiB clears diskCacheConstrained so sliding ahead caching resumes.
        await Task.detached {
            var remaining = 17 * 1024 * 1024
            var scratch = [UInt8](repeating: 0, count: 1024 * 1024)
            while remaining > 0 {
                let n = quotaStream.read(&scratch, maxLength: min(scratch.count, remaining))
                guard n > 0 else { break }
                remaining -= n
            }
        }.value
        let resumedDeadline = Date().addingTimeInterval(15)
        while !quotaStream.isCurrentRunBufferedToEnd, Date() < resumedDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(quotaStream.isCurrentRunBufferedToEnd, "Advancing >= 16 MiB must clear quota constraint and buffer remaining tail")
        let tailAfterAdvance = await quotaSource.isCached(account: "fixture", file: file, offset: 20 * 1024 * 1024)
        XCTAssertTrue(tailAfterAdvance, "Tail blocks must cache once earlier blocks fall behind protectedFrom")
        quotaStream.close()
        await quotaSource.clear()

        // Low disk space test: reported free space below reserve stops disk caching cleanly.
        ReadAheadProtocol.reset(length: 24 * 1024 * 1024, delay: 0.03)
        let lowDiskSource = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir.appendingPathComponent("lowdisk"),
            streamCacheCapacity: 256 * 1024 * 1024,
            minimumFreeDiskBytes: 512 * 1024 * 1024,
            freeDiskSpaceProvider: { 100 * 1024 * 1024 }
        )
        let lowDiskStream = DriveMediaInputStream(
            source: lowDiskSource, account: "fixture", file: file,
            buffering: .playback, memoryWindowBytes: 8 * 1024 * 1024
        )
        lowDiskStream.open()
        _ = await Task.detached { var b: UInt8 = 0; return lowDiskStream.read(&b, maxLength: 1) }.value
        lowDiskStream.setReadAheadEnabled(true)
        let lowDiskDeadline = Date().addingTimeInterval(15)
        while (lowDiskStream.currentRun.bytes < 8 * 1024 * 1024 || lowDiskStream.isReadAheadActive), Date() < lowDiskDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(lowDiskStream.streamStatus, .open)
        XCTAssertNil(lowDiskStream.streamError)
        XCTAssertGreaterThanOrEqual(lowDiskStream.currentRun.bytes, 8 * 1024 * 1024)
        XCTAssertLessThanOrEqual(lowDiskStream.currentRun.bytes, 14 * 1024 * 1024)
        XCTAssertFalse(lowDiskStream.isReadAheadActive)
        lowDiskStream.close()
        await lowDiskSource.clear()
    }

    func testTransientReadAheadErrorBacksOffWithoutFailingStreamAndResumes() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let length: Int64 = 9 * 1024 * 1024
        var failSecondBlockRemaining = 1
        let lock = NSLock()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.install { request in
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: length)
            if range.lower == 256 * 1024 {
                let shouldFail = lock.withLock { () -> Bool in
                    if failSecondBlockRemaining > 0 { failSecondBlockRemaining -= 1; return true }
                    return false
                }
                if shouldFail { throw URLError(.networkConnectionLost) }
            }
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(length)"],
                    Data(repeating: UInt8(range.lower / 1024 % 251), count: Int(range.count)))
        }
        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            minimumFreeDiskBytes: 0
        )
        let file = DriveFile(id: "transient", name: "retry.mkv", mimeType: "video/x-matroska", size: String(length))
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file, buffering: .playback)
        stream.open()
        _ = await Task.detached { var b: UInt8 = 0; return stream.read(&b, maxLength: 1) }.value
        stream.setReadAheadEnabled(true)
        let deadline = Date().addingTimeInterval(15)
        while !stream.isCurrentRunBufferedToEnd, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(stream.isCurrentRunBufferedToEnd, "Read-ahead must recover from transient errors via backoff")
        XCTAssertEqual(stream.streamStatus, .open)
        XCTAssertNil(stream.streamError)
        stream.close()
        await source.clear()
    }

    func testPausedSeekRetargetsReadAheadWithoutReadingAndTeardownCancels() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: 96 * 1024 * 1024, delay: 0.03)
        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            minimumFreeDiskBytes: 0
        )
        let file = DriveFile(id: "retarget", name: "movie.mkv", mimeType: "video/x-matroska", size: String(ReadAheadProtocol.length))
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file, buffering: .playback)
        stream.open()
        _ = await Task.detached { var b: UInt8 = 0; return stream.read(&b, maxLength: 1) }.value
        stream.setReadAheadEnabled(true)

        // Seek without calling read(), simulating VLC seeking while paused.
        let seekTarget: Int64 = 72 * 1024 * 1024
        let sought = await Task.detached { stream.setProperty(NSNumber(value: seekTarget), forKey: .fileCurrentOffsetKey) }.value
        XCTAssertTrue(sought)
        let deadline = Date().addingTimeInterval(20)
        while stream.currentRun.bytes < 8 * 1024 * 1024, Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertGreaterThanOrEqual(stream.currentRun.bytes, 8 * 1024 * 1024, "Paused seek must retarget and resume read-ahead")
        stream.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        let stoppedCount = ReadAheadProtocol.ranges.count
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(ReadAheadProtocol.ranges.count, stoppedCount, "Closing stream must stop all read-ahead tasks")
        await source.clear()
    }

    func testBackwardSeekAfterDiskEvictionResyncsCoverageAndRebuffers() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: 28 * 1024 * 1024, delay: 0.01)

        // 10 MiB disk cap and 4 MiB RAM cap force earlier body blocks to be evicted once offset > 20.25 MiB (protectedFloor > 4.25 MiB).
        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 10 * 1024 * 1024,
            minimumFreeDiskBytes: 0,
            memoryCapacity: 4 * 1024 * 1024
        )
        let file = DriveFile(id: "evict-seek", name: "movie.mkv", mimeType: "video/x-matroska", size: String(ReadAheadProtocol.length))
        let stream = DriveMediaInputStream(
            source: source, account: "fixture", file: file,
            buffering: .playback, memoryWindowBytes: 4 * 1024 * 1024
        )
        stream.open()
        _ = await Task.detached { var b: UInt8 = 0; return stream.read(&b, maxLength: 1) }.value
        stream.setReadAheadEnabled(true)

        // Advance 22 MiB so protectedFloor (6 MiB) moves past [256 KiB, 4.25 MiB) and quota eviction removes it.
        await Task.detached {
            var remaining = 22 * 1024 * 1024
            var scratch = [UInt8](repeating: 0, count: 1024 * 1024)
            while remaining > 0 {
                let n = stream.read(&scratch, maxLength: min(scratch.count, remaining))
                guard n > 0 else { break }
                remaining -= n
            }
        }.value
        let tailDeadline = Date().addingTimeInterval(15)
        while !stream.isCurrentRunBufferedToEnd, Date() < tailDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(stream.isCurrentRunBufferedToEnd)
        let evictedBeforeSeek = await source.isCached(account: "fixture", file: file, offset: 2 * 1024 * 1024)
        XCTAssertFalse(evictedBeforeSeek, "Early body block should have been evicted under the 10 MiB disk cap")

        // Seek back into the evicted region without calling read(); syncCachedCoverage must clear stale coverage and re-buffer.
        let seekTarget: Int64 = 2 * 1024 * 1024
        let sought = await Task.detached { stream.setProperty(NSNumber(value: seekTarget), forKey: .fileCurrentOffsetKey) }.value
        XCTAssertTrue(sought)
        let rebufferDeadline = Date().addingTimeInterval(15)
        while Date() < rebufferDeadline {
            if await source.isCached(account: "fixture", file: file, offset: seekTarget) { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let recached = await source.isCached(account: "fixture", file: file, offset: seekTarget)
        XCTAssertTrue(recached, "Backward seek into evicted range must clear stale cachedCoverage and re-buffer")
        XCTAssertGreaterThanOrEqual(stream.currentRun.bytes, 2 * 1024 * 1024)
        stream.close()
        await source.clear()
    }

    func testScheduleReadAheadHydratesPrefetchedFromDiskCacheWithinMemoryWindow() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let length: Int64 = 12 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: length, delay: 0.01)

        let warmSource = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 64 * 1024 * 1024,
            minimumFreeDiskBytes: 0
        )
        let file = DriveFile(id: "hydrate-test", name: "movie.mkv", mimeType: "video/x-matroska", size: String(length))
        let warmStream = DriveMediaInputStream(source: warmSource, account: "fixture", file: file, buffering: .playback)
        warmStream.open()
        _ = await Task.detached { var b: UInt8 = 0; return warmStream.read(&b, maxLength: 1) }.value
        warmStream.setReadAheadEnabled(true)
        let warmDeadline = Date().addingTimeInterval(15)
        while !warmStream.isCurrentRunBufferedToEnd, Date() < warmDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(warmStream.isCurrentRunBufferedToEnd)
        warmStream.close()

        // Reopen with a failing network client so only disk cache (and hydrated prefetched RAM) can satisfy reads.
        let offlineConfig = URLSessionConfiguration.ephemeral
        offlineConfig.protocolClasses = [FailingProtocol.self]
        let reopenedSource = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: offlineConfig)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 64 * 1024 * 1024,
            minimumFreeDiskBytes: 0
        )
        let stream = DriveMediaInputStream(
            source: reopenedSource, account: "fixture", file: file,
            buffering: .playback, memoryWindowBytes: 8 * 1024 * 1024
        )
        stream.open()
        // Wait for open()'s initial syncCachedCoverage to populate cachedCoverage from StreamDiskCache.
        let syncDeadline = Date().addingTimeInterval(5)
        while stream.cachedByteCount < length, Date() < syncDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(stream.cachedByteCount, length)
        _ = await Task.detached { var b: UInt8 = 0; return stream.read(&b, maxLength: 1) }.value
        stream.setReadAheadEnabled(true)
        // Wait for read-ahead hydration of the 8 MiB memory window into `prefetched` to settle.
        try await Task.sleep(nanoseconds: 150_000_000)
        let hydrateDeadline = Date().addingTimeInterval(5)
        while stream.isReadAheadActive, Date() < hydrateDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Now wipe MediaDataSource RAM and disk cache completely; reads inside memoryWindowBytes must still succeed from `prefetched`.
        await reopenedSource.clear()
        let hydratedRead = await Task.detached { () -> (Int, UInt8) in
            // Advance sequentially past the 256 KiB first buffer into the 4 MiB prefetched block without seeking (which clears prefetched).
            var scratch = [UInt8](repeating: 0, count: 256 * 1024)
            let rest = stream.read(&scratch, maxLength: 256 * 1024 - 1)
            guard rest == 256 * 1024 - 1 else { return (-1, 0) }
            var nextByte: UInt8 = 0
            let n = stream.read(&nextByte, maxLength: 1)
            return (n, nextByte)
        }.value
        XCTAssertEqual(hydratedRead.0, 1, "Blocks inside memoryWindowBytes must be hydrated from StreamDiskCache into prefetched")
        XCTAssertEqual(hydratedRead.1, UInt8((256 * 1024) / 1024 % 251))
        XCTAssertEqual(stream.downloadedBytes, 0, "Local disk cache hits must not increment downloadedBytes")
        stream.close()
    }

    func testSubrangeAssemblyDeduplicatesRAMCacheAndCountsOnlyNetworkBytes() async throws {
        let length: Int64 = 16 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: length, delay: 0)

        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            memoryCapacity: 16 * 1024 * 1024
        )
        let file = DriveFile(id: "ram-dedup", name: "movie.mkv", mimeType: "video/x-matroska", size: String(length))

        // Cache a 1 MiB scrub subrange strictly inside the 4 MiB playback block [256 KiB, 4.25 MiB).
        let scrubRange = try ByteRange(lower: 1024 * 1024, upper: 2 * 1024 * 1024 - 1)
        let scrubResult = try await source.readWithOutcome(account: "fixture", file: file, range: scrubRange)
        XCTAssertEqual(scrubResult.networkBytes, 1024 * 1024)
        let usageAfterScrub = await source.usage()
        XCTAssertEqual(usageAfterScrub, 1024 * 1024)

        // Reading the enclosing 4 MiB playback block must fetch only the 3 MiB missing gaps and evict subsumed RAM sub-blocks.
        let fullBlock = try ByteRange(lower: 256 * 1024, upper: 256 * 1024 + 4 * 1024 * 1024 - 1)
        let assembled = try await source.readWithOutcome(account: "fixture", file: file, range: fullBlock)
        XCTAssertEqual(assembled.data.count, 4 * 1024 * 1024)
        XCTAssertEqual(assembled.networkBytes, 3 * 1024 * 1024)
        let usageAfterAssembly = await source.usage()
        XCTAssertEqual(usageAfterAssembly, 4 * 1024 * 1024, "Assembling a 4 MiB block must evict subsumed sub-range RAM keys")

        // A second stream reading the already-cached 4 MiB block must record zero downloadedBytes.
        let stream = DriveMediaInputStream(source: source, account: "fixture", file: file, buffering: .playback)
        stream.open()
        let readCount = await Task.detached { () -> Int in
            XCTAssertTrue(stream.setProperty(NSNumber(value: 256 * 1024), forKey: .fileCurrentOffsetKey))
            var buf = [UInt8](repeating: 0, count: 1024)
            return stream.read(&buf, maxLength: buf.count)
        }.value
        XCTAssertEqual(readCount, 1024)
        XCTAssertEqual(stream.downloadedBytes, 0, "RAM cache hits must not inflate downloadedBytes")
        stream.close()
        await source.clear()
    }

    func testOnDemandScrubReadDoesNotEvictMainPlaybackDiskCache() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let length: Int64 = 32 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: length, delay: 0)

        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 10 * 1024 * 1024,
            minimumFreeDiskBytes: 0,
            memoryCapacity: 4 * 1024 * 1024
        )
        let file = DriveFile(id: "scrub-protect", name: "movie.mkv", mimeType: "video/x-matroska", size: String(length))

        // Main playback stream caches [0, 256 KiB), [256 KiB, 4.25 MiB), and [4.25 MiB, 8.25 MiB) (8.25 MiB total on disk).
        let playback = DriveMediaInputStream(source: source, account: "fixture", file: file, buffering: .playback, memoryWindowBytes: 8 * 1024 * 1024)
        playback.open()
        _ = await Task.detached { var b: UInt8 = 0; return playback.read(&b, maxLength: 1) }.value
        playback.setReadAheadEnabled(true)
        let deadline = Date().addingTimeInterval(15)
        while (playback.currentRun.bytes < 8 * 1024 * 1024 || playback.isReadAheadActive), Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let midCachedBefore = await source.isCached(account: "fixture", file: file, offset: 2 * 1024 * 1024)
        let nextCachedBefore = await source.isCached(account: "fixture", file: file, offset: 6 * 1024 * 1024)
        XCTAssertTrue(midCachedBefore)
        XCTAssertTrue(nextCachedBefore)

        // Scrub preview (.onDemand) jumps far ahead (> 16 MiB) and reads multiple 1 MiB blocks exceeding the 10 MiB disk cap.
        let scrub = DriveMediaInputStream(source: source, account: "fixture", file: file, buffering: .onDemand)
        scrub.open()
        await Task.detached {
            var b: UInt8 = 0
            for pos: Int64 in [24 * 1024 * 1024, 26 * 1024 * 1024, 28 * 1024 * 1024] {
                XCTAssertTrue(scrub.setProperty(NSNumber(value: pos), forKey: .fileCurrentOffsetKey))
                XCTAssertEqual(scrub.read(&b, maxLength: 1), 1)
            }
        }.value
        scrub.close()

        // Main playback's active segments on disk must NOT have been evicted by .onDemand scrub reads.
        let midCachedAfter = await source.isCached(account: "fixture", file: file, offset: 2 * 1024 * 1024)
        let nextCachedAfter = await source.isCached(account: "fixture", file: file, offset: 6 * 1024 * 1024)
        XCTAssertTrue(midCachedAfter, ".onDemand scrub reads must not evict main playback disk cache")
        XCTAssertTrue(nextCachedAfter, ".onDemand scrub reads must not evict main playback disk cache")
        playback.close()
        await source.clear()
    }

    func testMediaDataSourceInvalidateRemovesRAMAndDiskForTargetFileOnly() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let length: Int64 = 6 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadAheadProtocol.self]
        ReadAheadProtocol.reset(length: length, delay: 0)

        let source = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 64 * 1024 * 1024,
            minimumFreeDiskBytes: 0
        )
        let fileA = DriveFile(id: "delete-a", name: "a.mkv", mimeType: "video/x-matroska", size: String(length), modifiedTime: "v1")
        let fileB = DriveFile(id: "keep-b", name: "b.mkv", mimeType: "video/x-matroska", size: String(length), modifiedTime: "v1")

        let head = try ByteRange(lower: 0, upper: 256 * 1024 - 1)
        let body = try ByteRange(lower: 256 * 1024, upper: 256 * 1024 + 1024 * 1024 - 1)
        _ = try await source.read(account: "acc", file: fileA, range: head)
        _ = try await source.read(account: "acc", file: fileA, range: body)
        _ = try await source.read(account: "acc", file: fileB, range: head)
        _ = try await source.read(account: "acc", file: fileB, range: body)

        await source.invalidate(account: "acc", fileID: fileA.id)

        let aHeadCached = await source.isCached(account: "acc", file: fileA, offset: 0)
        let aBodyCached = await source.isCached(account: "acc", file: fileA, offset: 512 * 1024)
        let bHeadCached = await source.isCached(account: "acc", file: fileB, offset: 0)
        let bBodyCached = await source.isCached(account: "acc", file: fileB, offset: 512 * 1024)
        XCTAssertFalse(aHeadCached)
        XCTAssertFalse(aBodyCached)
        XCTAssertTrue(bHeadCached)
        XCTAssertTrue(bBodyCached)

        // Verify disk segments for fileA are also removed across a fresh MediaDataSource instance.
        let reopened = MediaDataSource(
            drive: DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration)),
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 64 * 1024 * 1024,
            minimumFreeDiskBytes: 0
        )
        let aReopenedCached = await reopened.isCached(account: "acc", file: fileA, offset: 512 * 1024)
        let bReopenedCached = await reopened.isCached(account: "acc", file: fileB, offset: 512 * 1024)
        XCTAssertFalse(aReopenedCached)
        XCTAssertTrue(bReopenedCached)
        await reopened.clear()
    }
}

private final class FailingProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() { }
}

private final class ReadAheadProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var storedLength: Int64 = 96 * 1024 * 1024
    private static var storedDelay: TimeInterval = 0.03
    private static var storedRanges: [ByteRange] = []
    private static var active = 0
    private static var storedPeak = 0
    private var delivery: DispatchWorkItem?
    private var counted = false
    static var length: Int64 { lock.lock(); defer { lock.unlock() }; return storedLength }
    static var ranges: [ByteRange] { lock.lock(); defer { lock.unlock() }; return storedRanges }
    static var peak: Int { lock.lock(); defer { lock.unlock() }; return storedPeak }
    static func reset(length: Int64 = 96 * 1024 * 1024, delay: TimeInterval = 0.03) {
        lock.lock(); storedLength = length; storedDelay = delay; storedRanges = []; active = 0; storedPeak = 0; lock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let length = Self.storedLength, delay = Self.storedDelay; Self.lock.unlock()
        do {
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: length)
            Self.lock.lock(); Self.storedRanges.append(range); Self.active += 1
            Self.storedPeak = max(Self.storedPeak, Self.active); counted = true; Self.lock.unlock()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let response = HTTPURLResponse(url: self.request.url!, statusCode: 206, httpVersion: nil,
                    headerFields: ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(length)"])!
                self.finishCount()
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data(repeating: UInt8(range.lower / 1024 % 251), count: Int(range.count)))
                self.client?.urlProtocolDidFinishLoading(self)
            }
            delivery = work; DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: work)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    private func finishCount() {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if counted { counted = false; Self.active -= 1 }
    }
    override func stopLoading() { delivery?.cancel(); finishCount() }
}

private struct DelayedStreamTokens: AccessTokenProvider {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String {
        try await Task.sleep(nanoseconds: 10_000_000_000)
        return "unused"
    }
}

final class BufferedPlaybackMarkTests: XCTestCase {
    /// 80 MB over 300 s: 1 MB is 3.75 s.
    private let duration = 300.0, size: Int64 = 80_000_000
    private let start = Date(timeIntervalSince1970: 0)
    private func end(_ mark: inout BufferedPlaybackMark, run: Int, mb: Double, at position: Double, after seconds: TimeInterval,
                     toEnd: Bool = false) -> Double? {
        mark.end(run: (run, Int64(mb * 1_000_000)), bufferedToEnd: toEnd, position: position, duration: duration,
                 byteCount: size, now: start.addingTimeInterval(seconds))
    }

    func testSkipsInsideTheBufferKeepTheMarkAndItKeepsGrowing() throws {
        var mark = BufferedPlaybackMark()
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 1, mb: 8, at: 0, after: 0)), 30, accuracy: 0.01)
        // Repeated +15 s taps inside the buffer, each served from what VLC already read.
        mark.seeked(to: 20, at: start.addingTimeInterval(1))
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 1, mb: 8, at: 20, after: 1.5)), 30, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 1, mb: 12, at: 20.5, after: 2)), 45, accuracy: 0.01)
        mark.seeked(to: 35.5, at: start.addingTimeInterval(2.2))
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 1, mb: 16, at: 35.5, after: 2.5)), 60, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 1, mb: 20, at: 39, after: 6)), 75, accuracy: 0.01)
    }

    func testSkipPastTheBufferStartsAgainWhereTheReaderMoves() throws {
        var mark = BufferedPlaybackMark()
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 1, mb: 8, at: 0, after: 0)), 30, accuracy: 0.01)
        mark.seeked(to: 120, at: start.addingTimeInterval(1))
        XCTAssertNil(end(&mark, run: 1, mb: 8, at: 120, after: 1.5), "Nothing is buffered there yet")
        // The new run begins at the skip target, however long VLC took to move the reader.
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 2, mb: 4, at: 120, after: 2)), 135, accuracy: 0.01)
        XCTAssertNil(mark.secondsSinceSeek(now: start.addingTimeInterval(2)))
    }

    func testReaderJumpWithoutSkipAnchorsAtPlaybackAndCachedEndReachesDuration() throws {
        var mark = BufferedPlaybackMark()
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 1, mb: 8, at: 0, after: 0)), 30, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 2, mb: 2, at: 10, after: 1)), 17.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(end(&mark, run: 2, mb: 2, at: 11, after: 2, toEnd: true)), duration)
        mark.reset()
        XCTAssertNil(end(&mark, run: 2, mb: 0, at: 12, after: 3))
    }
}

import XCTest
import AVFoundation
import CoreGraphics
#if os(macOS)
import AppKit
@testable import maxuseMac
#else
import UIKit
@testable import maxuse
#endif

@MainActor final class ScrubPreviewTests: XCTestCase {
    func testLocalMP4UsesFastPathAcrossSparseKeyframes() async throws {
        // LightJourney.mp4 has keyframes only at 0s and ~10.4s across 12s; seeking to 9s must be fast and distinct.
        let url = try XCTUnwrap(DemoLibrary.videoURL)
        let preview = VLCScrubPreview()
        defer { preview.stop() }
        preview.prepare(url: url, duration: 12)

        let one = try await captureFrame(preview, at: 1)
        let five = try await captureFrame(preview, at: 5)
        let nine = try await captureFrame(preview, at: 9)
        XCTAssertNotEqual(one, five)
        XCTAssertNotEqual(five, nine)
        XCTAssertNotEqual(one, nine)
    }

    func testLocalMKVFallsBackToPersistentVLCSession() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mkv"))
        let preview = VLCScrubPreview()
        defer { preview.stop() }
        preview.prepare(url: fixture, duration: 6)

        let one = try await captureFrame(preview, at: 1)
        let four = try await captureFrame(preview, at: 4)
        let two = try await captureFrame(preview, at: 2)
        XCTAssertNotEqual(one, four)
        XCTAssertNotEqual(four, two)
    }

    func testOfflineCachedMediaURLWorksThroughAVFastPathWithSymlink() async throws {
        let sourceURL = try XCTUnwrap(DemoLibrary.videoURL)
        let mediaData = try Data(contentsOf: sourceURL)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ScrubOffline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dotMedia = dir.appendingPathComponent("cached.media")
        try mediaData.write(to: dotMedia)

        let preview = VLCScrubPreview()
        defer { preview.stop() }
        preview.prepare(url: dotMedia, duration: 12, fileExtension: "mp4")

        let two = try await captureFrame(preview, at: 2)
        let eight = try await captureFrame(preview, at: 8)
        XCTAssertNotEqual(two, eight)
    }

    func testLongVideoDriveStreamFastSeekReusesSessionAndCancelsStaleTargets() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ScrubLong-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let longMP4 = tempDir.appendingPathComponent("long.mp4")
        try await Self.writeMultiKeyframeMP4(to: longMP4, durationSeconds: 90)
        let bytes = try Data(contentsOf: longMP4)

        ScrubFixtureProtocol.install(bytes, delayFirstUncached: 0)
        defer { ScrubFixtureProtocol.install(Data()) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrubFixtureProtocol.self]
        let drive = DriveClient(tokens: ScrubFixtureTokens(), session: URLSession(configuration: config))
        let source = MediaDataSource(drive: drive)
        let file = DriveFile(id: "long-scrub", name: "long.mp4", mimeType: "video/mp4", size: String(bytes.count))

        let preview = VLCScrubPreview()
        defer { preview.stop(); Task { await source.clear() } }
        preview.prepare(duration: 90, fileExtension: "mp4") {
            DriveMediaInputStream(source: source, account: "fixture", file: file)
        }

        // Exercises duration > 60s fastSeek path + persistent DCVideoScrubSession reuse forward & backward.
        let t10 = try await captureFrame(preview, at: 10)
        let t45 = try await captureFrame(preview, at: 45)
        let t80 = try await captureFrame(preview, at: 80)
        let t25 = try await captureFrame(preview, at: 25)
        XCTAssertNotEqual(t10, t45)
        XCTAssertNotEqual(t45, t80)
        XCTAssertNotEqual(t25, t80)
        XCTAssertNotEqual(t10, t25)
    }

    func testSlowStaleDriveSeekIsCancelledWhenUserMovesToNewTarget() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let bytes = try Data(contentsOf: fixture)
        // First request hangs 3.5s, subsequent requests resolve fast -> moving target must cancel stale read quickly.
        ScrubFixtureProtocol.install(bytes, delayFirstUncached: 3.5)
        defer { ScrubFixtureProtocol.install(Data()) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrubFixtureProtocol.self]
        let drive = DriveClient(tokens: ScrubFixtureTokens(), session: URLSession(configuration: config))
        let source = MediaDataSource(drive: drive)
        let file = DriveFile(id: "stale-cancel", name: "probe.mp4", mimeType: "video/mp4", size: String(bytes.count))

        let preview = VLCScrubPreview()
        defer { preview.stop(); Task { await source.clear() } }
        preview.prepare(duration: 6) {
            DriveMediaInputStream(source: source, account: "fixture", file: file)
        }

        preview.show(1)
        // Wait until first capture has started and is blocked in the 3.5s delayed Drive read.
        try await waitUntil { preview.probeSeekCount == 1 }
        let start = Date()
        preview.show(4)
        try await waitUntil(timeout: 3.0) { preview.hasFrame && !preview.isLoading }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(preview.failed)
        XCTAssertLessThan(elapsed, 2.5, "New target must cancel stale slow Drive read instead of waiting 3.5s+")
    }

    func testContinuousDragStillCancelsStaleSlowDriveSeek() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let bytes = try Data(contentsOf: fixture)
        ScrubFixtureProtocol.install(bytes, delayFirstUncached: 3.5)
        defer { ScrubFixtureProtocol.install(Data()) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrubFixtureProtocol.self]
        let drive = DriveClient(tokens: ScrubFixtureTokens(), session: URLSession(configuration: config))
        let source = MediaDataSource(drive: drive)
        let file = DriveFile(id: "continuous-drag-cancel", name: "probe.mp4", mimeType: "video/mp4", size: String(bytes.count))

        let preview = VLCScrubPreview()
        defer { preview.stop(); Task { await source.clear() } }
        preview.prepare(duration: 6) {
            DriveMediaInputStream(source: source, account: "fixture", file: file)
        }

        preview.show(1)
        try await waitUntil { preview.probeSeekCount == 1 }

        let dragStart = Date()
        let steps: [Double] = [2.0, 2.5, 3.0, 3.5, 4.0, 4.5, 5.0, 2.5, 3.0, 3.5, 4.0, 4.5, 5.0, 2.5, 3.0, 3.5, 4.0, 4.5]
        for step in steps {
            try await Task.sleep(nanoseconds: 50_000_000)
            preview.show(step)
        }
        // 18 * 50ms = ~900ms drag exceeds the 450ms Drive stale-cancel grace; staleCancelTask must already have fired.
        XCTAssertGreaterThanOrEqual(preview.probeSeekCount, 2, "Continuous 50ms drag updates must not continuously reset staleCancelTask")
        try await waitUntil(timeout: 3.0) { preview.hasFrame && !preview.isLoading }
        let totalElapsed = Date().timeIntervalSince(dragStart)
        XCTAssertFalse(preview.failed)
        XCTAssertLessThan(totalElapsed, 2.5, "Must recover well before the 3.5s stalled request finishes")
    }

    func testOfflineMediaCacheUpgradeFromMakeStreamMakesZeroNetworkReads() async throws {
        let sourceURL = try XCTUnwrap(DemoLibrary.videoURL)
        let bytes = try Data(contentsOf: sourceURL)
        let file = DriveFile(
            id: "offline-scrub",
            name: "LightJourney.mp4",
            mimeType: "video/mp4",
            size: String(bytes.count),
            modifiedTime: "v1"
        )
        ScrubFixtureProtocol.install(bytes, file: file)
        defer { ScrubFixtureProtocol.install(Data()) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrubFixtureProtocol.self]
        let drive = DriveClient(tokens: ScrubFixtureTokens(), session: URLSession(configuration: config))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OfflineScrub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = OfflineMediaCache(directory: dir)
        try await cache.download(account: "acc", file: file, drive: drive) { _ in }

        // Fail any subsequent network access.
        ScrubFixtureProtocol.install(Data(), failAllRequests: true)
        let source = MediaDataSource(drive: drive, offline: cache)
        let preview = VLCScrubPreview()
        defer { preview.stop(); Task { await source.clear() } }
        preview.prepare(duration: 12, fileExtension: "mp4") {
            DriveMediaInputStream(source: source, account: "acc", file: file)
        }

        let two = try await captureFrame(preview, at: 2)
        let eight = try await captureFrame(preview, at: 8)
        XCTAssertNotEqual(two, eight)
    }

    func testCancellingFirstScrubBeforeOfflineURLResolvesStillUpgradesNextScrub() async throws {
        let sourceURL = try XCTUnwrap(DemoLibrary.videoURL)
        let bytes = try Data(contentsOf: sourceURL)
        let file = DriveFile(
            id: "offline-scrub-cancel",
            name: "LightJourney.mp4",
            mimeType: "video/mp4",
            size: String(bytes.count),
            modifiedTime: "v1"
        )
        ScrubFixtureProtocol.install(bytes, file: file)
        defer { ScrubFixtureProtocol.install(Data()) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrubFixtureProtocol.self]
        let drive = DriveClient(tokens: ScrubFixtureTokens(), session: URLSession(configuration: config))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OfflineScrubCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = OfflineMediaCache(directory: dir)
        try await cache.download(account: "acc", file: file, drive: drive) { _ in }

        ScrubFixtureProtocol.install(Data(), failAllRequests: true)
        let source = MediaDataSource(drive: drive, offline: cache)
        let preview = VLCScrubPreview()
        defer { preview.stop(); Task { await source.clear() } }
        preview.prepare(duration: 12, fileExtension: "mp4") {
            DriveMediaInputStream(source: source, account: "acc", file: file)
        }

        // Start a scrub and cancel immediately right as capture begins so cachedMediaURL() is interrupted.
        preview.show(2)
        try await Task.sleep(nanoseconds: 95_000_000)
        preview.cancelPending()

        // Subsequent scrubs must still re-check cachedMediaURL() and succeed offline via the AV fast path.
        let two = try await captureFrame(preview, at: 2)
        let eight = try await captureFrame(preview, at: 8)
        XCTAssertNotEqual(two, eight)
    }

    func testTailMoovMP4ThroughPersistentVLCSession() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe-tail", withExtension: "mp4"))
        let bytes = try Data(contentsOf: fixture)
        let file = DriveFile(id: "tail-moov", name: "probe-tail.mp4", mimeType: "video/mp4", size: String(bytes.count))
        ScrubFixtureProtocol.install(bytes, file: file)
        defer { ScrubFixtureProtocol.install(Data()) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrubFixtureProtocol.self]
        let drive = DriveClient(tokens: ScrubFixtureTokens(), session: URLSession(configuration: config))
        let source = MediaDataSource(drive: drive)

        let preview = VLCScrubPreview()
        defer { preview.stop(); Task { await source.clear() } }
        preview.prepare(duration: 6) {
            DriveMediaInputStream(source: source, account: "fixture", file: file)
        }

        let one = try await captureFrame(preview, at: 1)
        let four = try await captureFrame(preview, at: 4)
        let two = try await captureFrame(preview, at: 2)
        XCTAssertNotEqual(one, four)
        XCTAssertNotEqual(four, two)
    }

    func testLongVideoShowsOneFramePerThirtySecondSegment() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ScrubSegments-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("long.mp4")
        try await Self.writeMultiKeyframeMP4(to: url, durationSeconds: 90)
        let preview = VLCScrubPreview()
        defer { preview.stop() }
        preview.prepare(url: url, duration: 7200)

        _ = try await captureFrame(preview, at: 1.0)
        let seeksAfterFirst = preview.probeSeekCount
        _ = try await captureFrame(preview, at: 29.5)
        XCTAssertEqual(preview.probeSeekCount, seeksAfterFirst, "Positions in one 30 s segment share its frame")
        _ = try await captureFrame(preview, at: 31)
        XCTAssertEqual(preview.probeSeekCount, seeksAfterFirst + 1)
        _ = try await captureFrame(preview, at: 59.9)
        XCTAssertEqual(preview.probeSeekCount, seeksAfterFirst + 1)
        XCTAssertEqual(VLCScrubPreview.segmentLength(duration: 7200), 30)
        XCTAssertEqual(VLCScrubPreview.segmentLength(duration: 2700), 30)
        XCTAssertEqual(VLCScrubPreview.segmentLength(duration: 60), 6, "A one-minute clip keeps ten frames")
    }

    func testLoopbackURLThroughPersistentVLCSession() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let bytes = try Data(contentsOf: fixture)
        let file = DriveFile(id: "loopback-scrub", name: "probe.mp4", mimeType: "video/mp4", size: String(bytes.count))
        ScrubFixtureProtocol.install(bytes, file: file)
        defer { ScrubFixtureProtocol.install(Data()) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrubFixtureProtocol.self]
        let drive = DriveClient(tokens: ScrubFixtureTokens(), session: URLSession(configuration: config))
        let source = MediaDataSource(drive: drive)
        let server = LoopbackMediaServer(source: source, account: "fixture")
        try await server.start()
        let url = try await server.register(file)

        let preview = VLCScrubPreview()
        defer { preview.stop(); Task { await server.stop(); await source.clear() } }
        preview.prepare(url: url, duration: 6)

        let one = try await captureFrame(preview, at: 1)
        let four = try await captureFrame(preview, at: 4)
        XCTAssertNotEqual(one, four)
    }

    private func captureFrame(_ preview: VLCScrubPreview, at seconds: Double, line: UInt = #line) async throws -> Data {
        preview.show(seconds)
        try await waitUntil(timeout: 8.0, line: line) { preview.hasFrame && !preview.isLoading }
        XCTAssertFalse(preview.failed, line: line)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("scrub-\(UUID().uuidString).jpg").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        preview.probeSnapshot(to: path)
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    private func waitUntil(timeout: TimeInterval = 10, line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            if Date() > deadline {
                XCTFail("Timed out waiting for scrub preview", line: line)
                throw CinemaError.invalidResponse
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// Generates a 90s 320x180 H.264 MP4 (1 fps, keyframe every 5s, distinct color per segment) in ~0.2s.
    private static func writeMultiKeyframeMP4(to url: URL, durationSeconds: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 180,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: 5,
                AVVideoAverageBitRateKey: 180_000
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let space = CGColorSpaceCreateDeviceRGB()
        for sec in 0..<durationSeconds {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var maybeBuffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &maybeBuffer)
            guard let buffer = maybeBuffer else { throw CinemaError.invalidResponse }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer),
               let ctx = CGContext(data: base, width: 320, height: 180, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                let r = CGFloat((sec * 29) % 255) / 255.0
                let g = CGFloat((sec * 73 + 60) % 255) / 255.0
                let b = CGFloat((sec * 131 + 120) % 255) / 255.0
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
                let barX = CGFloat((sec * 17) % 260)
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                ctx.fill(CGRect(x: barX, y: 50, width: 40, height: 80))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(sec), timescale: 1))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }
}

private struct ScrubFixtureTokens: AccessTokenProvider {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String { "scrub-token" }
}

private final class ScrubFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var bytes = Data()
    private static var metadata: DriveFile?
    private static var firstDelay: TimeInterval = 0
    private static var requestIndex = 0
    private static var failAll = false
    private var delivery: DispatchWorkItem?

    static func install(_ data: Data, file: DriveFile? = nil, delayFirstUncached: TimeInterval = 0, failAllRequests: Bool = false) {
        lock.lock()
        bytes = data
        metadata = file
        firstDelay = delayFirstUncached
        requestIndex = 0
        failAll = failAllRequests
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "www.googleapis.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let data = Self.bytes
        let file = Self.metadata
        let idx = Self.requestIndex
        Self.requestIndex += 1
        let delay = (idx == 0) ? Self.firstDelay : 0
        let shouldFail = Self.failAll
        Self.lock.unlock()

        if shouldFail {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }

        let work = DispatchWorkItem { [weak self] in self?.respond(data, file: file) }
        delivery = work
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func respond(_ data: Data, file: DriveFile?) {
        do {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer scrub-token" else { throw CinemaError.notSignedIn }
            guard let rangeHeader = request.value(forHTTPHeaderField: "Range") else {
                let payload = try JSONEncoder().encode(file)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": String(payload.count)])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: payload)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let range = try ByteRange.parse(rangeHeader, length: Int64(data.count))
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Range": "bytes \(range.lower)-\(range.upper)/\(data.count)",
                    "Content-Length": String(range.count)
                ]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data.subdata(in: Int(range.lower)..<Int(range.upper + 1)))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        delivery?.cancel()
        delivery = nil
    }
}

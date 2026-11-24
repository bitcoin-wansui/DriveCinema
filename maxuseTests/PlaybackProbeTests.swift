import XCTest
#if os(macOS)
import AppKit
@testable import maxuseMac
#else
import UIKit
@testable import maxuse
#endif

@MainActor final class PlaybackProbeTests: XCTestCase {
    func testMP4ThroughDirectDriveStream() async throws { try await verifyDirectPlayback("mp4") }
    func testMKVThroughDirectDriveStream() async throws { try await verifyDirectPlayback("mkv") }
    func testMP4WithTailMetadataThroughDirectDriveStream() async throws { try await verifyDirectPlayback("mp4", resource: "probe-tail") }

    private func verifyDirectPlayback(_ ext: String, resource: String = "probe") async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: resource, withExtension: ext))
        let data = try Data(contentsOf: fixture)
        PlaybackFixtureProtocol.install(data)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackFixtureProtocol.self]
        let drive = DriveClient(tokens: PlaybackFixtureTokens(), session: URLSession(configuration: configuration))
        let source = MediaDataSource(drive: drive)
        let file = DriveFile(id: "fixture", name: resource + "." + ext, mimeType: "video/" + ext, size: String(data.count))
        try await PlaybackReadProbe.verify(source: source, account: "fixture-account", file: file)
        let stream = DriveMediaInputStream(source: source, account: "fixture-account", file: file)
        let engine = VLCPlaybackEngine()
        let window = try show(CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180)))
        #if os(macOS)
        engine.attach(try XCTUnwrap(window.contentView as? CinemaVideoView))
        #else
        engine.attach(try XCTUnwrap(window.rootViewController?.view))
        #endif
        defer { engine.stop(); hide(window); Task { await source.clear() } }
        engine.open(stream, resume: 0)
        try await wait(engine) { engine.state == .playing && engine.videoSize.width > 0 && engine.duration > 0 }
        XCTAssertNil(stream.streamError)
        XCTAssertGreaterThan(PlaybackFixtureProtocol.readCount, 0)
        XCTAssertFalse(stream.diagnosticSummary.contains("交给 VLC：0 "))
        XCTAssertGreaterThan(stream.downloadedBytes, 0)
        try await wait(engine) { engine.downloadRate != nil }
        // The fixture fits in the first reads, so the downloaded-ahead mark reaches the end.
        try await wait(engine) { (engine.bufferedPosition ?? 0) >= engine.duration - 0.5 }
        if ext == "mkv" {
            try await wait(engine) { engine.audioTracks.filter { $0.id != -1 }.count >= 2 && engine.subtitleTracks.contains { $0.id != -1 } }
        }
        engine.setRate(2)
        XCTAssertEqual(engine.rate, 2)
        XCTAssertEqual(engine.probeRate, 2, accuracy: 0.05)
        engine.setRate(1)
        XCTAssertEqual(engine.rate, 1)
        XCTAssertEqual(engine.probeRate, 1, accuracy: 0.05)
        engine.seek(to: 3)
        try await wait(engine) { abs(engine.probeActualPosition - 3) < 0.8 && engine.probeIsPlaying }
        engine.pause(); engine.seek(to: 1)
        XCTAssertEqual(engine.state, .paused)
        engine.toggle()
        try await wait(engine) { abs(engine.probeActualPosition - 1) < 0.8 && engine.probeIsPlaying }
    }

    func testMP4ThroughAuthorizedRangeAndLoopback() async throws { try await verifyLoopbackPlayback("mp4") }
    func testMKVThroughAuthorizedRangeAndLoopback() async throws { try await verifyLoopbackPlayback("mkv") }

    private func verifyLoopbackPlayback(_ ext: String) async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: ext))
        let data = try Data(contentsOf: fixture)
        PlaybackFixtureProtocol.install(data)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackFixtureProtocol.self]
        let drive = DriveClient(tokens: PlaybackFixtureTokens(), session: URLSession(configuration: configuration))
        let source = MediaDataSource(drive: drive)
        let server = LoopbackMediaServer(source: source, account: "fixture-account")
        let file = DriveFile(id: "fixture", name: "probe." + ext, mimeType: "video/" + ext, size: String(data.count))
        try await PlaybackReadProbe.verify(source: source, account: "fixture-account", file: file)
        try await server.start()
        let url = try await server.register(file)
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface)
        engine.attach(surface)
        defer {
            engine.stop(); hide(window)
            Task { await server.stop(); await source.clear() }
        }
        engine.stop(); engine.open(url, resume: 0)
        try await wait(engine) { engine.state == .playing && engine.videoSize.width > 0 && engine.duration > 0 }
        XCTAssertTrue(engine.probeHasDrawable)
        XCTAssertGreaterThan(PlaybackFixtureProtocol.readCount, 0)
        if ext == "mkv" {
            try await wait(engine) { engine.audioTracks.filter { $0.id != -1 }.count >= 2 && engine.subtitleTracks.contains { $0.id != -1 } }
        }
        engine.setRate(2)
        XCTAssertEqual(engine.rate, 2)
        XCTAssertEqual(engine.probeRate, 2, accuracy: 0.05)
        engine.setRate(1)
        XCTAssertEqual(engine.rate, 1)
        XCTAssertEqual(engine.probeRate, 1, accuracy: 0.05)
        engine.seek(to: 3)
        try await wait(engine) { abs(engine.probeActualPosition - 3) < 0.8 && engine.probeIsPlaying }
        let failure = await server.lastError
        XCTAssertNil(failure)
    }

    func testAttachedSurfaceSurvivesStopAndReopen() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface)
        engine.attach(surface)
        defer { engine.stop(); hide(window) }
        // PlayerView stops the previous session before preparing a new source.
        engine.stop()
        engine.open(fixture, resume: 0)
        XCTAssertTrue(engine.probeHasDrawable)
        try await wait(engine) { engine.state == .playing && engine.videoSize.width > 0 && engine.duration > 0 }
    }

    func testMP4DecodePauseAndSeek() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface)
        engine.attach(surface)
        defer { engine.stop(); hide(window) }
        engine.open(fixture, resume: 0)
        try await wait(engine) { engine.state == .playing && engine.videoSize.width > 0 && engine.duration > 0 }
        XCTAssertEqual(engine.videoSize.width, 320)
        XCTAssertEqual(engine.videoSize.height, 180)
        engine.pause()
        try await wait(engine) { engine.state == .paused && !engine.probeIsPlaying }
        engine.seek(to: 3)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(engine.probeIsPlaying)
        XCTAssertEqual(engine.position, 3, accuracy: 0.8)
        engine.toggle()
        try await wait(engine) { abs(engine.probeActualPosition - 3) < 0.8 && engine.probeIsPlaying }
        XCTAssertGreaterThan(engine.audioTracks.filter { $0.id != -1 }.count, 0)
    }

    func testScrubPreviewShowsFramesThroughItsOwnDriveStream() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let data = try Data(contentsOf: fixture)
        PlaybackFixtureProtocol.install(data)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackFixtureProtocol.self]
        let source = MediaDataSource(drive: DriveClient(tokens: PlaybackFixtureTokens(), session: URLSession(configuration: configuration)))
        let file = DriveFile(id: "fixture", name: "probe.mp4", mimeType: "video/mp4", size: String(data.count))
        let preview = VLCScrubPreview()
        // No drawable or visible window: this was the black-preview failure on iPhone.
        defer { preview.stop(); Task { await source.clear() } }
        preview.show(1) // An early drag must survive opening and start near the requested frame.
        preview.prepare(duration: 6) { DriveMediaInputStream(source: source, account: "fixture-account", file: file) }
        try await waitFor { preview.hasFrame }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func frame(at seconds: Double) async throws -> Data {
            preview.show(seconds)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try await waitFor { !preview.isLoading }
            XCTAssertFalse(preview.failed)
            let path = folder.appendingPathComponent("\(seconds).png").path
            preview.probeSnapshot(to: path)
            try await waitFor { FileManager.default.fileExists(atPath: path) }
            return try Data(contentsOf: URL(fileURLWithPath: path))
        }
        // The fixture burns a frame counter into the picture, so frames at different times differ.
        // A seek that fails to render (or falls back to the only keyframe at 0 s) yields identical snapshots.
        let one = try await frame(at: 1)
        let four = try await frame(at: 4)
        XCTAssertNotEqual(one, four, "The preview must draw the requested position while paused")
        let seeks = preview.probeSeekCount
        for _ in 0..<30 { preview.show(4.02) }
        preview.show(.nan)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(preview.probeSeekCount, seeks, "Repeated touch events at the same position must reuse the frame")
        // A burst must be coalesced to its final target, including when the previous seek is settling.
        for index in 0..<100 { preview.show(Double(index) / 25) }
        preview.show(2)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(preview.probeSeekCount, seeks + 1, "Rapid dragging must only decode the latest target")
        let finalPath = folder.appendingPathComponent("final.png").path
        preview.probeSnapshot(to: finalPath)
        try await waitFor { FileManager.default.fileExists(atPath: finalPath) }
        XCTAssertNotEqual(four, try Data(contentsOf: URL(fileURLWithPath: finalPath)))
        _ = try await frame(at: 6) // The end of the slider must capture the last frame, not seek beyond EOF.
        preview.show(3)
        preview.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(preview.hasFrame)
        XCTAssertFalse(preview.isPrepared)
        XCTAssertEqual(preview.probeSeekCount, 0, "Stopping must cancel queued seeks")
    }

    func testSubtitleChoiceAndOffSurviveReopeningTheSameVideo() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mkv"))
        let suite = "SubtitleChoiceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var selected: Int32 = -1
        func session(_ check: (VLCPlaybackEngine) async throws -> Void) async throws {
            let engine = VLCPlaybackEngine()
            engine.usePreferences(defaults); engine.configureSubtitles(identity: "account|video", version: "v1")
            let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
            let window = try show(surface); engine.attach(surface)
            defer { engine.stop(); hide(window) }
            engine.open(fixture, resume: 0)
            try await wait(engine) { engine.state == .playing && engine.subtitleTracks.contains { $0.id != -1 } }
            try await check(engine)
        }
        try await session { engine in
            selected = try XCTUnwrap(engine.subtitleTracks.last { $0.id != -1 }).id
            engine.selectSubtitle(selected); engine.setSubtitleDelay(1.25)
        }
        try await session { engine in
            try await wait(engine) { engine.probeSubtitleIndex == selected }
            XCTAssertEqual(engine.subtitleDelay, 1.25)
            engine.selectSubtitle(-1)
        }
        try await session { engine in try await wait(engine) { engine.probeSubtitleIndex == -1 } }
        let other = PlaybackSubtitlePreferences(defaults: defaults, identity: "other-account|video", version: "v1")
        XCTAssertNil(other.load().selection, "Account choices must be isolated")
        let changed = PlaybackSubtitlePreferences(defaults: defaults, identity: "account|video", version: "v2")
        XCTAssertNil(changed.load().selection, "A replaced video must not inherit old track indexes")
    }

    func testExternalSubtitleIsRetainedBeyondTheImportSession() throws {
        let suite = "ExternalSubtitleTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = PlaybackSubtitlePreferences(defaults: defaults, identity: suite, version: "v1")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: store.directory) }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "external", withExtension: "srt"))
        let retained = try store.retainExternal(source)
        store.save(PlaybackSubtitlePreference(version: "v1", selection: .external(filename: retained.lastPathComponent)))
        let reopened = PlaybackSubtitlePreferences(defaults: defaults, identity: suite, version: "v1")
        guard case .external(let filename) = reopened.load().selection else { return XCTFail("External selection was lost") }
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.externalURL(filename: filename))), try Data(contentsOf: source))
        XCTAssertNil(reopened.externalURL(filename: "../../external.srt"))
    }

    func testSelectedExternalSubtitleIsRestoredByTheDecoder() async throws {
        let suite = "ExternalRestore." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = PlaybackSubtitlePreferences(defaults: defaults, identity: suite, version: "v1")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: store.directory) }
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let subtitle = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "external", withExtension: "srt"))
        let retained = try store.retainExternal(subtitle)
        store.save(PlaybackSubtitlePreference(version: "v1", selection: .external(filename: retained.lastPathComponent)))
        let engine = VLCPlaybackEngine()
        engine.usePreferences(defaults); engine.configureSubtitles(identity: suite, version: "v1")
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface); engine.attach(surface)
        defer { engine.stop(); hide(window) }
        engine.open(fixture, resume: 0)
        try await wait(engine) { engine.state == .playing && engine.subtitleTracks.contains { $0.id != -1 } && engine.probeSubtitleIndex != -1 }
    }

    func testFirstFrameMP4AndMKVKeepsTheSingleOpeningRedFrame() async throws {
        // Only the first frame is red; all following frames are blue. A default thumbnail or late snapshot fails.
        for ext in ["mp4", "mkv"] {
            let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "first-frame", withExtension: ext))
            let data = try await VLCFirstFrame().generate(url: fixture)
            try assertRedFirstFrame(data)
        }
    }

    func testFirstFrameSkipsABlackOpening() async throws {
        // 1.2 s of black precedes green; a black cover is what users reported as a missing poster.
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "dark-opening", withExtension: "mp4"))
        let data = try await VLCFirstFrame().generate(url: fixture)
        let pixel = try centerPixel(data)
        XCTAssertGreaterThan(pixel.green, 150); XCTAssertLessThan(pixel.red, 100)
    }

    private func centerPixel(_ data: Data, line: UInt = #line) throws -> (red: Int, green: Int, blue: Int) {
        #if os(macOS)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), line: line)
        let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB), line: line)
        return (Int(color.redComponent * 255), Int(color.greenComponent * 255), Int(color.blueComponent * 255))
        #else
        let image = try XCTUnwrap(UIImage(data: data)?.cgImage, line: line)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), line: line)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        #endif
    }

    private func assertRedFirstFrame(_ data: Data, line: UInt = #line) throws {
        #if os(macOS)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data), line: line)
        let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB), line: line)
        XCTAssertGreaterThan(color.redComponent, 0.8, line: line)
        XCTAssertLessThan(color.blueComponent, 0.2, line: line)
        #else
        let image = try XCTUnwrap(UIImage(data: data)?.cgImage, line: line)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), line: line)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(pixel[0], 200, line: line); XCTAssertLessThan(pixel[2], 50, line: line)
        #endif
    }

    func testFirstFrameThroughDrivePersistsAndInvalidatesWithVersion() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "first-frame", withExtension: "mkv"))
        let bytes = try Data(contentsOf: fixture)
        PlaybackFixtureProtocol.install(bytes)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackFixtureProtocol.self]
        let drive = DriveClient(tokens: PlaybackFixtureTokens(), session: URLSession(configuration: configuration))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var file = DriveFile(id: "first-frame", name: "first-frame.mkv", mimeType: "video/mkv", size: String(bytes.count), modifiedTime: "one")
        let loader = DriveArtworkLoader(drive: drive, directory: directory)
        // Ignore the old thumbnail cache, which may contain a frame from the middle of a film.
        await loader.disk.store(Data("obsolete thumbnail".utf8), for: "frame-v1:fixture:" + file.id + ":" + file.version)
        let image = try await loader.firstFrame(file: file, account: "fixture")
        #if os(macOS)
        try assertRedFirstFrame(try XCTUnwrap(image.tiffRepresentation))
        #else
        try assertRedFirstFrame(try XCTUnwrap(image.pngData()))
        #endif
        let reads = PlaybackFixtureProtocol.readCount
        XCTAssertGreaterThan(reads, 0)
        let reopened = DriveArtworkLoader(drive: drive, directory: directory)
        _ = try await reopened.firstFrame(file: file, account: "fixture")
        XCTAssertEqual(PlaybackFixtureProtocol.readCount, reads)
        file.modifiedTime = "two"
        _ = try await reopened.firstFrame(file: file, account: "fixture")
        XCTAssertGreaterThan(PlaybackFixtureProtocol.readCount, reads)
        await reopened.clear().value
    }

    func testCancellingGridStopsActiveAndQueuedFirstFrames() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "first-frame", withExtension: "mkv"))
        let bytes = try Data(contentsOf: fixture)
        PlaybackFixtureProtocol.install(bytes, delay: 3)
        defer { PlaybackFixtureProtocol.install(Data()) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackFixtureProtocol.self]
        let drive = DriveClient(tokens: PlaybackFixtureTokens(), session: URLSession(configuration: configuration))
        let loader = DriveArtworkLoader(drive: drive)
        let tasks = (0..<8).map { index in Task {
            try await loader.firstFrame(file: DriveFile(id: "cancel-\(index)", name: "clip.mkv", mimeType: "video/mkv", size: String(bytes.count)), account: "fixture")
        } }
        try await waitFor { PlaybackFixtureProtocol.readCount >= 2 }
        tasks.forEach { $0.cancel() }
        for task in tasks {
            do { _ = try await task.value; XCTFail("Cancelled grid must not receive an image") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
        XCTAssertEqual(PlaybackFixtureProtocol.readCount, 2, "Queued offscreen files must never start reading")
    }

    private func waitFor(line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !predicate() {
            guard Date() < deadline else { return XCTFail("Timed out", line: line) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    func testPauseRequestedWhileOpeningIsHonoured() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface)
        engine.attach(surface)
        defer { engine.stop(); hide(window) }
        engine.open(fixture, resume: 0)
        XCTAssertTrue(engine.playbackRequested)
        engine.toggle()
        XCTAssertFalse(engine.playbackRequested)
        XCTAssertEqual(engine.state, .paused)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(engine.probeIsPlaying)
        engine.toggle()
        XCTAssertTrue(engine.playbackRequested)
        try await wait(engine) { engine.state == .playing && engine.probeIsPlaying }
    }

    func testPausedDirectStreamContinuesBufferingAndUpdatesBufferedPosition() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe-tail", withExtension: "mp4"))
        let data = try Data(contentsOf: fixture)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        PlaybackFixtureProtocol.install(data, delay: 0.02)
        defer { PlaybackFixtureProtocol.install(Data()) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackFixtureProtocol.self]
        let drive = DriveClient(tokens: PlaybackFixtureTokens(), session: URLSession(configuration: configuration))
        let source = MediaDataSource(drive: drive, streamCacheDirectory: tempDir, minimumFreeDiskBytes: 0)
        let file = DriveFile(id: "paused-probe", name: "probe-tail.mp4", mimeType: "video/mp4", size: String(data.count))
        let stream = DriveMediaInputStream(source: source, account: "fixture-account", file: file, buffering: .playback)
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface)
        engine.attach(surface)
        defer { engine.stop(); hide(window); Task { await source.clear() } }

        engine.open(stream, resume: 0)
        // Pause immediately while opening so VLC never drives continuous playback reads.
        engine.toggle()
        XCTAssertEqual(engine.state, .paused)

        try await wait(engine) {
            engine.state == .paused && !engine.probeIsPlaying && engine.duration > 0 &&
            stream.isCurrentRunBufferedToEnd && (engine.bufferedPosition ?? 0) >= engine.duration - 0.5
        }
        let middleCached = await source.isCached(account: "fixture-account", file: file, offset: Int64(data.count / 2))
        XCTAssertTrue(middleCached, "Paused playback must still buffer middle bytes into MediaDataSource")

        // Skipping inside what is buffered keeps the buffered mark: nothing was lost.
        engine.seek(to: 2)
        for _ in 0..<8 {
            XCTAssertGreaterThanOrEqual(engine.bufferedPosition ?? 0, engine.duration - 0.5, "the buffered mark must survive a skip")
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(engine.probeIsPlaying)
        XCTAssertEqual(engine.position, 2, accuracy: 0.8)

        engine.toggle()
        try await wait(engine) { abs(engine.probeActualPosition - 2) < 0.8 && engine.probeIsPlaying }
    }

    func testMKVAudioAndEmbeddedSubtitles() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mkv"))
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface)
        engine.attach(surface)
        defer { engine.stop(); hide(window) }
        engine.open(fixture, resume: 0)
        try await wait(engine) {
            engine.state == .playing && engine.videoSize.width > 0 &&
            engine.subtitleTracks.contains { $0.id != -1 } && engine.audioTracks.filter { $0.id != -1 }.count >= 2
        }
        let subtitle = try XCTUnwrap(engine.subtitleTracks.first { $0.id != -1 })
        engine.selectSubtitle(subtitle.id)
        let audio = engine.audioTracks.filter { $0.id != -1 }[1]
        engine.selectAudio(audio.id)
        try await wait(engine) { engine.probeSubtitleIndex == subtitle.id && engine.probeAudioIndex == audio.id }
        let previousSize = engine.subtitleSize
        defer { engine.setSubtitleSize(previousSize) }
        engine.setSubtitleSize(.small)
        let previousClock = engine.probeActualPosition
        try await wait(engine) { engine.probeActualPosition > previousClock + 0.1 && engine.probeIsPlaying }
        engine.setSubtitleSize(.standard)
        XCTAssertTrue(engine.probeIsPlaying, "Changing subtitle size must keep the decoder running")
    }

    func testExternalSRTCanBeLoaded() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "probe", withExtension: "mp4"))
        let subtitle = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "external", withExtension: "srt"))
        let engine = VLCPlaybackEngine()
        let surface = CinemaPlatform.videoView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let window = try show(surface)
        engine.attach(surface)
        defer { engine.stop(); hide(window) }
        engine.open(fixture, resume: 0)
        try await wait(engine) { engine.state == .playing }
        try engine.addSubtitle(subtitle)
        try await wait(engine) { engine.subtitleTracks.contains { $0.id != -1 } }
    }

    func testPreventSleepStaysActiveAcrossOverlappingEpisodeTransition() {
        let episode1 = UUID()
        let episode2 = UUID()
        defer {
            CinemaPlatform.preventSleep(false, owner: episode1)
            CinemaPlatform.preventSleep(false, owner: episode2)
        }
        CinemaPlatform.preventSleep(true, owner: episode1)
        XCTAssertTrue(CinemaPlatform.isPreventingSleep)
        // Incoming episode acquires sleep prevention before outgoing episode's onDisappear releases it.
        CinemaPlatform.preventSleep(true, owner: episode2)
        CinemaPlatform.preventSleep(false, owner: episode1)
        CinemaPlatform.preventSleep(false, owner: episode1) // Idempotent duplicate cleanup
        XCTAssertTrue(CinemaPlatform.isPreventingSleep, "Outgoing episode cleanup must not disable sleep prevention for the incoming episode")
        CinemaPlatform.preventSleep(false, owner: episode2)
        XCTAssertFalse(CinemaPlatform.isPreventingSleep)
    }

    #if os(macOS)
    private func show(_ surface: CinemaVideoView) throws -> NSWindow {
        let window = NSWindow(contentRect: surface.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = surface
        window.makeKeyAndOrderFront(nil)
        return window
    }
    private func hide(_ window: NSWindow) { window.orderOut(nil) }
    #else
    private func hide(_ window: UIWindow) { window.isHidden = true }
    private func show(_ surface: UIView) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = surface
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return window
    }

    #endif

    private func wait(_ engine: VLCPlaybackEngine, line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(12)
        var attempts = 0
        while !predicate() {
            if attempts < 12 { print("Probe step \(line): " + engine.probeState) }
            attempts += 1
            if Date() > deadline { XCTFail("VLC probe step \(line) timed out: " + engine.probeState); throw CinemaError.invalidResponse }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

private struct PlaybackFixtureTokens: AccessTokenProvider {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String { "fixture-token" }
}

private final class PlaybackFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var bytes = Data()
    private static var reads = 0
    private static var delay: TimeInterval = 0
    private var delivery: DispatchWorkItem?
    static var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }
    static func install(_ data: Data, delay: TimeInterval = 0) { lock.lock(); bytes = data; reads = 0; self.delay = delay; lock.unlock() }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "www.googleapis.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let data = Self.bytes, delay = Self.delay; Self.reads += 1; Self.lock.unlock()
        let delivery = DispatchWorkItem { [weak self] in self?.respond(data) }
        self.delivery = delivery
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: delivery)
    }
    private func respond(_ data: Data) {
        do {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" else { throw CinemaError.notSignedIn }
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(data.count))
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(data.count)", "Content-Length": String(range.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data.subdata(in: Int(range.lower)..<Int(range.upper + 1)))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { delivery?.cancel(); delivery = nil }
}

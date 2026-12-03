import Foundation
import Combine
import AVFoundation
import CoreGraphics
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Decode scrub thumbnails offscreen via AVAssetImageGenerator (hardware fast path for local/cached MP4/MOV)
/// or a persistent headless libVLC scrub session (no hidden drawable view required).
@MainActor final class VLCScrubPreview: ObservableObject {
    @Published private(set) var image: CinemaImage?
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    var hasFrame: Bool { image != nil }
    var isPrepared: Bool { url != nil || makeStream != nil }

    private var url: URL?
    private var fileExtension: String?
    private var makeStream: (() -> DriveMediaInputStream)?
    private var target: Double?
    private var displayedTarget: Double?
    private var frames: [Double: Data] = [:]
    private var frameOrder: [Double] = []
    private var decodedImages: [Double: CinemaImage] = [:]
    private var decodedOrder: [Double] = []

    private var debounceTask: Task<Void, Never>?
    private var debounceStartedAt: Date = .distantPast
    private var inFlightTask: Task<Void, Never>?
    private var inFlightTarget: Double?
    private var staleCancelTask: Task<Void, Never>?
    private var activeCaptureCancel: (() -> Void)?
    private var generation = UUID()
    private var frameData: Data?
    private var duration: Double = 0

    private var avExtractor: AVScrubExtractor?
    private var avFailed = false
    private var scrubSession: DCVideoScrubSession?
    private var sessionIsRemote = false
    private var checkedStreamOfflineURL = false
    private var tempSymlinkURL: URL?

    private static let maxFrameDataCacheCount = 180
    private static let maxDecodedImageCacheCount = 80
    private static let avCompatibleExtensions: Set<String> = ["mp4", "m4v", "mov"]

    #if DEBUG
    private(set) var probeSeekCount = 0
    #endif

    deinit {
        scrubSession?.invalidate()
        avExtractor?.cancel()
        if let tempSymlinkURL { try? FileManager.default.removeItem(at: tempSymlinkURL) }
    }

    func prepare(url: URL, duration: Double = 0, fileExtension: String? = nil) {
        if duration > 0 { self.duration = duration }
        guard !isPrepared else { return }
        self.url = url
        self.fileExtension = (fileExtension ?? url.pathExtension).lowercased()
        if let target { show(target) }
    }

    func prepare(duration: Double = 0, fileExtension: String? = nil, makeStream: @escaping () -> DriveMediaInputStream) {
        if duration > 0 { self.duration = duration }
        guard !isPrepared else { return }
        self.makeStream = makeStream
        self.fileExtension = fileExtension?.lowercased()
        if let target { show(target) }
    }

    func updateDuration(_ duration: Double) {
        if duration > 0 { self.duration = duration }
    }

    func show(_ seconds: Double) {
        guard seconds.isFinite else { return }
        let requested = bucket(for: seconds)
        target = requested
        guard isPrepared else { return }

        if let cachedImage = decodedImages[requested], let data = frames[requested] {
            debounceTask?.cancel(); debounceTask = nil
            staleCancelTask?.cancel(); staleCancelTask = nil
            publish(image: cachedImage, data: data, at: requested)
            return
        }
        if let data = frames[requested], let decoded = CinemaImage(data: data) {
            debounceTask?.cancel(); debounceTask = nil
            staleCancelTask?.cancel(); staleCancelTask = nil
            cacheDecodedImage(decoded, at: requested)
            publish(image: decoded, data: data, at: requested)
            return
        }
        guard requested != displayedTarget else {
            debounceTask?.cancel(); debounceTask = nil
            staleCancelTask?.cancel(); staleCancelTask = nil
            isLoading = false
            return
        }

        isLoading = true
        failed = false

        if inFlightTask != nil {
            if inFlightTarget == requested {
                staleCancelTask?.cancel()
                staleCancelTask = nil
            } else if staleCancelTask == nil {
                scheduleStaleCancelIfNeeded()
            }
            return
        }
        scheduleDebouncedStart()
    }

    /// One preview frame per segment: 30 seconds, shorter only for clips under five minutes so they keep ten.
    static func segmentLength(duration: Double) -> Double {
        duration > 0 ? min(30, max(0.5, duration / 10)) : 0.5
    }

    private func bucket(for seconds: Double) -> Double {
        let limit = duration > 0 ? max(0, duration - 0.05) : Double(Int32.max) / 1000
        let step = Self.segmentLength(duration: duration)
        let start = (min(max(0, seconds), limit) / step).rounded(.down) * step
        // The middle is at most half a segment from any position in it, and passes over a black opening.
        return min(start + step / 2, limit)
    }

    private func isFastSource() -> Bool {
        url?.isFileURL == true
    }

    private func scheduleDebouncedStart() {
        let now = Date()
        if debounceTask == nil {
            debounceStartedAt = now
        } else if now.timeIntervalSince(debounceStartedAt) >= 0.14 {
            // Do not starve live preview updates during a long continuous finger drag.
            return
        }
        debounceTask?.cancel()
        let id = generation
        let delay: UInt64
        if isFastSource() {
            delay = (avExtractor != nil && !avFailed) ? 25_000_000 : 40_000_000
        } else {
            delay = 90_000_000
        }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled, self.generation == id else { return }
            self.debounceTask = nil
            self.startInFlightLoop(generationID: id)
        }
    }

    private func scheduleStaleCancelIfNeeded() {
        staleCancelTask?.cancel()
        let id = generation
        let grace: UInt64
        if avExtractor != nil && !avFailed {
            grace = 50_000_000
        } else if isFastSource() {
            grace = 90_000_000
        } else {
            grace = 450_000_000
        }
        staleCancelTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: grace)
            guard let self, !Task.isCancelled, self.generation == id else { return }
            self.staleCancelTask = nil
            guard self.inFlightTask != nil,
                  let desired = self.target,
                  desired != self.inFlightTarget else { return }
            self.activeCaptureCancel?()
        }
    }

    private func startInFlightLoop(generationID id: UUID) {
        guard inFlightTask == nil, generation == id else { return }
        inFlightTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == id {
                    self.inFlightTask = nil
                    self.inFlightTarget = nil
                    self.staleCancelTask?.cancel()
                    self.staleCancelTask = nil
                    self.activeCaptureCancel = nil
                    if self.target == self.displayedTarget || self.target == nil {
                        self.isLoading = false
                    }
                }
            }
            while !Task.isCancelled, self.generation == id, let requested = self.target {
                self.staleCancelTask?.cancel()
                self.staleCancelTask = nil
                if let cachedImage = self.decodedImages[requested], let data = self.frames[requested] {
                    self.publish(image: cachedImage, data: data, at: requested)
                    return
                }
                if let data = self.frames[requested], let decoded = CinemaImage(data: data) {
                    self.cacheDecodedImage(decoded, at: requested)
                    self.publish(image: decoded, data: data, at: requested)
                    return
                }
                self.inFlightTarget = requested
                #if DEBUG
                self.probeSeekCount += 1
                #endif
                do {
                    let (decoded, data) = try await self.capture(at: requested)
                    try Task.checkCancellation()
                    guard self.generation == id else { return }
                    self.cacheFrame(data: data, image: decoded, at: requested)
                    if self.target == requested {
                        self.publish(image: decoded, data: data, at: requested)
                        return
                    }
                    // Show interim feedback only when the latest target isn't already cached/displayed, avoiding a micro-flash.
                    if let currentTarget = self.target,
                       currentTarget != self.displayedTarget,
                       self.frames[currentTarget] == nil {
                        self.publish(image: decoded, data: data, at: requested, keepLoading: true)
                    }
                } catch is CancellationError {
                    guard self.generation == id, !Task.isCancelled else { return }
                } catch {
                    if !Task.isCancelled, self.generation == id, self.target == requested {
                        self.failed = true
                        self.isLoading = false
                        return
                    }
                }
            }
        }
    }

    private func publish(image: CinemaImage, data: Data, at target: Double, keepLoading: Bool = false) {
        frameData = data
        self.image = image
        displayedTarget = target
        failed = false
        isLoading = keepLoading || (self.target != nil && self.target != target)
    }

    private func cacheFrame(data: Data, image: CinemaImage, at target: Double) {
        frames[target] = data
        frameOrder.removeAll { $0 == target }
        frameOrder.append(target)
        while frameOrder.count > Self.maxFrameDataCacheCount {
            frames[frameOrder.removeFirst()] = nil
        }
        cacheDecodedImage(image, at: target)
    }

    private func cacheDecodedImage(_ image: CinemaImage, at target: Double) {
        decodedImages[target] = image
        decodedOrder.removeAll { $0 == target }
        decodedOrder.append(target)
        while decodedOrder.count > Self.maxDecodedImageCacheCount {
            decodedImages[decodedOrder.removeFirst()] = nil
        }
    }

    private func capture(at seconds: Double) async throws -> (CinemaImage, Data) {
        let id = generation
        if url == nil, !checkedStreamOfflineURL, let makeStream {
            let probeStream = makeStream()
            let offlineURL = await probeStream.cachedMediaURL()
            guard generation == id, !Task.isCancelled else {
                probeStream.close()
                throw CancellationError()
            }
            checkedStreamOfflineURL = true
            if let offlineURL {
                probeStream.close()
                url = offlineURL
                scrubSession?.invalidate()
                scrubSession = nil
            } else {
                // Reuse this uncached stream for the persistent scrub session below instead of discarding it.
                scrubSession?.invalidate()
                scrubSession = DCVideoScrubSession(url: nil, stream: probeStream, length: probeStream.contentLength)
                sessionIsRemote = true
            }
        }

        if let avURL = resolvedAVURL() {
            do {
                let extractor = avExtractor ?? AVScrubExtractor(url: avURL)
                avExtractor = extractor
                let (cgImage, jpeg) = try await runWithCaptureCancel(onCancel: { extractor.cancel() }) {
                    try await extractor.frame(at: seconds, tolerance: self.duration > 60 ? Self.segmentLength(duration: self.duration) / 2 : 0.1)
                }
                let image = Self.cinemaImage(from: cgImage)
                return (image, jpeg)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to libVLC for codecs/containers AVFoundation cannot decode (e.g., MKV, unsupported tracks).
                avFailed = true
                avExtractor = nil
            }
        }

        let session: DCVideoScrubSession
        if let existing = scrubSession {
            session = existing
        } else if let url {
            session = DCVideoScrubSession(url: url, stream: nil, length: 0)
            scrubSession = session
            sessionIsRemote = !url.isFileURL
        } else if let makeStream {
            let stream = makeStream()
            session = DCVideoScrubSession(url: nil, stream: stream, length: stream.contentLength)
            scrubSession = session
            sessionIsRemote = true
        } else {
            throw CinemaError.invalidResponse
        }

        let fastSeek = duration > 60
        let isRemote = sessionIsRemote
        do {
            let data = try await runWithCaptureCancel(timeoutNanoseconds: 8_000_000_000, onCancel: { [weak self] in
                if isRemote {
                    // Closing the stream unblocks a stalled DriveMediaInputStream.read() immediately.
                    session.invalidate()
                    Task { @MainActor [weak self] in
                        if self?.scrubSession === session { self?.scrubSession = nil }
                    }
                } else {
                    session.cancelCurrent()
                }
            }) {
                try await withCheckedThrowingContinuation { continuation in
                    session.capture(at: seconds, fastSeek: fastSeek) { data, error in
                        if let data { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: error ?? CinemaError.invalidResponse) }
                    }
                }
            }
            try Task.checkCancellation()
            guard let cgImage = await Self.decodeCGImageOffMain(from: data) else {
                throw CinemaError.invalidResponse
            }
            return (Self.cinemaImage(from: cgImage), data)
        } catch is CancellationError {
            if isRemote, scrubSession === session {
                session.invalidate()
                scrubSession = nil
            }
            throw CancellationError()
        } catch {
            // Reset broken/timed-out VLC session so the next scrub opens cleanly.
            session.invalidate()
            if scrubSession === session { scrubSession = nil }
            throw error
        }
    }

    private func runWithCaptureCancel<T: Sendable>(
        timeoutNanoseconds: UInt64? = nil,
        onCancel: @escaping @Sendable () -> Void,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let cancelState = CaptureCancelState(onCancel: onCancel)
        activeCaptureCancel = { cancelState.trigger(timedOut: false) }
        let timeoutTask: Task<Void, Never>? = timeoutNanoseconds.map { ns in
            Task {
                try? await Task.sleep(nanoseconds: ns)
                if !Task.isCancelled { cancelState.trigger(timedOut: true) }
            }
        }
        defer {
            timeoutTask?.cancel()
            activeCaptureCancel = nil
        }
        return try await withTaskCancellationHandler {
            do {
                let result = try await operation()
                if cancelState.didTimeOut { throw CaptureTimedOutError() }
                if cancelState.wasCancelled { throw CancellationError() }
                return result
            } catch {
                if cancelState.didTimeOut { throw CaptureTimedOutError() }
                if cancelState.wasCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            cancelState.trigger(timedOut: false)
        }
    }

    private func resolvedAVURL() -> URL? {
        guard !avFailed, let url, url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        if Self.avCompatibleExtensions.contains(ext) {
            return url
        }
        if ext == "media", let hinted = fileExtension, Self.avCompatibleExtensions.contains(hinted) {
            if let tempSymlinkURL, FileManager.default.fileExists(atPath: tempSymlinkURL.path) {
                return tempSymlinkURL
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DriveCinemaScrub", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let link = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(hinted)
            if (try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)) != nil {
                tempSymlinkURL = link
                return link
            }
        }
        return nil
    }

    private static func cinemaImage(from cgImage: CGImage) -> CinemaImage {
        #if os(macOS)
        return CinemaImage(cgImage: cgImage, size: .zero)
        #else
        return CinemaImage(cgImage: cgImage)
        #endif
    }

    private static func decodeCGImageOffMain(from data: Data) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
    }

    func cancelPending() {
        generation = UUID()
        debounceTask?.cancel(); debounceTask = nil
        staleCancelTask?.cancel(); staleCancelTask = nil
        activeCaptureCancel?(); activeCaptureCancel = nil
        inFlightTask?.cancel(); inFlightTask = nil
        inFlightTarget = nil
        isLoading = false
        target = nil
    }

    func stop() {
        cancelPending()
        scrubSession?.invalidate(); scrubSession = nil
        avExtractor?.cancel(); avExtractor = nil
        avFailed = false
        sessionIsRemote = false
        checkedStreamOfflineURL = false
        if let tempSymlinkURL {
            try? FileManager.default.removeItem(at: tempSymlinkURL)
            self.tempSymlinkURL = nil
        }
        url = nil
        fileExtension = nil
        makeStream = nil
        image = nil
        frameData = nil
        frames = [:]
        frameOrder = []
        decodedImages = [:]
        decodedOrder = []
        displayedTarget = nil
        failed = false
        duration = 0
        #if DEBUG
        probeSeekCount = 0
        #endif
    }

    #if DEBUG
    func probeSnapshot(to path: String) { try? frameData?.write(to: URL(fileURLWithPath: path)) }
    #endif
}

private struct CaptureTimedOutError: Error {}

private final class CaptureCancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var timedOut = false
    private var onCancel: (() -> Void)?

    init(onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    var wasCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled
    }

    var didTimeOut: Bool {
        lock.lock(); defer { lock.unlock() }; return timedOut
    }

    func trigger(timedOut: Bool = false) {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        self.timedOut = timedOut
        let action = onCancel
        onCancel = nil
        lock.unlock()
        action?()
    }
}

private final class AVScrubExtractor: @unchecked Sendable {
    private let asset: AVURLAsset
    private let generator: AVAssetImageGenerator
    private let encodeQueue = DispatchQueue(label: "DriveCinema.av-scrub-encode", qos: .userInitiated)

    init(url: URL) {
        self.asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        self.generator = generator
    }

    func cancel() {
        generator.cancelAllCGImageGeneration()
    }

    /// `tolerance` lets the generator use a keyframe that close to the target instead of decoding up to it.
    func frame(at seconds: Double, tolerance: Double) async throws -> (CGImage, Data) {
        let tolerance = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        let generator = self.generator
        let encodeQueue = self.encodeQueue

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let gate = ContinuationGate(continuation)
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: target)]) { _, cgImage, _, result, error in
                    if result == .cancelled {
                        gate.resume(throwing: CancellationError())
                        return
                    }
                    guard result == .succeeded, let cgImage else {
                        gate.resume(throwing: error ?? CinemaError.invalidResponse)
                        return
                    }
                    encodeQueue.async {
                        if let jpeg = Self.encodeJPEG(cgImage: cgImage, quality: 0.78) {
                            gate.resume(returning: (cgImage, jpeg))
                        } else {
                            gate.resume(throwing: CinemaError.invalidResponse)
                        }
                    }
                }
            }
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }

    private static func encodeJPEG(cgImage: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (data as Data) : nil
    }
}

private final class ContinuationGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(throwing: error)
    }
}

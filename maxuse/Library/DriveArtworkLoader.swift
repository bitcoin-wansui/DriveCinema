#if os(macOS)
import AppKit
#else
import UIKit
#endif
import ImageIO

@MainActor final class DriveArtworkLoader {
    private let drive: DriveClient
    private let source: MediaDataSource
    private let session: URLSession
    let disk: ArtworkDiskCache
    private let cache = NSCache<NSString, CinemaImage>()
    private struct Pending {
        let id: UUID
        let task: Task<CinemaImage, Error>
        var waiters: Set<UUID>
    }
    private var jobs: [String: Pending] = [:]
    private var failures: [String: Date] = [:]
    private var activeThumbnails = 0
    private var epoch = 0
    private var clearing: Task<Void, Never>?

    init(drive: DriveClient, source: MediaDataSource? = nil, directory: URL? = nil, session: URLSession = .shared) {
        self.drive = drive; self.source = source ?? MediaDataSource(drive: drive)
        self.session = session; disk = ArtworkDiskCache(directory: directory)
        cache.totalCostLimit = 32 * 1024 * 1024; cache.countLimit = 100
    }

    func image(file: DriveFile, account: String) async throws -> CinemaImage {
        let key = "drive:" + account + ":" + file.id + ":" + file.version
        return try await cached(key) { [drive] in
            guard file.isImage, file.byteCount > 0, file.byteCount <= 8 * 1024 * 1024 else {
                throw CinemaError.configuration("目录海报需为 8 MiB 以内的 JPG、PNG 或 WebP 图片。")
            }
            var data = Data(), offset: Int64 = 0
            while offset < file.byteCount {
                try Task.checkCancellation()
                let end = min(file.byteCount - 1, offset + 4 * 1024 * 1024 - 1)
                data.append(try await drive.read(file: file, range: ByteRange(lower: offset, upper: end)))
                offset = end + 1
            }
            return data
        }
    }

    func image(url: URL) async throws -> CinemaImage {
        try await cached("remote:" + url.absoluteString) { [session] in
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  data.count <= 16 * 1024 * 1024 else { throw CinemaError.invalidResponse }
            return data
        }
    }

    func firstFrame(file: DriveFile, account: String) async throws -> CinemaImage {
        try await cached("frame-v3:" + account + ":" + file.id + ":" + file.version) { [self] in
            guard file.isVideo, file.capabilities?.canDownload != false else { throw CinemaError.invalidResponse }
            // Bound background decoding and Drive reads when a whole grid appears at once.
            while activeThumbnails >= 2 { try await Task.sleep(nanoseconds: 100_000_000) }
            try Task.checkCancellation()
            activeThumbnails += 1
            defer { activeThumbnails -= 1 }
            let stream = DriveMediaInputStream(source: source, account: account, file: file)
            defer { stream.close() }
            return try await VLCFirstFrame().generate(stream: stream)
        }
    }

    private func cached(_ key: String, load: @escaping @MainActor () async throws -> Data) async throws -> CinemaImage {
        let capturedEpoch = epoch
        await clearing?.value
        try Task.checkCancellation()
        guard epoch == capturedEpoch else { throw CancellationError() }
        if let image = cache.object(forKey: key as NSString) { return image }
        let waiter = UUID()
        let work: Pending
        if var existing = jobs[key] {
            existing.waiters.insert(waiter); jobs[key] = existing; work = existing
        } else {
            if let failed = failures[key], Date().timeIntervalSince(failed) < 60 { throw CinemaError.invalidResponse }
            let task = Task<CinemaImage, Error> { [self] in
                let cgImage: CGImage
                if let data = await disk.data(for: key), let saved = await Self.decodeAsync(data) {
                    cgImage = saved
                } else {
                    await disk.remove(key)
                    try Task.checkCancellation()
                    let data = try await load()
                    try Task.checkCancellation()
                    guard epoch == capturedEpoch else { throw CancellationError() }
                    guard let decoded = await Self.decodeAsync(data) else {
                        throw CinemaError.invalidResponse
                    }
                    try Task.checkCancellation()
                    guard epoch == capturedEpoch else { throw CancellationError() }
                    await disk.store(data, for: key)
                    cgImage = decoded
                }
                try Task.checkCancellation()
                guard epoch == capturedEpoch else { throw CancellationError() }
                let image = Self.makeImage(cgImage)
                cache.setObject(image, forKey: key as NSString, cost: cgImage.bytesPerRow * cgImage.height)
                failures[key] = nil
                return image
            }
            work = Pending(id: UUID(), task: task, waiters: [waiter])
            jobs[key] = work
        }
        defer { release(key, waiter: waiter, workID: work.id) }
        do {
            return try await withTaskCancellationHandler {
                let image = try await work.task.value
                try Task.checkCancellation()
                guard epoch == capturedEpoch else { throw CancellationError() }
                return image
            } onCancel: {
                Task { @MainActor [weak self] in self?.release(key, waiter: waiter, workID: work.id) }
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if epoch == capturedEpoch, jobs[key]?.id == work.id, !Task.isCancelled,
               !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                if failures.count >= 500 { failures.removeAll() }
                failures[key] = .now
            }
            throw error
        }
    }

    private func release(_ key: String, waiter: UUID, workID: UUID) {
        guard var work = jobs[key], work.id == workID else { return }
        work.waiters.remove(waiter)
        if work.waiters.isEmpty { work.task.cancel(); jobs[key] = nil }
        else { jobs[key] = work }
    }

    private nonisolated static func decodeCGImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private nonisolated static func decodeAsync(_ data: Data) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            decodeCGImage(data)
        }.value
    }

    private static func makeImage(_ cgImage: CGImage) -> CinemaImage {
        #if os(macOS)
        return CinemaImage(cgImage: cgImage, size: .zero)
        #else
        return CinemaImage(cgImage: cgImage)
        #endif
    }

    @discardableResult func clear() -> Task<Void, Never> {
        epoch += 1
        jobs.values.forEach { $0.task.cancel() }; jobs.removeAll(); failures.removeAll()
        cache.removeAllObjects()
        let previous = clearing, disk = disk
        let task = Task { await previous?.value; await disk.clear() }
        clearing = task
        return task
    }
}

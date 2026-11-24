import Foundation

/// Captures the first non-dark opening frame from VLC's decoder; thumbnailer would seek into the film instead.
@MainActor final class VLCFirstFrame {
    func generate(stream: DriveMediaInputStream) async throws -> Data {
        try await generate(url: nil, stream: stream, length: stream.contentLength)
    }
    func generate(url: URL) async throws -> Data {
        try await generate(url: url, stream: nil, length: 0)
    }
    private func generate(url: URL?, stream: DriveMediaInputStream?, length: UInt64) async throws -> Data {
        try Task.checkCancellation()
        let capture = DCVideoFrameCapture()
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            // A long dark opening still yields its brightest decoded frame.
            if !Task.isCancelled { capture.finishWithBestFrame() }
        }
        defer { timeout.cancel() }
        do {
            let data: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    capture.start(with: url, stream: stream, length: length) { data, error in
                        if let data { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: error ?? CinemaError.invalidResponse) }
                    }
                }
            } onCancel: { capture.cancel() }
            try Task.checkCancellation()
            return data
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }
}

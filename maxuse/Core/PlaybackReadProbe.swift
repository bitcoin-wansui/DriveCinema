import Foundation
import OSLog

enum PlaybackReadProbe {
    static func verify(source: MediaDataSource, account: String, file: DriveFile,
                       timeoutNanoseconds: UInt64 = 45_000_000_000) async throws {
        guard file.byteCount > 0 else { throw CinemaError.configuration("文件大小未知，无法读取影片。") }
        let range = try ByteRange(lower: 0, upper: min(file.byteCount, 256 * 1024) - 1)
        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "DriveCinema", category: "MediaRead")
        logger.notice("Verifying first media range: bytes=\(range.count, privacy: .public)")
        PlaybackDiagnostics.shared.record("MediaRead", "Verifying Drive range bytes=\(range.count)")
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { _ = try await source.read(account: account, file: file, range: range) }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw CinemaError.configuration("45 秒内未能读取 Drive 视频，请检查 VPN、网络和文件下载权限后重试。")
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        logger.notice("First media range verified")
        PlaybackDiagnostics.shared.record("MediaRead", "Drive first range verified")
    }
}

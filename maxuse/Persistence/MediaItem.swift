import Foundation
import SwiftData

@Model final class MediaItem {
    @Attribute(.unique) var key: String
    var accountID: String
    var tmdbID: Int
    var kind: String
    var encodedMetadata: Data

    init(accountID: String, metadata: MediaMetadata) throws {
        key = accountID + ":" + metadata.kind.rawValue + ":" + String(metadata.id)
        self.accountID = accountID; tmdbID = metadata.id; kind = metadata.kind.rawValue
        encodedMetadata = try JSONEncoder().encode(metadata)
    }
    private static let cacheLock = NSLock()
    private static var decodeCache: [Data: MediaMetadata] = [:]

    var metadata: MediaMetadata? {
        let data = encodedMetadata
        Self.cacheLock.lock()
        if let cached = Self.decodeCache[data] {
            Self.cacheLock.unlock()
            return cached
        }
        Self.cacheLock.unlock()
        guard let decoded = try? JSONDecoder().decode(MediaMetadata.self, from: data) else { return nil }
        Self.cacheLock.lock()
        if Self.decodeCache.count >= 1024 { Self.decodeCache.removeAll(keepingCapacity: true) }
        Self.decodeCache[data] = decoded
        Self.cacheLock.unlock()
        return decoded
    }
}

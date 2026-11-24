import Foundation
import CryptoKit

/// Disposable image bytes only. Keys are hashed so filenames expose neither accounts nor URLs.
actor ArtworkDiskCache {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DriveCinema/Artwork-v1", isDirectory: true)
    }
    private let directory: URL?
    private let capacity: Int
    init(directory: URL?, capacity: Int = 256 * 1024 * 1024) {
        self.directory = directory; self.capacity = capacity
    }
    private func url(for key: String) -> URL? {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent(digest).appendingPathExtension("image")
    }
    func data(for key: String) -> Data? {
        guard let url = url(for: key), let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path)
        return data
    }
    func store(_ data: Data, for key: String) {
        guard !data.isEmpty, data.count <= capacity, let directory, let url = url(for: key) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            var total = usage()
            for file in files().sorted(by: { $0.date < $1.date }) where total > capacity {
                try FileManager.default.removeItem(at: file.url); total -= file.size
            }
        } catch { /* Cache storage must never fail an otherwise successful image load. */ }
    }
    func remove(_ key: String) { if let url = url(for: key) { try? FileManager.default.removeItem(at: url) } }
    func clear() { if let directory { try? FileManager.default.removeItem(at: directory) } }
    func usage() -> Int { files().reduce(0) { $0 + $1.size } }
    private func files() -> [(url: URL, size: Int, date: Date)] {
        guard let directory, let urls = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return [] }
        return urls.filter { $0.pathExtension == "image" }.compactMap {
            guard let values = try? $0.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return ($0, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
    }
}

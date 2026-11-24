import Foundation

/// Metadata only; never stores access tokens or media bytes. Account and query are part of every key.
actor DriveDirectoryCache {
    struct Key: Codable, Hashable, Sendable {
        var account: String
        var parent: String
        var search: String
        var page: String?
    }
    struct Entry: Codable, Sendable {
        var key: Key
        var page: DrivePage
        var savedAt: Date
        func isFresh(at now: Date = .now) -> Bool { now.timeIntervalSince(savedAt) < 15 * 60 }
    }
    private var entries: [Key: Entry] = [:]
    private let fileURL: URL?

    init(directory: URL? = nil) {
        fileURL = directory?.appendingPathComponent("directories-v1.json")
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = Dictionary(saved.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
        }
    }
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("DriveCinema/Directories", isDirectory: true)
    }
    func entry(for key: Key, now: Date = .now) -> Entry? {
        guard let entry = entries[key], now.timeIntervalSince(entry.savedAt) < 7 * 24 * 3600 else { return nil }
        return entry
    }
    func store(_ page: DrivePage, for key: Key, now: Date = .now) {
        guard page.incompleteSearch != true else { return }
        entries[key] = Entry(key: key, page: page, savedAt: now)
        if entries.count > 200 {
            for old in entries.values.sorted(by: { $0.savedAt < $1.savedAt }).prefix(entries.count - 200) { entries[old.key] = nil }
        }
        persist()
    }
    func replaceDirectory(_ files: [DriveFile], account: String, parent: String) {
        entries = entries.filter { $0.key.account != account || $0.key.parent != parent }
        store(DrivePage(files: files, nextPageToken: nil), for: Key(account: account, parent: parent, search: "", page: nil))
    }
    /// Forgets every cached page of a folder, e.g. after files in it were trashed.
    func removeDirectory(account: String, parent: String) {
        entries = entries.filter { $0.key.account != account || $0.key.parent != parent }
        persist()
    }
    func clear() {
        entries.removeAll()
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }
    private func persist() {
        guard let fileURL, let data = try? JSONEncoder().encode(Array(entries.values)) else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch { /* A cache write must not fail a successful directory request. */ }
    }
}

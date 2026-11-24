import Foundation
import CryptoKit

struct PlaybackSubtitlePreference: Codable, Equatable {
    enum Selection: Codable, Equatable {
        case off
        case embedded(id: Int32, name: String)
        case external(filename: String)
    }
    var version: String
    var selection: Selection?
    var delay: Double = 0
}

/// Separate from watch progress: remember the user's choice for this account and video, including off.
struct PlaybackSubtitlePreferences {
    let defaults: UserDefaults
    let identity: String
    let version: String
    private var digest: String { SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined() }
    private var key: String { "playback.subtitle." + digest }
    var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DriveCinema/Subtitles", isDirectory: true).appendingPathComponent(digest, isDirectory: true)
    }
    func load() -> PlaybackSubtitlePreference {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(PlaybackSubtitlePreference.self, from: data),
              value.version == version else { return PlaybackSubtitlePreference(version: version) }
        return value
    }
    func save(_ preference: PlaybackSubtitlePreference) {
        if let data = try? JSONEncoder().encode(preference) { defaults.set(data, forKey: key) }
    }
    func externalURL(filename: String) -> URL? {
        guard filename == (filename as NSString).lastPathComponent else { return nil }
        let url = directory.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    func retainExternal(_ source: URL) throws -> URL {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value > 0, size.int64Value <= 8 * 1024 * 1024 else {
            throw CinemaError.configuration("字幕文件为空或超过 8 MiB。")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(source.pathExtension)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
}

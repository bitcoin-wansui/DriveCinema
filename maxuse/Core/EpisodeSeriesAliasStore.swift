import Foundation

/// Persists title aliases discovered when queueing episode downloads so newly uploaded Drive files
/// with English/Romaji/Original titles reconcile to the same series entry.
public enum EpisodeSeriesAliasStore {
    private static let keyPrefix = "episodeUpdate.seriesAliases."
    private static let lock = NSLock()
    private static var standardCache: [String: [String: String]] = [:]

    public static func aliases(account: String, defaults: UserDefaults = .standard) -> [String: String] {
        guard !account.isEmpty else { return [:] }
        if defaults === UserDefaults.standard {
            lock.lock()
            if let cached = standardCache[account] {
                lock.unlock()
                return cached
            }
            lock.unlock()
        }
        let decoded: [String: String]
        if let data = defaults.data(forKey: keyPrefix + account),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            decoded = map
        } else {
            decoded = [:]
        }
        if defaults === UserDefaults.standard {
            lock.lock()
            standardCache[account] = decoded
            lock.unlock()
        }
        return decoded
    }

    public static func record(
        aliases: [String],
        targetKey: String,
        account: String,
        defaults: UserDefaults = .standard
    ) {
        guard !account.isEmpty, !targetKey.isEmpty else { return }
        var map = self.aliases(account: account, defaults: defaults)
        var changed = false
        for raw in aliases {
            let parsedTitle = FilenameParser.parse(raw).title
            for candidate in [raw, parsedTitle] {
                let series = FilenameParser.seriesKey(candidate)
                guard !series.isEmpty else { continue }
                if map[series] != targetKey {
                    map[series] = targetKey
                    changed = true
                }
            }
        }
        if changed, let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: keyPrefix + account)
            if defaults === UserDefaults.standard {
                lock.lock()
                standardCache[account] = map
                lock.unlock()
            }
        }
    }

    public static func clear(account: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: keyPrefix + account)
        if defaults === UserDefaults.standard {
            lock.lock()
            standardCache[account] = nil
            lock.unlock()
        }
    }
}

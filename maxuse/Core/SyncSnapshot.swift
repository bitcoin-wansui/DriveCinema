import Foundation

/// Account-wide state shared between platforms through the Drive appDataFolder.
/// Timestamps are seconds since 1970; 0 means the value predates sync and has no known edit time.
struct SyncSnapshot: Codable, Equatable, Sendable {
    var version = 1
    var settings = SyncedSettings()
    var watch: [String: WatchRecord] = [:]
    var roots: [String: SyncedRoot] = [:]

    /// Newest edit wins per entry; library folders are a union.
    static func merged(local: SyncSnapshot, remote: SyncSnapshot?) -> SyncSnapshot {
        guard let remote else { return local }
        var result = remote
        result.version = max(local.version, remote.version)
        result.settings = .merged(local: local.settings, remote: remote.settings)
        for (id, record) in local.watch where record.updatedAt > (remote.watch[id]?.updatedAt ?? -1) {
            result.watch[id] = record
        }
        for (id, root) in local.roots where remote.roots[id] == nil { result.roots[id] = root }
        return result
    }
}

struct SyncedSettings: Codable, Equatable, Sendable {
    var updatedAt: Double = 0
    var tmdbToken = ""
    var cloudDownloadBaseURL = ""
    /// Settings of the in-app AI features that were removed. Older app versions still require these
    /// keys when decoding, so the values are carried through unchanged and never read or written locally.
    var aiKey = ""
    var aiBaseURL = ""
    var aiModel = ""

    private static let fields: [WritableKeyPath<SyncedSettings, String>] = [\.tmdbToken, \.cloudDownloadBaseURL, \.aiKey, \.aiBaseURL, \.aiModel]

    /// Takes the remote copy's legacy AI values, which this version has no local copy of, so they
    /// neither count as a local change nor get dropped from the shared file.
    mutating func keepLegacyAIFields(of remote: SyncedSettings) {
        aiKey = remote.aiKey; aiBaseURL = remote.aiBaseURL; aiModel = remote.aiModel
    }

    /// A side saved after the other wins as a whole, so cleared values propagate. Values that predate
    /// sync (time 0) only fill fields the other side lacks, so a first sync never wipes a key.
    static func merged(local: SyncedSettings, remote: SyncedSettings) -> SyncedSettings {
        if local.updatedAt > 0, remote.updatedAt > 0, local.updatedAt != remote.updatedAt {
            return local.updatedAt > remote.updatedAt ? local : remote
        }
        let (primary, secondary) = local.updatedAt > remote.updatedAt ? (local, remote) : (remote, local)
        var result = primary
        for field in fields where result[keyPath: field].isEmpty { result[keyPath: field] = secondary[keyPath: field] }
        result.updatedAt = max(local.updatedAt, remote.updatedAt)
        return result
    }
}

struct WatchRecord: Codable, Equatable, Sendable {
    var position: Double
    var duration: Double
    var watchedOverride: Int
    var isFavorite: Bool
    var personalRating: Int
    /// When playback progress last moved; drives "continue watching" order.
    var progressAt: Double?
    var updatedAt: Double
    /// md5 or size of the file the record belongs to; a replaced file does not inherit old progress.
    var fingerprint: String
}

struct SyncedRoot: Codable, Equatable, Sendable {
    var name: String
}

/// Reads and writes one JSON file in the Drive appDataFolder, which only this app's OAuth project can see.
actor DriveAppDataStore {
    static let scope = "https://www.googleapis.com/auth/drive.appdata"
    static let fileName = "drivecinema-sync.json"
    private let tokens: any AccessTokenProvider
    private let session: URLSession
    private var fileID: String?

    init(tokens: any AccessTokenProvider, session: URLSession? = nil) {
        self.tokens = tokens
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.urlCache = nil
            self.session = URLSession(configuration: config, delegate: DriveRedirectPolicy(), delegateQueue: nil)
        }
    }

    /// Account switches must call this so one account's file ID is never reused for another.
    func reset() { fileID = nil }

    func load() async throws -> SyncSnapshot? {
        if fileID == nil {
            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            components.queryItems = [URLQueryItem(name: "spaces", value: "appDataFolder"),
                                     URLQueryItem(name: "q", value: "name = '\(Self.fileName)' and trashed = false"),
                                     URLQueryItem(name: "fields", value: "files(id)"),
                                     URLQueryItem(name: "orderBy", value: "modifiedTime desc")]
            struct Listing: Decodable { struct Item: Decodable { let id: String }; let files: [Item] }
            let listing = try JSONDecoder().decode(Listing.self, from: try await send(URLRequest(url: components.url!)))
            fileID = listing.files.first?.id
        }
        guard let fileID else { return nil }
        let data = try await send(URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)?alt=media")!))
        return try JSONDecoder().decode(SyncSnapshot.self, from: data)
    }

    func save(_ snapshot: SyncSnapshot) async throws {
        let body = try JSONEncoder().encode(snapshot)
        if let fileID {
            var request = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(fileID)?uploadType=media")!)
            request.httpMethod = "PATCH"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            _ = try await send(request)
            return
        }
        let boundary = "drivecinema-" + UUID().uuidString
        let metadata = try JSONSerialization.data(withJSONObject: ["name": Self.fileName, "parents": ["appDataFolder"]])
        var multipart = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        multipart += metadata + Data("\r\n--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8)
        multipart += body + Data("\r\n--\(boundary)--\r\n".utf8)
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id")!)
        request.httpMethod = "POST"
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = multipart
        struct Created: Decodable { let id: String }
        fileID = try JSONDecoder().decode(Created.self, from: try await send(request)).id
    }

    private func send(_ original: URLRequest) async throws -> Data {
        var token = try await tokens.accessToken(forceRefresh: false, rejectedToken: nil)
        var refreshed = false
        while true {
            try Task.checkCancellation()
            var request = original
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, raw) = try await session.data(for: request)
            guard let response = raw as? HTTPURLResponse else { throw CinemaError.invalidResponse }
            if response.statusCode == 401, !refreshed {
                refreshed = true
                token = try await tokens.accessToken(forceRefresh: true, rejectedToken: token)
                continue
            }
            if response.statusCode == 404, original.httpMethod == "PATCH" || original.url?.query == "alt=media" {
                fileID = nil
            }
            switch response.statusCode {
            case 200...299: return data
            case 401: throw CinemaError.notSignedIn
            case 403: throw CinemaError.permission("尚未授权多端同步")
            case 429: throw CinemaError.rateLimited
            default: throw CinemaError.http(response.statusCode)
            }
        }
    }
}

import XCTest
@testable import DriveCinemaCore

final class SyncSnapshotTests: XCTestCase {
    private func record(_ position: Double, at time: Double, fingerprint: String = "md5") -> WatchRecord {
        WatchRecord(position: position, duration: 100, watchedOverride: -1, isFavorite: false, personalRating: 0,
                    progressAt: time, updatedAt: time, fingerprint: fingerprint)
    }

    func testFirstSyncFillsMissingKeysWithoutWipingEitherDevice() {
        let mac = SyncedSettings(updatedAt: 0, tmdbToken: "", cloudDownloadBaseURL: "https://mac.example")
        let phone = SyncedSettings(updatedAt: 0, tmdbToken: "tmdb-phone", cloudDownloadBaseURL: "https://phone.example")
        let merged = SyncedSettings.merged(local: mac, remote: phone)
        XCTAssertEqual(merged.tmdbToken, "tmdb-phone")
        XCTAssertEqual(merged.cloudDownloadBaseURL, "https://phone.example")
        // A device saved after sync existed keeps its values and only gains what it lacks from an unsynced one.
        let saved = SyncedSettings(updatedAt: 10, tmdbToken: "", cloudDownloadBaseURL: "https://new.example")
        XCTAssertEqual(SyncedSettings.merged(local: mac, remote: saved),
                       SyncedSettings(updatedAt: 10, tmdbToken: "", cloudDownloadBaseURL: "https://new.example"))
        XCTAssertEqual(SyncedSettings.merged(local: phone, remote: saved).tmdbToken, "tmdb-phone")
    }

    func testLaterSaveWinsWholeSoClearedKeysPropagate() {
        let older = SyncedSettings(updatedAt: 5, tmdbToken: "old", cloudDownloadBaseURL: "https://old.example")
        let cleared = SyncedSettings(updatedAt: 9, tmdbToken: "new", cloudDownloadBaseURL: "")
        XCTAssertEqual(SyncedSettings.merged(local: older, remote: cleared), cleared)
        XCTAssertEqual(SyncedSettings.merged(local: cleared, remote: older), cleared)
    }

    func testRemovedAISettingsPassThroughForOlderVersions() throws {
        // An older version on another device still writes, and requires, the AI fields.
        let remote = SyncedSettings(updatedAt: 9, tmdbToken: "t", aiKey: "secret", aiBaseURL: "https://ai.example", aiModel: "m")
        var local = SyncedSettings(updatedAt: 9, tmdbToken: "t")
        local.keepLegacyAIFields(of: remote)
        XCTAssertEqual(local, remote, "unchanged settings must not look like a local edit")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SyncedSettings.merged(local: local, remote: remote))) as? [String: Any]
        XCTAssertEqual(json?["aiKey"] as? String, "secret")
        XCTAssertNotNil(json?["aiBaseURL"]); XCTAssertNotNil(json?["aiModel"])
    }

    func testWatchRecordsMergePerFileAndFoldersUnion() {
        var local = SyncSnapshot()
        local.watch = ["a": record(30, at: 20), "b": record(5, at: 1), "local-only": record(1, at: 1)]
        local.roots = ["movies": SyncedRoot(name: "电影")]
        var remote = SyncSnapshot()
        remote.watch = ["a": record(10, at: 10), "b": record(50, at: 2), "remote-only": record(2, at: 2)]
        remote.roots = ["shows": SyncedRoot(name: "剧集")]
        let merged = SyncSnapshot.merged(local: local, remote: remote)
        XCTAssertEqual(merged.watch["a"]?.position, 30)
        XCTAssertEqual(merged.watch["b"]?.position, 50)
        XCTAssertEqual(Set(merged.watch.keys), ["a", "b", "local-only", "remote-only"])
        XCTAssertEqual(Set(merged.roots.keys), ["movies", "shows"])
        XCTAssertEqual(SyncSnapshot.merged(local: local, remote: nil), local)
    }

    func testAppDataStoreCreatesThenUpdatesOneHiddenFile() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let tokens = MockTokens()
        let store = DriveAppDataStore(tokens: tokens, session: URLSession(configuration: configuration))
        var snapshot = SyncSnapshot()
        snapshot.settings.tmdbToken = "tmdb"
        snapshot.watch["file"] = record(42, at: 3)
        let stored = try JSONEncoder().encode(snapshot)
        var requests: [(String, String, Data)] = []
        let remote = Locked(Data?.none)
        MockURLProtocol.install { request in
            let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
            requests.append((request.httpMethod ?? "GET", request.url!.absoluteString, body))
            XCTAssertEqual(request.url?.host, "www.googleapis.com")
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer test-old", request.httpMethod == "PATCH" { return (401, [:], Data()) }
            switch (request.httpMethod ?? "GET", request.url!.path) {
            case ("GET", "/drive/v3/files"):
                XCTAssertTrue(request.url!.query!.contains("spaces=appDataFolder"))
                return (200, [:], Data((remote.value == nil ? #"{"files":[]}"# : #"{"files":[{"id":"sync-file"}]}"#).utf8))
            case ("POST", "/upload/drive/v3/files"):
                XCTAssertTrue(String(decoding: body, as: UTF8.self).contains(#""appDataFolder""#))
                remote.value = stored
                return (200, [:], Data(#"{"id":"sync-file"}"#.utf8))
            case ("PATCH", "/upload/drive/v3/files/sync-file"):
                remote.value = body
                return (200, [:], Data("{}".utf8))
            case ("GET", "/drive/v3/files/sync-file"):
                return (200, [:], remote.value ?? Data())
            default:
                XCTFail("Unexpected \(request.url!)"); return (500, [:], Data())
            }
        }
        let empty = try await store.load()
        XCTAssertNil(empty)
        try await store.save(snapshot)
        snapshot.watch["file"]?.position = 60
        try await store.save(snapshot)
        let refreshes = await tokens.refreshes
        XCTAssertEqual(refreshes, 1)
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.watch["file"]?.position, 60)
        XCTAssertEqual(loaded?.settings.tmdbToken, "tmdb")
        XCTAssertEqual(requests.filter { $0.0 == "POST" }.count, 1, "One file is created, later saves update it")
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(buffer, count: count) }
        return data
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

import Foundation

/// An isolated, in-memory service sandbox. Its URLSession intercepts EVERY request,
/// including unsupported URLs, so demo credentials/content can never reach a server.
final class DemoServices: @unchecked Sendable {
    static let endpoint = "https://demo.drivecinema.invalid"
    let id = UUID().uuidString
    let store: DemoServiceStore
    let session: URLSession
    let defaults: UserDefaults

    init() {
        store = DemoServiceStore()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DemoServiceProtocol.self]
        configuration.httpAdditionalHeaders = ["X-DriveCinema-Demo": id]
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        defaults = UserDefaults(suiteName: "DriveCinema.demo." + id)!
        DemoServiceProtocol.registry.insert(store, id: id)
    }

    deinit {
        session.invalidateAndCancel()
        DemoServiceProtocol.registry.remove(id: id)
        defaults.removePersistentDomain(forName: "DriveCinema.demo." + id)
    }
}

struct DemoAccessTokens: AccessTokenProvider {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String { "offline-demo-only" }
}

private final class DemoServiceRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var stores: [String: DemoServiceStore] = [:]
    func insert(_ store: DemoServiceStore, id: String) { lock.lock(); defer { lock.unlock() }; stores[id] = store }
    func remove(id: String) { lock.lock(); defer { lock.unlock() }; stores[id] = nil }
    func store(id: String) -> DemoServiceStore? { lock.lock(); defer { lock.unlock() }; return stores[id] }
}

private final class DemoServiceProtocol: URLProtocol {
    static let registry = DemoServiceRegistry()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let id = request.value(forHTTPHeaderField: "X-DriveCinema-Demo"),
                  let store = Self.registry.store(id: id), let url = request.url else { throw URLError(.cancelled) }
            let result = try store.respond(to: request)
            guard let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class DemoServiceStore: @unchecked Sendable {
    struct Response { var status = 200; var headers = ["Content-Type": "application/json"]; var data: Data }
    private let lock = NSLock()
    private var files: [DriveFile] = DemoLibrary.driveFiles
    private var permissions: [String: String] = [:]
    private var snapshot = SyncSnapshot()
    private var deleted = false
    private var pendingUploads: [String: DriveFile] = [:]
    private struct Transfer {
        let id: String
        let name: String
        var state: String
        var progress: Double
        var cleaned = false
    }
    private var transfers: [Transfer] = [
        .init(id: "00000000-0000-4000-8000-000000000001", name: "光的旅程 · 下载操作示例", state: "downloading", progress: 0.25),
        .init(id: "00000000-0000-4000-8000-000000000002", name: "流动的边界 · 重试操作示例", state: "failed", progress: 0.1),
        .init(id: "00000000-0000-4000-8000-000000000003", name: "原创示例 · 已完成", state: "uploaded", progress: 1)
    ]

    func deleteAccount() {
        lock.lock(); defer { lock.unlock() }
        clearAccount()
    }

    private func clearAccount() {
        deleted = true
        files.removeAll()
        permissions.removeAll()
        snapshot = SyncSnapshot()
        transfers.removeAll()
        pendingUploads.removeAll()
    }

    func respond(to request: URLRequest) throws -> Response {
        lock.lock(); defer { lock.unlock() }
        guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        let query = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        let method = request.httpMethod ?? "GET"
        let path = parts.path
        let body = Self.body(request)
        func json(_ value: Any, status: Int = 200) throws -> Response {
            Response(status: status, data: try JSONSerialization.data(withJSONObject: value))
        }
        func encoded<T: Encodable>(_ value: T) throws -> Response { Response(data: try JSONEncoder().encode(value)) }

        // A request already queued when the demo was deleted must not recreate its data.
        if deleted, method != "GET" {
            return try json(["detail": "本次演示数据已删除。"], status: 410)
        }
        if parts.host == "www.googleapis.com" {
            if query["spaces"] == "appDataFolder" { return try json(["files": [["id": "demo-sync"]]]) }
            if path.hasSuffix("/demo-sync") {
                if method == "PATCH" { snapshot = try JSONDecoder().decode(SyncSnapshot.self, from: body) }
                return try encoded(snapshot)
            }
            let segments = path.split(separator: "/").map(String.init)
            guard let marker = segments.firstIndex(of: "files") else { return try json(["error": "Unsupported demo request"], status: 404) }
            if marker == segments.count - 1 {
                let q = query["q"] ?? ""
                let components = q.components(separatedBy: "'")
                let parent = components.count > 1 ? components[1] : "root"
                let search = q.contains("name contains") && components.count > 3 ? components[3] : ""
                let selected = files.filter { ($0.parents ?? []).contains(parent) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
                return try encoded(DrivePage(files: selected, nextPageToken: nil))
            }
            let id = segments[marker + 1]
            guard let file = files.first(where: { $0.id == id }) else { return try json(["error": "Demo file not found"], status: 404) }
            if segments.contains("permissions") {
                if method == "POST" { permissions[id] = "demo-permission-" + id }
                if method == "DELETE" { permissions[id] = nil; return Response(status: 204, data: Data()) }
                let permission: [String: Any] = ["id": permissions[id] ?? "", "type": "anyone", "role": "reader", "allowFileDiscovery": false]
                if method == "POST" { return try json(permission) }
                let listed: [[String: Any]] = permissions[id] == nil ? [] : [permission]
                return try json(["permissions": listed])
            }
            if method == "PATCH",
               let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               payload["trashed"] as? Bool == true {
                files.removeAll { $0.id == id }
                permissions[id] = nil
                return try json(["id": id, "trashed": true])
            }
            if query["alt"] == "media" {
                let bytes: Data
                if file.isSubtitle { bytes = Data(DemoLibrary.subtitle.utf8) }
                else if let media = DemoLibrary.videoURL { bytes = try Data(contentsOf: media) }
                else { throw URLError(.fileDoesNotExist) }
                if let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") {
                    let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                    guard bounds.count == 2, bounds[0] >= 0, bounds[1] >= bounds[0], bounds[1] < bytes.count else {
                        return Response(status: 416, data: Data())
                    }
                    return Response(status: 206, headers: ["Content-Range": "bytes \(bounds[0])-\(bounds[1])/\(bytes.count)"], data: bytes.subdata(in: bounds[0]..<(bounds[1] + 1)))
                }
                return Response(data: bytes)
            }
            return try encoded(file)
        }
        if parts.host == "api.themoviedb.org" {
            let kind: MediaKind = path.contains("/tv") ? .tv : .movie
            if path.contains("/search/") {
                let term = query["query"] ?? ""
                let results = DemoLibrary.titles.enumerated().filter { term.isEmpty || $0.element.localizedCaseInsensitiveContains(term) }.map { index, title in
                    ["id": index + 1, "title": title, "release_date": "2026-01-01", "poster_path": "demo:\(index)"] as [String: Any]
                }
                return try json(["results": results])
            }
            let index = (Int(url.lastPathComponent) ?? 1) - 1
            let metadata = DemoLibrary.metadata(index: index, kind: kind)
            return try json(["title": metadata.title, "overview": metadata.overview, "release_date": "2026-01-01", "poster_path": metadata.posterPath ?? "", "backdrop_path": metadata.backdropPath ?? "", "genres": [["name": "原创示例"]]])
        }
        if parts.host == "torrentclaw.com" {
            if path == "/api/v1/popular" {
                let typeFilter = query["type"]
                let page = max(1, Int(query["page"] ?? "1") ?? 1)
                let limit = max(1, Int(query["limit"] ?? String(TorrentClawClient.popularPageSize)) ?? TorrentClawClient.popularPageSize)
                let allItems: [[String: Any]] = DemoLibrary.titles.enumerated().compactMap { index, title in
                    let isShow = index >= 4
                    let contentType = isShow ? "show" : "movie"
                    if let typeFilter, !typeFilter.isEmpty, typeFilter != contentType { return nil }
                    let metadata = DemoLibrary.metadata(index: index)
                    return [
                        "id": index + 1,
                        "imdbId": String(format: "tt999999%d", index + 1),
                        "tmdbId": index + 1,
                        "contentType": contentType,
                        "title": title,
                        "year": 2026,
                        "overview": metadata.overview,
                        "genres": metadata.genres,
                        "rating": String(format: "%.1f", 8.2 + Double(index) * 0.1)
                    ]
                }
                let start = (page - 1) * limit
                let pageItems = start < allItems.count ? Array(allItems[start..<min(allItems.count, start + limit)]) : []
                return try json(["items": pageItems, "total": allItems.count, "page": page, "pageSize": limit])
            }
            if path == "/api/v1/search" {
                let tmdb = Int(query["tmdbid"] ?? "") ?? 5
                let index = min(max(0, tmdb - 1), DemoLibrary.titles.count - 1)
                let title = query["q"].flatMap { q in DemoLibrary.titles.first { $0.localizedCaseInsensitiveContains(q) } } ?? DemoLibrary.titles[index]
                let season = Int(query["season"] ?? "1") ?? 1
                let episode = Int(query["episode"] ?? "4") ?? 4
                let hash = String(format: "%040d", season * 100 + episode)
                let contentType = query["type"] == "movie" ? "movie" : (query["type"] == "show" ? "show" : (index >= 4 ? "show" : "movie"))
                let releaseName = contentType == "movie"
                    ? "[DriveCinema] \(title).2026.1080p.mp4"
                    : String(format: "[DriveCinema] %@.S%02dE%02d.1080p.mp4", title, season, episode)
                let episodes: [[String: Any]] = (1...6).map { ep in
                    ["episode": ep, "name": "第 \(ep) 集 · 原创演示", "airDate": "2026-01-0\(ep)"]
                }
                let result: [String: Any] = [
                    "id": index + 1,
                    "imdbId": String(format: "tt999999%d", index + 1),
                    "tmdbId": index + 1,
                    "contentType": contentType,
                    "title": title,
                    "seasons": contentType == "show" ? [["season": 1, "episodeCount": 6, "episodes": episodes]] : [],
                    "torrents": [[
                        "infoHash": hash,
                        "rawTitle": releaseName,
                        "quality": "1080p",
                        "codec": "h264",
                        "sizeBytes": 3670016,
                        "seeders": 48,
                        "leechers": 1,
                        "magnetUrl": "magnet:?xt=urn:btih:\(hash)&dn=\(releaseName)",
                        "qualityScore": 88,
                        "releaseGroup": "DriveCinema",
                        "languages": ["zh"],
                        "verified": true,
                        "season": season,
                        "episode": episode
                    ]]
                ]
                return try json(["total": 1, "results": [result]])
            }
            if path.hasPrefix("/api/stremio/stream/series/") {
                return try json(["streams": []])
            }
        }
        if url.host == "demo.drivecinema.invalid" {
            if path.hasSuffix("/config") {
                return try json(["configured": true, "maxTaskBytes": 104857600, "seedRetentionHours": 0, "driveRootName": "演示下载"])
            }
            if path.hasSuffix("/account/delete") {
                clearAccount()
                return try json(["accepted": true])
            }
            if path.hasSuffix("/jobs") {
                if method == "POST" {
                    let value = try JSONDecoder().decode([String: String].self, from: body)
                    guard let id = value["clientRequestID"], UUID(uuidString: id) != nil, let source = value["source"], !source.isEmpty else {
                        return try json(["detail": "请输入磁力链接或种子。"], status: 400)
                    }
                    if let existing = transfers.first(where: { $0.id == id }) { return try json(jobJSON(existing)) }
                    let name = URLComponents(string: source)?.queryItems?.first(where: { $0.name == "dn" })?.value ?? "本机演示下载"
                    let transfer = Transfer(id: id, name: name, state: "downloading", progress: 0)
                    transfers.insert(transfer, at: 0)
                    let fileName = (name as NSString).pathExtension.isEmpty ? name + ".mp4" : name
                    let file = DriveFile(id: "demo-job-" + id, name: fileName, mimeType: "video/mp4",
                        size: DemoLibrary.driveFiles.first(where: \.isVideo)?.size, parents: ["demo-downloads"],
                        capabilities: .init(canDownload: true, canShare: true),
                        videoMediaMetadata: .init(width: 960, height: 540, durationMillis: "12000"), ownedByMe: true)
                    pendingUploads[id] = file
                    return try json(jobJSON(transfer))
                }
                for index in transfers.indices {
                    if transfers[index].state == "downloading" {
                        transfers[index].progress = min(1, transfers[index].progress + 0.12)
                        if transfers[index].progress == 1 { transfers[index].state = "uploading"; transfers[index].progress = 0 }
                    } else if transfers[index].state == "uploading" {
                        transfers[index].progress = min(1, transfers[index].progress + 0.25)
                        if transfers[index].progress == 1 {
                            transfers[index].state = "uploaded"
                            if let file = pendingUploads.removeValue(forKey: transfers[index].id) { files.append(file) }
                        }
                    }
                }
                return try json(["jobs": transfers.map(jobJSON), "quota": ["taskLimitBytes": 104857600, "monthlyLimitBytes": 1073741824, "monthlyUsedBytes": 3670016, "periodEnd": Date().addingTimeInterval(86400 * 30).timeIntervalSince1970]])
            }
            if path.hasSuffix("/actions") {
                let id = url.deletingLastPathComponent().lastPathComponent
                guard let index = transfers.firstIndex(where: { $0.id == id }) else { return try json(["detail": "任务不存在"], status: 404) }
                let action = try JSONDecoder().decode([String: String].self, from: body)["action"]
                switch action {
                case "pause": transfers[index].state = "paused"
                case "resume", "retry": transfers[index].state = "downloading"
                case "cancel": transfers[index].state = "cancelled"
                case "cleanup": transfers[index].cleaned = true
                case "delete":
                    let removed = transfers.remove(at: index)
                    pendingUploads[removed.id] = nil
                    return try json(jobJSON(removed))
                default: return try json(["detail": "不支持的操作"], status: 400)
                }
                return try json(jobJSON(transfers[index]))
            }
        }
        // Never fall back to an external network, even for an unimplemented operation.
        return try json(["detail": "此地址不属于本机演示服务。"], status: 404)
    }

    private func jobJSON(_ transfer: Transfer) -> [String: Any] {
        let uploaded = transfer.state == "uploaded"
        let uploadPhase = uploaded || transfer.state == "uploading"
        let folder = transfer.id.hasPrefix("00000000-") ? "demo-movies" : "demo-downloads"
        return ["id": transfer.id, "name": transfer.name, "state": transfer.state, "totalBytes": 3670016,
                "downloadedBytes": Int(Double(3670016) * (uploadPhase ? 1 : transfer.progress)),
                "uploadedBytes": Int(Double(3670016) * (uploadPhase ? transfer.progress : 0)),
                "downloadProgress": uploadPhase ? 1 : transfer.progress, "uploadProgress": uploadPhase ? transfer.progress : 0,
                "localCleaned": transfer.cleaned, "driveFolderID": uploaded ? folder : NSNull(),
                "completedAt": uploaded ? 1790000000 : NSNull(), "error": transfer.state == "failed" ? "演示错误：可通过任务菜单重试" : NSNull()]
    }

    private static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var output = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }; output.append(buffer, count: count)
        }
        return output
    }
}

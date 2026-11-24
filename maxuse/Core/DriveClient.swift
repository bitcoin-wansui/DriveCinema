import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol AccessTokenProvider: Sendable {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String
}

/// Optional hook implemented by auth services so per-account `DriveClient` instances
/// share the primary `DriveDirectoryCache` wired up by `AppModel`.
protocol DriveDirectoryCacheHost: AnyObject, Sendable {
    nonisolated func registerSharedDirectoryCache(_ cache: DriveDirectoryCache)
}

// Authorization never follows a redirect to a different host. Drive blob reads use files.get.
final class DriveRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme == "https", request.url?.host == "www.googleapis.com" else {
            completionHandler(nil)
            return
        }
        var authorized = request
        authorized.setValue(task.originalRequest?.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
        authorized.setValue(task.originalRequest?.value(forHTTPHeaderField: "Range"), forHTTPHeaderField: "Range")
        authorized.setValue(task.originalRequest?.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys"), forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
        completionHandler(authorized)
    }
}

actor DriveClient {
    static let fields = "id,name,mimeType,size,modifiedTime,md5Checksum,parents,resourceKey,ownedByMe,copyRequiresWriterPermission,capabilities(canDownload,canShare),videoMediaMetadata(width,height,durationMillis)"
    private let tokens: any AccessTokenProvider
    private let session: URLSession
    private let ownsSession: Bool
    let directoryCache: DriveDirectoryCache
    private let maxRead = 4 * 1024 * 1024

    init(tokens: any AccessTokenProvider, session: URLSession? = nil, directoryCache: DriveDirectoryCache = DriveDirectoryCache()) {
        self.tokens = tokens
        self.directoryCache = directoryCache
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 120
            config.httpMaximumConnectionsPerHost = 4
            config.urlCache = nil
            self.session = URLSession(configuration: config, delegate: DriveRedirectPolicy(), delegateQueue: nil)
            self.ownsSession = true
        }
        if let host = tokens as? any DriveDirectoryCacheHost {
            host.registerSharedDirectoryCache(directoryCache)
        }
    }

    deinit {
        if ownsSession { session.finishTasksAndInvalidate() }
    }

    nonisolated func invalidate() {
        if ownsSession { session.finishTasksAndInvalidate() }
    }

    /// Internal test hook exposing the underlying session identity to verify reuse without leaking sessions.
    nonisolated var sessionObjectIdentifier: ObjectIdentifier { ObjectIdentifier(session) }

    static func escapedQuery(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    func list(parentID: String, search: String = "", pageToken: String? = nil) async throws -> DrivePage {
        var query = "'\(Self.escapedQuery(parentID))' in parents and trashed = false"
        if !search.isEmpty {
            query = "'\(Self.escapedQuery(parentID))' in parents and trashed = false and name contains '\(Self.escapedQuery(search))'"
        }
        var items = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "pageSize", value: "100"),
                     URLQueryItem(name: "fields", value: "nextPageToken,incompleteSearch,files(\(Self.fields))"),
                     URLQueryItem(name: "orderBy", value: "folder,name"), URLQueryItem(name: "spaces", value: "drive")]
        if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        let (data, _) = try await perform(path: "files", query: items)
        return try JSONDecoder().decode(DrivePage.self, from: data)
    }

    func directoryPage(account: String, parentID: String, search: String = "", pageToken: String? = nil, refresh: Bool = false) async throws -> DrivePage {
        let key = DriveDirectoryCache.Key(account: account, parent: parentID, search: search, page: pageToken)
        if !refresh, let entry = await directoryCache.entry(for: key), entry.isFresh() { return entry.page }
        let page = try await list(parentID: parentID, search: search, pageToken: pageToken)
        try Task.checkCancellation()
        await directoryCache.store(page, for: key)
        return page
    }

    func allChildren(parentID: String) async throws -> [DriveFile] {
        var files: [DriveFile] = []
        var next: String?
        var seen: Set<String> = []
        repeat {
            let page = try await list(parentID: parentID, pageToken: next)
            guard page.incompleteSearch != true else { throw CinemaError.invalidResponse }
            files += page.files
            next = page.nextPageToken
            if let next, !seen.insert(next).inserted { throw CinemaError.invalidResponse }
        } while next != nil
        return files
    }

    func file(id: String, resourceKey: String? = nil) async throws -> DriveFile {
        let (data, _) = try await perform(path: "files/\(id)", query: [URLQueryItem(name: "fields", value: Self.fields)], resourceKey: resourceKey)
        var file = try JSONDecoder().decode(DriveFile.self, from: data)
        guard file.id == id else { throw CinemaError.invalidResponse }
        if file.resourceKey == nil { file.resourceKey = resourceKey }
        return file
    }

    func read(file: DriveFile, range: ByteRange) async throws -> Data {
        guard file.capabilities?.canDownload != false else { throw CinemaError.permission("文件所有者禁止下载") }
        guard range.count <= maxRead, range.upper < file.byteCount else { throw CinemaError.invalidRange }
        let (data, response) = try await perform(path: "files/\(file.id)", query: [URLQueryItem(name: "alt", value: "media")], range: range, resourceKey: file.resourceKey)
        guard response.statusCode == 206, range.matches(contentRange: response.value(forHTTPHeaderField: "Content-Range"), total: file.byteCount),
              data.count == Int(range.count) else { throw CinemaError.incompleteRange }
        return data
    }

    func perform(path: String, query: [URLQueryItem], range: ByteRange? = nil, resourceKey: String? = nil,
                 method: String = "GET", body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        guard path.split(separator: "/").allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) }) else {
            throw CinemaError.invalidResponse
        }
        var components = URLComponents(string: "https://www.googleapis.com/drive/v3/\(path)")!
        components.queryItems = query
        var token = try await tokens.accessToken(forceRefresh: false, rejectedToken: nil)
        var refreshed = false
        var retry = 0
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: components.url!)
            request.httpMethod = method
            request.httpBody = body
            if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if let resourceKey {
                guard SharedDriveLink.isValidComponent(resourceKey), let fileID = path.split(separator: "/").dropFirst().first else { throw CinemaError.invalidResponse }
                request.setValue("\(fileID)/\(resourceKey)", forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
            }
            if let range { request.setValue(range.header, forHTTPHeaderField: "Range") }
            if let range { PlaybackDiagnostics.shared.record("Drive", "Request range=\(range.lower)-\(range.upper) retry=\(retry) refreshed=\(refreshed)") }
            let (data, rawResponse) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let response = rawResponse as? HTTPURLResponse else { throw CinemaError.invalidResponse }
            if range != nil { PlaybackDiagnostics.shared.record("Drive", "Response status=\(response.statusCode)") }
            if response.statusCode == 401, !refreshed {
                refreshed = true
                token = try await tokens.accessToken(forceRefresh: true, rejectedToken: token)
                continue
            }
            if method == "GET", (response.statusCode == 429 || response.statusCode >= 500), retry < 3 {
                let serverDelay = Double(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? pow(2, Double(retry))
                retry += 1
                try await Task.sleep(nanoseconds: UInt64(max(0.1, min(serverDelay, 30)) * 1_000_000_000))
                continue
            }
            guard (200...299).contains(response.statusCode) else {
                if response.statusCode == 401 { throw CinemaError.notSignedIn }
                if response.statusCode == 429 { throw CinemaError.rateLimited }
                if response.statusCode == 403 {
                    let envelope = try? JSONDecoder().decode(DriveErrorEnvelope.self, from: data.prefix(16_384))
                    let reason = envelope?.error.errors?.first?.reason ?? "权限不足或下载受限"
                    if method == "GET", ["rateLimitExceeded", "userRateLimitExceeded"].contains(reason), retry < 3 {
                        retry += 1
                        try await Task.sleep(nanoseconds: UInt64(pow(2, Double(retry))) * 1_000_000_000)
                        continue
                    }
                    throw CinemaError.permission(reason)
                }
                throw CinemaError.http(response.statusCode)
            }
            if let range {
                guard response.statusCode == 206,
                      response.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(range.lower)-\(range.upper)/") == true else {
                    throw CinemaError.incompleteRange
                }
            }
            let limit = range.map { Int($0.count) } ?? (8 * 1024 * 1024)
            guard data.count <= limit else { throw CinemaError.incompleteRange }
            if range != nil { PlaybackDiagnostics.shared.record("Drive", "Received bytes=\(data.count)") }
            return (data, response)
        }
    }
}

private struct DriveErrorEnvelope: Decodable {
    struct ErrorBody: Decodable {
        struct Reason: Decodable { let reason: String }
        let errors: [Reason]?
    }
    let error: ErrorBody
}

import Foundation

struct CloudDownloadConfiguration: Decodable, Sendable {
    let configured: Bool
    let serverClientID: String?
    let maxTaskBytes: Int64
    let seedRetentionHours: Int
    let driveRootName: String
}
struct CloudDownloadSession: Codable, Sendable {
    let sessionToken: String
    let userID: String
    let driveRootID: String
    let expiresAt: Double
}
struct CloudDownloadJob: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let state: String
    let pendingAction: String?
    let totalBytes: Int64
    let downloadedBytes: Int64
    let uploadedBytes: Int64
    let downloadProgress: Double
    let uploadProgress: Double
    let error: String?
    let driveFolderID: String?
    let cleanupAt: Double?
    let completedAt: Double?
    let localCleaned: Bool
    /// Bytes per second for the active phase; absent on servers that predate live rates.
    let downloadRate: Int64?
    let uploadRate: Int64?
    /// Lowercase hex BitTorrent info hash once known; absent on older servers.
    var infoHash: String? = nil
    var activeBytes: Int64? { state == "downloading" ? downloadedBytes : state == "uploading" ? uploadedBytes : nil }
    var serverRate: Int64? { state == "downloading" ? downloadRate : state == "uploading" ? uploadRate : nil }

    /// Produces an optimistic local copy for immediate UI updates while a remote action is in flight.
    func applyingOptimisticAction(_ action: String) -> CloudDownloadJob {
        switch action {
        case "pause":
            return CloudDownloadJob(
                id: id, name: name, state: "paused", pendingAction: pendingAction,
                totalBytes: totalBytes, downloadedBytes: downloadedBytes, uploadedBytes: uploadedBytes,
                downloadProgress: downloadProgress, uploadProgress: uploadProgress,
                error: error, driveFolderID: driveFolderID, cleanupAt: cleanupAt,
                completedAt: completedAt, localCleaned: localCleaned,
                downloadRate: nil, uploadRate: nil, infoHash: infoHash
            )
        case "resume":
            return CloudDownloadJob(
                id: id, name: name, state: "downloading", pendingAction: pendingAction,
                totalBytes: totalBytes, downloadedBytes: downloadedBytes, uploadedBytes: uploadedBytes,
                downloadProgress: downloadProgress, uploadProgress: uploadProgress,
                error: error, driveFolderID: driveFolderID, cleanupAt: cleanupAt,
                completedAt: completedAt, localCleaned: localCleaned,
                downloadRate: downloadRate, uploadRate: uploadRate, infoHash: infoHash
            )
        case "cancel":
            return CloudDownloadJob(
                id: id, name: name, state: "cancelled", pendingAction: pendingAction,
                totalBytes: totalBytes, downloadedBytes: downloadedBytes, uploadedBytes: uploadedBytes,
                downloadProgress: downloadProgress, uploadProgress: uploadProgress,
                error: error, driveFolderID: driveFolderID, cleanupAt: cleanupAt,
                completedAt: completedAt, localCleaned: localCleaned,
                downloadRate: nil, uploadRate: nil, infoHash: infoHash
            )
        case "retry":
            return CloudDownloadJob(
                id: id, name: name, state: "queued", pendingAction: pendingAction,
                totalBytes: totalBytes, downloadedBytes: downloadedBytes, uploadedBytes: uploadedBytes,
                downloadProgress: downloadProgress, uploadProgress: uploadProgress,
                error: nil, driveFolderID: driveFolderID, cleanupAt: cleanupAt,
                completedAt: completedAt, localCleaned: localCleaned,
                downloadRate: nil, uploadRate: nil, infoHash: infoHash
            )
        case "cleanup":
            return CloudDownloadJob(
                id: id, name: name, state: state, pendingAction: pendingAction,
                totalBytes: totalBytes, downloadedBytes: downloadedBytes, uploadedBytes: uploadedBytes,
                downloadProgress: downloadProgress, uploadProgress: uploadProgress,
                error: error, driveFolderID: driveFolderID, cleanupAt: cleanupAt,
                completedAt: completedAt, localCleaned: true,
                downloadRate: downloadRate, uploadRate: uploadRate, infoHash: infoHash
            )
        case "delete":
            return CloudDownloadJob(
                id: id, name: name, state: state == "uploaded" ? "uploaded" : "cancelled", pendingAction: nil,
                totalBytes: totalBytes, downloadedBytes: downloadedBytes, uploadedBytes: uploadedBytes,
                downloadProgress: downloadProgress, uploadProgress: uploadProgress,
                error: error, driveFolderID: driveFolderID, cleanupAt: nil,
                completedAt: completedAt, localCleaned: localCleaned,
                downloadRate: nil, uploadRate: nil, infoHash: infoHash
            )
        default:
            return self
        }
    }
}

extension CloudDownloadJob {
    /// Whether a scan of the download folder `root` listed a video this finished task uploaded. Drive can
    /// list a new file a little after the server reports the upload; such a scan is repeated. An episode
    /// joins the folder of its series, so a video counts only if Drive changed it around the time the
    /// task finished, not when an earlier episode arrived.
    func isListed(in snapshot: DriveLibrarySnapshot, root: String) -> Bool {
        guard let folder = driveFolderID else { return true }
        let parents = Dictionary(snapshot.folders.map { ($0.id, $0.parents?.first) }, uniquingKeysWith: { first, _ in first })
        // A folder outside this root (moved away in Drive) is nothing this scan can wait for.
        guard folder == root || parents.keys.contains(folder) else { return true }
        func inFolder(_ file: DriveFile) -> Bool {
            var current = file.parents?.first
            var seen: Set<String> = []
            while let id = current, seen.insert(id).inserted {
                if id == folder { return true }
                if id == root { return false }
                current = parents[id] ?? nil
            }
            return false
        }
        let since = completedAt.map { Date(timeIntervalSince1970: $0 - Self.listingWindow) }
        return snapshot.files.contains { file in
            guard file.isVideo, inFolder(file) else { return false }
            guard let since, let modified = file.modifiedTime.flatMap(Self.driveDate) else { return true }
            return modified >= since
        }
    }

    /// How long before the reported completion a task's last video may have finished uploading.
    static let listingWindow: TimeInterval = 10 * 60

    private static func driveDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

/// Reconciles optimistic local actions against overlapping server polls using monotonic
/// sequence numbers so stale polls never resurrect deleted tasks or overwrite in-flight changes.
struct CloudDownloadListState: Sendable {
    struct PendingDelete: Sendable {
        let job: CloudDownloadJob?
        let index: Int?
        let token: UUID
    }
    struct PendingMutation: Sendable {
        let action: String
        let original: CloudDownloadJob
        let optimistic: CloudDownloadJob
        let token: UUID
    }
    private struct SequencedJob: Sendable {
        let seq: UInt64
        let job: CloudDownloadJob
    }

    private(set) var jobs: [CloudDownloadJob] = []
    private(set) var seq: UInt64 = 0
    private(set) var pendingDeletes: [String: PendingDelete] = [:]
    private(set) var deletedAtSeq: [String: UInt64] = [:]
    private(set) var pendingMutations: [String: PendingMutation] = [:]
    private var mutatedAtSeq: [String: SequencedJob] = [:]
    private var addedAtSeq: [String: SequencedJob] = [:]

    private mutating func nextSeq() -> UInt64 {
        seq &+= 1
        return seq
    }

    mutating func reset(jobs: [CloudDownloadJob] = []) {
        self.jobs = jobs
        seq = 0
        pendingDeletes.removeAll()
        deletedAtSeq.removeAll()
        pendingMutations.removeAll()
        mutatedAtSeq.removeAll()
        addedAtSeq.removeAll()
    }

    mutating func beginPoll() -> UInt64 {
        nextSeq()
    }

    /// Optimistically removes `jobID` from `jobs` and records a pending deletion guard.
    /// Returns nil only if `jobID` already has a deletion in flight.
    mutating func beginDelete(jobID: String) -> PendingDelete? {
        guard pendingDeletes[jobID] == nil else { return nil }
        pendingMutations[jobID] = nil
        mutatedAtSeq[jobID] = nil
        addedAtSeq[jobID] = nil
        let token = UUID()
        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            let removed = jobs.remove(at: index)
            let pending = PendingDelete(job: removed, index: index, token: token)
            pendingDeletes[jobID] = pending
            return pending
        }
        let pending = PendingDelete(job: nil, index: nil, token: token)
        pendingDeletes[jobID] = pending
        return pending
    }

    mutating func commitDelete(jobID: String, token: UUID) {
        guard pendingDeletes[jobID]?.token == token else { return }
        pendingDeletes[jobID] = nil
        deletedAtSeq[jobID] = nextSeq()
    }

    @discardableResult
    mutating func rollbackDelete(jobID: String, token: UUID) -> CloudDownloadJob? {
        guard let pending = pendingDeletes[jobID], pending.token == token else { return nil }
        pendingDeletes[jobID] = nil
        guard let job = pending.job else { return nil }
        if !jobs.contains(where: { $0.id == jobID }) {
            let insertionIndex = min(pending.index ?? 0, jobs.count)
            jobs.insert(job, at: insertionIndex)
        }
        return job
    }

    /// Optimistically patches `jobID` for a non-delete action (`pause`, `resume`, `cancel`, `retry`, `cleanup`).
    mutating func beginMutation(action: String, jobID: String) -> PendingMutation? {
        guard pendingDeletes[jobID] == nil, pendingMutations[jobID] == nil,
              let index = jobs.firstIndex(where: { $0.id == jobID }) else { return nil }
        let original = jobs[index]
        let optimistic = original.applyingOptimisticAction(action)
        jobs[index] = optimistic
        let pending = PendingMutation(action: action, original: original, optimistic: optimistic, token: UUID())
        pendingMutations[jobID] = pending
        return pending
    }

    mutating func commitMutation(jobID: String, token: UUID, serverJob: CloudDownloadJob) {
        guard pendingMutations[jobID]?.token == token else { return }
        pendingMutations[jobID] = nil
        guard pendingDeletes[jobID] == nil else { return }
        mutatedAtSeq[jobID] = SequencedJob(seq: nextSeq(), job: serverJob)
        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[index] = serverJob
        }
    }

    @discardableResult
    mutating func rollbackMutation(jobID: String, token: UUID) -> CloudDownloadJob? {
        guard let pending = pendingMutations[jobID], pending.token == token else { return nil }
        pendingMutations[jobID] = nil
        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[index] = pending.original
        }
        return pending.original
    }

    mutating func recordAdded(_ job: CloudDownloadJob) {
        deletedAtSeq[job.id] = nil
        guard pendingDeletes[job.id] == nil else { return }
        addedAtSeq[job.id] = SequencedJob(seq: nextSeq(), job: job)
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index] = job
        } else {
            jobs.insert(job, at: 0)
        }
    }

    mutating func recordUpdated(_ job: CloudDownloadJob) {
        guard pendingDeletes[job.id] == nil else { return }
        mutatedAtSeq[job.id] = SequencedJob(seq: nextSeq(), job: job)
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index] = job
        }
    }

    /// Applies a polled job list taken at `pollSeq`, protecting optimistic deletes,
    /// in-flight mutations, and recently added tasks from stale responses.
    @discardableResult
    mutating func applyPoll(_ serverJobs: [CloudDownloadJob], pollSeq: UInt64) -> [CloudDownloadJob] {
        let serverIDs = Set(serverJobs.map(\.id))
        var merged: [CloudDownloadJob] = []
        merged.reserveCapacity(serverJobs.count + addedAtSeq.count)

        for serverJob in serverJobs {
            let id = serverJob.id
            if pendingDeletes[id] != nil { continue }
            if let commitSeq = deletedAtSeq[id], commitSeq > pollSeq { continue }
            if let pending = pendingMutations[id] {
                merged.append(pending.optimistic)
                continue
            }
            if let recent = mutatedAtSeq[id], recent.seq > pollSeq {
                merged.append(recent.job)
                continue
            }
            merged.append(serverJob)
        }

        // Keep tasks added after `pollSeq` until a subsequent poll includes them.
        let recentAdditions = addedAtSeq.values
            .filter { $0.seq > pollSeq && !serverIDs.contains($0.job.id) && pendingDeletes[$0.job.id] == nil && (deletedAtSeq[$0.job.id] ?? 0) <= pollSeq }
            .sorted { $0.seq > $1.seq }
            .map(\.job)
        if !recentAdditions.isEmpty {
            merged.insert(contentsOf: recentAdditions, at: 0)
        }

        // Prune completed sequence guards once a newer poll has observed server truth.
        for (id, commitSeq) in deletedAtSeq where pollSeq >= commitSeq && !serverIDs.contains(id) {
            deletedAtSeq[id] = nil
        }
        for (id, entry) in mutatedAtSeq where pollSeq >= entry.seq {
            mutatedAtSeq[id] = nil
        }
        for (id, entry) in addedAtSeq where pollSeq >= entry.seq {
            addedAtSeq[id] = nil
        }

        jobs = merged
        return merged
    }
}
/// A personal token for AI clients on the MCP endpoint. The secret itself is returned only once.
struct AIAccessToken: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let created: Double
    let lastUsed: Double?
    /// Present only in the response that created it.
    let token: String?
}
/// Per-account limits; nil limits are unlimited. Absent on servers that predate quotas.
struct CloudDownloadQuota: Codable, Equatable, Sendable {
    let taskLimitBytes: Int64?
    let monthlyLimitBytes: Int64?
    let monthlyUsedBytes: Int64
    let periodEnd: Double
}
/// Prefers the server's live rate, otherwise estimates from byte counts seen across recent polls.
struct TransferRateEstimator: Sendable {
    private var samples: [String: [(time: Date, bytes: Int64)]] = [:]
    var window: TimeInterval = 20
    var minimumSpan: TimeInterval = 4
    mutating func update(_ jobs: [CloudDownloadJob], now: Date = .now) -> [String: Int64] {
        var rates: [String: Int64] = [:]
        var kept: [String: [(time: Date, bytes: Int64)]] = [:]
        for job in jobs {
            guard let bytes = job.activeBytes else { continue }
            let key = job.id + ":" + job.state
            let history = (samples[key] ?? []).filter { now.timeIntervalSince($0.time) <= window && $0.bytes <= bytes } + [(now, bytes)]
            kept[key] = history
            if let rate = job.serverRate { rates[job.id] = max(0, rate) }
            else if let first = history.first, now.timeIntervalSince(first.time) >= minimumSpan {
                rates[job.id] = Int64(Double(bytes - first.bytes) / now.timeIntervalSince(first.time))
            }
        }
        samples = kept
        return rates
    }
}
final class CloudDownloadRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let next = request.url,
              next.scheme == "https", next.host == original.host, next.port == original.port else {
            completionHandler(nil); return
        }
        completionHandler(request)
    }
}
actor CloudDownloadClient {
    private struct Failure: Decodable { let detail: String }
    /// Outcome of posting a job action; `.alreadyDeleted` treats HTTP 404 on `"delete"` as idempotent success.
    enum ActionOutcome: Sendable {
        case updated(CloudDownloadJob)
        case alreadyDeleted
    }
    /// Server set at build time through `DRIVECINEMA_SERVER` (host and path, no scheme);
    /// empty when not configured, so the user enters an address in Settings.
    static let defaultBaseURL = serverURL(fromBuildSetting: Bundle.main.object(forInfoDictionaryKey: "DriveCinemaServer") as? String)
    static let previousBaseURL = serverURL(fromBuildSetting: Bundle.main.object(forInfoDictionaryKey: "DriveCinemaPreviousServer") as? String)
    static func serverURL(fromBuildSetting value: String?) -> String {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return "" }
        return trimmed.contains("://") ? trimmed : "https://" + trimmed
    }
    /// A build can move its own backend without replacing a user-configured service.
    /// Sessions stay scoped to their original endpoint; the new endpoint requires authorization.
    static func migratedEndpoint(saved: String?, defaultURL: String, previousURL: String) -> String {
        guard let saved else { return defaultURL }
        guard !previousURL.isEmpty, !defaultURL.isEmpty,
              let old = try? validatedBaseURL(previousURL),
              let current = try? validatedBaseURL(saved), current == old,
              let replacement = try? validatedBaseURL(defaultURL) else { return saved }
        return replacement.absoluteString
    }
    private let baseURL: URL
    private let session: URLSession
    private let ownsSession: Bool
    init(baseURL: String, session: URLSession? = nil) throws {
        self.baseURL = try Self.validatedBaseURL(baseURL)
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 45
            self.session = URLSession(configuration: configuration, delegate: CloudDownloadRedirectPolicy(), delegateQueue: nil)
            self.ownsSession = true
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
    static func validatedBaseURL(_ value: String) throws -> URL {
        guard var parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.path.contains("/transmission/") else {
            throw CinemaError.configuration("请填写 App 云端下载服务的 HTTPS 地址，这里不是 Transmission 9091 管理接口。")
        }
        parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !parts.path.isEmpty { parts.path = "/" + parts.path }
        guard let url = parts.url else { throw CinemaError.invalidResponse }
        return url
    }
    /// Magnet links in pasted text, in paste order and without duplicates; links may be
    /// separated by whitespace, commas or nothing at all.
    static func magnetLinks(in text: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: #"magnet:\?(?:(?!magnet:\?)[^\s,，;；"'<>])+"#, options: .caseInsensitive)
        var seen = Set<String>()
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let link = String(text[range])
            return seen.insert(link).inserted ? link : nil
        }
    }
    func configuration() async throws -> CloudDownloadConfiguration { try await request(path: "v1/config") }
    func authorize(code: String) async throws -> CloudDownloadSession {
        try await request(path: "v1/auth/google", body: ["serverAuthCode":code])
    }
    func deleteAccount(token: String) async throws {
        struct Response: Decodable { let accepted: Bool }
        let response: Response = try await request(path: "v1/account/delete", token: token, body: [:])
        guard response.accepted else { throw CinemaError.invalidResponse }
    }
    func jobs(token: String) async throws -> (jobs: [CloudDownloadJob], quota: CloudDownloadQuota?) {
        struct Response: Decodable { let jobs: [CloudDownloadJob]; let quota: CloudDownloadQuota? }
        let value: Response = try await request(path: "v1/jobs", token: token)
        return (value.jobs, value.quota)
    }
    func add(kind: String, source: String, requestID: UUID, token: String) async throws -> CloudDownloadJob {
        try await request(path: "v1/jobs", token: token, body: ["clientRequestID":requestID.uuidString,"kind":kind,"source":source])
    }
    func action(_ action: String, jobID: String, token: String) async throws -> CloudDownloadJob {
        guard UUID(uuidString: jobID) != nil else { throw CinemaError.invalidResponse }
        return try await request(path: "v1/jobs/\(jobID)/actions", token: token, body: ["action":action])
    }
    func performAction(_ action: String, jobID: String, token: String) async throws -> ActionOutcome {
        guard UUID(uuidString: jobID) != nil else { throw CinemaError.invalidResponse }
        let (data, response) = try await rawRequest(path: "v1/jobs/\(jobID)/actions", token: token, body: ["action": action])
        if action == "delete" && response.statusCode == 404 {
            return .alreadyDeleted
        }
        try validateStatus(response, data: data)
        return .updated(try JSONDecoder().decode(CloudDownloadJob.self, from: data))
    }
    /// Where MCP clients connect.
    var mcpURL: URL { baseURL.appendingPathComponent("mcp") }
    func aiTokens(token: String) async throws -> [AIAccessToken] {
        struct Response: Decodable { let tokens: [AIAccessToken] }
        let value: Response = try await request(path: "v1/ai-tokens", token: token)
        return value.tokens
    }
    func createAIToken(label: String, token: String) async throws -> AIAccessToken {
        try await request(path: "v1/ai-tokens", token: token, body: ["label": label])
    }
    func revokeAIToken(id: String, token: String) async throws {
        struct Response: Decodable { let revoked: Bool }
        guard UUID(uuidString: id) != nil else { throw CinemaError.invalidResponse }
        let _: Response = try await request(path: "v1/ai-tokens/\(id)/revoke", token: token, body: [:])
    }
    private func rawRequest(path: String, token: String? = nil, body: [String:String]? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.setValue("DriveCinema", forHTTPHeaderField: "X-Requested-With")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await load(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw CinemaError.invalidResponse }
        return (data, http)
    }
    private func validateStatus(_ response: HTTPURLResponse, data: Data) throws {
        guard (200...299).contains(response.statusCode) else {
            if response.statusCode == 401 { throw CinemaError.configuration("云端下载会话已过期，请重新授权。") }
            let detail = (try? JSONDecoder().decode(Failure.self, from: data))?.detail
            throw CinemaError.configuration(detail.map { String($0.prefix(300)) } ?? "云端服务请求失败（HTTP \(response.statusCode)）。")
        }
    }
    private func request<Response: Decodable>(path: String, token: String? = nil, body: [String:String]? = nil) async throws -> Response {
        let (data, response) = try await rawRequest(path: path, token: token, body: body)
        try validateStatus(response, data: data)
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        // A lost connection can be transient (including during a VPN route change).
        // Never replay POSTs: the OAuth code may already have been consumed.
        for attempt in 0...2 {
            try Task.checkCancellation()
            do { return try await session.data(for: request) }
            catch {
                let failure = error as NSError
                guard request.httpMethod == "GET", attempt < 2,
                      failure.domain == NSURLErrorDomain, failure.code == NSURLErrorNetworkConnectionLost else { throw error }
                try await Task.sleep(nanoseconds: attempt == 0 ? 250_000_000 : 750_000_000)
            }
        }
        throw CinemaError.invalidResponse
    }
}

extension CloudDownloadClient {
    /// The cloud-download server to use: the saved address, else the build-time default.
    static func endpoint(in defaults: UserDefaults, defaultURL: String = defaultBaseURL,
                         previousURL: String = previousBaseURL) -> String {
        let saved = defaults.string(forKey: "cloudDownload.baseURL")
        let resolved = migratedEndpoint(saved: saved, defaultURL: defaultURL, previousURL: previousURL)
        if let saved, saved != resolved { defaults.set(resolved, forKey: "cloudDownload.baseURL") }
        return resolved
    }
}

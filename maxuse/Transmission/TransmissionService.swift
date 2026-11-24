import Foundation
import Combine
import CryptoKit

@MainActor protocol CloudDownloadAuthorizing: AnyObject {
    var accountID: String? { get }
    func signIn(serverClientID: String) async throws -> String
}

private struct CloudDownloadSnapshot: Codable, Sendable {
    let jobs: [CloudDownloadJob]
    let quota: CloudDownloadQuota?
}

private final class CloudDownloadSnapshotStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DriveCinema.CloudDownloadSnapshotStore", qos: .utility)
    private var lastSaved: [URL: Data] = [:]
    private var minEpoch: UInt64 = 0

    func seed(_ data: Data, for url: URL) {
        queue.async {
            self.lastSaved[url] = data
        }
    }

    func saveAsync(_ snapshot: CloudDownloadSnapshot, to url: URL, epoch: UInt64) {
        queue.async {
            self.write(snapshot, to: url, epoch: epoch)
        }
    }

    func save(_ snapshot: CloudDownloadSnapshot, to url: URL, epoch: UInt64) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.write(snapshot, to: url, epoch: epoch)
                continuation.resume()
            }
        }
    }

    func removeFile(at url: URL, epoch: UInt64) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.minEpoch = max(self.minEpoch, epoch)
                self.lastSaved[url] = nil
                try? FileManager.default.removeItem(at: url)
                continuation.resume()
            }
        }
    }

    func clearDirectory(_ directory: URL, epoch: UInt64) {
        queue.sync {
            self.minEpoch = max(self.minEpoch, epoch)
            self.lastSaved.removeAll()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func write(_ snapshot: CloudDownloadSnapshot, to url: URL, epoch: UInt64) {
        guard epoch >= minEpoch else { return }
        guard let data = try? JSONEncoder().encode(snapshot), lastSaved[url] != data else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            lastSaved[url] = data
        } catch { /* A cache write must not fail a successful poll. */ }
    }
}

@MainActor final class CloudDownloadModel: ObservableObject {
    @Published private(set) var jobs: [CloudDownloadJob] = []
    @Published private(set) var session: CloudDownloadSession?
    @Published private(set) var configuration: CloudDownloadConfiguration?
    @Published private(set) var rates: [String: Int64] = [:]
    @Published private(set) var quota: CloudDownloadQuota?
    @Published private(set) var pendingActions: [String: String] = [:]
    private var listState = CloudDownloadListState()
    private var estimator = TransferRateEstimator()
    private let httpSession: URLSession?
    private let defaultServerClientID: String?
    private let demo: Bool
    var isDemo: Bool { demo }
    /// Last job list per account and server, shown on launch until the first poll answers.
    private let cacheDirectory: URL?
    private let snapshotStore = CloudDownloadSnapshotStore()
    private var snapshotEpoch: UInt64 = 0
    private var cachedClient: (endpoint: String, client: CloudDownloadClient)?
    private var inflightRefresh: (generation: UUID, task: Task<Void, Never>)?

    var hasPendingActions: Bool {
        !pendingActions.isEmpty || jobs.contains { $0.pendingAction != nil }
    }

    func pendingAction(for jobID: String) -> String? {
        pendingActions[jobID] ?? jobs.first(where: { $0.id == jobID })?.pendingAction
    }

    static var defaultCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("DriveCinema/CloudDownloads", isDirectory: true)
    }
    init(session: URLSession? = nil, defaultServerClientID: String? = Bundle.main.object(forInfoDictionaryKey: "GIDServerClientID") as? String,
         cacheDirectory: URL? = nil, demo: Bool = false) {
        httpSession = session
        self.defaultServerClientID = defaultServerClientID
        self.cacheDirectory = cacheDirectory
        self.demo = demo
    }
    @Published var error: String? {
        didSet {
            if error == nil { stickyError = false }
        }
    }
    private(set) var lastRefreshError: String?
    private var stickyError = false
    /// Reserved for account-level OAuth authorization and account deletion (never individual job actions).
    @Published var busy = false
    private var generation = UUID()
    private var account: String?
    private var endpoint = CloudDownloadClient.defaultBaseURL

    private func client(for targetEndpoint: String? = nil) throws -> CloudDownloadClient {
        let target = targetEndpoint ?? endpoint
        let canonical = try CloudDownloadClient.validatedBaseURL(target).absoluteString
        if let cached = cachedClient, cached.endpoint == canonical {
            return cached.client
        }
        cachedClient?.client.invalidate()
        let fresh = try CloudDownloadClient(baseURL: target, session: httpSession)
        cachedClient = (canonical, fresh)
        return fresh
    }

    func restore(account: String?, endpoint: String) {
        if demo {
            guard self.account != account || session == nil else { return }
            generation = UUID(); self.account = account; self.endpoint = DemoServices.endpoint
            inflightRefresh?.task.cancel(); inflightRefresh = nil
            session = account == DemoLibrary.account ? CloudDownloadSession(sessionToken: "offline-demo-only", userID: DemoLibrary.account,
                driveRootID: "demo-downloads", expiresAt: Date().addingTimeInterval(86400).timeIntervalSince1970) : nil
            listState.reset()
            jobs = []; configuration = nil; quota = nil; error = nil; lastRefreshError = nil; rates = [:]; pendingActions = [:]
            return
        }
        // The same shared model is used by sign-in and the download tab. Reappearing
        // views must not discard a session that sign-in just established.
        if self.account == account, self.endpoint == endpoint,
           let session, session.expiresAt > Date().timeIntervalSince1970 { return }
        if self.endpoint != endpoint || account == nil {
            cachedClient?.client.invalidate()
            cachedClient = nil
        }
        generation = UUID(); self.account = account; self.endpoint = endpoint
        inflightRefresh?.task.cancel(); inflightRefresh = nil
        listState.reset()
        jobs = []; session = nil; configuration = nil; error = nil; lastRefreshError = nil; rates = [:]; quota = nil; pendingActions = [:]
        estimator = TransferRateEstimator()
        guard let account else { return }
        let data = Data(KeychainStore.read(key(account: account)).utf8)
        if let value = try? JSONDecoder().decode(CloudDownloadSession.self, from: data),
           value.userID == account, value.expiresAt > Date().timeIntervalSince1970 {
            session = value
            if let url = snapshotURL(account: account), let data = try? Data(contentsOf: url),
               let saved = try? JSONDecoder().decode(CloudDownloadSnapshot.self, from: data) {
                listState.reset(jobs: saved.jobs)
                jobs = saved.jobs; quota = saved.quota
                snapshotStore.seed(data, for: url)
            }
        }
    }

    private func snapshotURL(account: String) -> URL? {
        cacheDirectory?.appendingPathComponent(key(account: account)).appendingPathExtension("json")
    }

    private func scheduleSaveSnapshot() {
        guard let account, let url = snapshotURL(account: account) else { return }
        let snapshot = CloudDownloadSnapshot(jobs: jobs, quota: quota)
        snapshotStore.saveAsync(snapshot, to: url, epoch: snapshotEpoch)
    }

    private func saveSnapshotNow() async {
        guard let account, let url = snapshotURL(account: account) else { return }
        let snapshot = CloudDownloadSnapshot(jobs: jobs, quota: quota)
        await snapshotStore.save(snapshot, to: url, epoch: snapshotEpoch)
    }

    /// Removes every saved job list, e.g. on sign-out.
    func clearCache() {
        guard let cacheDirectory else { return }
        snapshotEpoch &+= 1
        snapshotStore.clearDirectory(cacheDirectory, epoch: snapshotEpoch)
    }

    func refresh() async {
        let captured = generation
        if let existing = inflightRefresh, existing.generation == captured {
            await existing.task.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh(captured: captured)
        }
        inflightRefresh = (captured, task)
        await task.value
        if inflightRefresh?.generation == captured {
            inflightRefresh = nil
        }
    }

    private func performRefresh(captured: UUID) async {
        do {
            let client = try self.client()
            if configuration == nil {
                let value = try await client.configuration()
                guard captured == generation else { return }
                configuration = value
            }
            if let session {
                let pollSeq = listState.beginPoll()
                let values = try await client.jobs(token: session.sessionToken)
                guard captured == generation else { return }
                let merged = listState.applyPoll(values.jobs, pollSeq: pollSeq)
                // An unchanged poll must not redraw every screen that watches the downloads.
                if merged != jobs { jobs = merged }
                if values.quota != quota { quota = values.quota }
                lastRefreshError = nil
                if !stickyError, error != nil { error = nil }
                var updatedRates = estimator.update(merged)
                for (id, pending) in listState.pendingMutations where pending.action == "pause" || pending.action == "cancel" || pending.action == "retry" {
                    updatedRates[id] = nil
                }
                for job in merged where job.pendingAction == "pause" || job.pendingAction == "cancel" || job.pendingAction == "retry" {
                    updatedRates[job.id] = nil
                }
                if updatedRates != rates { rates = updatedRates }
                await saveSnapshotNow()
            }
        } catch {
            if captured == generation && !Task.isCancelled {
                if !Self.isCancellation(error) {
                    lastRefreshError = (error as? CinemaError)?.localizedDescription ?? "云端服务暂时无法连接，请检查网络后重试。"
                }
                show(error)
            }
        }
    }

    func authorize(auth: any CloudDownloadAuthorizing) async throws {
        if demo { restore(account: auth.accountID, endpoint: DemoServices.endpoint); await refresh(); return }
        guard !busy else { return }
        busy = true; defer { busy = false }
        let selectedEndpoint = endpoint
        let client = try self.client(for: selectedEndpoint)
        let serverClientID: String
        let loginConfiguration: CloudDownloadConfiguration?
        if try CloudDownloadClient.validatedBaseURL(selectedEndpoint).absoluteString == CloudDownloadClient.defaultBaseURL,
           let bundledID = defaultServerClientID, bundledID.hasSuffix(".apps.googleusercontent.com"),
           !bundledID.contains("$("), !bundledID.contains("UNCONFIGURED") {
            // Opening Google sign-in must not depend on a separate service being reachable.
            // Custom endpoints must still supply their own client ID.
            serverClientID = bundledID
            loginConfiguration = nil
        } else {
            let value: CloudDownloadConfiguration
            do { value = try await client.configuration() }
            catch { throw Self.loginError(error, stage: "读取云端登录配置", host: clientHost(selectedEndpoint)) }
            guard value.configured, let id = value.serverClientID else {
                throw CinemaError.configuration("服务器还没有配置 Google Web OAuth。")
            }
            serverClientID = id; loginConfiguration = value
        }
        try Task.checkCancellation()
        guard endpoint == selectedEndpoint else { throw CinemaError.configuration("服务器已改变，请重新登录。") }
        let code: String
        do { code = try await auth.signIn(serverClientID: serverClientID) }
        catch { throw Self.loginError(error, stage: "连接 Google 登录", host: "Google") }
        try Task.checkCancellation()
        guard let identity = auth.accountID else { throw CinemaError.notSignedIn }
        let value: CloudDownloadSession
        do { value = try await client.authorize(code: code) }
        catch { throw Self.loginError(error, stage: "Google 账号已登录，连接云端下载服务", host: clientHost(selectedEndpoint)) }
        guard value.userID == identity, auth.accountID == identity, endpoint == selectedEndpoint else {
            throw CinemaError.configuration("账号或服务器已改变，请重新连接云端下载。")
        }
        restore(account: identity, endpoint: selectedEndpoint)
        try KeychainStore.write(String(decoding: try JSONEncoder().encode(value), as: UTF8.self), key: key(account: identity))
        session = value; self.configuration = loginConfiguration; error = nil
        await refresh()
    }

    private func clientHost(_ endpoint: String) -> String { URL(string: endpoint)?.host ?? "云端服务" }

    private static func loginError(_ error: Error, stage: String, host: String) -> Error {
        if error is CancellationError { return error }
        var failure = error as NSError
        // Google SDK errors can wrap a URL loading error.
        for _ in 0..<4 {
            if failure.domain == NSURLErrorDomain {
                if failure.code == NSURLErrorCancelled { return CancellationError() }
                let reason = failure.code == NSURLErrorNetworkConnectionLost ? "连接中途断开" : "网络请求失败"
                return CinemaError.configuration("\(stage)失败：\(reason)（\(failure.code)，\(host)）。请重试；若持续失败，请检查 VPN 分流规则或更换网络。")
            }
            guard let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            failure = underlying
        }
        return error
    }

    func deleteAccount(auth: any CloudDownloadAuthorizing) async throws {
        guard let confirmedIdentity = auth.accountID else { throw CinemaError.notSignedIn }
        if session == nil { try await authorize(auth: auth) }
        guard let session, let identity = auth.accountID, identity == confirmedIdentity, identity == session.userID else {
            throw CinemaError.configuration("账号已变化，请重新确认要删除的账号。")
        }
        guard !busy else { return }
        busy = true; defer { busy = false }
        let captured = generation
        let selectedEndpoint = endpoint
        try await self.client(for: selectedEndpoint).deleteAccount(token: session.sessionToken)
        guard captured == generation, auth.accountID == identity else { return }
        if !demo { try KeychainStore.write("", key: key(account: identity)) }
        if let url = snapshotURL(account: identity) {
            snapshotEpoch &+= 1
            let epoch = snapshotEpoch
            await snapshotStore.removeFile(at: url, epoch: epoch)
        }
        restore(account: nil, endpoint: selectedEndpoint)
    }

    struct NewJob: Identifiable, Sendable { let id: UUID; let kind: String; let source: String; let label: String }

    /// Submits each job concurrently so one rejected link does not block the rest.
    /// Returns error messages keyed by job ID; an empty result means everything was added.
    func add(_ newJobs: [NewJob]) async -> [UUID: String] {
        guard let session else { return Dictionary(uniqueKeysWithValues: newJobs.map { ($0.id, "请先授权云端下载。") }) }
        guard !newJobs.isEmpty else { return [:] }
        let captured = generation
        let selectedEndpoint = endpoint
        let token = session.sessionToken
        let client: CloudDownloadClient
        do {
            client = try self.client(for: selectedEndpoint)
        } catch {
            let message = (error as? CinemaError)?.localizedDescription ?? "提交失败，请稍后重试。"
            return Dictionary(uniqueKeysWithValues: newJobs.map { ($0.id, message) })
        }

        let results: [(Int, UUID, Result<CloudDownloadJob, Error>)] = await withTaskGroup(
            of: (Int, UUID, Result<CloudDownloadJob, Error>).self
        ) { group in
            for (index, job) in newJobs.enumerated() {
                group.addTask {
                    do {
                        let created = try await client.add(kind: job.kind, source: job.source, requestID: job.id, token: token)
                        return (index, job.id, .success(created))
                    } catch {
                        return (index, job.id, .failure(error))
                    }
                }
            }
            var collected: [(Int, UUID, Result<CloudDownloadJob, Error>)] = []
            collected.reserveCapacity(newJobs.count)
            for await entry in group { collected.append(entry) }
            return collected
        }

        var failures: [UUID: String] = [:]
        var created: [(Int, CloudDownloadJob)] = []
        for (index, id, result) in results {
            switch result {
            case .success(let job):
                created.append((index, job))
            case .failure(let error):
                failures[id] = (error as? CinemaError)?.localizedDescription ?? "提交失败，请稍后重试。"
            }
        }

        if captured == generation && !created.isEmpty {
            // Insert newest-first while preserving the user's submission order for a batch.
            for (_, job) in created.sorted(by: { $0.0 > $1.0 }) {
                listState.recordAdded(job)
            }
            jobs = listState.jobs
            scheduleSaveSnapshot()
        }
        return failures
    }

    /// Synchronously applies the optimistic update for `action` on `job` and starts a
    /// model-owned background task for the network request so it survives view navigation.
    @discardableResult
    func startAction(_ action: String, job: CloudDownloadJob) -> Task<Void, Never> {
        guard let session else {
            self.error = "请先在「云端下载」中完成授权。"
            return Task {}
        }
        let captured = generation
        let selectedEndpoint = endpoint
        let token = session.sessionToken

        if action == "delete" {
            guard let op = listState.beginDelete(jobID: job.id) else { return Task {} }
            jobs = listState.jobs
            rates[job.id] = nil
            pendingActions[job.id] = nil
            scheduleSaveSnapshot()

            return Task { [weak self] in
                guard let self else { return }
                do {
                    let client = try self.client(for: selectedEndpoint)
                    _ = try await client.performAction("delete", jobID: job.id, token: token)
                    guard self.generation == captured else { return }
                    self.listState.commitDelete(jobID: job.id, token: op.token)
                    self.scheduleSaveSnapshot()
                } catch {
                    guard self.generation == captured else { return }
                    if Self.isCancellation(error) {
                        if self.listState.rollbackDelete(jobID: job.id, token: op.token) != nil {
                            self.jobs = self.listState.jobs
                            self.scheduleSaveSnapshot()
                        }
                        return
                    }
                    if let restored = self.listState.rollbackDelete(jobID: job.id, token: op.token) {
                        self.jobs = self.listState.jobs
                        self.scheduleSaveSnapshot()
                        let reason = (error as? CinemaError)?.localizedDescription ?? "云端服务暂时无法连接，请检查网络后重试。"
                        self.error = "删除「\(restored.name)」失败：\(reason)"
                        self.stickyError = true
                    } else {
                        self.show(error, sticky: true)
                    }
                    await self.refresh()
                }
            }
        }

        guard let op = listState.beginMutation(action: action, jobID: job.id) else { return Task {} }
        jobs = listState.jobs
        pendingActions[job.id] = action
        if action == "pause" || action == "cancel" || action == "retry" {
            rates[job.id] = nil
        }
        scheduleSaveSnapshot()

        return Task { [weak self] in
            guard let self else { return }
            do {
                let client = try self.client(for: selectedEndpoint)
                let outcome = try await client.performAction(action, jobID: job.id, token: token)
                guard self.generation == captured,
                      self.listState.pendingMutations[job.id]?.token == op.token else { return }
                self.pendingActions[job.id] = nil
                if case .updated(let updatedJob) = outcome {
                    self.listState.commitMutation(jobID: job.id, token: op.token, serverJob: updatedJob)
                    self.jobs = self.listState.jobs
                    if updatedJob.pendingAction == "pause" || updatedJob.pendingAction == "cancel" || updatedJob.pendingAction == "retry"
                        || updatedJob.state == "paused" || updatedJob.state == "cancelled" {
                        self.rates[job.id] = nil
                    }
                    self.scheduleSaveSnapshot()
                }
            } catch {
                guard self.generation == captured else { return }
                guard self.listState.rollbackMutation(jobID: job.id, token: op.token) != nil else { return }
                self.pendingActions[job.id] = nil
                self.jobs = self.listState.jobs
                self.scheduleSaveSnapshot()
                if !Self.isCancellation(error) {
                    self.show(error, sticky: true)
                    await self.refresh()
                }
            }
        }
    }

    func action(_ action: String, job: CloudDownloadJob) async {
        let task = startAction(action, job: job)
        await task.value
    }

    /// Runs a job action with optimistic state tracking and returns the updated job; throws the
    /// server's message.
    @discardableResult
    func perform(_ action: String, jobID: String) async throws -> CloudDownloadJob {
        guard let session else { throw CinemaError.configuration("请先在「云端下载」中完成授权。") }
        let captured = generation
        let selectedEndpoint = endpoint
        let client = try self.client(for: selectedEndpoint)

        if action == "delete" {
            let existingPendingJob = listState.pendingDeletes[jobID]?.job
            let op = listState.beginDelete(jobID: jobID)
            if op != nil {
                jobs = listState.jobs
                rates[jobID] = nil
                pendingActions[jobID] = nil
                scheduleSaveSnapshot()
            }
            do {
                let outcome = try await client.performAction("delete", jobID: jobID, token: session.sessionToken)
                if generation == captured, let op {
                    listState.commitDelete(jobID: jobID, token: op.token)
                    scheduleSaveSnapshot()
                }
                switch outcome {
                case .updated(let job):
                    return job
                case .alreadyDeleted:
                    if let removed = op?.job ?? existingPendingJob {
                        return removed.applyingOptimisticAction("delete")
                    }
                    throw CinemaError.configuration("任务不存在。")
                }
            } catch {
                if generation == captured, let op {
                    if listState.rollbackDelete(jobID: jobID, token: op.token) != nil {
                        jobs = listState.jobs
                        scheduleSaveSnapshot()
                    }
                }
                throw error
            }
        }

        let op = listState.beginMutation(action: action, jobID: jobID)
        if op != nil {
            jobs = listState.jobs
            pendingActions[jobID] = action
            if action == "pause" || action == "cancel" || action == "retry" {
                rates[jobID] = nil
            }
            scheduleSaveSnapshot()
        }
        do {
            let outcome = try await client.performAction(action, jobID: jobID, token: session.sessionToken)
            guard case .updated(let updatedJob) = outcome else {
                throw CinemaError.invalidResponse
            }
            if generation == captured {
                if let op {
                    guard listState.pendingMutations[jobID]?.token == op.token else { return updatedJob }
                    pendingActions[jobID] = nil
                    listState.commitMutation(jobID: jobID, token: op.token, serverJob: updatedJob)
                } else {
                    if listState.pendingMutations[jobID] == nil {
                        pendingActions[jobID] = nil
                    }
                    listState.recordUpdated(updatedJob)
                }
                jobs = listState.jobs
                if updatedJob.pendingAction == "pause" || updatedJob.pendingAction == "cancel" || updatedJob.pendingAction == "retry"
                    || updatedJob.state == "paused" || updatedJob.state == "cancelled" {
                    rates[jobID] = nil
                }
                scheduleSaveSnapshot()
            }
            return updatedJob
        } catch {
            if generation == captured {
                if let op {
                    if listState.rollbackMutation(jobID: jobID, token: op.token) != nil {
                        pendingActions[jobID] = nil
                        jobs = listState.jobs
                        scheduleSaveSnapshot()
                    }
                } else if listState.pendingMutations[jobID] == nil {
                    pendingActions[jobID] = nil
                }
            }
            throw error
        }
    }

    /// A client and session token for account-level calls outside the job list.
    func authorizedClient() throws -> (client: CloudDownloadClient, token: String) {
        guard let session else { throw CinemaError.configuration("请先在「云端下载」中完成授权。") }
        return (try self.client(), session.sessionToken)
    }

    /// Adds one job and patches the local list directly; throws the server's message.
    func submit(kind: String, source: String, requestID: UUID = UUID()) async throws -> CloudDownloadJob {
        guard let session else { throw CinemaError.configuration("请先在「云端下载」中完成授权。") }
        let captured = generation
        let job = try await self.client().add(kind: kind, source: source, requestID: requestID, token: session.sessionToken)
        if captured == generation {
            listState.recordAdded(job)
            jobs = listState.jobs
            scheduleSaveSnapshot()
        }
        return job
    }

    private func key(account: String) -> String {
        let canonical = (try? CloudDownloadClient.validatedBaseURL(endpoint).absoluteString) ?? endpoint
        let digest = SHA256.hash(data: Data((canonical + "|" + account).utf8)).map { String(format: "%02x", $0) }.joined()
        return "cloud-download.session." + digest
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private func show(_ error: Error, sticky: Bool = false) {
        if Self.isCancellation(error) { return }
        self.error = (error as? CinemaError)?.localizedDescription ?? "云端服务暂时无法连接，请检查网络后重试。"
        stickyError = sticky
    }
}

import Foundation
import Combine

@MainActor final class OfflineDownloadModel: ObservableObject {
    struct Status {
        var bytes: Int64 = 0
        var running = false
        var complete = false
        var error: String?
    }
    let cache: OfflineMediaCache
    @Published private(set) var statuses: [String: Status] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var taskTokens: [String: UUID] = [:]
    private var drainingTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private var mutationGen: [String: UInt64] = [:]

    init(cache: OfflineMediaCache) { self.cache = cache }
    private func key(_ account: String, _ file: DriveFile) -> String { account + "\0" + file.id + "\0" + file.version }
    @discardableResult
    private func bumpGen(_ id: String) -> UInt64 {
        let next = (mutationGen[id] ?? 0) &+ 1
        mutationGen[id] = next
        return next
    }
    func status(account: String, file: DriveFile) -> Status { statuses[key(account, file)] ?? Status() }

    func refresh(account: String, file: DriveFile) async {
        let id = key(account, file)
        let gen = mutationGen[id] ?? 0
        let state = await cache.status(account: account, file: file)
        guard (mutationGen[id] ?? 0) == gen, tasks[id] == nil else { return }
        statuses[id] = Status(bytes: state.downloaded, complete: state.complete, error: statuses[id]?.error)
    }

    func start(account: String, file: DriveFile, drive: DriveClient) {
        let id = key(account, file)
        guard tasks[id] == nil else { return }
        bumpGen(id)
        let token = UUID()
        let previousDraining = drainingTasks.removeValue(forKey: id)?.task
        taskTokens[id] = token
        statuses[id] = Status(bytes: statuses[id]?.bytes ?? 0, running: true)
        tasks[id] = Task {
            defer {
                if taskTokens[id] == token {
                    tasks[id] = nil
                    taskTokens[id] = nil
                    statuses[id]?.running = false
                }
                if drainingTasks[id]?.token == token {
                    drainingTasks[id] = nil
                }
            }
            if let previousDraining {
                await previousDraining.value
            }
            guard taskTokens[id] == token, !Task.isCancelled else { return }
            do {
                let fresh = try await drive.file(id: file.id, resourceKey: file.resourceKey)
                try Task.checkCancellation()
                guard taskTokens[id] == token else { return }
                guard fresh.version == file.version else { throw CinemaError.fileChanged }
                try await cache.download(account: account, file: fresh, drive: drive) { [weak self] bytes in
                    await self?.record(bytes, id: id, token: token)
                }
                guard taskTokens[id] == token else { return }
                statuses[id]?.complete = true
            } catch is CancellationError { }
            catch let error as URLError where error.code == .cancelled { }
            catch {
                if taskTokens[id] == token { statuses[id]?.error = error.localizedDescription }
            }
            guard taskTokens[id] == token else { return }
            let state = await cache.status(account: account, file: file)
            if taskTokens[id] == token {
                statuses[id]?.bytes = state.downloaded
                statuses[id]?.complete = state.complete
            }
        }
    }

    private func record(_ bytes: Int64, id: String, token: UUID) {
        guard taskTokens[id] == token else { return }
        statuses[id]?.bytes = bytes
    }

    func pause(account: String, file: DriveFile) {
        let id = key(account, file)
        bumpGen(id)
        let oldToken = taskTokens.removeValue(forKey: id)
        if let running = tasks.removeValue(forKey: id) {
            running.cancel()
            if let oldToken { drainingTasks[id] = (oldToken, running) }
        }
        statuses[id]?.running = false
    }

    func cancelAll() {
        for (id, task) in tasks {
            bumpGen(id)
            let oldToken = taskTokens.removeValue(forKey: id)
            task.cancel()
            if let oldToken { drainingTasks[id] = (oldToken, task) }
            statuses[id]?.running = false
        }
        tasks.removeAll()
    }

    func remove(account: String, file: DriveFile) async throws {
        let id = key(account, file)
        let previous = statuses[id]
        let gen = bumpGen(id)
        taskTokens[id] = nil
        let running = tasks.removeValue(forKey: id)
        running?.cancel()
        let draining = drainingTasks.removeValue(forKey: id)?.task
        draining?.cancel()
        statuses[id] = Status()
        await running?.value
        await draining?.value
        do {
            try await cache.remove(account: account, file: file)
            if (mutationGen[id] ?? 0) == gen {
                statuses[id] = Status()
            }
        } catch {
            if (mutationGen[id] ?? 0) == gen {
                if var previous {
                    previous.running = false
                    statuses[id] = previous
                } else {
                    let state = await cache.status(account: account, file: file)
                    if (mutationGen[id] ?? 0) == gen {
                        statuses[id] = Status(bytes: state.downloaded, complete: state.complete)
                    }
                }
            }
            throw error
        }
    }

    func removeAccount(_ account: String) async throws {
        let prefix = account + "\0"
        let ownedActive = tasks.filter { $0.key.hasPrefix(prefix) }
        let ownedDraining = drainingTasks.filter { $0.key.hasPrefix(prefix) }
        for (id, task) in ownedActive {
            bumpGen(id)
            taskTokens[id] = nil
            tasks[id] = nil
            task.cancel()
        }
        for (id, entry) in ownedDraining {
            bumpGen(id)
            drainingTasks[id] = nil
            entry.task.cancel()
        }
        for id in statuses.keys where id.hasPrefix(prefix) {
            bumpGen(id)
            statuses[id] = nil
        }
        for task in ownedActive.values { await task.value }
        for entry in ownedDraining.values { await entry.task.value }
        try await cache.removeAccount(account)
        statuses = statuses.filter { !$0.key.hasPrefix(prefix) }
    }
}

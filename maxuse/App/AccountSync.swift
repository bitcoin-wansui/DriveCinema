import Foundation
import SwiftData
import Combine

/// Syncs keys, service addresses, watch state and library folders through the account's Drive appDataFolder.
@MainActor final class AccountSync: ObservableObject {
    static let settingsUpdatedKey = "sync.settingsUpdatedAt"
    @Published private(set) var syncing = false
    @Published private(set) var lastSynced: Date?
    @Published private(set) var error: String?
    /// Bumped when synced settings replace local values so open forms reload them.
    @Published private(set) var settingsRevision = 0
    weak var app: AppModel?
    private let auth: GoogleAuthService
    private let store: DriveAppDataStore
    private var account: String?
    private var running: Task<Void, Never>?
    private var pending = false
    private var debounce: Task<Void, Never>?

    init(auth: GoogleAuthService, store: DriveAppDataStore? = nil) {
        self.auth = auth
        self.store = store ?? DriveAppDataStore(tokens: auth)
    }

    /// Call after the user saves keys or service addresses on this device.
    static func settingsEdited() { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: settingsUpdatedKey) }

    /// Coalesces bursts of edits, such as progress saved every few seconds during playback.
    func request(context: ModelContext, delay: TimeInterval = 10) {
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.now(context: context)
        }
    }

    func now(context: ModelContext) {
        guard auth.canSync, auth.accountID != nil else { return }
        app?.keepStore(of: context)
        if running != nil { pending = true; return }
        running = Task { [weak self] in
            guard let self else { return }
            repeat {
                pending = false
                await run(context: context)
            } while pending
            running = nil
        }
    }

    private func run(context: ModelContext) async {
        guard let account = auth.accountID, auth.canSync else { return }
        if account != self.account { await store.reset(); self.account = account; lastSynced = nil }
        syncing = true; defer { syncing = false }
        do {
            let remote = try await store.load()
            guard auth.accountID == account else { return }
            var (local, files) = try snapshot(account: account, context: context)
            if let remote {
                local.settings.keepLegacyAIFields(of: remote.settings)
            }
            let merged = SyncSnapshot.merged(local: local, remote: remote)
            try apply(merged, local: local, files: files, context: context)
            // Never write one account's state into another account's folder after a switch.
            if merged != remote, auth.accountID == account { try await store.save(merged) }
            lastSynced = .now; error = nil
        } catch is CancellationError {
        } catch {
            self.error = (error as? CinemaError)?.localizedDescription ?? "同步失败，请检查网络后重试。"
        }
    }

    private func snapshot(account: String, context: ModelContext) throws -> (SyncSnapshot, [String: IndexedFile]) {
        var value = SyncSnapshot()
        value.settings = app?.isDemo == true ? SyncedSettings() : Self.localSettings()
        let inFlight = app?.inFlightDeletedFileIDs(for: account) ?? []
        let files = try context.fetch(FetchDescriptor<IndexedFile>(predicate: #Predicate { $0.accountID == account && !$0.isSubtitle && !$0.missing }))
            .filter { !inFlight.contains($0.fileID) }
        let byID = Dictionary(files.map { ($0.fileID, $0) }, uniquingKeysWith: { first, _ in first })
        for file in files where file.hasWatchState {
            value.watch[file.fileID] = WatchRecord(
                position: file.position, duration: file.duration, watchedOverride: file.watchedOverride,
                isFavorite: file.isFavorite, personalRating: file.personalRating,
                progressAt: file.progressUpdatedAt?.timeIntervalSince1970,
                updatedAt: (file.stateUpdatedAt ?? file.progressUpdatedAt)?.timeIntervalSince1970 ?? 0,
                fingerprint: file.syncFingerprint)
        }
        // The whole-Drive root is added automatically on each device; syncing it would widen other devices' scans.
        for root in try context.fetch(FetchDescriptor<LibraryRoot>(predicate: #Predicate { $0.accountID == account }))
            where root.folderID != "root" {
            value.roots[root.folderID] = SyncedRoot(name: root.name)
        }
        return (value, byID)
    }

    private func apply(_ merged: SyncSnapshot, local: SyncSnapshot, files: [String: IndexedFile], context: ModelContext) throws {
        if app?.isDemo != true, merged.settings != local.settings {
            try Self.write(merged.settings)
            var comparable = merged.settings; comparable.updatedAt = local.settings.updatedAt
            if comparable != local.settings {
                settingsRevision += 1
                app?.reloadPosterConfiguration(context: context)
            }
        }
        var changed = false
        for (id, record) in merged.watch {
            guard let file = files[id], record != local.watch[id], record.updatedAt > (local.watch[id]?.updatedAt ?? -1),
                  record.fingerprint == file.syncFingerprint else { continue }
            file.position = record.position; file.duration = record.duration; file.watchedOverride = record.watchedOverride
            file.isFavorite = record.isFavorite; file.personalRating = record.personalRating
            file.progressUpdatedAt = record.progressAt.map(Date.init(timeIntervalSince1970:))
            file.stateUpdatedAt = Date(timeIntervalSince1970: record.updatedAt)
            changed = true
        }
        if changed { try context.save() }
        for (id, root) in merged.roots where local.roots[id] == nil { app?.addRoot(id: id, name: root.name, context: context) }
    }

    static func localSettings() -> SyncedSettings {
        let defaults = UserDefaults.standard
        return SyncedSettings(updatedAt: defaults.double(forKey: settingsUpdatedKey),
                              tmdbToken: KeychainStore.readStored("tmdb"),
                              cloudDownloadBaseURL: defaults.string(forKey: "cloudDownload.baseURL") ?? "")
    }

    private static func write(_ settings: SyncedSettings) throws {
        try KeychainStore.write(settings.tmdbToken, key: "tmdb")
        let defaults = UserDefaults.standard
        let endpoint = settings.cloudDownloadBaseURL
        if endpoint.isEmpty { defaults.removeObject(forKey: "cloudDownload.baseURL") } else { defaults.set(endpoint, forKey: "cloudDownload.baseURL") }
        _ = CloudDownloadClient.endpoint(in: defaults)
        defaults.set(settings.updatedAt, forKey: settingsUpdatedKey)
    }
}

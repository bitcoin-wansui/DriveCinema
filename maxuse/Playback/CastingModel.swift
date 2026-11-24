import Foundation
import Combine
#if os(macOS)
@preconcurrency import VLCKit
#else
@preconcurrency import MobileVLCKit
#endif

@MainActor final class CastingModel: NSObject, ObservableObject, VLCRendererDiscovererDelegate {
    struct Renderer: Identifiable {
        let item: VLCRendererItem
        var id: ObjectIdentifier { ObjectIdentifier(item) }
        var name: String { item.name }
    }
    @Published private(set) var renderers: [Renderer] = []
    @Published private(set) var devices: [DLNADevice] = []
    @Published private(set) var scanning = false
    @Published private(set) var busy = false
    @Published private(set) var activeName: String?
    @Published private(set) var mediaURL: URL?
    @Published private(set) var pageURL: URL?
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var paused = false
    @Published var error: String?
    @Published var discoveryMessage: String?
    private var discoverers: [VLCRendererDiscoverer] = []
    private var scan: Task<Void, Never>?
    private var discoveryGeneration = UUID()
    private var monitor: Task<Void, Never>?
    private var server: LoopbackMediaServer?
    private var castEngine: VLCPlaybackEngine?
    private var device: DLNADevice?
    private var pendingDevice: DLNADevice?
    private var controlTask: Task<Void, Error>?
    private var pendingStop: Task<Void, Never>?
    private let dlna: DLNAClient
    private var generation = UUID()
    private var controlGeneration: UInt64 = 0
    private var pendingSeekTarget: Double?
    private var seekDispatchTask: Task<Void, Never>?
    var onProgress: ((Double, Double) -> Void)?
    var isRemote: Bool { castEngine != nil || device != nil }
    var hasSession: Bool { isRemote || mediaURL != nil }

    init(dlna: DLNAClient = DLNAClient()) { self.dlna = dlna; super.init() }

    static var rendererDiscoveryNames: [String] {
        let all = (VLCRendererDiscoverer.list() ?? []).map(\.name)
        #if os(iOS)
        // Apple's Bonjour API works with local-network consent, without a raw multicast entitlement.
        return all.filter { $0.lowercased().contains("bonjour") }
        #else
        return all
        #endif
    }

    func discover() {
        stopDiscovery(); error = nil; discoveryMessage = nil; scanning = true
        let id = discoveryGeneration
        for name in Self.rendererDiscoveryNames {
            guard let discoverer = VLCRendererDiscoverer(name: name) else { continue }
            discoverer.delegate = self
            if discoverer.start() { discoverers.append(discoverer) }
        }
        scan = Task { [weak self] in
            guard let self else { return }
            do {
                let locations = try await SSDPDiscovery.locations()
                for location in locations {
                    try Task.checkCancellation()
                    let value = try? await dlna.device(at: location)
                    guard !Task.isCancelled, discoveryGeneration == id else { return }
                    if let value, !devices.contains(where: { $0.id == value.id }) { devices.append(value) }
                }
                guard !Task.isCancelled, discoveryGeneration == id else { return }
                if devices.isEmpty { discoveryMessage = "未发现 DLNA 设备，可输入电视的设备描述地址连接，也可使用 Chromecast 或局域网播放链接。" }
            } catch is CancellationError { return }
            catch { if !Task.isCancelled, discoveryGeneration == id { discoveryMessage = error.localizedDescription } }
            guard !Task.isCancelled, discoveryGeneration == id else { return }
            scanning = false
        }
    }

    func stopDiscovery() {
        discoveryGeneration = UUID()
        scan?.cancel(); scan = nil; scanning = false
        for discoverer in discoverers { discoverer.delegate = nil; discoverer.stop() }
        discoverers = []; renderers = []
    }

    nonisolated func rendererDiscovererItemAdded(_ rendererDiscoverer: VLCRendererDiscoverer, item: VLCRendererItem) {
        Task { @MainActor [weak self] in
            guard let self, discoverers.contains(where: { $0 === rendererDiscoverer }), item.flags & 2 != 0,
                  !renderers.contains(where: { $0.item === item }) else { return }
            renderers.append(Renderer(item: item))
        }
    }
    nonisolated func rendererDiscovererItemDeleted(_ rendererDiscoverer: VLCRendererDiscoverer, item: VLCRendererItem) {
        Task { @MainActor [weak self] in self?.renderers.removeAll { $0.item === item } }
    }

    func addDevice(_ text: String) async {
        guard !busy else { return }
        busy = true; error = nil
        let id = generation
        defer { if generation == id { busy = false } }
        do {
            let value = try await dlna.device(at: LocalNetworkAddress.deviceURL(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            try Task.checkCancellation(); guard generation == id else { return }
            if !devices.contains(where: { $0.id == value.id }) { devices.append(value) }
        } catch { if generation == id, !(error is CancellationError) { self.error = error.localizedDescription } }
    }

    private enum Asset {
        case local(URL, fileExtension: String? = nil)
        case drive(DriveFile, MediaDataSource, String)
    }
    private func asset(app: AppModel, file: IndexedFile?, localURL: URL?) async throws -> Asset {
        if let localURL { return .local(localURL) }
        if app.isDemo, let file, let url = DemoLibrary.playbackURL(for: file) { return .local(url) }
        guard let file, let account = app.auth.accountID, file.accountID == account else { throw CinemaError.notSignedIn }
        let source = app.mediaSource
        if let saved = file.driveFile,
           let offlineURL = await source.cachedMediaURL(account: account, file: saved) {
            guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
            return .local(offlineURL, fileExtension: saved.fileExtension)
        }
        let fresh: DriveFile
        if let saved = file.driveFile {
            fresh = try await source.playbackFile(account: account, file: saved)
        } else {
            fresh = try await app.driveClient(for: account).file(id: file.fileID, resourceKey: nil)
        }
        guard fresh.isVideo, fresh.byteCount > 0, fresh.capabilities?.canDownload != false else { throw CinemaError.permission("此视频无法读取原文件，不能投屏。") }
        if let offlineURL = await source.cachedMediaURL(account: account, file: fresh) {
            guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
            return .local(offlineURL, fileExtension: fresh.fileExtension)
        }
        try await PlaybackReadProbe.verify(source: source, account: account, file: fresh)
        guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
        return .drive(fresh, source, account)
    }

    func cast(_ renderer: Renderer, app: AppModel, file: IndexedFile?, localURL: URL?, resume: Double) async -> Bool {
        guard !busy else { return false }
        stop(); busy = true; error = nil
        let id = generation
        defer { if id == generation { busy = false } }
        do {
            await pendingStop?.value
            try requireCurrent(id)
            let input = try await asset(app: app, file: file, localURL: localURL)
            try Task.checkCancellation(); guard id == generation else { throw CancellationError() }
            let engine = VLCPlaybackEngine()
            try engine.configureRenderer(renderer.item)
            engine.onProgress = { [weak self] position, duration in self?.onProgress?(position, duration) }
            castEngine = engine; activeName = renderer.name; position = resume; duration = 0
            switch input {
            case .local(let url, _): engine.open(url, resume: resume)
            case .drive(let file, let source, let account): engine.open(DriveMediaInputStream(source: source, account: account, file: file, buffering: .playback), resume: resume)
            }
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard !Task.isCancelled, let self, generation == id else { return }
                    position = engine.position; duration = engine.duration; paused = engine.pausedByUser
                    if engine.state == .failed {
                        error = engine.readFailureMessage ?? engine.failureMessage ?? "Chromecast 播放失败，请检查电视、网络和视频格式。"
                        stop(); return
                    }
                }
            }
            return true
        } catch is CancellationError { return false }
        catch { if generation == id { self.error = error.localizedDescription }; return false }
    }

    func startLAN(app: AppModel, file: IndexedFile?, localURL: URL?, address: String, resume: Double) async -> Bool {
        guard let session = await prepareLAN(app: app, file: file, localURL: localURL, address: address, resume: resume) else { return false }
        return session.id == generation
    }

    private struct LANSession { let id: UUID; let url: URL }
    private func prepareLAN(app: AppModel, file: IndexedFile?, localURL: URL?, address: String, resume: Double) async -> LANSession? {
        guard !busy else { return nil }
        stop(); busy = true; error = nil
        let id = generation
        defer { if id == generation { busy = false } }
        var pending: LoopbackMediaServer?
        do {
            await pendingStop?.value
            try requireCurrent(id)
            let input = try await asset(app: app, file: file, localURL: localURL)
            try requireCurrent(id)
            let source: MediaDataSource
            let account: String
            switch input {
            case .drive(_, let value, let identity): source = value; account = identity
            case .local: source = app.mediaSource; account = app.auth.accountID ?? "local"
            }
            let host = LoopbackMediaServer(source: source, account: account, binding: .localNetwork(address: address))
            pending = host
            try await host.start()
            let url: URL
            switch input {
            case .local(let fileURL, let ext): url = try await host.registerLocal(fileURL, fileExtension: ext)
            case .drive(let file, _, _): url = try await host.register(file)
            }
            let page = try await host.registerPage(mediaURL: url, title: file?.title ?? localURL?.lastPathComponent ?? "DriveCinema", position: resume)
            try Task.checkCancellation(); guard generation == id else { throw CancellationError() }
            server = host; mediaURL = url; pageURL = page; activeName = "局域网播放"; position = resume; duration = 0
            return LANSession(id: id, url: url)
        } catch {
            if let pending { await pending.stop() }
            if generation == id, !(error is CancellationError) { self.error = error.localizedDescription }
            return nil
        }
    }

    func castDLNA(_ target: DLNADevice, app: AppModel, file: IndexedFile?, localURL: URL?, address: String, resume: Double) async -> Bool {
        guard let session = await prepareLAN(app: app, file: file, localURL: localURL, address: address, resume: resume) else { return false }
        let id = session.id; let url = session.url
        guard generation == id else { return false }
        busy = true
        defer { if id == generation { busy = false } }
        do {
            try requireCurrent(id)
            pendingDevice = target
            let title = file?.title ?? localURL?.lastPathComponent ?? "DriveCinema"
            let client = dlna
            try await command { try await client.load(target, mediaURL: url, title: title, contentType: MediaContentType.forExtension(url.pathExtension)) }
            try requireCurrent(id)
            device = target; pendingDevice = nil; activeName = target.name
            if resume > 0 {
                do { try await command { try await client.seek(target, to: resume) } }
                catch { if generation == id { self.error = "已投屏，但电视不支持恢复到当前进度，请使用电视遥控器定位。" } }
            }
            try requireCurrent(id)
            monitor = Task { [weak self] in
                var failures = 0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, let self, generation == id else { return }
                    let pollControlGen = controlGeneration
                    do {
                        let value = try await dlna.position(target)
                        guard generation == id else { return }
                        failures = 0
                        if value.duration > 0 { duration = value.duration }
                        if controlGeneration == pollControlGen, pendingSeekTarget == nil {
                            position = value.position
                            if duration > 0 { onProgress?(position, duration) }
                        }
                    } catch {
                        guard generation == id, !Task.isCancelled else { return }
                        failures += 1; if failures == 3 { self.error = "无法读取电视播放进度，请检查接收端连接。" }
                    }
                }
            }
            return true
        } catch {
            if generation == id {
                if !(error is CancellationError) { self.error = error.localizedDescription }
                stop()
            }
            return false
        }
    }

    func toggle() async {
        if let castEngine { castEngine.toggle(); return }
        guard let device, !busy else { return }
        let id = generation; let client = dlna
        let desiredPaused = !paused
        paused = desiredPaused
        controlGeneration &+= 1
        let myControlGen = controlGeneration
        error = nil
        do {
            try await command { if desiredPaused { try await client.pause(device) } else { try await client.play(device) } }
            try requireCurrent(id)
        } catch {
            if generation == id, !(error is CancellationError) {
                if controlGeneration == myControlGen { paused = !desiredPaused }
                self.error = error.localizedDescription
            }
        }
    }
    func seek(to value: Double) async {
        if let castEngine { castEngine.seek(to: value); return }
        guard let device, !busy, value.isFinite else { return }
        let id = generation
        let target = max(0, duration > 0 ? min(value, duration) : value)
        let previousPosition = position
        position = target
        controlGeneration &+= 1
        error = nil
        pendingSeekTarget = target
        if let existing = seekDispatchTask {
            await existing.value
            return
        }
        let client = dlna
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.generation == id { self.seekDispatchTask = nil } }
            var lastConfirmedPosition = previousPosition
            // Coalesce rapid +/-15s taps into a single SOAP Seek while updating UI immediately.
            try? await Task.sleep(nanoseconds: 120_000_000)
            while !Task.isCancelled, self.generation == id, let latest = self.pendingSeekTarget {
                let dispatchedGen = self.controlGeneration
                self.pendingSeekTarget = nil
                do {
                    try await self.command { try await client.seek(device, to: latest) }
                    guard self.generation == id else { return }
                    lastConfirmedPosition = latest
                    if self.controlGeneration == dispatchedGen {
                        self.controlGeneration &+= 1
                    }
                } catch {
                    if self.generation == id, !(error is CancellationError) {
                        if self.pendingSeekTarget == nil && self.controlGeneration == dispatchedGen {
                            self.position = lastConfirmedPosition
                        }
                        self.error = error.localizedDescription
                    }
                    return
                }
            }
        }
        seekDispatchTask = task
        await task.value
    }

    private func requireCurrent(_ id: UUID) throws {
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
    }

    private func command(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let previous = controlTask
        // Keep an in-flight control request until it settles; Stop follows it before another session loads.
        let work = Task { _ = await previous?.result; try await operation() }
        controlTask = work
        try await work.value
    }

    func stop() {
        generation = UUID(); busy = false
        controlGeneration &+= 1
        pendingSeekTarget = nil
        seekDispatchTask?.cancel(); seekDispatchTask = nil
        monitor?.cancel(); monitor = nil
        if let castEngine {
            position = castEngine.position; duration = castEngine.duration
            castEngine.stop(); castEngine.onProgress = nil
        }
        castEngine = nil
        let target = device ?? pendingDevice
        let oldServer = server
        if target != nil || oldServer != nil {
            let previous = pendingStop; let control = controlTask; let client = dlna
            pendingStop = Task {
                if let oldServer { await oldServer.stop() }
                await previous?.value; _ = await control?.result
                if let target { try? await client.stop(target) }
            }
        }
        device = nil; pendingDevice = nil; controlTask = nil
        server = nil
        mediaURL = nil; pageURL = nil; activeName = nil; paused = false
    }

    func stopAndWait() async { stop(); await pendingStop?.value }
}

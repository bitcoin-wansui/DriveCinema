import Foundation
#if os(macOS)
import AppKit
@preconcurrency import VLCKit
#else
import UIKit
import AVFAudio
@preconcurrency import MobileVLCKit
#endif
import Combine
import OSLog

@MainActor final class VLCPlaybackEngine: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    enum State: Equatable { case idle, loading, playing, paused, buffering, ended, failed }
    struct Track: Identifiable, Equatable { let id: Int32; let name: String }
    enum SubtitleSize: Int, CaseIterable, Identifiable {
        case small = 40, standard = 32, large = 24
        var id: Int { rawValue }
        var label: String { switch self { case .small: "小"; case .standard: "标准"; case .large: "大" } }
    }
    @Published private(set) var state: State = .idle
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var audioTracks: [Track] = []
    @Published private(set) var subtitleTracks: [Track] = []
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var failureMessage: String?
    /// Drive bytes per second over the last few seconds; nil for local files.
    @Published private(set) var downloadRate: Int64?
    /// How far ahead the Drive stream has downloaded, in seconds; nil for local files or when unknown.
    @Published private(set) var bufferedPosition: Double?
    /// The user's intent, which can differ from VLC's state while it opens or buffers.
    @Published private(set) var pausedByUser = false
    @Published private(set) var rendererName: String?
    @Published var audioIndex: Int32 = -1
    @Published var subtitleIndex: Int32 = -1
    @Published var subtitleDelay: Double = 0
    @Published var rate: Float = 1
    @Published private(set) var subtitleSize = SubtitleSize(rawValue: UserDefaults.standard.integer(forKey: "subtitleRelativeSize")) ?? .standard
    private var preferences = UserDefaults.standard
    private var subtitleStore: PlaybackSubtitlePreferences?
    private var subtitlePreference: PlaybackSubtitlePreference?
    private var subtitleRestored = false
    private let player = VLCMediaPlayer(options: ["--verbose=2", "--no-color"])
    private var poll: Task<Void, Never>?
    private var resumeAt: Double = 0
    private var resumeApplied = false
    private var aspectStorage: UnsafeMutablePointer<CChar>?
    private enum Input { case url(URL), stream(DriveMediaInputStream) }
    private var pendingInput: Input?
    private var activeStream: DriveMediaInputStream?
    private weak var drawable: CinemaVideoView?
    private var lastTimeAdvance = Date()
    private var lastObservedTime: Int32 = -1
    private var pendingSeek: Double?
    private var rateSamples: [(time: Date, bytes: Int64)] = []
    private var bufferAnchor: (run: Int, time: Double)?
    private var seekAnchor: (time: Double, at: Date)?
    private var redraw: Task<Void, Never>?
    private var openedAt: Date?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "DriveCinema", category: "Playback")
    private var loggedState: State?
    private let vlcLogger = VLCPlaybackLogger()
    var onProgress: ((Double, Double) -> Void)?

    override init() {
        super.init()
        player.libraryInstance.loggers = [vlcLogger]
        player.delegate = self
    }
    deinit {
        activeStream?.close()
        // libVLC stops asynchronously. Keep the player alive until the stopped event;
        // releasing it on the main queue earlier can join a renderer waiting on that queue.
        let retiringPlayer = player
        DispatchQueue.main.async { VLCPlayerRetirement.retainUntilStopped(retiringPlayer) }
    }
    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        let eventState = (notification.object as? VLCMediaPlayer)?.state
        Task { @MainActor [weak self] in
            guard let self else { return }
            if eventState == .ended {
                self.state = .ended; self.position = self.duration; self.saveProgress()
            } else { self.update() }
        }
    }
    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        // Fires several times a second; the 500 ms poll and state events keep the track lists current.
        Task { @MainActor [weak self] in self?.update(refreshTracks: false) }
    }

    func attach(_ view: CinemaVideoView) {
        drawable = view
        player.drawable = view
        if let input = pendingInput { pendingInput = nil; open(input, resume: resumeAt) }
    }

    func open(_ url: URL, resume: Double) { open(.url(url), resume: resume) }
    func open(_ stream: DriveMediaInputStream, resume: Double) { open(.stream(stream), resume: resume) }

    /// Configure a fresh player before its first play, as required by VLCKit.
    func configureRenderer(_ item: VLCRendererItem) throws {
        guard state == .idle, player.media == nil, player.setRendererItem(item) else {
            throw CinemaError.configuration("无法连接此 Chromecast 接收设备。")
        }
        rendererName = item.name
    }

    private func open(_ input: Input, resume: Double) {
        activeStream?.close(); activeStream = nil
        poll?.cancel(); player.stop()
        resumeAt = resume; resumeApplied = false
        pendingSeek = nil
        pausedByUser = false
        subtitleRestored = false
        subtitlePreference = subtitleStore?.load()
        subtitleDelay = subtitlePreference?.delay ?? 0
        rateSamples = []; downloadRate = nil; bufferedPosition = nil; bufferAnchor = nil; seekAnchor = nil
        lastTimeAdvance = .now; lastObservedTime = -1
        position = resume; duration = 0; state = .loading
        failureMessage = nil; videoSize = .zero; openedAt = .now
        vlcLogger.level = .debug
        guard drawable != nil || rendererName != nil else { pendingInput = input; return }
        // stop() clears VLC's drawable; SwiftUI keeps the same CinemaVideoView across retries.
        player.drawable = drawable
        let transport: String
        let media: VLCMedia
        switch input {
        case .url(let url): transport = url.isFileURL ? "file" : "loopback"; media = VLCMedia(url: url)
        case .stream(let stream): transport = "direct-stream"; activeStream = stream; media = VLCMedia(stream: stream)
        }
        PlaybackDiagnostics.shared.record("Playback", "Opening transport=\(transport) drawable=\(Int(drawable?.bounds.width ?? 0))x\(Int(drawable?.bounds.height ?? 0)) VLC=\(player.libraryInstance.version) OS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        activateAudioSession()
        media.addOption(":network-caching=1000")
        media.addOption(":freetype-rel-fontsize=\(subtitleSize.rawValue)")
        media.addOption(":freetype-outline-thickness=2")
        player.media = media
        applySubtitleSize()
        player.play()
        if let message = VLCLibrary.currentErrorMessage {
            PlaybackDiagnostics.shared.record("Playback", "libVLC: \(message)")
        }
        poll = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                self.update(); self.sampleStream(); ticks += 1
                if self.state == .failed { self.saveProgress(); return }
                if ticks % 10 == 0 || self.state == .ended { self.saveProgress() }
            }
        }
    }

    /// Whether the play/pause button should offer to pause. Follows the user's intent rather than
    /// `player.isPlaying`, which is also true while buffering and false while opening.
    var playbackRequested: Bool { !pausedByUser && ![.idle, .ended, .failed].contains(state) }
    func toggle() {
        if playbackRequested { pause() }
        else { activateAudioSession(); pausedByUser = false; player.play(); player.rate = rate; activeStream?.resumeReadAheadIfNeeded(); update() }
    }
    private func activateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }
    func pause() { pausedByUser = true; player.pause(); activeStream?.resumeReadAheadIfNeeded(); update(); saveProgress() }
    /// VLC does not redraw while paused, so after a rotation the last frame stays stretched to the
    /// old layout. Stepping one frame once the new size settles renders it again at the right aspect.
    func redrawIfPaused() {
        redraw?.cancel()
        redraw = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self, self.pausedByUser, self.player.state == .paused, self.videoSize != .zero else { return }
            self.player.gotoNextFrame()
        }
    }
    func seek(to seconds: Double) {
        guard duration > 0, seconds.isFinite else { return }
        let value = max(0, min(seconds, duration))
        player.time = VLCTime(int: Int32(min(value * 1000, Double(Int32.max))))
        pendingSeek = value
        seekAnchor = (value, .now)
        lastTimeAdvance = .now
        position = value
        activeStream?.resumeReadAheadIfNeeded()
        saveProgress()
    }
    func skip(_ seconds: Double) { seek(to: position + seconds) }
    func setRate(_ value: Float) { rate = value; player.rate = value }
    func selectAudio(_ id: Int32) { audioIndex = id; player.currentAudioTrackIndex = id }
    func configureSubtitles(identity: String, version: String) {
        subtitleStore = PlaybackSubtitlePreferences(defaults: preferences, identity: identity, version: version)
    }
    func selectSubtitle(_ id: Int32) {
        subtitleRestored = true
        subtitleIndex = id; player.currentVideoSubTitleIndex = id
        if id == -1 { rememberSubtitle(.off) }
        else if let track = subtitleTracks.first(where: { $0.id == id }) { rememberSubtitle(.embedded(id: id, name: track.name)) }
    }
    private func rememberSubtitle(_ selection: PlaybackSubtitlePreference.Selection) {
        guard let subtitleStore else { return }
        var value = subtitlePreference ?? subtitleStore.load()
        value.selection = selection; value.delay = subtitleDelay
        subtitlePreference = value; subtitleStore.save(value)
    }
    func setSubtitleDelay(_ seconds: Double) {
        subtitleDelay = seconds
        player.currentVideoSubTitleDelay = Int(seconds * 1_000_000)
        if let subtitleStore {
            var value = subtitlePreference ?? subtitleStore.load()
            value.delay = seconds; subtitlePreference = value; subtitleStore.save(value)
        }
    }
    func setSubtitleSize(_ size: SubtitleSize) {
        subtitleSize = size
        preferences.set(size.rawValue, forKey: "subtitleRelativeSize")
        applySubtitleSize()
    }
    func usePreferences(_ defaults: UserDefaults) {
        preferences = defaults
        subtitleSize = SubtitleSize(rawValue: defaults.integer(forKey: "subtitleRelativeSize")) ?? .standard
    }
    private func applySubtitleSize() {
        // VLCKit 3 implements this selector and uses it in its own iOS example,
        // but does not include it in the public Objective-C header. Guard SDK support.
        let selector = NSSelectorFromString("setTextRendererFontSize:")
        if player.responds(to: selector) { _ = player.perform(selector, with: NSNumber(value: subtitleSize.rawValue)) }
    }
    func addSubtitle(_ url: URL) throws {
        let retained = try subtitleStore?.retainExternal(url) ?? url
        guard player.addPlaybackSlave(retained, type: .subtitle, enforce: true) == 0 else {
            if retained != url { try? FileManager.default.removeItem(at: retained) }
            throw CinemaError.configuration("VLC 未能载入此字幕，请检查文件格式与编码。")
        }
        subtitleRestored = true
        if retained != url { rememberSubtitle(.external(filename: retained.lastPathComponent)) }
    }
    private func restoreSubtitleIfReady() {
        guard !subtitleRestored, resumeApplied else { return }
        switch subtitlePreference?.selection {
        case .off:
            guard subtitleTracks.contains(where: { $0.id != -1 }) else { return }
            player.currentVideoSubTitleIndex = -1; subtitleRestored = true
        case .embedded(let id, let name):
            // VLC track indexes can change after reopening; prefer the same named track.
            let selected = subtitleTracks.first { $0.id == id && $0.name == name }
                ?? subtitleTracks.first { $0.id != -1 && $0.name == name }
            guard let selected else { return } // Tracks may arrive after the first playing event.
            player.currentVideoSubTitleIndex = selected.id; subtitleRestored = true
        case .external(let filename):
            if let url = subtitleStore?.externalURL(filename: filename) {
                _ = player.addPlaybackSlave(url, type: .subtitle, enforce: true)
            }
            subtitleRestored = true
        case nil: subtitleRestored = true
        }
        player.currentVideoSubTitleDelay = Int(subtitleDelay * 1_000_000)
    }
    func setAspect(_ value: String?) {
        let previous = aspectStorage
        aspectStorage = value.flatMap { strdup($0) }
        player.videoAspectRatio = aspectStorage
        if let previous { free(previous) }
    }
    func stop() {
        saveProgress(); poll?.cancel(); poll = nil; redraw?.cancel(); redraw = nil; pendingInput = nil
        activeStream?.close(); activeStream = nil
        player.stop(); player.drawable = nil; pendingSeek = nil
        pausedByUser = false
        openedAt = nil
        rateSamples = []; downloadRate = nil; bufferedPosition = nil; bufferAnchor = nil; seekAnchor = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        if let aspectStorage { free(aspectStorage); self.aspectStorage = nil }
        state = .idle
    }
    func saveProgress() { if duration > 0 { onProgress?(position, duration) } }
    var readDiagnostic: String { activeStream?.diagnosticSummary ?? "本地文件播放" }
    var readFailureMessage: String? { (activeStream?.streamError as? CinemaError)?.localizedDescription }
    #if DEBUG
    var probeActualPosition: Double { Double(player.time.intValue) / 1000 }
    var probeIsPlaying: Bool { player.isPlaying }
    var probeRate: Float { player.rate }
    var probeAudioIndex: Int32 { player.currentAudioTrackIndex }
    var probeSubtitleIndex: Int32 { player.currentVideoSubTitleIndex }
    var probeHasDrawable: Bool { player.drawable != nil }
    var probeState: String {
        "VLC=\(player.state.rawValue) UI=\(state) pos=\(position) duration=\(duration) size=\(videoSize) audio=\(audioTracks.count) subtitles=\(subtitleTracks.count)"
    }
    #endif
    /// Publishes only real changes: every @Published assignment re-renders the player UI, even when
    /// the value is unchanged.
    private func assign<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<VLCPlaybackEngine, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
    private func update(refreshTracks: Bool = true) {
        var state = self.state
        switch player.state {
        case .opening: state = .loading
        case .buffering: state = .buffering
        case .playing: state = .playing
        case .paused: state = .paused
        case .ended: state = .ended
        case .error: state = .failed
        case .stopped: if state != .loading && state != .ended { state = .idle }
        case .esAdded: if player.isPlaying { state = .playing }
        default: break
        }
        let length = Double(player.media?.length.intValue ?? 0) / 1000
        if length > 0 { assign(\.duration, length) }
        let observedTime = player.time.intValue
        if observedTime != lastObservedTime { lastObservedTime = observedTime; lastTimeAdvance = .now }
        // VLCKit 3 caches the last buffering notification even after buffering reaches 100%.
        // Combine actual libVLC activity with clock movement instead of leaving the HUD buffering forever.
        if player.isPlaying {
            state = player.state == .buffering && Date().timeIntervalSince(lastTimeAdvance) > 2 ? .buffering : .playing
        }
        // Seeking while paused can emit buffering events without restarting playback.
        if pausedByUser && state != .failed && state != .ended && state != .idle {
            // A pause requested while VLC is still opening or buffering may be ignored; repeat it.
            if player.isPlaying && player.canPause { player.pause() }
            state = .paused
        }
        if let openedAt, !pausedByUser, player.videoSize == .zero, observedTime <= 0,
           Date().timeIntervalSince(openedAt) >= 45, state != .ended {
            failureMessage = "45 秒内未能打开画面，请检查网络、VPN 或文件格式后重试。"
            state = .failed
        }
        if state == .failed && failureMessage == nil { failureMessage = "VLC 无法打开影片，请检查读取诊断和文件格式。" }
        assign(\.state, state)
        if !resumeApplied, duration > 0, (state == .playing || state == .paused) {
            resumeApplied = true
            // Debug output is for diagnosing opens. Once playing, VLC logs a burst on every track
            // switch, so keep only warnings and errors.
            vlcLogger.level = .warning
            applySubtitleSize()
            if resumeAt > 0 && resumeAt < duration - 1 { seek(to: resumeAt) }
            if !pausedByUser { player.rate = rate }
        }
        if resumeApplied {
            if [.loading, .buffering, .playing, .paused].contains(state) {
                if resumeAt <= 0 || seekAnchor == nil || Date().timeIntervalSince(seekAnchor!.at) > 0.5 {
                    activeStream?.setReadAheadEnabled(true)
                }
            } else {
                activeStream?.setReadAheadEnabled(false)
            }
            let actualPosition = max(0, Double(player.time.intValue) / 1000)
            if let pendingSeek {
                // Paused seeks do not emit a time update until VLC resumes decoding.
                if abs(actualPosition - pendingSeek) < 0.8 { self.pendingSeek = nil; assign(\.position, actualPosition) }
                else { assign(\.position, pendingSeek) }
            } else if refreshTracks || abs(actualPosition - position) >= 0.2 {
                assign(\.position, actualPosition)
            }
        }
        if state == .ended && duration > 0 { assign(\.position, duration) }
        assign(\.videoSize, player.videoSize)
        if loggedState != state {
            logger.notice("State=\(String(describing: self.state), privacy: .public) duration=\(self.duration, privacy: .public) video=\(Int(self.videoSize.width), privacy: .public)x\(Int(self.videoSize.height), privacy: .public)")
            loggedState = state
            PlaybackDiagnostics.shared.record("Playback", "State=\(state) VLCState=\(player.state.rawValue) isPlaying=\(player.isPlaying) duration=\(duration) video=\(Int(videoSize.width))x\(Int(videoSize.height))")
        }
        guard refreshTracks else { return }
        // Each of these locks VLC's input thread, which is busy restarting decoders during a track switch.
        assign(\.audioTracks, tracks(names: player.audioTrackNames, indexes: player.audioTrackIndexes))
        assign(\.subtitleTracks, tracks(names: player.videoSubTitlesNames, indexes: player.videoSubTitlesIndexes))
        restoreSubtitleIfReady()
        assign(\.audioIndex, player.currentAudioTrackIndex); assign(\.subtitleIndex, player.currentVideoSubTitleIndex)
    }
    private func sampleStream() {
        guard let activeStream else { assign(\.downloadRate, nil); assign(\.bufferedPosition, nil); return }
        // A run starts where VLC last seeked, which is where playback then resumed. Its downloaded bytes,
        // at the file's average bitrate, say how far past that point the data reaches. Mapping absolute
        // byte offsets to time instead drifts by minutes in variable-bitrate files.
        let run = activeStream.currentRun
        if bufferAnchor?.run != run.id {
            bufferAnchor = (run.id, seekAnchor?.time ?? position); seekAnchor = nil
        } else if let seekAnchor, Date().timeIntervalSince(seekAnchor.at) > 3 {
            // VLC served a short skip from its own buffer without moving the reader; the run still applies.
            self.seekAnchor = nil
        }
        if seekAnchor != nil {
            // Until VLC is seen to move the reader or not, the run's start time is unknown. A skip that
            // stays inside what was buffered loses nothing, so the mark stays; one past it has none yet.
            if let shown = bufferedPosition, shown <= position { assign(\.bufferedPosition, nil) }
        } else if let anchor = bufferAnchor, duration > 0, activeStream.byteCount > 0, resumeApplied {
            let end: Double
            if activeStream.isCurrentRunBufferedToEnd {
                end = duration
            } else {
                end = min(duration, anchor.time + Double(run.bytes) / (Double(activeStream.byteCount) / duration))
            }
            assign(\.bufferedPosition, end > position ? end : nil)
        } else { assign(\.bufferedPosition, nil) }
        let now = Date(), bytes = activeStream.downloadedBytes
        // Drive reads arrive in 1 MiB blocks, so average over a few seconds instead of per poll.
        rateSamples = rateSamples.filter { now.timeIntervalSince($0.time) <= 4 && $0.bytes <= bytes } + [(now, bytes)]
        if let first = rateSamples.first, now.timeIntervalSince(first.time) >= 1 {
            assign(\.downloadRate, Int64(Double(bytes - first.bytes) / now.timeIntervalSince(first.time)))
        }
    }
    private func tracks(names: [Any], indexes: [Any]) -> [Track] {
        zip(names, indexes).compactMap { name, index in
            guard let id = index as? NSNumber else { return nil }
            return Track(id: id.int32Value, name: id.int32Value == -1 ? "关闭" : String(describing: name))
        }
    }
}

private final class VLCPlaybackLogger: NSObject, VLCLogging, @unchecked Sendable {
    // Written on the main actor, read on VLC's threads.
    private let storedLevel = OSAllocatedUnfairLock(initialState: VLCLogLevel.debug)
    var level: VLCLogLevel {
        get { storedLevel.withLock { $0 } }
        set { storedLevel.withLock { $0 = newValue } }
    }
    func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?) {
        guard logLevel.rawValue <= level.rawValue else { return }
        PlaybackDiagnostics.shared.record("VLC", "\(context?.module ?? "unknown") level=\(logLevel.rawValue): \(message)")
    }
}

@MainActor final class VLCPlayerRetirement: NSObject, VLCMediaPlayerDelegate {
    private static var retiring: [UUID: VLCPlayerRetirement] = [:]
    private let id = UUID()
    private let player: VLCMediaPlayer
    private init(player: VLCMediaPlayer) { self.player = player; super.init() }

    static func retainUntilStopped(_ player: VLCMediaPlayer) {
        let retirement = VLCPlayerRetirement(player: player)
        retiring[retirement.id] = retirement
        player.delegate = retirement
        if player.media == nil || player.state == .stopped || player.state == .ended || player.state == .error {
            retirement.finish()
        } else { player.stop() }
    }

    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        let state = (notification.object as? VLCMediaPlayer)?.state
        if state == .stopped || state == .ended || state == .error {
            Task { @MainActor [weak self] in self?.finish() }
        }
    }

    private func finish() {
        player.delegate = nil
        player.drawable = nil
        let release = VLCPlayerRelease(player)
        // The final libVLC release joins its worker threads. They may still need main-thread
        // UIKit work after the stopped notification; never perform that join on the main queue.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { release.releasePlayer() }
        Self.retiring[id] = nil
    }
}

private final class VLCPlayerRelease: @unchecked Sendable {
    private var player: VLCMediaPlayer?
    init(_ player: VLCMediaPlayer) { self.player = player }
    func releasePlayer() { player = nil }
}

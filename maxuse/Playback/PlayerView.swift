import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import OSLog

struct PlayerView: View {
    var file: IndexedFile?
    var localURL: URL?
    #if DEBUG
    var probe: PlayerInteractionProbe?
    #endif
    @EnvironmentObject private var app: AppModel
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Query private var indexed: [IndexedFile]
    @StateObject private var engine = VLCPlaybackEngine()
    @StateObject private var preview = VLCScrubPreview()
    @StateObject private var casting = CastingModel()
    @State private var castingSheet = false
    @State private var previewStream: (() -> DriveMediaInputStream)?
    @State private var previewOfflineURL: URL?
    @State private var previewFileExtension: String?
    @State private var previewStart: Task<Void, Never>?
    @State private var scrubberFrame: CGRect = .zero
    #if os(macOS)
    @FocusState private var keyboardFocused: Bool
    #endif
    @State private var external: [DriveFile] = []
    @State private var error: String?
    @State private var preparing = false
    @State private var playingOffline = false
    @State private var preparationStatus = "正在打开影片…"
    @State private var readDiagnostic = ""
    @State private var subtitleLookup: Task<Void, Never>?
    @State private var subtitleDownload: Task<Void, Never>?
    @State private var preparationID = UUID()
    @State private var subtitleStatus: String?
    @State private var controlsVisible = true
    @State private var subtitleSheet = false
    @State private var subtitleImporter = false
    @State private var dragging = false
    @State private var sliderPosition = 0.0
    @State private var hideJob: Task<Void, Never>?
    @State private var opening: Task<Void, Never>?
    @State private var subtitleFiles: [URL] = []
    @State private var sessionFolder = FileManager.default.temporaryDirectory.appendingPathComponent("DriveCinemaSubtitles-" + UUID().uuidString)
    @State private var userRate: Float = 1
    @State private var speedHoldActive = false
    @State private var speedMenuVisible = false
    @State private var sleepToken = UUID()
    private static let playbackRates: [Float] = [0.5, 1, 1.25, 1.5, 2]
    private var title: String { file?.title ?? localURL?.lastPathComponent ?? "本地播放测试" }
    private var nextEpisode: IndexedFile? {
        guard let file, file.isEpisode, !file.isLibrarySupplement else { return nil }
        let current = (file.season ?? 0, file.episode ?? 0)
        let targetSeriesKey = FilenameParser.seriesKey(file.title)
        return indexed.filter {
            $0.accountID == file.accountID && !$0.isSubtitle && !$0.missing && !$0.isLibrarySupplement && $0.isEpisode &&
            (file.metadataKey != nil ? $0.metadataKey == file.metadataKey : FilenameParser.seriesKey($0.title) == targetSeriesKey) &&
            ($0.season ?? 0, $0.episode ?? 0) > current
        }.sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }.first
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()
                VLCVideoSurface(attach: engine.attach).ignoresSafeArea().allowsHitTesting(false)
                PlayerInteractionSurface(onTap: {
                    if speedMenuVisible {
                        withAnimation(.easeInOut(duration: 0.18)) { speedMenuVisible = false }
                        scheduleHide()
                    } else {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            controlsVisible.toggle()
                            if !controlsVisible { speedMenuVisible = false }
                        }
                        scheduleHide()
                    }
                }, onBack: close, onLongPress: setSpeedHold, onPrepareInteractiveBack: prepareExit).ignoresSafeArea()
                if speedHoldActive {
                    VStack {
                        HStack(spacing: 6) {
                            Image(systemName: "forward.fill").font(.caption.weight(.bold))
                            Text("2× 倍速播放中").font(.subheadline.weight(.semibold).monospacedDigit())
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.75), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.2), lineWidth: 1))
                        .padding(.top, geometry.size.width > geometry.size.height ? 24 : 56)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(2)
                }
                if preparing || engine.state == .loading || engine.state == .buffering {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text(preparing ? preparationStatus : engine.state == .loading ? "正在打开影片…" : "缓冲中…").font(.subheadline)
                        if !preparing, let rate = engine.downloadRate {
                            Text(rate.formatted(.byteCount(style: .file)) + "/s").font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                        .foregroundStyle(.white).padding(24).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 18)).allowsHitTesting(false)
                        // Sit below the centre play/pause button instead of covering it.
                        .offset(y: controlsVisible && !preparing ? 110 : 0)
                        .transition(.opacity)
                        .zIndex(2)
                }
                if let error {
                    VStack(spacing: 16) {
                        Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                        Text(error).multilineTextAlignment(.center)
                        if !readDiagnostic.isEmpty { Text(readDiagnostic).font(.caption).textSelection(.enabled) }
                        Button("重试") { prepare() }.buttonStyle(.borderedProminent)
                        Button("复制诊断") { CinemaPlatform.copy(PlaybackDiagnostics.shared.report + "\n" + readDiagnostic) }
                            .buttonStyle(.bordered)
                    }.foregroundStyle(.white).padding(24).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 18)).padding(24)
                        .transition(.opacity)
                        .zIndex(2)
                }
                if controlsVisible {
                    VStack(spacing: 16) {
                        HStack {
                            Button { close() } label: { Image(systemName: "chevron.left").font(.title2).frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle()) }.accessibilityLabel("退出播放")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(title).font(.headline).lineLimit(2)
                                Text(app.isDemo ? "内置原创示例 · 离线播放" : playingOffline ? "本机缓存 · 离线播放" : file?.isEpisode == true ? file!.episodeLabel : localURL != nil ? "本地视频" : "Google Drive 直读").font(.caption).foregroundStyle(.white.opacity(0.7))
                            }
                            Spacer()
                            Button { hideJob?.cancel(); castingSheet = true } label: {
                                Image(systemName: casting.hasSession ? "tv.fill" : "tv").frame(width: 44, height: 44)
                            }.accessibilityLabel("投屏与局域网播放").disabled(preparing || error != nil)
                            #if os(macOS)
                            Button { CinemaPlatform.toggleFullScreen() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44) }.accessibilityLabel("切换全屏")
                            #endif
                        }
                        Spacer()
                        HStack(spacing: 42) {
                            Button { engine.skip(-15); scheduleHide() } label: { Image(systemName: "gobackward.15").font(.system(size: 30)) }.accessibilityLabel("后退15秒")
                            Button { engine.toggle(); scheduleHide() } label: { Image(systemName: engine.playbackRequested ? "pause.fill" : "play.fill").font(.system(size: 42)).frame(width: 60, height: 60) }.accessibilityLabel(engine.playbackRequested ? "暂停" : "播放")
                            Button { engine.skip(15); scheduleHide() } label: { Image(systemName: "goforward.15").font(.system(size: 30)) }.accessibilityLabel("前进15秒")
                        }.disabled(engine.duration <= 0 || casting.isRemote).opacity(error == nil && !preparing && !casting.isRemote ? 1 : 0)
                        Spacer()
                        VStack(spacing: 8) {
                            PlaybackScrubber(position: engine.position, duration: engine.duration, buffered: engine.bufferedPosition,
                                             dragging: $dragging, dragPosition: $sliderPosition) { target in
                                engine.seek(to: target); scheduleHide()
                            }
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("player")) } action: { scrubberFrame = $0 }
                            .allowsHitTesting(!casting.isRemote)
                            HStack { Text(ProgressPolicy.timestamp(dragging ? sliderPosition : engine.position)); Spacer(); Text(ProgressPolicy.timestamp(engine.duration)) }
                                .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
                        }
                        if speedMenuVisible {
                            HStack(spacing: 8) {
                                ForEach(Self.playbackRates, id: \.self) { rate in
                                    let selected = abs(userRate - rate) < 0.01
                                    Button {
                                        selectRate(rate)
                                    } label: {
                                        Text("\(rate, specifier: "%.2g")×")
                                            .font(.subheadline.monospacedDigit().weight(selected ? .semibold : .regular))
                                            .foregroundStyle(selected ? .black : .white)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 8)
                                            .frame(minWidth: 48, minHeight: 36)
                                            .background(selected ? CinemaTheme.orange : .white.opacity(0.14), in: Capsule())
                                            .contentShape(Capsule())
                                    }
                                    .accessibilityLabel("倍速 \(rate, specifier: "%.2g")×")
                                }
                                Spacer(minLength: 0)
                            }
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        HStack(spacing: 24) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) { speedMenuVisible.toggle() }
                                if speedMenuVisible { hideJob?.cancel() } else { scheduleHide() }
                            } label: {
                                Text("\(engine.rate, specifier: "%.2g")×")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .frame(minWidth: 52, minHeight: 38)
                                    .background(.white.opacity(speedMenuVisible ? 0.28 : 0.14), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .accessibilityLabel("播放速度")
                            .accessibilityValue("\(engine.rate, specifier: "%.2g")×")
                            Menu {
                                if engine.audioTracks.isEmpty { Text("尚未发现音轨") }
                                ForEach(engine.audioTracks) { track in Button((engine.audioIndex == track.id ? "✓ " : "") + track.name) { engine.selectAudio(track.id); scheduleHide() } }
                            } label: { Label("音轨", systemImage: "waveform").padding(.vertical, 6).contentShape(Rectangle()) }
                            Button { openSubtitles() } label: { Label("字幕", systemImage: "captions.bubble").padding(.vertical, 6).contentShape(Rectangle()) }
                            Spacer(minLength: 0)
                            Menu {
                                Button("原始比例") { engine.setAspect(nil); scheduleHide() }
                                Button("16:9") { engine.setAspect("16:9"); scheduleHide() }
                                Button("4:3") { engine.setAspect("4:3"); scheduleHide() }
                            } label: { Image(systemName: "aspectratio").frame(width: 38, height: 38).contentShape(Rectangle()) }.accessibilityLabel("画面比例")
                        }.font(.subheadline).disabled(casting.isRemote)
                    }.padding(geometry.size.width > geometry.size.height ? 28 : 20)
                        .foregroundStyle(.white).background {
                            // Extend under the status bar and home indicator so the scrim covers the whole picture.
                            LinearGradient(colors: [.black.opacity(0.65), .clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                                .ignoresSafeArea().allowsHitTesting(false)
                        }
                        .transition(.opacity)
                        .zIndex(1)
                }
                scrubPreview(compact: geometry.size.width < 600).zIndex(1.5)
                if casting.isRemote, let name = casting.activeName {
                    VStack(spacing: 12) {
                        Image(systemName: "tv.fill").font(.largeTitle)
                        Text("正在投屏到 \(name)").font(.headline)
                        Text("\(ProgressPolicy.timestamp(casting.position)) / \(ProgressPolicy.timestamp(casting.duration))").font(.caption.monospacedDigit())
                        Button("投屏控制") { castingSheet = true }.buttonStyle(.borderedProminent)
                    }.padding(24).foregroundStyle(.white).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 18))
                        .transition(.opacity)
                        .zIndex(2)
                }
                if engine.state == .ended {
                    VStack(spacing: 14) {
                        Text("播放结束").font(.title2.bold())
                        if let nextEpisode {
                            Button("播放下一集 · \(nextEpisode.episodeLabel)") { app.playingFile = nextEpisode }.buttonStyle(.borderedProminent)
                        }
                        if nextEpisode == nil, let file, file.isEpisode, app.episodeUpdates.isConfigured {
                            let sid = file.metadataKey ?? ("tv:" + FilenameParser.seriesKey(file.title))
                            let catalog = app.episodeUpdates.catalogsBySeries[sid]
                            let seen = EpisodeUpdateModel.place(of: file, catalog: catalog) ?? (file.season ?? 1, file.episode ?? 0)
                            let next = TorrentClawClient.nextTarget(afterSeason: seen.season, episode: seen.episode, catalog: catalog)
                            let nextLabel = EpisodeUpdateModel.episodeLabel(season: next.season, episode: next.episode)
                            if app.episodeUpdates.busySeries.contains(sid) {
                                HStack(spacing: 8) {
                                    ProgressView().tint(.white)
                                    Text("正在从片源索引自动追加 \(nextLabel)…").font(.subheadline)
                                }
                            } else if let status = app.episodeUpdates.statusBySeries[sid] {
                                Text(status).font(.footnote).foregroundStyle(CinemaTheme.orange).multilineTextAlignment(.center)
                                Button("重新查找下一集 · \(nextLabel)") {
                                    app.triggerAutoEpisodeUpdateIfNeeded(for: file, context: context, force: true)
                                }.buttonStyle(.bordered)
                            } else {
                                Button("自动追加下一集 · \(nextLabel)") {
                                    app.triggerAutoEpisodeUpdateIfNeeded(for: file, context: context, force: true)
                                }.buttonStyle(.borderedProminent)
                            }
                        }
                        Button("返回详情") { close() }.buttonStyle(.bordered)
                    }.padding(28).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 20)).foregroundStyle(.white)
                        .transition(.opacity)
                        .zIndex(2)
                }
                #if os(iOS)
                if subtitleSheet { subtitlePanel(in: geometry.size).zIndex(3) }
                #endif
            }
            .coordinateSpace(.named("player"))
            .onChange(of: geometry.size) { _, _ in engine.redrawIfPaused() }
        }
        .preferredColorScheme(.dark).tint(CinemaTheme.orange)
        #if os(iOS)
        .background(PlayerOrientationScope())
        .statusBarHidden(!controlsVisible)
        #else
        .buttonStyle(.plain)
        .focusable()
        .focused($keyboardFocused)
        .focusEffectDisabled()
        .onAppear { keyboardFocused = true }
        .onKeyPress(.space) { if casting.isRemote { Task { await casting.toggle() } } else { engine.toggle() }; scheduleHide(); return .handled }
        .onKeyPress(.leftArrow) { if casting.isRemote { Task { await casting.seek(to: max(0, casting.position - 15)) } } else { engine.skip(-15) }; scheduleHide(); return .handled }
        .onKeyPress(.rightArrow) { if casting.isRemote { Task { await casting.seek(to: casting.position + 15) } } else { engine.skip(15) }; scheduleHide(); return .handled }
        .onKeyPress(.escape) { close(); return .handled }
        .onKeyPress("f") { CinemaPlatform.toggleFullScreen(); return .handled }
        #endif
        .task { prepare() }
        .onDisappear { cleanup() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, casting.hasSession || casting.busy {
                let remotePosition = casting.position; let remote = casting.isRemote
                casting.stop()
                if remote { engine.seek(to: remotePosition) }
                casting.error = "App 已进入后台，局域网投屏已停止。保持 App 在前台可继续投屏。"
            }
            #if os(macOS)
            if phase == .background { setSpeedHold(false); engine.pause(); controlsVisible = true }
            #else
            if phase != .active { setSpeedHold(false); engine.pause(); controlsVisible = true }
            #endif
        }
        .onChange(of: engine.state) { _, state in
            if state == .failed {
                setSpeedHold(false)
                error = engine.readFailureMessage ?? engine.failureMessage ?? "播放失败，请检查文件、网络和 VPN 后重试。"
                readDiagnostic = engine.readDiagnostic
                withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }
            } else if state == .playing { scheduleHide(); startPreview() }
            else if state == .paused { setSpeedHold(false); withAnimation(.easeInOut(duration: 0.18)) { controlsVisible = true }; hideJob?.cancel() }
            else if state == .ended || state == .idle {
                setSpeedHold(false)
                if state == .ended, let file, file.isEpisode, nextEpisode == nil {
                    app.triggerAutoEpisodeUpdateIfNeeded(for: file, context: context)
                }
            }
        }
        .onChange(of: dragging) { _, value in
            if value {
                speedMenuVisible = false; setSpeedHold(false)
                hideJob?.cancel(); startPreview(immediate: true); preview.show(sliderPosition)
            } else { preview.cancelPending(); scheduleHide() }
        }
        .onChange(of: casting.isRemote) { old, new in if old && !new { engine.seek(to: casting.position) } }
        .onChange(of: engine.duration) { _, duration in preview.updateDuration(duration) }
        .onChange(of: sliderPosition) { _, value in if dragging { preview.show(value) } }
        #if os(macOS)
        .sheet(isPresented: $subtitleSheet, onDismiss: scheduleHide) { subtitleControls }
        #endif
        .sheet(isPresented: $castingSheet, onDismiss: scheduleHide) {
            CastingView(casting: casting, file: file, localURL: localURL, position: engine.position,
                        onRemoteStarted: { setSpeedHold(false); engine.pause(); previewStart?.cancel(); previewStart = nil; preview.stop() },
                        onReturnToLocal: { position in engine.seek(to: position); if engine.pausedByUser { engine.toggle() } })
        }
        .fileImporter(isPresented: $subtitleImporter, allowedContentTypes: [.data]) { result in importSubtitle(result) }
    }

    /// Real decoded images also render when the preview bubble was previously hidden.
    private func scrubPreview(compact: Bool) -> some View {
        let width: CGFloat = min(compact ? 160 : 220, max(80, scrubberFrame.width))
        let video = engine.videoSize
        let height = video.width > 0 && video.height > 0 ? min(width, max(width * 0.4, width * video.height / video.width)) : width * 9 / 16
        let fraction = engine.duration > 0 ? CGFloat(min(max(sliderPosition / engine.duration, 0), 1)) : 0
        let x = min(max(scrubberFrame.minX + scrubberFrame.width * fraction, scrubberFrame.minX + width / 2), scrubberFrame.maxX - width / 2)
        return VStack(spacing: 6) {
            Group {
                if let image = preview.image { Image(cinemaImage: image).resizable().scaledToFit() }
                else { Color.black }
            }
                .frame(width: width, height: height)
                .background(.black, in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.8), lineWidth: 1.5))
                .overlay {
                    if preview.isLoading { ProgressView().tint(.white) }
                    else if preview.failed { Text("预览暂不可用").font(.caption).foregroundStyle(.white) }
                }
            Text(ProgressPolicy.timestamp(sliderPosition)).font(.subheadline.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 8).padding(.vertical, 3).background(.black.opacity(0.6), in: Capsule())
        }
        .foregroundStyle(.white)
        .position(x: scrubberFrame.width > 0 ? x : 0, y: scrubberFrame.minY - (height + 30) / 2 - 14)
        .opacity(dragging && controlsVisible && scrubberFrame.width > 0 ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Warm the preview shortly after the main player has produced video.
    private func startPreview(immediate: Bool = false) {
        guard !casting.isRemote, !preview.isPrepared else { return }
        if immediate { previewStart?.cancel(); previewStart = nil }
        guard previewStart == nil else { return }
        let makeStream = previewStream
        let url = localURL ?? previewOfflineURL ?? (app.isDemo ? file.flatMap { DemoLibrary.playbackURL(for: $0) } : nil)
        let ext = previewFileExtension ?? file?.driveFile?.fileExtension ?? url?.pathExtension
        guard url != nil || makeStream != nil else { return }
        previewStart = Task {
            if !immediate { try? await Task.sleep(nanoseconds: 500_000_000) }
            guard !Task.isCancelled else { return }
            if let url { preview.prepare(url: url, duration: engine.duration, fileExtension: ext) }
            else if let makeStream { preview.prepare(duration: engine.duration, fileExtension: ext, makeStream: makeStream) }
        }
    }

    private var subtitleControls: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("文字大小", selection: Binding(get: { engine.subtitleSize }, set: { engine.setSubtitleSize($0) })) {
                        ForEach(VLCPlaybackEngine.SubtitleSize.allCases) { size in Text(size.label).tag(size) }
                    }.pickerStyle(.segmented)
                } header: { Text("字幕大小") } footer: { Text("记住你的选择。适用于文字字幕；图形字幕和 ASS 自带样式可能不受此设置影响。") }
                Section("内嵌字幕") {
                    Button("关闭字幕") { engine.selectSubtitle(-1) }
                    ForEach(engine.subtitleTracks.filter { $0.id != -1 }) { track in
                        Button((engine.subtitleIndex == track.id ? "✓ " : "") + track.name) { engine.selectSubtitle(track.id) }
                    }
                    if engine.subtitleTracks.filter({ $0.id != -1 }).isEmpty { Text("当前未发现内嵌字幕").foregroundStyle(.secondary) }
                }
                Section("外挂字幕 · 同目录") {
                    if let subtitleStatus { Text(subtitleStatus).foregroundStyle(.secondary) }
                    ForEach(external) { entry in
                        Button(entry.name) { loadDriveSubtitle(entry) }
                    }
                    if external.isEmpty { Text("未发现同名 SRT / ASS 字幕").foregroundStyle(.secondary) }
                    Button("从「文件」导入 SRT / ASS") { closeSubtitles(); subtitleImporter = true }
                }
                Section {
                    Stepper(value: Binding(get: { engine.subtitleDelay }, set: { engine.setSubtitleDelay($0) }), in: -30...30, step: 0.25) {
                        Text("延迟 \(engine.subtitleDelay, specifier: "%.2f") 秒")
                    }
                    Button("重置延迟") { engine.setSubtitleDelay(0) }
                } header: { Text("字幕同步") } footer: { Text("正值让字幕晚显示，负值让字幕提前。") }
            }.cinemaForm().navigationTitle("字幕").cinemaInlineTitle()
                .toolbar { Button("完成") { closeSubtitles() } }
        }.tint(CinemaTheme.orange).cinemaSheetSize()
    }

    private func openSubtitles() {
        hideJob?.cancel()
        speedMenuVisible = false
        setSpeedHold(false)
        #if os(iOS)
        withAnimation(.easeInOut(duration: 0.22)) { subtitleSheet = true; controlsVisible = false }
        #else
        subtitleSheet = true
        #endif
    }
    private func closeSubtitles() {
        #if os(iOS)
        withAnimation(.easeInOut(duration: 0.22)) { subtitleSheet = false; controlsVisible = true }
        scheduleHide()
        #else
        subtitleSheet = false
        #endif
    }

    #if os(iOS)
    /// A system sheet covers the whole picture in landscape, where detents are ignored. Keep the video
    /// visible instead: a side panel in landscape, the lower half in portrait.
    private func subtitlePanel(in size: CGSize) -> some View {
        let landscape = size.width > size.height
        return ZStack(alignment: landscape ? .trailing : .bottom) {
            // Tapping the uncovered picture closes the panel.
            Color.black.opacity(0.001).ignoresSafeArea().onTapGesture { closeSubtitles() }
            subtitleControls
                .scrollContentBackground(.hidden)
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .frame(width: landscape ? min(420, size.width * 0.45) : nil, height: landscape ? nil : size.height * 0.5)
                .padding(landscape ? 8 : 0)
        }
        .transition(.move(edge: landscape ? .trailing : .bottom))
    }
    #endif

    private func prepare() {
        #if DEBUG
        probe?.engine = engine
        probe?.toggleSpeedMenu = {
            withAnimation(.easeInOut(duration: 0.16)) { speedMenuVisible.toggle() }
            if speedMenuVisible { hideJob?.cancel() } else { scheduleHide() }
        }
        probe?.selectRate = { selectRate($0) }
        probe?.isSpeedMenuVisible = { speedMenuVisible }
        probe?.isSpeedHoldActive = { speedHoldActive }
        probe?.areControlsVisible = { controlsVisible }
        #endif
        engine.usePreferences(app.preferences)
        engine.saveProgress()
        engine.onProgress = nil
        casting.stop(); casting.error = nil
        casting.onProgress = { position, duration in
            guard let file, file.accountID == app.auth.accountID else { return }
            let wasWatched = file.watched
            file.position = position; file.duration = duration; file.progressUpdatedAt = .now
            app.saveWatchState(file, context: context, syncDelay: 15)
            if !wasWatched && file.watched, nextEpisode == nil {
                app.triggerAutoEpisodeUpdateIfNeeded(for: file, context: context)
            }
        }
        PlaybackDiagnostics.shared.beginSession()
        opening?.cancel(); subtitleLookup?.cancel(); subtitleDownload?.cancel(); engine.stop(); error = nil; external = []; readDiagnostic = ""
        previewStart?.cancel(); previewStart = nil; previewStream = nil; previewOfflineURL = nil; previewFileExtension = nil; preview.stop()
        controlsVisible = true; preparing = true; subtitleStatus = nil; preparationStatus = "正在读取文件信息…"
        speedHoldActive = false; speedMenuVisible = false; engine.setRate(userRate)
        playingOffline = false
        let currentPreparation = UUID()
        preparationID = currentPreparation
        opening = Task {
            defer { if preparationID == currentPreparation { preparing = false } }
            do {
                if let localURL {
                    let attributes = try? FileManager.default.attributesOfItem(atPath: localURL.path)
                    let version = "\(attributes?[.size] ?? 0)|\(attributes?[.modificationDate] ?? "")"
                    previewFileExtension = localURL.pathExtension
                    engine.configureSubtitles(identity: "local|" + localURL.absoluteString, version: version)
                    engine.open(localURL, resume: 0); scheduleHide(); return
                }
                if let file, app.isDemo, let url = DemoLibrary.playbackURL(for: file) {
                    engine.onProgress = { position, duration in
                        guard !casting.isRemote else { return }
                        let wasWatched = file.watched
                        file.position = position; file.duration = duration; file.progressUpdatedAt = .now
                        app.saveWatchState(file, context: context, syncDelay: 15)
                        if !wasWatched && file.watched, nextEpisode == nil {
                            app.triggerAutoEpisodeUpdateIfNeeded(for: file, context: context)
                        }
                    }
                    external = DemoLibrary.driveFiles.filter(\.isSubtitle)
                    engine.configureSubtitles(identity: file.key, version: file.driveFile?.version ?? "demo")
                    if let media = file.driveFile, await app.offlineDownloads.cache.contains(account: file.accountID,file: media) {
                        playingOffline = true
                        let source = app.mediaSource, account = file.accountID
                        previewFileExtension = media.fileExtension
                        previewOfflineURL = await source.cachedMediaURL(account: account, file: media)
                        previewStream = { DriveMediaInputStream(source: source,account: account,file: media) }
                        engine.open(DriveMediaInputStream(source: source,account: account,file: media,buffering: .playback),resume: file.watched ? 0 : file.position)
                    } else {
                        previewFileExtension = url.pathExtension
                        engine.open(url, resume: file.watched ? 0 : file.position)
                    }
                    scheduleHide(); return
                }
                guard let file, let account = app.auth.accountID, account == file.accountID else { throw CinemaError.notSignedIn }
                guard let saved = file.driveFile else { throw CinemaError.invalidResponse }
                let fresh = try await app.mediaSource.playbackFile(account: account,file: saved)
                playingOffline = await app.offlineDownloads.cache.contains(account: account,file: fresh)
                try Task.checkCancellation()
                guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
                engine.configureSubtitles(identity: file.key, version: fresh.version)
                let changed = file.driveFile?.md5Checksum != fresh.md5Checksum || file.driveFile?.size != fresh.size
                if changed { file.position = 0; file.duration = 0; file.watchedOverride = -1; file.stateUpdatedAt = .now }
                file.encodedFile = try JSONEncoder().encode(fresh); file.name = fresh.name
                app.save(context)
                preparationStatus = playingOffline ? "正在读取本机缓存…" : "正在验证 Drive 视频读取…"
                try await PlaybackReadProbe.verify(source: app.mediaSource, account: account, file: fresh)
                try Task.checkCancellation()
                guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
                preparationStatus = "正在打开播放器…"
                let stream = DriveMediaInputStream(source: app.mediaSource, account: account, file: fresh, buffering: .playback)
                let source = app.mediaSource
                previewFileExtension = fresh.fileExtension
                previewOfflineURL = playingOffline ? await source.cachedMediaURL(account: account, file: fresh) : nil
                previewStream = { DriveMediaInputStream(source: source, account: account, file: fresh) }
                engine.onProgress = { position, duration in
                    guard !casting.isRemote, app.auth.accountID == account, !file.isDeleted else { return }
                    let wasWatched = file.watched
                    file.position = position; file.duration = duration; file.progressUpdatedAt = .now
                    // Progress saves every few seconds; the debounce uploads once playback pauses or closes.
                    app.saveWatchState(file, context: context, syncDelay: 15)
                    if !wasWatched && file.watched, nextEpisode == nil {
                        app.triggerAutoEpisodeUpdateIfNeeded(for: file, context: context)
                    }
                }
                engine.open(stream, resume: file.watched ? 0 : file.position)
                preparing = false
                if let parent = fresh.parents?.first {
                    let base = (fresh.name as NSString).deletingPathExtension.lowercased()
                    external = indexed.filter { $0.accountID == account && $0.isSubtitle && !$0.missing }.compactMap(\.driveFile).filter {
                        let name = ($0.name as NSString).deletingPathExtension.lowercased()
                        return $0.parents?.first == parent && (name == base || name.hasPrefix(base+"."))
                    }
                }
                if !playingOffline, let parent = fresh.parents?.first {
                    subtitleLookup = Task {
                        do {
                            let children = try await app.drive.allChildren(parentID: parent)
                            try Task.checkCancellation()
                            let base = (fresh.name as NSString).deletingPathExtension.lowercased()
                            for child in children where child.isSubtitle {
                                let subtitleBase = (child.name as NSString).deletingPathExtension.lowercased()
                                if subtitleBase == base || subtitleBase.hasPrefix(base + ".") {
                                    if !external.contains(where: { $0.id == child.id }) { external.append(child) }
                                }
                            }
                        } catch { if !Task.isCancelled { subtitleStatus = "同目录字幕读取失败，可以手动导入字幕。" } }
                    }
                }
                scheduleHide()
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled {
                    let code = (error as NSError).code
                    self.error = (error as? CinemaError)?.localizedDescription ?? "无法读取影片（\(code)），请检查账号权限、VPN 与网络。"
                    readDiagnostic = "失败阶段：\(preparationStatus)"
                    Logger(subsystem: Bundle.main.bundleIdentifier ?? "DriveCinema", category: "MediaRead").error("Preparation failed: code=\(code, privacy: .public) stage=\(preparationStatus, privacy: .public)")
                    PlaybackDiagnostics.shared.record("MediaRead", "Preparation failed code=\(code) stage=\(preparationStatus)")
                }
            }
        }
    }
    private func close() {
        hideJob?.cancel()
        #if os(macOS)
        cleanup()
        app.playingFile = nil
        app.localPlaybackURL = nil
        #else
        prepareExit(); dismiss()
        #endif
    }
    /// Silences the player as its exit animation starts; `cleanup` follows once it has disappeared.
    /// Saving progress here would redraw the library underneath while it slides into view.
    private func prepareExit() {
        hideJob?.cancel(); opening?.cancel(); previewStart?.cancel()
        engine.mute()
    }
    private func cleanup() {
        if speedHoldActive { speedHoldActive = false; engine.setRate(userRate) }
        speedMenuVisible = false
        engine.saveProgress()
        engine.onProgress = nil
        casting.stop(); casting.stopDiscovery(); casting.onProgress = nil
        opening?.cancel(); subtitleLookup?.cancel(); subtitleDownload?.cancel(); hideJob?.cancel(); engine.stop(); engine.onProgress = nil
        previewStart?.cancel(); preview.stop()
        try? FileManager.default.removeItem(at: sessionFolder)
        CinemaPlatform.preventSleep(false, owner: sleepToken)
    }
    private func selectRate(_ rate: Float) {
        userRate = rate
        if !speedHoldActive { engine.setRate(rate) }
        withAnimation(.easeInOut(duration: 0.16)) { speedMenuVisible = false }
        scheduleHide()
    }
    private func setSpeedHold(_ active: Bool) {
        if active {
            guard engine.playbackRequested, !casting.isRemote, !preparing, error == nil, engine.state != .ended, !speedHoldActive else { return }
            userRate = engine.rate
            withAnimation(.easeInOut(duration: 0.14)) {
                speedHoldActive = true
                speedMenuVisible = false
            }
            hideJob?.cancel()
            engine.setRate(2)
        } else if speedHoldActive {
            withAnimation(.easeInOut(duration: 0.14)) { speedHoldActive = false }
            engine.setRate(userRate)
            scheduleHide()
        }
    }
    private func loadDriveSubtitle(_ subtitle: DriveFile) {
        subtitleDownload?.cancel()
        subtitleStatus = "正在读取字幕…"
        subtitleDownload = Task {
            do {
                guard let account = app.auth.accountID, account == file?.accountID else { throw CinemaError.notSignedIn }
                guard subtitle.byteCount > 0, subtitle.byteCount <= 8 * 1024 * 1024 else {
                    throw CinemaError.configuration("字幕文件大小未知或超过 8 MiB，请从「文件」导入。")
                }
                var data = Data()
                var offset: Int64 = 0
                while offset < subtitle.byteCount {
                    try Task.checkCancellation()
                    let range = try ByteRange(lower: offset, upper: min(offset + 1024 * 1024, subtitle.byteCount) - 1)
                    data.append(try await app.mediaSource.read(account: account, file: subtitle, range: range))
                    offset = range.upper + 1
                }
                try Task.checkCancellation()
                guard app.auth.accountID == account else { throw CinemaError.notSignedIn }
                try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
                let url = sessionFolder.appendingPathComponent(UUID().uuidString).appendingPathExtension(subtitle.fileExtension)
                try data.write(to: url)
                subtitleFiles.append(url)
                try engine.addSubtitle(url)
                subtitleStatus = "已载入字幕"
            } catch {
                if !Task.isCancelled { subtitleStatus = (error as? CinemaError)?.localizedDescription ?? "字幕读取失败，请重试或从「文件」导入。" }
            }
        }
    }
    private func scheduleHide() {
        hideJob?.cancel(); CinemaPlatform.preventSleep(true, owner: sleepToken)
        guard engine.state == .playing, !subtitleSheet, !speedMenuVisible, !speedHoldActive else { return }
        hideJob = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && !dragging && !speedMenuVisible && !speedHoldActive {
                withAnimation(.easeInOut(duration: 0.25)) { controlsVisible = false; speedMenuVisible = false }
            }
        }
    }
    private func importSubtitle(_ result: Result<URL, Error>) {
        do {
            let source = try result.get()
            guard ["srt", "ass", "ssa", "vtt"].contains(source.pathExtension.lowercased()) else { throw CinemaError.configuration("请选择 SRT、ASS、SSA 或 VTT 字幕文件。") }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
            let destination = sessionFolder.appendingPathComponent(UUID().uuidString).appendingPathExtension(source.pathExtension)
            try FileManager.default.copyItem(at: source, to: destination)
            subtitleFiles.append(destination); try engine.addSubtitle(destination)
        } catch { self.error = (error as? CinemaError)?.localizedDescription ?? "无法导入字幕文件。" }
    }
}

#if DEBUG
@MainActor final class PlayerInteractionProbe {
    var engine: VLCPlaybackEngine?
    var toggleSpeedMenu: (() -> Void)?
    var selectRate: ((Float) -> Void)?
    var isSpeedMenuVisible: (() -> Bool)?
    var isSpeedHoldActive: (() -> Bool)?
    var areControlsVisible: (() -> Bool)?
}
#endif

/// Progress bar with a downloaded-ahead layer. Replaces `Slider`, which cannot draw a buffer track.
private struct PlaybackScrubber: View {
    let position: Double
    let duration: Double
    let buffered: Double?
    @Binding var dragging: Bool
    @Binding var dragPosition: Double
    var onSeek: (Double) -> Void
    private func fraction(_ seconds: Double) -> CGFloat { duration > 0 ? CGFloat(min(max(seconds / duration, 0), 1)) : 0 }
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let thumb: CGFloat = dragging ? 22 : 16
            let played = width * fraction(dragging ? dragPosition : position)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25)).frame(height: 4)
                if let buffered { Capsule().fill(.white.opacity(0.5)).frame(width: width * fraction(max(buffered, position)), height: 4) }
                Capsule().fill(CinemaTheme.orange).frame(width: played, height: 4)
                Circle().fill(.white).frame(width: thumb, height: thumb).shadow(radius: 2)
                    .offset(x: min(max(played - thumb / 2, 0), width - thumb))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard duration > 0, width > 0 else { return }
                    dragPosition = Double(min(max(value.location.x / width, 0), 1)) * duration
                    if !dragging { dragging = true }
                }
                .onEnded { _ in
                    guard dragging else { return }
                    onSeek(dragPosition); dragging = false
                })
            .animation(.easeOut(duration: 0.12), value: dragging)
        }
        .frame(height: 28)
        .opacity(duration > 0 ? 1 : 0.5)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue(ProgressPolicy.timestamp(position) + " / " + ProgressPolicy.timestamp(duration))
        .accessibilityAdjustableAction { direction in
            guard duration > 0 else { return }
            switch direction {
            case .increment: onSeek(min(duration, position + 15))
            case .decrement: onSeek(max(0, position - 15))
            @unknown default: break
            }
        }
    }
}

#if os(macOS)
private struct VLCVideoSurface: NSViewRepresentable {
    let attach: (CinemaVideoView) -> Void
    func makeNSView(context: Context) -> CinemaVideoView {
        let view = CinemaPlatform.videoView()
        attach(view)
        return view
    }
    func updateNSView(_ view: CinemaVideoView, context: Context) { }
}
#else
private struct VLCVideoSurface: UIViewRepresentable {
    let attach: (CinemaVideoView) -> Void
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .black; attach(view); return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { }
}

#endif

import XCTest
import SwiftData
#if os(iOS)
import SwiftUI
#endif
#if os(macOS)
@testable import maxuseMac
#else
@testable import maxuse
#endif

@MainActor final class DemoExperienceTests: XCTestCase {
    func testSampleLibraryIsOfflinePlayableAndEphemeral() async throws {
        let first = try DemoLibrary.container()
        let files = try first.mainContext.fetch(FetchDescriptor<IndexedFile>())
        XCTAssertEqual(files.count, 10)
        let sample = try XCTUnwrap(files.first)
        let video = try XCTUnwrap(DemoLibrary.playbackURL(for: sample))
        XCTAssertGreaterThan(try Data(contentsOf: video).count, 100_000)
        sample.isFavorite = true; sample.position = 5
        try first.mainContext.save()
        let second = try DemoLibrary.container()
        XCTAssertFalse(try second.mainContext.fetch(FetchDescriptor<IndexedFile>()).contains { $0.isFavorite || $0.position > 0 })
        let app = AppModel(demo: true)
        XCTAssertEqual(app.auth.accountID, DemoLibrary.account)
        XCTAssertTrue(app.auth.canSync)
        XCTAssertEqual(app.cloudDownloads.session?.sessionToken, "offline-demo-only")
        XCTAssertEqual(app.cloudDownloads.session?.userID, DemoLibrary.account)
        XCTAssertEqual(app.cloudDownloads.session?.driveRootID, "demo-downloads")
        do { _ = try await app.auth.accessToken(forceRefresh: false, rejectedToken: nil); XCTFail("The sample must not obtain a private Google token") }
        catch { }
    }

    func testDemoBrowsesScansAndImportsThroughTheRealDriveClient() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let root = try await app.drive.list(parentID: "root")
        let expectedFolders = ["demo-movies", "demo-series", "demo-downloads"]
        XCTAssertEqual(Set(root.files.filter(\.isFolder).map(\.id)), Set(expectedFolders))
        let movies = try await app.drive.list(parentID: "demo-movies", search: "光的旅程")
        XCTAssertEqual(movies.files.filter(\.isVideo).count, 1)
        let video = try XCTUnwrap(movies.files.first(where: \.isVideo))
        let bytes = try await app.drive.read(file: video, range: ByteRange(lower: 0, upper: 99))
        XCTAssertEqual(bytes.count, 100)
        app.addRoot(id: "root", name: "演示文件", context: context)
        try await waitUntil { app.scanningRoots.isEmpty }
        let indexed = try context.fetch(FetchDescriptor<IndexedFile>())
        XCTAssertTrue(indexed.contains(where: \.isSubtitle))
        XCTAssertFalse(indexed.contains(where: \.missing))
        XCTAssertEqual(indexed.filter { !$0.isSubtitle }.count, 10)
        app.sharedVideoInput = "drivecinema://watch?file=demo-0-1"
        let imported = try await app.importSharedVideo(context: context)
        XCTAssertEqual(imported.fileID, "demo-0-1")
        XCTAssertEqual(try context.fetch(FetchDescriptor<IndexedFile>()).count, indexed.count)
    }

    func testDemoSharingCanPublishImportAndRevokeWithoutGoogleAuthorization() async throws {
        let app = AppModel(demo: true)
        let before = try await app.drive.sharingState(id: "demo-0-1")
        XCTAssertTrue(before.canPublish); XCTAssertFalse(before.isPublic)
        let created = try await app.drive.publishVideo(id: "demo-0-1")
        let permission = try XCTUnwrap(created)
        let published = try await app.drive.sharingState(id: "demo-0-1")
        XCTAssertTrue(published.isPublic)
        let duplicate = try await app.drive.publishVideo(id: "demo-0-1")
        XCTAssertNil(duplicate)
        try await app.drive.revokePublishedVideo(id: "demo-0-1", permissionID: permission.id)
        let revoked = try await app.drive.sharingState(id: "demo-0-1")
        XCTAssertFalse(revoked.isPublic)
        let other = AppModel(demo: true)
        let isolated = try await other.drive.sharingState(id: "demo-0-1")
        XCTAssertFalse(isolated.isPublic)
    }

    func testDemoDownloadsSupportLifecycleAndNewPlayableFiles() async throws {
        let app = AppModel(demo: true)
        let downloads = app.cloudDownloads
        downloads.restore(account: DemoLibrary.account, endpoint: "https://must-not-be-contacted.invalid")
        await downloads.refresh()
        XCTAssertNil(downloads.error)
        XCTAssertNotNil(downloads.quota)
        XCTAssertEqual(downloads.jobs.count, 3)
        let active = try XCTUnwrap(downloads.jobs.first { $0.state == "downloading" })
        await downloads.action("pause", job: active)
        XCTAssertEqual(downloads.jobs.first { $0.id == active.id }?.state, "paused")
        await downloads.action("resume", job: active)
        XCTAssertEqual(downloads.jobs.first { $0.id == active.id }?.state, "downloading")
        let failed = try XCTUnwrap(downloads.jobs.first { $0.state == "failed" })
        await downloads.action("retry", job: failed)
        XCTAssertEqual(downloads.jobs.first { $0.id == failed.id }?.state, "downloading")
        let input = CloudDownloadModel.NewJob(id: UUID(), kind: "magnet", source: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000&dn=审核示例", label: "审核示例")
        let failures = await downloads.add([input])
        XCTAssertTrue(failures.isEmpty)
        let pending = try await app.drive.list(parentID: "demo-downloads")
        XCTAssertFalse(pending.files.contains { $0.name.contains("审核示例") })
        _ = await downloads.add([input])
        XCTAssertEqual(downloads.jobs.filter { $0.id == input.id.uuidString }.count, 1)
        for _ in 0..<16 { await downloads.refresh() }
        let completed = try XCTUnwrap(downloads.jobs.first { $0.id == input.id.uuidString })
        XCTAssertEqual(completed.state, "uploaded")
        await downloads.action("cleanup", job: completed)
        XCTAssertTrue(downloads.jobs.first { $0.id == completed.id }?.localCleaned == true)
        let uploaded = try await app.drive.list(parentID: "demo-downloads")
        XCTAssertTrue(uploaded.files.contains { $0.name.contains("审核示例") && $0.isVideo })
        await downloads.action("cancel", job: failed)
        XCTAssertEqual(downloads.jobs.first { $0.id == failed.id }?.state, "cancelled")
    }

    func testDemoMetadataSearchAndAutoMatchingNeedNoAPIKeys() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let file = try XCTUnwrap(context.fetch(FetchDescriptor<IndexedFile>()).first { $0.fileID == "demo-0-1" })
        let candidates = try await app.tmdb.search(query: "光的旅程", kind: .movie, token: app.tmdbAccessToken)
        XCTAssertEqual(candidates.map(\.displayTitle), ["光的旅程"])
        let metadata = try await app.tmdb.details(id: try XCTUnwrap(candidates.first).id, kind: .movie, token: app.tmdbAccessToken)
        try app.match(metadata, files: [file], context: context)
        let result = try await app.matchPoster(files: [file])
        XCTAssertEqual(result.metadata?.title, "光的旅程")
        XCTAssertNotNil(file.metadataKey)
        app.autoMatchPosters(context: context, force: true)
        XCTAssertNotNil(app.posterMatchSummary)
    }

    func testDemoSyncRoundTripAndDeletionLeaveRealPreferencesAndCredentialsAlone() async throws {
        let identity = UserDefaults.standard.data(forKey: "auth.lastIdentity")
        let settings = AccountSync.localSettings()
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        let context = container.mainContext
        let file = try XCTUnwrap(context.fetch(FetchDescriptor<IndexedFile>()).first)
        file.isFavorite = true; file.stateUpdatedAt = .now
        app.sync.now(context: context)
        try await waitUntil { app.sync.lastSynced != nil && !app.sync.syncing }
        let services = try XCTUnwrap(app.demoServices)
        let remote = DriveAppDataStore(tokens: DemoAccessTokens(), session: services.session)
        let loaded = try await remote.load()
        var snapshot = try XCTUnwrap(loaded)
        XCTAssertTrue(snapshot.watch[file.fileID]?.isFavorite == true)
        XCTAssertEqual(snapshot.settings, SyncedSettings())
        snapshot.watch[file.fileID]?.isFavorite = false
        snapshot.watch[file.fileID]?.updatedAt = Date().addingTimeInterval(10).timeIntervalSince1970
        try await remote.save(snapshot)
        app.sync.now(context: context)
        try await waitUntil { !file.isFavorite }
        try await app.deleteDemoData(context: context)
        XCTAssertTrue(try context.fetch(FetchDescriptor<IndexedFile>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<MediaItem>()).isEmpty)
        let deletedFiles = try await app.drive.list(parentID: "root")
        XCTAssertTrue(deletedFiles.files.isEmpty)
        let deletedSnapshot = try await remote.load()
        XCTAssertTrue(deletedSnapshot?.watch.isEmpty == true)
        XCTAssertNil(app.auth.accountID)
        XCTAssertNil(app.cloudDownloads.session)
        XCTAssertTrue(UserDefaults.standard.data(forKey: "auth.lastIdentity") == identity)
        XCTAssertTrue(AccountSync.localSettings() == settings, "Demo operations must not modify real credentials")
    }

    func testDemoSessionInterceptsUnknownHostsAndIsolatesPreferences() async throws {
        let first = DemoServices()
        let second = DemoServices()
        first.defaults.set("demo-value", forKey: "test")
        XCTAssertNil(second.defaults.string(forKey: "test"))
        let (_, response) = try await first.session.data(from: URL(string: "https://unsupported.invalid/private")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404, "Unknown hosts must never fall back to the network")
    }

    func testDemoCanCachePlayReadAndDeleteBundledVideoWithoutGoogle() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = OfflineMediaCache(directory: directory)
        let app = AppModel(demo: true,offlineCache: cache)
        let file = try XCTUnwrap(DemoLibrary.driveFiles.first(where: \.isVideo))
        app.offlineDownloads.start(account: DemoLibrary.account,file: file,drive: app.driveClient(for: DemoLibrary.account))
        try await waitUntil { !app.offlineDownloads.status(account: DemoLibrary.account,file: file).running }
        XCTAssertTrue(app.offlineDownloads.status(account: DemoLibrary.account,file: file).complete)
        let saved = try await app.mediaSource.playbackFile(account: DemoLibrary.account,file: file)
        let range = try ByteRange(lower: 0,upper: 99)
        let bytes = try await app.mediaSource.read(account: DemoLibrary.account,file: saved,range: range)
        XCTAssertEqual(bytes,try Data(contentsOf: XCTUnwrap(DemoLibrary.videoURL)).prefix(100))
        try await app.offlineDownloads.remove(account: DemoLibrary.account,file: file)
        let ready = await cache.contains(account: DemoLibrary.account,file: file)
        XCTAssertFalse(ready)
    }

    func testWatchingLatestSeriesEpisodeAutoQueuesNextEpisodeViaTorrentClawAndReconcilesIntoLibrary() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let downloads = app.cloudDownloads
        downloads.restore(account: DemoLibrary.account, endpoint: DemoServices.endpoint)
        await downloads.refresh()

        let allBefore = try context.fetch(FetchDescriptor<IndexedFile>())
        let itemsBefore = try context.fetch(FetchDescriptor<MediaItem>())
        let latestEp = try XCTUnwrap(allBefore.first { $0.fileID == "demo-4-3" })
        XCTAssertEqual(latestEp.season, 1)
        XCTAssertEqual(latestEp.episode, 3)

        // Mark S01E03 watched and trigger auto episode update.
        latestEp.watchedOverride = 1
        let queued = await app.episodeUpdates.autoQueueNextEpisodeIfNeeded(
            after: latestEp,
            allFiles: allBefore,
            items: itemsBefore,
            downloads: downloads
        )
        let candidate = try XCTUnwrap(queued)
        XCTAssertEqual(candidate.season, 1)
        XCTAssertEqual(candidate.episode, 4)
        XCTAssertTrue(candidate.rawTitle.contains("S01E04"))

        // Calling again must not duplicate the queued episode.
        let duplicate = await app.episodeUpdates.autoQueueNextEpisodeIfNeeded(
            after: latestEp,
            allFiles: allBefore,
            items: itemsBefore,
            downloads: downloads
        )
        XCTAssertNil(duplicate)

        // Advance simulated cloud download to uploaded and scan the download folder.
        for _ in 0..<16 { await downloads.refresh() }
        app.addRoot(id: "demo-downloads", name: "演示下载", context: context)
        try await waitUntil { app.scanningRoots.isEmpty }

        let allAfter = try context.fetch(FetchDescriptor<IndexedFile>())
        let ep4 = try XCTUnwrap(allAfter.first { $0.season == 1 && $0.episode == 4 && $0.name.contains("微观宇宙") })
        XCTAssertEqual(ep4.metadataKey, latestEp.metadataKey)
    }

    func testDemoPopularBrowseReturnsDemoCatalogWithout404() async throws {
        let app = AppModel(demo: true)
        let all = try await app.episodeUpdates.catalogClient().popular(kind: nil, page: 1, apiKey: app.episodeUpdates.apiKey)
        XCTAssertEqual(all.items.map(\.title), DemoLibrary.titles)
        XCTAssertFalse(all.hasMore)

        let movies = try await app.episodeUpdates.catalogClient().popular(kind: .movie, page: 1, apiKey: app.episodeUpdates.apiKey)
        XCTAssertEqual(movies.items.count, 4)
        XCTAssertTrue(movies.items.allSatisfy { $0.kind == .movie })

        let shows = try await app.episodeUpdates.catalogClient().popular(kind: .tv, page: 1, apiKey: app.episodeUpdates.apiKey)
        XCTAssertEqual(shows.items.count, 2)
        XCTAssertTrue(shows.items.allSatisfy { $0.kind == .tv })

        let page2 = try await app.episodeUpdates.catalogClient().popular(kind: nil, page: 2, apiKey: app.episodeUpdates.apiKey)
        XCTAssertTrue(page2.items.isEmpty)
        XCTAssertFalse(page2.hasMore)
    }

    func testDemoDeletionTrashesRemotelyPreventsResurrectionClearsPlayingFileAndSkipsMissingSubtitles() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext

        app.addRoot(id: "root", name: "演示文件", context: context)
        try await waitUntil { app.scanningRoots.isEmpty }

        let allFiles = try context.fetch(FetchDescriptor<IndexedFile>())
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        let movie = try XCTUnwrap(allFiles.first { $0.fileID == "demo-0-1" })
        let subtitle = try XCTUnwrap(allFiles.first { $0.fileID == "demo-subtitle" })

        // Insert a previously-deleted (missing) subtitle to verify LibraryDeletionPlan excludes it.
        let staleSubDrive = DriveFile(id: "demo-stale-sub", name: "光的旅程.2026.en.srt", mimeType: "application/x-subrip", size: "50", parents: ["demo-movies"])
        let staleSub = try IndexedFile(accountID: DemoLibrary.account, file: staleSubDrive, rootID: "root")
        staleSub.missing = true
        staleSub.rootIDs = []
        context.insert(staleSub)
        try context.save()

        let entries = LibraryEntry.group(files: [movie], items: items, defaults: app.preferences)
        let entry = try XCTUnwrap(entries.first)
        let plan = deletionPlan(entry, allFiles: try context.fetch(FetchDescriptor<IndexedFile>()), app: app)
        XCTAssertEqual(plan.videos.map(\.fileID), ["demo-0-1"])
        XCTAssertEqual(plan.subtitles.map(\.fileID), ["demo-subtitle"])

        app.playingFile = movie
        let result = try await app.trashRemotely(plan, context: context)
        XCTAssertNil(result.failure)
        XCTAssertEqual(Set(result.removed.map(\.fileID)), ["demo-0-1", "demo-subtitle"])
        XCTAssertNil(app.playingFile, "Deleting the currently playing file must stop playback")
        XCTAssertTrue(movie.missing)
        XCTAssertTrue(subtitle.missing)

        let listed = try await app.drive.list(parentID: "demo-movies")
        XCTAssertFalse(listed.files.contains { $0.id == "demo-0-1" || $0.id == "demo-subtitle" })

        // Rescanning must not resurrect trashed demo items.
        let root = try XCTUnwrap(context.fetch(FetchDescriptor<LibraryRoot>()).first { $0.folderID == "root" })
        app.scan(root, context: context)
        try await waitUntil { app.scanningRoots.isEmpty }
        XCTAssertTrue(movie.missing)
        XCTAssertTrue(subtitle.missing)
    }

    func testOptimisticDemoDeletionHidesImmediatelyGuardsInFlightResurrectionAndTrashesInBackground() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        app.addRoot(id: "root", name: "演示文件", context: context)
        try await waitUntil { app.scanningRoots.isEmpty }

        let allFiles = try context.fetch(FetchDescriptor<IndexedFile>())
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        let seriesFiles = allFiles.filter { $0.fileID.hasPrefix("demo-4-") }
        XCTAssertEqual(seriesFiles.count, 3)
        let entry = try XCTUnwrap(LibraryEntry.group(files: seriesFiles, items: items, defaults: app.preferences).first)
        let plan = deletionPlan(entry, allFiles: allFiles, app: app)

        app.playingFile = seriesFiles.first
        let bgTask = app.deleteOptimistically(plan, context: context)

        // Immediately hidden synchronously before remote Drive trash finishes.
        XCTAssertNil(app.playingFile)
        XCTAssertTrue(seriesFiles.allSatisfy(\.missing))
        XCTAssertEqual(app.inFlightDeletedFileIDs(for: DemoLibrary.account), Set(seriesFiles.map(\.fileID)))

        await bgTask.value
        XCTAssertTrue(app.inFlightDeletions.isEmpty)
        XCTAssertTrue(seriesFiles.allSatisfy(\.missing))
        let listed = try await app.drive.list(parentID: "demo-series")
        for file in seriesFiles {
            XCTAssertFalse(listed.files.contains { $0.id == file.fileID })
        }
    }

    func testDemoSyncExcludesMissingFiles() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let files = try context.fetch(FetchDescriptor<IndexedFile>())
        let active = try XCTUnwrap(files.first { $0.fileID == "demo-0-1" })
        let deleted = try XCTUnwrap(files.first { $0.fileID == "demo-1-1" })
        active.isFavorite = true; active.stateUpdatedAt = .now
        deleted.isFavorite = true; deleted.stateUpdatedAt = .now; deleted.missing = true; deleted.rootIDs = []
        try context.save()

        app.sync.now(context: context)
        try await waitUntil { app.sync.lastSynced != nil && !app.sync.syncing }
        let services = try XCTUnwrap(app.demoServices)
        let remote = DriveAppDataStore(tokens: DemoAccessTokens(), session: services.session)
        let loaded = try await remote.load()
        let snapshot = try XCTUnwrap(loaded)
        XCTAssertEqual(snapshot.watch[active.fileID]?.isFavorite, true)
        XCTAssertNil(snapshot.watch[deleted.fileID], "Missing/deleted files must not be uploaded in watch state sync")
    }

    func testCrossBranchIntegrationMediaInvalidationSharedDirectoryCacheAndOfflineStatus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = OfflineMediaCache(directory: directory)
        let app = AppModel(demo: true, offlineCache: cache)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext

        // 1. GoogleAuthService.client(for:) shares the exact AppModel.drive.directoryCache instance.
        let perAccountClient = app.auth.client(for: DemoLibrary.account)
        let primaryCache = await app.drive.directoryCache
        let sharedCache = await perAccountClient.directoryCache
        XCTAssertTrue(primaryCache === sharedCache)

        // 2. Optimistic library deletion invalidates MediaDataSource RAM + StreamDiskCache segments.
        app.addRoot(id: "root", name: "演示文件", context: context)
        try await waitUntil { app.scanningRoots.isEmpty }
        let allFiles = try context.fetch(FetchDescriptor<IndexedFile>())
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        let movie = try XCTUnwrap(allFiles.first { $0.fileID == "demo-0-1" })
        let driveFile = try XCTUnwrap(movie.driveFile)
        _ = try await app.mediaSource.read(account: DemoLibrary.account, file: driveFile, range: ByteRange(lower: 0, upper: 1023))
        let cachedBefore = await app.mediaSource.isCached(account: DemoLibrary.account, file: driveFile, offset: 0, length: 1024)
        XCTAssertTrue(cachedBefore)

        // Also cache offline and verify OfflineDownloadModel.refresh uses OfflineMediaCache.status cleanly.
        app.offlineDownloads.start(account: DemoLibrary.account, file: driveFile, drive: app.driveClient(for: DemoLibrary.account))
        try await waitUntil { !app.offlineDownloads.status(account: DemoLibrary.account, file: driveFile).running }
        await app.offlineDownloads.refresh(account: DemoLibrary.account, file: driveFile)
        XCTAssertTrue(app.offlineDownloads.status(account: DemoLibrary.account, file: driveFile).complete)
        XCTAssertEqual(app.offlineDownloads.status(account: DemoLibrary.account, file: driveFile).bytes, driveFile.byteCount)

        let entry = try XCTUnwrap(LibraryEntry.group(files: [movie], items: items, defaults: app.preferences).first)
        let plan = deletionPlan(entry, allFiles: allFiles, app: app)
        let bgTask = app.deleteOptimistically(plan, context: context)
        await bgTask.value

        let cachedAfter = await app.mediaSource.isCached(account: DemoLibrary.account, file: driveFile, offset: 0, length: 1024)
        XCTAssertFalse(cachedAfter, "Deleting a library item must invalidate its MediaDataSource RAM & StreamDiskCache segments")
        let offlineAfter = await cache.contains(account: DemoLibrary.account, file: driveFile)
        XCTAssertFalse(offlineAfter)
    }

    #if os(macOS)
    func testMacOSLocalPlaybackURLReleasesSecurityScopedAccessOnReplaceAndClear() throws {
        let app = AppModel(demo: true)
        var started: [URL] = []
        var stopped: [URL] = []
        app.startSecurityScopedAccess = { url in started.append(url); return true }
        app.stopSecurityScopedAccess = { url in stopped.append(url) }

        let first = URL(fileURLWithPath: "/tmp/first.mp4")
        let second = URL(fileURLWithPath: "/tmp/second.mp4")

        try app.openLocalPlayback(first)
        XCTAssertEqual(app.localPlaybackURL, first)
        XCTAssertEqual(started, [first])
        XCTAssertTrue(stopped.isEmpty)

        // Re-opening the same URL must not leak a duplicate access count.
        try app.openLocalPlayback(first)
        XCTAssertEqual(started, [first])
        XCTAssertTrue(stopped.isEmpty)

        // Replacing with a new URL must release the previous URL.
        try app.openLocalPlayback(second)
        XCTAssertEqual(app.localPlaybackURL, second)
        XCTAssertEqual(started, [first, second])
        XCTAssertEqual(stopped, [first])

        // Clearing localPlaybackURL must release the active URL.
        app.localPlaybackURL = nil
        XCTAssertEqual(stopped, [first, second])
    }
    #endif

    #if os(iOS)
    func testAllDemoTabsFitPhoneAndIPad() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let output = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("TestSnapshots/review-demo")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for size in [CGSize(width: 393, height: 852), CGSize(width: 1024, height: 768)] {
            for tab in 0...3 {
                app.tab = tab
                let host = UIHostingController(rootView: ContentView().environmentObject(app).modelContainer(container)
                    .defaultAppStorage(try XCTUnwrap(app.demoServices).defaults))
                window.rootViewController = host; window.frame = CGRect(origin: .zero, size: size)
                window.makeKeyAndVisible(); host.view.frame = window.bounds
                try await Task.sleep(nanoseconds: 600_000_000)
                let scrolls = descendants(host.view).compactMap { $0 as? UIScrollView }
                for scroll in scrolls where scroll.contentSize.height > scroll.bounds.height {
                    XCTAssertLessThanOrEqual(scroll.contentSize.width, size.width + 1)
                }
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let name = "demo-\(Int(size.width))-tab-\(tab)"
                let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
                try image.pngData()?.write(to: output.appendingPathComponent(name + ".png"))
            }
        }
    }
    private func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
    #endif

    func testFinishedCloudDownloadReachesRecentlyAddedWithoutVisitingTheDownloadsTab() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let downloads = app.cloudDownloads
        let job = try await downloads.submit(kind: "magnet", source: "magnet:?xt=urn:btih:" + String(repeating: "5", count: 40) + "&dn=新片上线.2026.1080p")
        /// Whether the download's video is in the entry that leads 最近添加.
        func leadsRecentlyAdded() -> Bool {
            let files = ((try? context.fetch(FetchDescriptor<IndexedFile>())) ?? []).filter { !$0.isSubtitle && !$0.missing }
            let newest = LibraryEntry.group(files: files, items: [], defaults: app.preferences).first
            return newest?.files.contains { $0.fileID == "demo-job-" + job.id } == true
        }

        // Still downloading: nothing to index, and no scan is started.
        app.indexFinishedDownloads(context: context)
        XCTAssertTrue(app.scanningRoots.isEmpty)
        XCTAssertFalse(leadsRecentlyAdded())

        // The server finishes the task while the app is elsewhere; launching or returning to the app
        // then polls once and indexes what finished.
        for _ in 0..<16 { await downloads.refresh() }
        XCTAssertEqual(downloads.jobs.first?.state, "uploaded")
        XCTAssertFalse(leadsRecentlyAdded())
        app.monitorCloudDownloads(context: context)
        try await waitUntil { leadsRecentlyAdded() }
        try await waitUntil { app.scanningRoots.isEmpty }
        let root = try XCTUnwrap(context.fetch(FetchDescriptor<LibraryRoot>()).first { $0.folderID == "demo-downloads" })
        let scanned = try XCTUnwrap(root.lastScannedAt)

        // Indexed once: later polls of the same finished task leave the folder alone.
        await downloads.refresh()
        app.indexFinishedDownloads(context: context)
        XCTAssertTrue(app.scanningRoots.isEmpty)
        XCTAssertEqual(root.lastScannedAt, scanned)
    }

    func testTaskFinishingDuringAScanOfTheDownloadFolderIsIndexedByTheNextPoll() async throws {
        let app = AppModel(demo: true)
        let container = try DemoLibrary.container()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let downloads = app.cloudDownloads
        let job = try await downloads.submit(kind: "magnet", source: "magnet:?xt=urn:btih:" + String(repeating: "6", count: 40) + "&dn=扫描中完成.2026.1080p")
        func leadsRecentlyAdded() -> Bool {
            let files = ((try? context.fetch(FetchDescriptor<IndexedFile>())) ?? []).filter { !$0.isSubtitle && !$0.missing }
            return LibraryEntry.group(files: files, items: [], defaults: app.preferences).first?.files.contains { $0.fileID == "demo-job-" + job.id } == true
        }
        func recorded() -> Bool {
            (app.preferences.stringArray(forKey: "cloudDownload.indexedJobs." + DemoLibrary.account) ?? []).contains(job.id)
        }
        for _ in 0..<12 { await downloads.refresh() }
        XCTAssertEqual(downloads.jobs.first { $0.id == job.id }?.state, "uploading")

        // The download folder is being scanned when the server reports the task finished.
        app.addRoot(id: "demo-downloads", name: "DriveCinema 下载", context: context, quiet: true)
        XCTAssertFalse(app.scanningRoots.isEmpty)
        await downloads.refresh()
        XCTAssertEqual(downloads.jobs.first { $0.id == job.id }?.state, "uploaded")
        app.indexFinishedDownloads(context: context)
        try await waitUntil { app.scanningRoots.isEmpty }

        // A scan that started before the task finished cannot vouch for it: the next poll scans again
        // rather than waiting for a relaunch.
        app.monitorCloudDownloads(context: context)
        try await waitUntil { recorded() && leadsRecentlyAdded() && app.scanningRoots.isEmpty }
    }

    private func deletionPlan(_ entry: LibraryEntry, allFiles: [IndexedFile], app: AppModel) -> LibraryDeletionPlan {
        LibraryDeletionPlan(entry: entry, allFiles: allFiles, downloads: app.cloudDownloads, submittedHashes: [])
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(predicate())
    }
}

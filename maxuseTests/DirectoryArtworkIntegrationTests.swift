import XCTest
import UIKit
import SwiftUI
import SwiftData
@testable import maxuse

@MainActor final class DirectoryArtworkIntegrationTests: XCTestCase {
    private func drive() -> DriveClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkFixtureProtocol.self]
        return DriveClient(tokens: ArtworkFixtureTokens(), session: URLSession(configuration: configuration))
    }

    func testFolderCollectionAndSupplementsReplaceOldCardsWithoutLosingWatchHistory() throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let root = LibraryRoot(accountID: "fixture", folderID: "root", name: "我的云端硬盘")
        context.insert(root)
        let folders = [DriveFile(id: "clips", name: "收藏合集", mimeType: "application/vnd.google-apps.folder", parents: ["root"]),
                       DriveFile(id: "movie", name: "Kill Bill (2003)", mimeType: "application/vnd.google-apps.folder", parents: ["root"]),
                       DriveFile(id: "extras", name: "Featurettes", mimeType: "application/vnd.google-apps.folder", parents: ["movie"])]
        let videos = [DriveFile(id: "clip1", name: "P1020251115A.mkv", mimeType: "video/mkv", parents: ["clips"]),
                      DriveFile(id: "clip2", name: "P1120251115B.mkv", mimeType: "video/mkv", parents: ["clips"]),
                      DriveFile(id: "main", name: "Kill Bill (2003).mkv", mimeType: "video/mkv", parents: ["movie"]),
                      DriveFile(id: "making", name: "The Making of Kill Bill.mkv", mimeType: "video/mkv", parents: ["extras"])]
        let old = try IndexedFile(accountID: "fixture", file: videos[0], rootID: "root")
        old.position = 40; old.duration = 100; context.insert(old); try context.save()
        try LibraryIndexer(drive: drive()).apply(.init(files: videos, artwork: [], folders: folders), root: root, context: context)
        let files = try context.fetch(FetchDescriptor<IndexedFile>())
        let entries = LibraryEntry.group(files: files, items: [])
        XCTAssertEqual(files.count, 4, "Supplements remain available from Files")
        XCTAssertEqual(entries.count, 2)
        let collection = try XCTUnwrap(entries.first(where: \.isCollection))
        XCTAssertEqual(collection.title, "收藏合集"); XCTAssertEqual(collection.files.count, 2)
        XCTAssertEqual(old.position, 40)
        XCTAssertFalse(entries.contains { $0.files.contains { $0.fileID == "making" } })
    }

    func testUnmatchedPosterAttemptSurvivesSavingAndInvalidatesWhenFilenameChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = ModelConfiguration(url: directory.appendingPathComponent("library.store"))
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self, configurations: configuration)
        let file = DriveFile(id: "unmatched", name: "Unknown.2020.mkv", mimeType: "video/mkv", size: "100")
        let indexed = try IndexedFile(accountID: "fixture", file: file, rootID: "root")
        container.mainContext.insert(indexed)
        let entry = try XCTUnwrap(LibraryEntry.group(files: [indexed], items: []).first)
        XCTAssertFalse(entry.hasAttemptedPosterMatch)
        indexed.posterAttemptSignature = entry.posterSignature
        indexed.position = 25; indexed.duration = 100
        try container.mainContext.save()
        let reloaded = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self, configurations: configuration)
        let stored = try XCTUnwrap(reloaded.mainContext.fetch(FetchDescriptor<IndexedFile>()).first)
        XCTAssertTrue(try XCTUnwrap(LibraryEntry.group(files: [stored], items: []).first).hasAttemptedPosterMatch)
        let renamed = DriveFile(id: "unmatched", name: "Corrected.2020.mkv", mimeType: "video/mkv", size: "100")
        try stored.update(renamed, rootID: "root")
        XCTAssertFalse(try XCTUnwrap(LibraryEntry.group(files: [stored], items: []).first).hasAttemptedPosterMatch)
        XCTAssertEqual(stored.position, 25)
    }

    func testPrivateDriveImageIsDownsampledCachedAndIsolatedByAccountAndVersion() async throws {
        let bytes = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2000, height: 1000)).image { context in
            UIColor.orange.setFill(); context.fill(CGRect(x: 0, y: 0, width: 2000, height: 1000))
        }.pngData())
        var calls = 0
        ArtworkFixtureProtocol.install { request in
            calls += 1
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer artwork-fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-\(bytes.count - 1)")
            XCTAssertEqual(request.url?.path, "/drive/v3/files/poster")
            return (206, ["Content-Range": "bytes 0-\(bytes.count - 1)/\(bytes.count)"], bytes)
        }
        let loader = DriveArtworkLoader(drive: drive())
        var file = DriveFile(id: "poster", name: "poster.png", mimeType: "image/png", size: String(bytes.count), modifiedTime: "one")
        let image = try await loader.image(file: file, account: "first")
        XCTAssertLessThanOrEqual(try XCTUnwrap(image.cgImage).width, 1600)
        XCTAssertGreaterThan(try XCTUnwrap(image.cgImage).width, 0)
        _ = try await loader.image(file: file, account: "first")
        XCTAssertEqual(calls, 1)
        _ = try await loader.image(file: file, account: "second")
        XCTAssertEqual(calls, 2)
        file.modifiedTime = "two"
        _ = try await loader.image(file: file, account: "first")
        XCTAssertEqual(calls, 3)
        loader.clear()
        _ = try await loader.image(file: file, account: "first")
        XCTAssertEqual(calls, 4)
    }

    func testDiskPostersSurviveLoaderRecreationWithoutNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 32, height: 48)).image { context in
            UIColor.orange.setFill(); context.fill(CGRect(x: 0, y: 0, width: 32, height: 48))
        }.pngData())
        var requests = 0
        ArtworkFixtureProtocol.install { _ in
            requests += 1
            return (206, ["Content-Range": "bytes 0-\(bytes.count - 1)/\(bytes.count)"], bytes)
        }
        let file = DriveFile(id: "disk-poster", name: "poster.png", mimeType: "image/png", size: String(bytes.count))
        let first = DriveArtworkLoader(drive: drive(), directory: directory)
        _ = try await first.image(file: file, account: "fixture")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkFixtureProtocol.self]
        let remote = DriveArtworkLoader(drive: drive(), directory: directory, session: URLSession(configuration: configuration))
        let url = URL(string: "https://artwork.invalid/poster.png")!
        _ = try await remote.image(url: url)
        XCTAssertEqual(requests, 2)
        ArtworkFixtureProtocol.install { _ in XCTFail("Reopened image must work offline"); return (500, [:], Data()) }
        let reopened = DriveArtworkLoader(drive: drive(), directory: directory, session: URLSession(configuration: configuration))
        _ = try await reopened.image(file: file, account: "fixture")
        _ = try await reopened.image(url: url)
        await reopened.clear().value
        let usage = await reopened.disk.usage(); XCTAssertEqual(usage, 0)
    }

    func testCancellingOneReaderKeepsTheSharedPosterRequest() async throws {
        let bytes = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { context in
            UIColor.orange.setFill(); context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }.pngData())
        var requests = 0
        let started = expectation(description: "Image request started")
        ArtworkFixtureProtocol.install(delay: 0.3) { _ in
            requests += 1; started.fulfill(); return (200, [:], bytes)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkFixtureProtocol.self]
        let loader = DriveArtworkLoader(drive: drive(), session: URLSession(configuration: configuration))
        let url = URL(string: "https://artwork.invalid/shared.png")!
        let first = Task { try await loader.image(url: url) }
        await fulfillment(of: [started], timeout: 2)
        let second = Task { try await loader.image(url: url) }
        try await Task.sleep(nanoseconds: 30_000_000)
        first.cancel()
        do { _ = try await first.value; XCTFail("Cancelled reader must not receive a result") }
        catch { XCTAssertTrue(error is CancellationError) }
        _ = try await second.value
        XCTAssertEqual(requests, 1, "The remaining reader must retain the same request")
    }

    func testPosterFailureShowsVideoFrameAndKeepsTheTitle() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "first-frame", withExtension: "mp4"))
        let bytes = try Data(contentsOf: fixture)
        ArtworkFixtureProtocol.install { request in
            if request.url?.host == "image.tmdb.org" { return (404, [:], Data()) }
            return (206, ["Content-Range": "bytes 0-\(bytes.count - 1)/\(bytes.count)"], bytes)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkFixtureProtocol.self]
        let loader = DriveArtworkLoader(drive: drive(), session: URLSession(configuration: configuration))
        let app = AppModel(artwork: loader)
        app.auth.signInForPreview(accountID: "fixture", name: "Fixture")
        let indexed = try IndexedFile(accountID: "fixture", file: DriveFile(id: "ui-frame", name: "Video.mp4", mimeType: "video/mp4", size: String(bytes.count)), rootID: "root")
        let metadata = MediaMetadata(id: 1, kind: .movie, title: "失败海报仍保留片名", overview: "", year: "2026", posterPath: "/missing-poster.jpg", genres: [], cast: [], fetchedAt: .now)
        let entry = LibraryEntry(id: indexed.key, files: [indexed], metadata: metadata)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: PosterCard(entry: entry).frame(width: 160, height: 240)
            .environmentObject(app).preferredColorScheme(.dark))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; loader.clear() }
        try await Task.sleep(nanoseconds: 700_000_000)
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
        let pixels = try XCTUnwrap(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Crop the top half of the centered card, away from the title and scrim.
        let scale = image.scale
        let crop = try XCTUnwrap(pixels.cropping(to: CGRect(x: (host.view.bounds.midX - 40) * scale, y: (host.view.bounds.midY - 80) * scale, width: 80 * scale, height: 40 * scale)))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(pixel[0], 200); XCTAssertLessThan(pixel[2], 50)
        let titleCrop = try XCTUnwrap(pixels.cropping(to: CGRect(x: (host.view.bounds.midX - 80) * scale,
            y: (host.view.bounds.midY + 40) * scale, width: 160 * scale, height: 80 * scale)))
        let width = titleCrop.width, height = titleCrop.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let titleContext = try XCTUnwrap(CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        titleContext.draw(titleCrop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let whitePixels = stride(from: 0, to: rgba.count, by: 4).filter { rgba[$0] > 220 && rgba[$0 + 1] > 220 && rgba[$0 + 2] > 220 }.count
        XCTAssertGreaterThan(whitePixels, 30, "A red video frame must include visible white title text after the poster URL fails")
        let attachment = XCTAttachment(image: image); attachment.name = "first-frame-poster-with-title"; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testOversizedOrInvalidArtworkDoesNotBecomeAnImage() async throws {
        let loader = DriveArtworkLoader(drive: drive())
        ArtworkFixtureProtocol.install { _ in XCTFail("Oversized art must not download"); return (500, [:], Data()) }
        let oversized = DriveFile(id: "big", name: "poster.jpg", mimeType: "image/jpeg", size: String(8 * 1024 * 1024 + 1))
        do { _ = try await loader.image(file: oversized, account: "test"); XCTFail("Expected size rejection") }
        catch { XCTAssertTrue(error.localizedDescription.contains("8 MiB")) }
        let corrupt = Data("this is not an image".utf8)
        ArtworkFixtureProtocol.install { _ in
            (206, ["Content-Range": "bytes 0-\(corrupt.count - 1)/\(corrupt.count)"], corrupt)
        }
        let file = DriveFile(id: "invalid", name: "poster.png", mimeType: "image/png", size: String(corrupt.count))
        do { _ = try await loader.image(file: file, account: "test"); XCTFail("Expected decode rejection") }
        catch { XCTAssertEqual(error.localizedDescription, CinemaError.invalidResponse.localizedDescription) }
    }

    func testScanSavesAndRefreshesArtworkWithoutIndexingImagesOrChangingLockedMetadata() throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let root = LibraryRoot(accountID: "fixture", folderID: "movie-dir", name: "Movie")
        context.insert(root)
        let video = DriveFile(id: "movie", name: "Movie.2020.mkv", mimeType: "video/mkv", size: "100", parents: ["movie-dir"])
        var poster = DriveFile(id: "poster", name: "poster.jpg", mimeType: "image/jpeg", size: "100", modifiedTime: "one", parents: ["movie-dir"])
        let indexer = LibraryIndexer(drive: drive())
        try indexer.apply(.init(files: [video], artwork: [poster], folders: []), root: root, context: context)
        let item = try XCTUnwrap(context.fetch(FetchDescriptor<IndexedFile>()).first)
        item.metadataKey = "fixture:movie:10"; item.matchLocked = true; item.position = 40; item.duration = 100
        try context.save()
        poster.modifiedTime = "two"
        try indexer.apply(.init(files: [video], artwork: [poster], folders: []), root: root, context: context)
        let fetched = try context.fetch(FetchDescriptor<IndexedFile>())
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched[0].localArtwork?.poster?.modifiedTime, "two")
        XCTAssertEqual(fetched[0].metadataKey, "fixture:movie:10")
        XCTAssertTrue(fetched[0].matchLocked)
        XCTAssertEqual(fetched[0].position, 40)
        try indexer.apply(.init(files: [video], artwork: [], folders: []), root: root, context: context)
        XCTAssertNil(item.localArtwork)
        XCTAssertFalse(item.missing)
        XCTAssertEqual(item.metadataKey, "fixture:movie:10")
    }

    func testSubsequentDownloadedEpisodesAutomaticallyMergeIntoExistingSeriesEntry() throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let root = LibraryRoot(accountID: "fixture", folderID: "downloads", name: "DriveCinema 下载")
        context.insert(root)
        let metadata = MediaMetadata(id: 93405, kind: .tv, title: "庆余年", overview: "剧集简介", year: "2019",
                                     posterPath: "/poster.jpg", backdropPath: nil, logoPath: nil, runtime: 45,
                                     genres: ["剧情"], rating: 8.2, certification: nil, cast: [], trailer: nil, fetchedAt: .now)
        let mediaItem = try MediaItem(accountID: "fixture", metadata: metadata)
        context.insert(mediaItem)

        let ep1Folder = DriveFile(id: "ep1-dir", name: "庆余年2.第01集.4K", mimeType: "application/vnd.google-apps.folder", parents: ["downloads"])
        let ep1 = DriveFile(id: "ep1", name: "庆余年2.第01集.4K.mp4", mimeType: "video/mp4", size: "100", parents: ["ep1-dir"])
        let indexer = LibraryIndexer(drive: drive())
        try indexer.apply(.init(files: [ep1], artwork: [], folders: [ep1Folder]), root: root, context: context)
        let firstIndexed = try XCTUnwrap(context.fetch(FetchDescriptor<IndexedFile>()).first)
        firstIndexed.metadataKey = mediaItem.key
        firstIndexed.matchLocked = true
        try context.save()

        // Later, Episode 2 and Episode 3 are downloaded in separate magnet folders with different naming conventions.
        let ep2Folder = DriveFile(id: "ep2-dir", name: "庆余年.第二季.第02集.2160p", mimeType: "application/vnd.google-apps.folder", parents: ["downloads"])
        let ep2 = DriveFile(id: "ep2", name: "庆余年.第二季.第02集.2160p.mp4", mimeType: "video/mp4", size: "110", parents: ["ep2-dir"])
        let ep3Folder = DriveFile(id: "ep3-dir", name: "庆余年.2024.S02E03.2160p", mimeType: "application/vnd.google-apps.folder", parents: ["downloads"])
        let ep3 = DriveFile(id: "ep3", name: "03.mp4", mimeType: "video/mp4", size: "120", parents: ["ep3-dir"])
        try indexer.apply(.init(files: [ep1, ep2, ep3], artwork: [], folders: [ep1Folder, ep2Folder, ep3Folder]), root: root, context: context)

        let files = try context.fetch(FetchDescriptor<IndexedFile>())
        let items = try context.fetch(FetchDescriptor<MediaItem>())
        let entries = LibraryEntry.group(files: files, items: items)
        XCTAssertEqual(entries.count, 1, "All episodes of the updating series must merge into one LibraryEntry")
        let series = try XCTUnwrap(entries.first)
        XCTAssertEqual(series.title, "庆余年")
        XCTAssertEqual(series.files.map(\.episode), [1, 2, 3])
        XCTAssertTrue(series.files.allSatisfy { $0.metadataKey == mediaItem.key && $0.season == 2 })
    }

    func testParentFolderPersistsAcrossRefreshParsedMetadataAndEnsureLibrary() throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let root = LibraryRoot(accountID: "fixture", folderID: "downloads", name: "DriveCinema 下载")
        root.lastScannedAt = .now
        context.insert(root)

        let ep1Folder = DriveFile(id: "dir-1", name: "庆余年.2024.S02E03.2160p", mimeType: "application/vnd.google-apps.folder", parents: ["downloads"])
        let ep1 = DriveFile(id: "file-1", name: "03.mp4", mimeType: "video/mp4", size: "120", parents: ["dir-1"])
        let ep2Folder = DriveFile(id: "dir-2", name: "The.Last.of.Us.S02E02.1080p", mimeType: "application/vnd.google-apps.folder", parents: ["downloads"])
        let ep2 = DriveFile(id: "file-2", name: "S02E02.mkv", mimeType: "video/mkv", size: "130", parents: ["dir-2"])
        let indexer = LibraryIndexer(drive: drive())
        try indexer.apply(.init(files: [ep1, ep2], artwork: [], folders: [ep1Folder, ep2Folder]), root: root, context: context)

        let files = try context.fetch(FetchDescriptor<IndexedFile>())
        let bareNumber = try XCTUnwrap(files.first { $0.fileID == "file-1" })
        let bareMarker = try XCTUnwrap(files.first { $0.fileID == "file-2" })
        XCTAssertEqual(bareNumber.parentFolder, "庆余年.2024.S02E03.2160p")
        XCTAssertEqual(bareNumber.title, "庆余年")
        XCTAssertEqual(bareNumber.season, 2)
        XCTAssertEqual(bareNumber.episode, 3)
        XCTAssertEqual(bareMarker.parentFolder, "The.Last.of.Us.S02E02.1080p")
        XCTAssertEqual(bareMarker.title, "The Last of Us")
        XCTAssertEqual(bareMarker.season, 2)
        XCTAssertEqual(bareMarker.episode, 2)

        // Calling refreshParsedMetadata() with default parentFolder: nil must preserve parent-folder metadata.
        XCTAssertFalse(bareNumber.refreshParsedMetadata())
        XCTAssertFalse(bareMarker.refreshParsedMetadata())
        XCTAssertEqual(bareNumber.title, "庆余年")
        XCTAssertEqual(bareNumber.season, 2)
        XCTAssertEqual(bareNumber.episode, 3)
        XCTAssertEqual(bareMarker.title, "The Last of Us")

        // Updating without parentFolder (e.g. DriveBrowserView/shared import) preserves parentFolder when parents match.
        try bareNumber.update(ep1, rootID: "shared-links")
        XCTAssertEqual(bareNumber.parentFolder, "庆余年.2024.S02E03.2160p")
        XCTAssertEqual(bareNumber.title, "庆余年")
        XCTAssertEqual(bareNumber.season, 2)
        XCTAssertEqual(bareNumber.episode, 3)

        // Pre-migration legacy row (parentFolder == nil) with bare episode stem is also not wiped.
        bareNumber.parentFolder = nil
        XCTAssertFalse(bareNumber.refreshParsedMetadata())
        XCTAssertEqual(bareNumber.title, "庆余年")
        XCTAssertEqual(bareNumber.season, 2)
        XCTAssertEqual(bareNumber.episode, 3)
    }

    func testReconcileSeriesMetadataSkipsMoviesAndSupplementsOnAliasBranchAndUsesCustomDefaults() throws {
        let suiteName = "DriveCinema.test.reconcile." + UUID().uuidString
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }

        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let metadata = MediaMetadata(id: 93405, kind: .tv, title: "庆余年", overview: "", year: "2019",
                                     posterPath: nil, backdropPath: nil, logoPath: nil, runtime: 45,
                                     genres: [], rating: nil, certification: nil, cast: [], trailer: nil, fetchedAt: .now)
        let item = try MediaItem(accountID: "fixture", metadata: metadata)
        context.insert(item)

        EpisodeSeriesAliasStore.record(aliases: ["Joy of Life"], targetKey: item.key, account: "fixture", defaults: suite)

        let episode = try IndexedFile(accountID: "fixture", file: DriveFile(id: "ep", name: "Joy.of.Life.S01E01.mkv", mimeType: "video/mkv"), rootID: "root")
        let movie = try IndexedFile(accountID: "fixture", file: DriveFile(id: "mov", name: "Joy.of.Life.2024.mkv", mimeType: "video/mkv"), rootID: "root")
        let supplement = try IndexedFile(accountID: "fixture", file: DriveFile(id: "sup", name: "Joy.of.Life.S01E01.Trailer.mkv", mimeType: "video/mkv"), rootID: "root")
        supplement.encodedLibraryPlacement = try JSONEncoder().encode(LibraryPlacement(isSupplement: true))
        context.insert(episode); context.insert(movie); context.insert(supplement)
        try context.save()

        // Using .standard must not read aliases stored in the isolated suite.
        XCTAssertFalse(try LibraryIndexer.reconcileSeriesMetadata(account: "fixture", context: context, defaults: .standard))
        XCTAssertNil(episode.metadataKey)

        // Using the isolated suite matches only the real episode, never the movie or supplement.
        XCTAssertTrue(try LibraryIndexer.reconcileSeriesMetadata(account: "fixture", context: context, defaults: suite))
        XCTAssertEqual(episode.metadataKey, item.key)
        XCTAssertNil(movie.metadataKey, "A non-episode movie must never inherit a TV series alias")
        XCTAssertNil(supplement.metadataKey, "A supplement must never inherit a TV series alias")

        // LibraryEntry.group honors the supplied defaults suite.
        let unlinked = try IndexedFile(accountID: "fixture", file: DriveFile(id: "ep2", name: "Joy.of.Life.S01E02.mkv", mimeType: "video/mkv"), rootID: "root")
        let groupedWithSuite = LibraryEntry.group(files: [episode, unlinked], items: [item], defaults: suite)
        XCTAssertEqual(groupedWithSuite.count, 1)
    }

    func testMediaDetailMatchingSubtitlesToggleWatchedAndPartialDismiss() throws {
        let up = try IndexedFile(accountID: "acc", file: DriveFile(id: "v1", name: "Up.mkv", mimeType: "video/mkv", parents: ["movies"]), rootID: "root")
        let upgrade = try IndexedFile(accountID: "acc", file: DriveFile(id: "v2", name: "Upgrade.mkv", mimeType: "video/mkv", parents: ["movies"]), rootID: "root")
        let upSub = try IndexedFile(accountID: "acc", file: DriveFile(id: "s1", name: "Up.srt", mimeType: "application/x-subrip", parents: ["movies"]), rootID: "root")
        let upZhSub = try IndexedFile(accountID: "acc", file: DriveFile(id: "s2", name: "Up.zh.srt", mimeType: "application/x-subrip", parents: ["movies"]), rootID: "root")
        let upgradeSub = try IndexedFile(accountID: "acc", file: DriveFile(id: "s3", name: "Upgrade.srt", mimeType: "application/x-subrip", parents: ["movies"]), rootID: "root")
        let missingSub = try IndexedFile(accountID: "acc", file: DriveFile(id: "s4", name: "Up.en.srt", mimeType: "application/x-subrip", parents: ["movies"]), rootID: "root")
        missingSub.missing = true
        let otherFolderSub = try IndexedFile(accountID: "acc", file: DriveFile(id: "s5", name: "Up.srt", mimeType: "application/x-subrip", parents: ["other"]), rootID: "root")

        let matched = MediaDetailView.matchingSubtitles(for: [up], in: [up, upgrade, upSub, upZhSub, upgradeSub, missingSub, otherFolderSub], accountID: "acc")
        XCTAssertEqual(Set(matched.map(\.fileID)), ["s1", "s2"])

        // Toggling watched -> unwatched must reset position to 0 so playback doesn't resume at EOF.
        up.duration = 100
        up.position = 98
        XCTAssertTrue(up.watched)
        let becomingWatched = MediaDetailView.toggleWatched(up)
        XCTAssertFalse(becomingWatched)
        XCTAssertEqual(up.watchedOverride, 0)
        XCTAssertEqual(up.position, 0)
        XCTAssertFalse(up.watched)

        // Only dismiss MediaDetailView when all videos in the entry were removed.
        XCTAssertFalse(MediaDetailView.shouldDismissAfterDeletion(entryFiles: [up, upgrade], removed: [up]))
        XCTAssertTrue(MediaDetailView.shouldDismissAfterDeletion(entryFiles: [up, upgrade], removed: [up, upgrade]))

        // Re-opening a missing file via update() clears missing flag.
        up.missing = true
        up.rootIDs = []
        try up.update(try XCTUnwrap(up.driveFile), rootID: "movies")
        XCTAssertFalse(up.missing)
        XCTAssertTrue(up.rootIDs.contains("movies"))
    }

    func testIndexerExcludesInFlightDeletedFilesFromResurrection() throws {
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let root = LibraryRoot(accountID: "fixture", folderID: "root", name: "我的云端硬盘")
        context.insert(root)
        let video = DriveFile(id: "deleting-1", name: "Deleting.2026.mkv", mimeType: "video/mkv", size: "100", parents: ["root"])
        let kept = DriveFile(id: "kept-1", name: "Kept.2026.mkv", mimeType: "video/mkv", size: "100", parents: ["root"])
        let indexer = LibraryIndexer(drive: drive())
        try indexer.apply(.init(files: [video, kept], artwork: [], folders: []), root: root, context: context)

        let existing = try XCTUnwrap(context.fetch(FetchDescriptor<IndexedFile>()).first { $0.fileID == "deleting-1" })
        existing.missing = true
        existing.rootIDs = []
        try context.save()

        // A concurrent scan that still sees `deleting-1` on Drive must not resurrect it while it is in-flight.
        try indexer.apply(.init(files: [video, kept], artwork: [], folders: []), root: root, context: context, excludingFileIDs: ["deleting-1"])
        XCTAssertTrue(existing.missing)
        XCTAssertTrue(existing.rootIDs.isEmpty)
        let fetchedKept = try XCTUnwrap(context.fetch(FetchDescriptor<IndexedFile>()).first { $0.fileID == "kept-1" })
        XCTAssertFalse(fetchedKept.missing)
    }
}

private struct ArtworkFixtureTokens: AccessTokenProvider {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String { "artwork-fixture" }
}

private final class ArtworkFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var delay: TimeInterval = 0
    private var delivery: DispatchWorkItem?
    private static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    static func install(delay: TimeInterval = 0, _ callback: @escaping (URLRequest) -> (Int, [String: String], Data)) {
        lock.lock(); handler = callback; self.delay = delay; lock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let callback = Self.handler, delay = Self.delay; Self.lock.unlock()
        guard let callback, let url = request.url else { client?.urlProtocol(self, didFailWithError: CinemaError.invalidResponse); return }
        let (status, headers, bytes) = callback(request)
        let delivery = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: bytes)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        self.delivery = delivery
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: delivery)
    }
    override func stopLoading() { delivery?.cancel(); delivery = nil }
}

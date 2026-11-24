import XCTest
@testable import DriveCinemaCore

final class DirectoryArtworkTests: XCTestCase {
    private func file(_ id: String, _ name: String, parent: String = "movies", type: String = "application/octet-stream") -> DriveFile {
        DriveFile(id: id, name: name, mimeType: type, size: "100", parents: [parent])
    }

    func testExactVideoPosterWinsAndFanartIsSeparate() {
        let video = file("video", "Movie.2020.mkv")
        let snapshot = DriveLibrarySnapshot(files: [video], artwork: [
            file("generic", "poster.jpg"), file("exact", "Movie.2020.PNG"), file("fanart", "Movie.2020-fanart.jpg")
        ], folders: [])
        let result = DirectoryArtworkResolver(snapshot: snapshot).resolve(video)
        XCTAssertEqual(result?.poster?.id, "exact")
        XCTAssertEqual(result?.backdrop?.id, "fanart")
    }

    func testMixedMoviesDoNotShareGenericOrArbitraryPoster() {
        let first = file("first", "First.2020.mp4"), second = file("second", "Second.2020.mkv")
        for art in [file("image", "poster.jpg"), file("image", "holiday.jpg")] {
            let resolver = DirectoryArtworkResolver(snapshot: .init(files: [first, second], artwork: [art], folders: []))
            XCTAssertNil(resolver.resolve(first))
            XCTAssertNil(resolver.resolve(second))
        }
        let resolver = DirectoryArtworkResolver(snapshot: .init(files: [first, second], artwork: [file("image", "First.2020.jpg")], folders: []))
        XCTAssertEqual(resolver.resolve(first)?.poster?.id, "image")
        XCTAssertNil(resolver.resolve(second))
    }

    func testSingleTitleVersionsUseFolderCoverAndSingleUnnamedImage() {
        let first = file("a", "Movie.2020.1080p.mp4"), second = file("b", "Movie.2020.2160p.mkv")
        for name in ["poster.jpg", "folder.png", "cover.webp", "selected-cover.jpeg"] {
            let resolver = DirectoryArtworkResolver(snapshot: .init(files: [first, second], artwork: [file("cover", name)], folders: []))
            XCTAssertEqual(resolver.resolve(first)?.poster?.id, "cover")
            XCTAssertEqual(resolver.resolve(second)?.poster?.id, "cover")
        }
        let early = file("early", "Show.2020.S01E01.mkv"), later = file("later", "Show.2025.S02E01.mkv")
        let series = DirectoryArtworkResolver(snapshot: .init(files: [early, later], artwork: [file("poster", "poster.jpg")], folders: []))
        XCTAssertEqual(series.resolve(early)?.poster?.id, "poster")
        XCTAssertEqual(series.resolve(later)?.poster?.id, "poster")
    }

    func testSeriesSeasonFolderInheritsOnlyFromSeriesDirectory() {
        let episode = file("episode", "Show.S02E01.mkv", parent: "season")
        let season = file("season", "Season 2", parent: "series", type: "application/vnd.google-apps.folder")
        let resolver = DirectoryArtworkResolver(snapshot: .init(files: [episode], artwork: [
            file("series-poster", "poster.jpg", parent: "series"), file("series-background", "fanart.jpg", parent: "series"),
            file("unrelated", "poster.jpg", parent: "other")
        ], folders: [season]))
        XCTAssertEqual(resolver.resolve(episode)?.poster?.id, "series-poster")
        XCTAssertEqual(resolver.resolve(episode)?.backdrop?.id, "series-background")
        var ordinary = season
        ordinary = file(ordinary.id, "Unsorted", parent: "series", type: ordinary.mimeType)
        let blocked = DirectoryArtworkResolver(snapshot: .init(files: [episode], artwork: [file("root-art", "poster.jpg", parent: "series")], folders: [ordinary]))
        XCTAssertNil(blocked.resolve(episode))
    }

    func testBackgroundAndLogoAreNeverMistakenForSinglePoster() {
        let video = file("video", "Movie.mkv")
        for name in ["fanart.jpg", "backdrop.jpg", "background.png", "logo.png", "clearlogo.png", "Movie-fanart.jpg", "Movie-logo.png"] {
            let resolver = DirectoryArtworkResolver(snapshot: .init(files: [video], artwork: [file("image", name)], folders: []))
            XCTAssertNil(resolver.resolve(video)?.poster)
        }
    }

    func testScannerCollectsSidecarsAcrossPagesWithoutIndexingThemAsVideos() async throws {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [MockURLProtocol.self]
        let drive = DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
        MockURLProtocol.install { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let q = query.first { $0.name == "q" }!.value!
            if q.contains("'nested'") {
                return (200, [:], Data(#"{"files":[{"id":"show","name":"Show.S01E01.mkv","mimeType":"video/mkv"},{"id":"art","name":"poster.jpg","mimeType":"image/jpeg","size":"100"}]}"#.utf8))
            }
            return (200, [:], Data(#"{"files":[{"id":"nested","name":"Season 1","mimeType":"application/vnd.google-apps.folder"},{"id":"root-art","name":"fanart.jpg","mimeType":"image/jpeg","size":"100"}]}"#.utf8))
        }
        let snapshot = try await DriveLibraryScanner(drive: drive).scanSnapshot(root: "root")
        XCTAssertEqual(snapshot.files.map(\.id), ["show"])
        XCTAssertEqual(Set(snapshot.artwork.map(\.id)), ["art", "root-art"])
        XCTAssertEqual(snapshot.folders.first?.parents, ["root"])
        XCTAssertEqual(snapshot.files.first?.parents, ["nested"])
        let artwork = DirectoryArtworkResolver(snapshot: snapshot).resolve(try XCTUnwrap(snapshot.files.first))
        XCTAssertEqual(artwork?.poster?.id, "art")
        XCTAssertEqual(artwork?.backdrop?.id, "root-art")
    }
}

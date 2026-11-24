import XCTest
import SwiftData
#if os(macOS)
@testable import maxuseMac
#else
@testable import maxuse
#endif

/// A library whose release group keeps counting across seasons ("- 29" is S02E01) must get the
/// real next episode, not an episode it already has under another number or whatever else the
/// index holds for the season.
@MainActor final class EpisodeNumberingTests: XCTestCase {
    private func episode(_ number: Int) throws -> IndexedFile {
        let name = "[LoliHouse] Sousou no Frieren - \(number) [WebRip 1080p HEVC-10bit AAC].mkv"
        let file = try IndexedFile(accountID: DemoLibrary.account, file: DriveFile(id: "frieren-\(number)", name: name, mimeType: "video/x-matroska"), rootID: "r")
        file.watchedOverride = 1
        return file
    }

    private func updates(streams: [(name: String, size: Int64)]) -> (EpisodeUpdateModel, UserDefaults, String) {
        EpisodeFixtureProtocol.streams = streams
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EpisodeFixtureProtocol.self]
        let suite = "EpisodeNumberingTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        return (EpisodeUpdateModel(session: URLSession(configuration: configuration), defaults: defaults, demo: true), defaults, suite)
    }

    func testNextEpisodeFollowsTheCatalogWhenFilesKeepCountingAcrossSeasons() async throws {
        // What the index answers for an episode it lacks: the season's batch and an episode already here.
        let (model, defaults, suite) = updates(streams: [
            ("[SubsPlease] Sousou no Frieren S2 (01-10) (1080p) [Batch]", 60_000_000),
            ("[LoliHouse] Sousou no Frieren - 31 [WebRip 1080p HEVC-10bit AAC].mkv", 50_000_000)
        ])
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = try [29, 30, 31].map(episode)
        let app = AppModel(demo: true)
        let downloads = app.cloudDownloads

        let outcome = await model.queueNextEpisodeOutcome(after: files[2], allFiles: files, items: [], downloads: downloads, force: true)
        guard case .queued(let queued) = outcome else { return XCTFail("expected the batch that holds S02E04, got \(outcome)") }
        XCTAssertEqual([queued.season, queued.episode], [2, 4], "31 is S02E03 after a 28-episode season, so S02E04 is next")
        XCTAssertEqual(queued.packEpisodes, Array(1...10), "a batch is offered as a batch")
        XCTAssertFalse(queued.rawTitle.contains("- 31"), "an episode already in the library is not the next one")

        // With the season lengths known, the files count as their seasonal episodes.
        let series = model.sameSeriesFiles(for: files[2], in: files, items: [])
        func availability(_ season: Int, _ episode: Int) -> EpisodeAvailability {
            model.availability(season: season, episode: episode, seriesFiles: series.files, metadata: series.metadata,
                               account: DemoLibrary.account, downloads: downloads)
        }
        XCTAssertEqual(availability(2, 3), .inLibrary(fileID: "frieren-31", watched: true))
        XCTAssertEqual(availability(2, 1), .inLibrary(fileID: "frieren-29", watched: true))
        guard case .inCloudDownload = availability(2, 4) else { return XCTFail("the queued batch covers S02E04") }
        guard case .inCloudDownload = availability(2, 10) else { return XCTFail("and the rest of its season") }
        XCTAssertEqual(availability(1, 31), .missing, "season 1 ends at 28")

        let again = await model.queueNextEpisodeOutcome(after: files[2], allFiles: files, items: [], downloads: downloads, force: true)
        guard case .alreadyAvailable = again else { return XCTFail("asking again must not queue anything, got \(again)") }
        XCTAssertEqual(downloads.jobs.filter { $0.name.contains("Frieren") }.count, 1)
    }

    func testAnEpisodeThatIsNotOutQueuesNothing() async throws {
        // Past the season finale the index only has the season's own releases.
        let (model, defaults, suite) = updates(streams: [
            ("[SubsPlease] Sousou no Frieren S2 (01-10) (1080p) [Batch]", 60_000_000),
            ("Sousou.No.Frieren.S02.MULTi.1080p.BluRay.x265-KAF", 70_000_000),
            ("[ANi] Sousou no Frieren S02 /  葬送的芙莉蓮 第二季 - 38 [1080P][Baha][WEB-DL][AAC AVC][CHT][MP4]", 40_000_000)
        ])
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = try [36, 37, 38].map(episode)
        let app = AppModel(demo: true)
        let downloads = app.cloudDownloads

        let outcome = await model.queueNextEpisodeOutcome(after: files[2], allFiles: files, items: [], downloads: downloads, force: true)
        guard case .failed(let message) = outcome else { return XCTFail("nothing is S02E11, got \(outcome)") }
        XCTAssertTrue(message.contains("S02E11"), message)
        XCTAssertFalse(downloads.jobs.contains { $0.name.contains("Frieren") })
    }
}

/// TorrentClaw as it answers for Frieren: 28 + 10 episodes, no search torrents, and the given
/// Stremio streams for whatever episode is asked.
private final class EpisodeFixtureProtocol: URLProtocol {
    nonisolated(unsafe) static var streams: [(name: String, size: Int64)] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let body: Any
        if path == "/api/v1/search" {
            body = ["total": 1, "results": [[
                "id": 5802, "imdbId": "tt22248376", "tmdbId": 209867, "contentType": "show", "title": "Frieren Beyond Journeys End",
                "titleOriginal": "葬送のフリーレン", "seasons": [["season": 1, "episodeCount": 28], ["season": 2, "episodeCount": 10]],
                "torrents": [[String: Any]]()]]]
        } else if path.hasPrefix("/api/stremio/stream/series/") {
            body = ["streams": Self.streams.enumerated().map { index, stream in
                ["name": "1080p", "title": "👤 \(30 - index)", "infoHash": String(format: "%040x", index + 1),
                 "behaviorHints": ["filename": stream.name, "videoSize": stream.size]]
            }]
        } else {
            body = ["detail": "unexpected"]
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}

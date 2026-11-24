import XCTest
@testable import DriveCinemaCore

final class TorrentClawTests: XCTestCase {
    private func makeClient() throws -> TorrentClawClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return try TorrentClawClient(baseURL: "https://torrentclaw.com", session: URLSession(configuration: config))
    }

    func testExtractsReleaseGroupQualityCodecAndChinesePreferenceFromAnimeAndTVFilenames() {
        let subsplease = EpisodeReleaseParser.profile(
            from: ["[SubsPlease] Sousou no Frieren - 01 (1080p) [E5A85899].mkv"],
            maxSizeBytes: 4 * 1024 * 1024 * 1024
        )
        XCTAssertEqual(subsplease.releaseGroup, "SubsPlease")
        XCTAssertEqual(subsplease.quality, "1080p")
        XCTAssertEqual(subsplease.seriesTitle, "Sousou no Frieren")
        XCTAssertFalse(subsplease.prefersChinese)

        let ani = EpisodeReleaseParser.profile(
            from: ["[ANi] 葬送的芙莉莲 - 01 [1080P][Baha][WEB-DL][AAC AVC][CHT].mp4"]
        )
        XCTAssertEqual(ani.releaseGroup, "ANi")
        XCTAssertEqual(ani.quality, "1080p")
        XCTAssertEqual(ani.codec, "h264")
        XCTAssertTrue(ani.prefersChinese)

        let scene = EpisodeReleaseParser.profile(
            from: ["Frieren.Beyond.Journeys.End.S01E01.1080p.WEBRip.DDP2.0.x265-Arg0.mkv"]
        )
        XCTAssertEqual(scene.releaseGroup, "Arg0")
        XCTAssertEqual(scene.quality, "1080p")
        XCTAssertEqual(scene.codec, "hevc")
    }

    func testMatcherPrefersSameReleaseGroupResolutionAndRespectsQuotaAndEpisodeNumber() {
        let profile = EpisodeReleaseParser.profile(
            from: ["[SubsPlease] Sousou no Frieren - 01 (1080p) [11111111].mkv"],
            maxSizeBytes: 2_000_000_000
        )
        let wrongEpisode = EpisodeTorrentCandidate(
            infoHash: String(repeating: "1", count: 40),
            rawTitle: "[SubsPlease] Sousou no Frieren - 03 (1080p) [22222222].mkv",
            magnetURL: "magnet:?xt=urn:btih:" + String(repeating: "1", count: 40),
            season: 1,
            episode: 3,
            quality: "1080p",
            sizeBytes: 1_400_000_000,
            seeders: 200,
            qualityScore: 90,
            releaseGroup: "SubsPlease",
            verified: true
        )
        let oversized = EpisodeTorrentCandidate(
            infoHash: String(repeating: "2", count: 40),
            rawTitle: "Frieren.Beyond.Journeys.End.S01E02.1080p.WEBRip.DDP2.0.x265-Arg0.mkv",
            magnetURL: "magnet:?xt=urn:btih:" + String(repeating: "2", count: 40),
            season: 1,
            episode: 2,
            quality: "1080p",
            codec: "hevc",
            sizeBytes: 3_525_276_765,
            seeders: 150,
            qualityScore: 85,
            releaseGroup: "Arg0",
            verified: true
        )
        let otherGroup = EpisodeTorrentCandidate(
            infoHash: String(repeating: "3", count: 40),
            rawTitle: "[ASW] Sousou no Frieren - 02 [1080p HEVC][56A565DD].mkv",
            magnetURL: "magnet:?xt=urn:btih:" + String(repeating: "3", count: 40),
            season: 1,
            episode: 2,
            quality: "1080p",
            codec: "hevc",
            sizeBytes: 568_829_176,
            seeders: 120,
            qualityScore: 75,
            releaseGroup: "ASW",
            verified: true
        )
        let exactMatch = EpisodeTorrentCandidate(
            infoHash: String(repeating: "4", count: 40),
            rawTitle: "[SubsPlease] Sousou no Frieren - 02 (1080p) [E5A85899].mkv",
            magnetURL: "magnet:?xt=urn:btih:" + String(repeating: "4", count: 40),
            season: 1,
            episode: 2,
            quality: "1080p",
            codec: "h264",
            sizeBytes: 1_588_176_100,
            seeders: 100,
            qualityScore: 65,
            releaseGroup: "SubsPlease",
            verified: true
        )

        let ranked = EpisodeTorrentMatcher.rank(
            [wrongEpisode, oversized, otherGroup, exactMatch],
            for: profile,
            targetSeason: 1,
            targetEpisode: 2
        )
        XCTAssertEqual(ranked.map(\.infoHash), [exactMatch.infoHash, otherGroup.infoHash])
        let reasons = EpisodeTorrentMatcher.matchReasons(exactMatch, for: profile)
        XCTAssertTrue(reasons.contains("同发布组 SubsPlease"))
        XCTAssertTrue(reasons.contains("同分辨率 1080P"))
        XCTAssertTrue(reasons.contains("TrueSpec 校验"))
    }

    func testAnonymousSearchCombinesWithStremioStreamAndBuildsValidMagnetLink() async throws {
        let hashA = "544dd5563e4e2d7f979b991a65ac4bfffdcb1b82"
        let hashB = "22a6bf2682fd3a3a139148452667f5b876ff4586"
        MockURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "DriveCinema/1.0")
            guard let url = request.url else { return (400, [:], Data()) }
            if url.path == "/api/v1/search" {
                XCTAssertTrue(url.query?.contains("tmdbid=209867") == true)
                XCTAssertTrue(url.query?.contains("season=1") == true)
                XCTAssertTrue(url.query?.contains("episode=2") == true)
                let body = """
                {
                  "total": 1,
                  "results": [
                    {
                      "id": 5802,
                      "imdbId": "tt22248376",
                      "tmdbId": 209867,
                      "contentType": "show",
                      "title": "Frieren Beyond Journeys End",
                      "titleOriginal": "葬送のフリーレン",
                      "seasons": [
                        {
                          "season": 1,
                          "episodeCount": 28,
                          "episodes": [
                            {"episode": 1, "name": "The Journey's End", "airDate": "2023-09-29"},
                            {"episode": 2, "name": "It Didn't Have to Be Magic...", "airDate": "2023-09-29"}
                          ]
                        },
                        {
                          "season": 2,
                          "episodeCount": 10
                        }
                      ],
                      "torrents": [
                        {
                          "rawTitle": "[SubsPlease] Sousou no Frieren - 02 (1080p) [E5A85899].mkv",
                          "quality": "1080p",
                          "codec": "h264",
                          "sizeBytes": 1588176100,
                          "seeders": 100,
                          "leechers": 4,
                          "qualityScore": 65,
                          "releaseGroup": "SubsPlease",
                          "languages": ["ja", "en"],
                          "scanStatus": "success",
                          "season": 1,
                          "episode": 2
                        }
                      ]
                    }
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            if url.path == "/api/stremio/stream/series/tt22248376:1:2.json" {
                let body = """
                {
                  "streams": [
                    {
                      "name": "🌐 1080p",
                      "title": "🔵 65/100 · 👤 100\\n✅ TrueSpec Verified\\n🎞️ h264\\n🏷️ SubsPlease",
                      "infoHash": "\(hashA)",
                      "sources": ["tracker:udp://tracker.opentrackr.org:1337/announce", "dht:\(hashA)"],
                      "behaviorHints": {
                        "filename": "[SubsPlease] Sousou no Frieren - 02 (1080p) [E5A85899].mkv",
                        "videoSize": 1588176100
                      }
                    },
                    {
                      "name": "🌐 1080p",
                      "title": "🔵 60/100 · 👤 34\\n✅ TrueSpec Verified\\n🎞️ hevc\\n🏷️ ASW",
                      "infoHash": "\(hashB)",
                      "sources": ["tracker:udp://open.stealth.si:80/announce"],
                      "behaviorHints": {
                        "filename": "[ASW] Sousou no Frieren - 02 [1080p HEVC][56A565DD].mkv",
                        "videoSize": 568829176
                      }
                    }
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            XCTFail("Unexpected URL: \(url)")
            return (404, [:], Data())
        }

        let client = try makeClient()
        let (catalog, candidates) = try await client.fetchEpisodeTorrents(
            tmdbID: 209867,
            titles: ["葬送的芙莉莲", "Sousou no Frieren"],
            season: 1,
            episode: 2
        )
        XCTAssertEqual(catalog?.tmdbID, 209867)
        XCTAssertEqual(catalog?.imdbID, "tt22248376")
        XCTAssertEqual(catalog?.seasonInfo(1)?.episodeCount, 28)
        XCTAssertEqual(catalog?.episodeMeta(season: 1, episode: 2)?.name, "It Didn't Have to Be Magic...")
        XCTAssertEqual(candidates.count, 2)
        let first = try XCTUnwrap(candidates.first)
        XCTAssertEqual(first.infoHash, hashA)
        XCTAssertEqual(first.releaseGroup, "SubsPlease")
        XCTAssertEqual(first.seeders, 100)
        XCTAssertEqual(first.sizeBytes, 1_588_176_100)
        XCTAssertTrue(first.verified)
        XCTAssertEqual(CloudDownloadClient.magnetLinks(in: first.magnetURL), [first.magnetURL])

        // Season finale advances to next season when available.
        let nextAfterFinale = TorrentClawClient.nextTarget(afterSeason: 1, episode: 28, catalog: catalog)
        XCTAssertEqual(nextAfterFinale.season, 2)
        XCTAssertEqual(nextAfterFinale.episode, 1)
    }

    func testAuthenticatedSearchUsesDirectMagnetAndSendsBearerHeader() async throws {
        let hash = "aaf1e71c0a0e3b1c0f1a2b3c4d5e6f7a8b9c0d1e"
        let directMagnet = "magnet:?xt=urn:btih:\(hash)&dn=Frieren.S01E02.1080p.mkv"
        MockURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tc_test_key")
            let body = """
            {
              "total": 1,
              "results": [
                {
                  "id": 5802,
                  "imdbId": "tt22248376",
                  "tmdbId": "209867",
                  "contentType": "show",
                  "title": "Frieren",
                  "torrents": [
                    {
                      "infoHash": "\(hash)",
                      "rawTitle": "Frieren.S01E02.1080p.mkv",
                      "quality": "1080p",
                      "sizeBytes": "1234567890",
                      "seeders": 42,
                      "leechers": 2,
                      "magnetUrl": "\(directMagnet)",
                      "qualityScore": 80,
                      "languages": ["ja"],
                      "verified": true,
                      "season": 1,
                      "episode": 2
                    }
                  ]
                }
              ]
            }
            """
            return (200, ["Content-Type": "application/json"], Data(body.utf8))
        }
        let client = try makeClient()
        let (_, candidates) = try await client.fetchEpisodeTorrents(
            tmdbID: 209867,
            titles: ["Frieren"],
            season: 1,
            episode: 2,
            apiKey: "tc_test_key"
        )
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.magnetURL, directMagnet)
        XCTAssertEqual(candidates.first?.sizeBytes, 1_234_567_890)
    }

    func testSeriesAliasStorePersistsAndIsolatesByAccount() {
        let suite = "TorrentClawTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        EpisodeSeriesAliasStore.record(
            aliases: ["[SubsPlease] Sousou no Frieren - 02 (1080p).mkv", "Frieren Beyond Journeys End"],
            targetKey: "user-1:tv:209867",
            account: "user-1",
            defaults: defaults
        )
        let aliases = EpisodeSeriesAliasStore.aliases(account: "user-1", defaults: defaults)
        XCTAssertEqual(aliases[FilenameParser.seriesKey("Sousou no Frieren")], "user-1:tv:209867")
        XCTAssertEqual(aliases[FilenameParser.seriesKey("Frieren Beyond Journeys End")], "user-1:tv:209867")
        XCTAssertTrue(EpisodeSeriesAliasStore.aliases(account: "user-2", defaults: defaults).isEmpty)
    }

    func testTrueSpecChineseSubtitleTracksRankFirst() async throws {
        let hashNoZh = "1111111111111111111111111111111111111111"
        let hashWithZh = "2222222222222222222222222222222222222222"
        MockURLProtocol.install { request in
            guard let url = request.url else { return (400, [:], Data()) }
            if url.host == "torrentclaw.com", url.path == "/api/v1/search" {
                let body = """
                {
                  "total": 1,
                  "results": [
                    {
                      "id": 5802,
                      "imdbId": "tt22248376",
                      "tmdbId": 209867,
                      "contentType": "show",
                      "title": "Frieren",
                      "torrents": [
                        {
                          "infoHash": "\(hashNoZh)",
                          "rawTitle": "[SubsPlease] Sousou no Frieren - 02 (1080p).mkv",
                          "quality": "1080p",
                          "sizeBytes": 1400000000,
                          "seeders": 90,
                          "subtitleTracks": [{"lang": "en", "title": "English"}],
                          "season": 1,
                          "episode": 2
                        },
                        {
                          "infoHash": "\(hashWithZh)",
                          "rawTitle": "Frieren.Beyond.Journeys.End.S01E02.1080p.WEBRip.x265-Arg0.mkv",
                          "quality": "1080p",
                          "sizeBytes": 1600000000,
                          "seeders": 85,
                          "subtitleTracks": [{"lang": "en", "title": "English"}, {"lang": "zh", "title": "Chinese (Simplified)"}],
                          "season": 1,
                          "episode": 2
                        }
                      ]
                    }
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }

        let client = try makeClient()
        let (_, candidates) = try await client.fetchEpisodeTorrents(
            tmdbID: 209867,
            titles: ["Frieren"],
            season: 1,
            episode: 2,
            apiKey: "tc_key"
        )
        XCTAssertEqual(candidates.count, 2)
        XCTAssertFalse(candidates[0].hasChineseSubtitles)
        XCTAssertTrue(candidates[1].hasChineseSubtitles)

        // Rule matcher prefers Chinese subtitle track when release group is not locked.
        let ranked = EpisodeTorrentMatcher.rank(
            candidates,
            for: ExistingEpisodeProfile(prefersChinese: true),
            targetSeason: 1,
            targetEpisode: 2
        )
        XCTAssertEqual(ranked.first?.infoHash, hashWithZh)
    }

    func testPopularMapsItemsAndPaging() async throws {
        MockURLProtocol.install { request in
            guard let url = request.url, url.path == "/api/v1/popular" else { return (404, [:], Data()) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first { $0.name == "type" }?.value, "show")
            XCTAssertEqual(query.first { $0.name == "page" }?.value, "2")
            let body = """
            {"items":[{"id":7,"tmdbId":1368337,"title":"奥德赛","year":2026,"contentType":"show",
              "posterUrl":"https://image.tmdb.org/t/p/w500/abc.jpg","rating":"8.0","overview":"简介"}],
             "total":49,"page":2,"pageSize":24}
            """
            return (200, ["Content-Type": "application/json"], Data(body.utf8))
        }
        let page = try await makeClient().popular(kind: .tv, page: 2)
        XCTAssertEqual(page.items.first?.title, "奥德赛")
        XCTAssertEqual(page.items.first?.kind, .tv)
        XCTAssertEqual(page.items.first?.posterPath, "/abc.jpg")
        XCTAssertEqual(page.items.first?.tmdbID, 1368337)
        XCTAssertTrue(page.hasMore, "48 of 49 shown after page 2")
    }

    func testMatcherAllowsSeasonTwoPlusContinuousAnimeNumberingWithoutExplicitSeasonMarker() {
        let hashA = String(repeating: "a", count: 40)
        let hashB = String(repeating: "b", count: 40)
        let hashC = String(repeating: "c", count: 40)
        let hashD = String(repeating: "d", count: 40)
        let hashE = String(repeating: "e", count: 40)
        let hashF = String(repeating: "f", count: 40)

        let continuousS2E1 = EpisodeTorrentCandidate(
            infoHash: hashA,
            rawTitle: "[SubsPlease] Sousou no Frieren - 29 (1080p) [ABCDEF12].mkv",
            magnetURL: "magnet:?xt=urn:btih:\(hashA)",
            season: 2, episode: 1, quality: "1080p", seeders: 120, releaseGroup: "SubsPlease"
        )
        let resetS2E1 = EpisodeTorrentCandidate(
            infoHash: hashB,
            rawTitle: "[SubsPlease] Sousou no Frieren - 01 (1080p) [12345678].mkv",
            magnetURL: "magnet:?xt=urn:btih:\(hashB)",
            season: 2, episode: 1, quality: "1080p", seeders: 80, releaseGroup: "SubsPlease"
        )
        let explicitWrongSeason = EpisodeTorrentCandidate(
            infoHash: hashC,
            rawTitle: "Sousou.no.Frieren.S01E01.1080p.mkv",
            magnetURL: "magnet:?xt=urn:btih:\(hashC)",
            season: 2, episode: 1, quality: "1080p", seeders: 200
        )
        let explicitWrongEpisode = EpisodeTorrentCandidate(
            infoHash: hashD,
            rawTitle: "Sousou.no.Frieren.S02E29.1080p.mkv",
            magnetURL: "magnet:?xt=urn:btih:\(hashD)",
            season: 2, episode: 1, quality: "1080p", seeders: 200
        )
        let season1WrongEp = EpisodeTorrentCandidate(
            infoHash: hashE,
            rawTitle: "[SubsPlease] Sousou no Frieren - 29 (1080p).mkv",
            magnetURL: "magnet:?xt=urn:btih:\(hashE)",
            season: 1, episode: 1, quality: "1080p", seeders: 200
        )
        let smallerAbsoluteEp = EpisodeTorrentCandidate(
            infoHash: hashF,
            rawTitle: "[SubsPlease] Sousou no Frieren - 02 (1080p).mkv",
            magnetURL: "magnet:?xt=urn:btih:\(hashF)",
            season: 2, episode: 5, quality: "1080p", seeders: 200
        )

        XCTAssertTrue(EpisodeTorrentMatcher.isCompatible(continuousS2E1, targetSeason: 2, targetEpisode: 1, maxSizeBytes: nil))
        XCTAssertTrue(EpisodeTorrentMatcher.isCompatible(resetS2E1, targetSeason: 2, targetEpisode: 1, maxSizeBytes: nil))
        XCTAssertFalse(EpisodeTorrentMatcher.isCompatible(explicitWrongSeason, targetSeason: 2, targetEpisode: 1, maxSizeBytes: nil))
        XCTAssertFalse(EpisodeTorrentMatcher.isCompatible(explicitWrongEpisode, targetSeason: 2, targetEpisode: 1, maxSizeBytes: nil))
        XCTAssertFalse(EpisodeTorrentMatcher.isCompatible(season1WrongEp, targetSeason: 1, targetEpisode: 1, maxSizeBytes: nil))
        XCTAssertFalse(EpisodeTorrentMatcher.isCompatible(smallerAbsoluteEp, targetSeason: 2, targetEpisode: 5, maxSizeBytes: nil))

        let profile = EpisodeReleaseParser.profile(from: ["[SubsPlease] Sousou no Frieren - 28 (1080p).mkv"])
        let ranked = EpisodeTorrentMatcher.rank([explicitWrongSeason, explicitWrongEpisode, continuousS2E1],
                                                for: profile, targetSeason: 2, targetEpisode: 1)
        XCTAssertEqual(ranked.map(\.infoHash), [hashA])
    }

    private var frieren: SeriesEpisodeCatalog {
        SeriesEpisodeCatalog(tmdbID: 209867, imdbID: "tt22248376", title: "Frieren Beyond Journeys End",
                             seasons: [.init(season: 1, episodeCount: 28), .init(season: 2, episodeCount: 10)])
    }

    func testReleaseNamesTellOneEpisodeFromBatchesAndSeasonPacks() {
        let contents = EpisodeReleaseParser.contents(of:)
        XCTAssertEqual(contents("[SubsPlease] Sousou no Frieren S2 - 03 (1080p) [7556A22B].mkv"), .episode(season: 2, number: 3))
        XCTAssertEqual(contents("[Erai-raws] Sousou no Frieren 2nd Season - 03 [1080p CR WEB-DL AVC AAC][MultiSub][86271E51]"), .episode(season: 2, number: 3))
        XCTAssertEqual(contents("[喵萌奶茶屋&LoliHouse] 葬送的芙莉莲 / Sousou no Frieren - 31 [WebRip 1080p HEVC-10bit AAC][简繁日内封字幕]"), .episode(season: nil, number: 31))
        XCTAssertEqual(contents("[9volt] Sousou no Frieren - 31 (S02E03) (WEB 1080p HEVC EAC-3) [E83EF817].mkv"), .episode(season: 2, number: 3))
        XCTAssertEqual(contents("[ANi] Sousou no Frieren S02 /  葬送的芙莉蓮 第二季 - 38 [1080P][Baha][WEB-DL][AAC AVC][CHT][MP4]"), .episode(season: 2, number: 38))
        XCTAssertEqual(contents("Sousou no Frieren S2 - 03.mkv"), .episode(season: 2, number: 3))
        XCTAssertEqual(contents("Game.of.Thrones.S01E02.720p.HDTV.x264-CTU.mkv"), .episode(season: 1, number: 2))
        XCTAssertEqual(contents("Juego.de.Tronos.1x02.Dual.720p-lat"), .episode(season: 1, number: 2))
        XCTAssertEqual(contents("Game of Thones E02 mkv"), .episode(season: nil, number: 2))

        XCTAssertEqual(contents("[SubsPlease] Sousou no Frieren S2 (01-10) (1080p) [Batch]"), .episodes(season: 2, numbers: 1...10))
        XCTAssertEqual(contents("【喵萌奶茶屋】★01月新番★[葬送的芙莉蓮 / Sousou no Frieren][29-38][BDRip][1080p][繁日雙語]"), .episodes(season: nil, numbers: 29...38))
        XCTAssertEqual(contents("Show.S01E01-E12.1080p.WEB-DL.x265-GROUP"), .episodes(season: 1, numbers: 1...12))
        XCTAssertEqual(contents("某剧 第01-24集 1080P"), .episodes(season: nil, numbers: 1...24))
        XCTAssertEqual(contents("某剧.全36集.2160p"), .episodes(season: nil, numbers: 1...36))

        XCTAssertEqual(contents("[kikuri] Sousou no Frieren 2nd Season (BD 1080p HEVC Opus) | Frieren: Beyond Journey's End S02"), .seasons(2...2))
        XCTAssertEqual(contents("Sousou.No.Frieren.S02.MULTi.1080p.BluRay.x265-KAF"), .seasons(2...2))
        XCTAssertEqual(contents("[云光字幕组]葬送的芙莉莲 第二季 Sousou no Frieren S2 [合集][简体双语][1080p]招募翻译V2"), .seasons(2...2))
        XCTAssertEqual(contents("[electro-torrent.pl] Gra o tron 2011-2019 S01-02 1080p HMAX"), .seasons(1...2))
        XCTAssertEqual(contents("Some.Show.Complete.Series.1080p.BluRay"), .seasons(nil))
        XCTAssertEqual(contents("Juego De Tronos - Temporada 1 [BluRay Rip][Cap.102].avi"), .unknown)

        // Years, dates, codecs and bit depths are not episode ranges.
        XCTAssertEqual(contents("Show.2023-10-07.S01E05.1080p.H.264-10bit.DDP5.1-GRP.mkv"), .episode(season: 1, number: 5))
        XCTAssertEqual(FilenameParser.parse("[Erai-raws] Sousou no Frieren 2nd Season - 03 [1080p].mkv"),
                       ParsedFilename(title: "Sousou no Frieren", year: nil, season: 2, episode: 3))
        XCTAssertEqual(FilenameParser.seriesKey("Sousou no Frieren 2nd Season"), FilenameParser.seriesKey("Sousou no Frieren"))
    }

    func testCatalogFoldsContinuousNumberingIntoSeasons() {
        XCTAssertEqual(frieren.episodesBefore(season: 1), 0)
        XCTAssertEqual(frieren.episodesBefore(season: 2), 28)
        XCTAssertNil(frieren.episodesBefore(season: 4), "season 3 has no known length")
        XCTAssertTrue(frieren.seasonal(season: 1, episode: 31) == (2, 3))
        XCTAssertTrue(frieren.seasonal(season: 1, episode: 28) == (1, 28))
        XCTAssertTrue(frieren.seasonal(season: 2, episode: 11) == (2, 11), "no later season to fold into")
        XCTAssertTrue(frieren.seasonal(season: 0, episode: 40) == (0, 40), "specials keep their numbers")
    }

    func testCoveredEpisodesPlacesAReleaseAtTheTargetOrRejectsIt() {
        func covered(_ title: String, _ season: Int, _ episode: Int, catalog: SeriesEpisodeCatalog?, tagged: Bool = false) -> [Int]? {
            EpisodeTorrentMatcher.coveredEpisodes(title: title, targetSeason: season, targetEpisode: episode, catalog: catalog, tagged: tagged)
        }
        let loliHouse31 = "[喵萌奶茶屋&LoliHouse] 葬送的芙莉莲 / Sousou no Frieren - 31 [WebRip 1080p HEVC-10bit AAC]"
        XCTAssertEqual(covered(loliHouse31, 2, 3, catalog: frieren), [3], "31 = 28 + 3")
        XCTAssertNil(covered(loliHouse31, 2, 4, catalog: frieren), "a neighbouring episode is a different release, not the next one")
        XCTAssertNil(covered(loliHouse31, 2, 2, catalog: frieren))
        XCTAssertEqual(covered(loliHouse31, 2, 3, catalog: nil), [3], "without season lengths the number may still be continuous")
        XCTAssertEqual(covered("[ANi] Sousou no Frieren S02 /  葬送的芙莉蓮 第二季 - 38 [1080P]", 2, 10, catalog: frieren), [10])
        XCTAssertNil(covered("[ANi] Sousou no Frieren S02 /  葬送的芙莉蓮 第二季 - 38 [1080P]", 2, 11, catalog: frieren))
        XCTAssertEqual(covered("Sousou.no.Frieren.S01E31.1080p.mkv", 2, 3, catalog: frieren), [3])
        XCTAssertNil(covered("Sousou.no.Frieren.S01E03.1080p.mkv", 2, 3, catalog: frieren))
        XCTAssertEqual(covered("[SubsPlease] Sousou no Frieren S2 - 03 (1080p).mkv", 2, 3, catalog: frieren), [3])

        // Batches and season packs count as packs, and only when they reach the target.
        XCTAssertEqual(covered("[SubsPlease] Sousou no Frieren S2 (01-10) (1080p) [Batch]", 2, 3, catalog: frieren), Array(1...10))
        XCTAssertNil(covered("[SubsPlease] Sousou no Frieren S2 (01-10) (1080p) [Batch]", 2, 11, catalog: frieren))
        XCTAssertEqual(covered("[Sousou no Frieren][29-38][BDRip][1080p]", 2, 3, catalog: frieren), Array(1...10))
        XCTAssertNil(covered("[Sousou no Frieren][29-38][BDRip][1080p]", 2, 11, catalog: frieren))
        XCTAssertEqual(covered("Sousou.No.Frieren.S02.MULTi.1080p.BluRay.x265-KAF", 2, 3, catalog: frieren), Array(1...10))
        XCTAssertNil(covered("Sousou.No.Frieren.S02.MULTi.1080p.BluRay.x265-KAF", 2, 11, catalog: frieren), "the season has 10 episodes")
        XCTAssertNil(covered("Sousou.No.Frieren.S02.MULTi.1080p.BluRay.x265-KAF", 1, 3, catalog: frieren))
        XCTAssertEqual(covered("[electro-torrent.pl] Gra o tron 2011-2019 S01-02 1080p HMAX", 1, 2, catalog: nil), [1, 2])

        // A name that says nothing counts only on the index's word.
        XCTAssertNil(covered("Frieren", 2, 3, catalog: frieren))
        XCTAssertEqual(covered("Juego De Tronos - Temporada 1 [BluRay Rip][Cap.102].avi", 1, 2, catalog: nil, tagged: true), [2])
    }

    func testStremioAnswerForAnEpisodeThatIsNotOutYieldsNoCandidates() async throws {
        // What TorrentClaw really answers for Frieren S02E11 (the season has 10): no search
        // torrents, and Stremio streams holding season packs, a batch and another episode.
        let streams: [(name: String, size: Int64)] = [
            ("[kikuri] Sousou no Frieren 2nd Season (BD 1080p HEVC Opus) | Frieren: Beyond Journey's End S02", 24_588_000_000),
            ("[SubsPlease] Sousou no Frieren S2 (01-10) (1080p) [Batch]", 14_667_000_000),
            ("Sousou.No.Frieren.S02.MULTi.1080p.BluRay.x265-KAF", 5_046_000_000),
            ("【喵萌奶茶屋】★01月新番★[葬送的芙莉蓮 / Sousou no Frieren][29-38][BDRip][1080p][繁日雙語]", 8_160_000_000),
            ("[ANi] Sousou no Frieren S02 /  葬送的芙莉蓮 第二季 - 38 [1080P][Baha][WEB-DL][AAC AVC][CHT][MP4]", 708_000_000),
            ("Frieren S2", 14_667_000_001)
        ]
        var requestedEpisode = 0
        MockURLProtocol.install { request in
            guard let url = request.url else { return (400, [:], Data()) }
            if url.path == "/api/v1/search" {
                let body = """
                {"total":1,"results":[{"id":5802,"imdbId":"tt22248376","tmdbId":209867,"contentType":"show",
                  "title":"Frieren Beyond Journeys End",
                  "seasons":[{"season":1,"episodeCount":28},{"season":2,"episodeCount":10}],"torrents":[]}]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            if url.path == "/api/stremio/stream/series/tt22248376:2:\(requestedEpisode).json" {
                let items = streams.enumerated().map { index, stream -> [String: Any] in
                    ["name": "🌐 1080p", "title": "👤 \(40 - index)", "infoHash": String(format: "%040x", index + 1),
                     "behaviorHints": ["filename": stream.name, "videoSize": stream.size]]
                } + [["name": "🔎 More on TorrentClaw", "externalUrl": "https://torrentclaw.com"]]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: ["streams": items]))
            }
            XCTFail("Unexpected URL: \(url)")
            return (404, [:], Data())
        }
        let client = try makeClient()
        requestedEpisode = 11
        let unreleased = try await client.fetchEpisodeTorrents(tmdbID: 209867, titles: ["Sousou no Frieren"], season: 2, episode: 11)
        XCTAssertEqual(unreleased.candidates.map(\.rawTitle), [], "nothing here is S02E11")

        // The same streams asked for the finale: its own release counts as one episode, the rest as packs.
        requestedEpisode = 10
        let finale = try await client.fetchEpisodeTorrents(tmdbID: 209867, titles: ["Sousou no Frieren"], season: 2, episode: 10)
        XCTAssertEqual(finale.candidates.count, streams.count)
        XCTAssertEqual(finale.candidates.filter { !$0.isPack }.map(\.rawTitle), [streams[4].name])
        XCTAssertTrue(finale.candidates.filter(\.isPack).allSatisfy { $0.packEpisodes == Array(1...10) })
        let ranked = EpisodeTorrentMatcher.rank(finale.candidates, for: ExistingEpisodeProfile(maxSizeBytes: 6_000_000_000),
                                                targetSeason: 2, targetEpisode: 10, catalog: finale.catalog)
        XCTAssertEqual(ranked.map(\.rawTitle), [streams[4].name, streams[2].name], "the single episode first; packs over the size limit are dropped")
    }

    func testStreamTakesItsDetailsFromTheSearchEntryWithItsNameNotAnotherOfTheSameSize() async throws {
        // Anonymous search carries no hashes and rounds sizes, so releases of one episode often share a size.
        MockURLProtocol.install { request in
            guard let url = request.url else { return (400, [:], Data()) }
            if url.path == "/api/v1/search" {
                let body = """
                {"total":1,"results":[{"id":5802,"imdbId":"tt22248376","tmdbId":209867,"contentType":"show","title":"Frieren",
                  "seasons":[{"season":1,"episodeCount":28},{"season":2,"episodeCount":10}],
                  "torrents":[
                    {"rawTitle":"Frieren.Beyond.Journeys.End.S02E03.1080p.CR.WEB-DL.DUAL.AAC2.0.H.264-VARYG","sizeBytes":1503238528,
                     "seeders":146,"releaseGroup":"VARYG","season":2,"episode":3},
                    {"rawTitle":"[SubsPlease] Sousou no Frieren S2 - 03 (1080p) [7556A22B].mkv","sizeBytes":1503238528,
                     "seeders":605,"releaseGroup":"SubsPlease","season":2,"episode":3,"subtitleTracks":[{"lang":"zh"}]}
                  ]}]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            let streams: [[String: Any]] = [
                ["infoHash": String(repeating: "a", count: 40),
                 "behaviorHints": ["filename": "[SubsPlease] Sousou no Frieren S2 - 03 (1080p) [7556A22B].mkv", "videoSize": 1503238528]],
                ["infoHash": String(repeating: "b", count: 40), "title": "👤 21",
                 "behaviorHints": ["filename": "Frieren Beyond Journey's End S02E03 MULTi 1080p WEB x264 AAC -Tsundere-Raws (CR).mkv", "videoSize": 1503238528]]
            ]
            return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: ["streams": streams]))
        }
        let (_, candidates) = try await makeClient().fetchEpisodeTorrents(tmdbID: 209867, titles: ["Frieren"], season: 2, episode: 3)
        XCTAssertEqual(candidates.map(\.releaseGroup), ["SubsPlease", "Raws"], "read from its own name, not borrowed from VARYG")
        XCTAssertEqual(candidates.map(\.seeders), [605, 21], "a release unknown to the search keeps its own numbers")
        XCTAssertEqual(candidates.map(\.hasChineseSubtitles), [true, false])
    }

    func testFetchMovieTorrentsFallsBackToOriginalTitle() async throws {
        let hash = String(repeating: "9", count: 40)
        var queriedTerms: [String] = []
        MockURLProtocol.install { request in
            guard let url = request.url, url.path == "/api/v1/search" else { return (404, [:], Data()) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let q = query.first { $0.name == "q" }?.value ?? ""
            queriedTerms.append(q)
            if q == "千与千寻" {
                return (200, ["Content-Type": "application/json"], Data(#"{"total":0,"results":[]}"#.utf8))
            }
            if q == "Spirited Away" {
                let body = """
                {
                  "total": 1,
                  "results": [
                    {
                      "id": 99,
                      "contentType": "movie",
                      "title": "Spirited Away",
                      "torrents": [
                        {
                          "infoHash": "\(hash)",
                          "rawTitle": "Spirited.Away.2001.1080p.BluRay.x264.mkv",
                          "quality": "1080p",
                          "seeders": 75
                        }
                      ]
                    }
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }

        let candidates = try await makeClient().fetchMovieTorrents(titles: ["千与千寻", "Spirited Away"], apiKey: "tc_key")
        XCTAssertEqual(queriedTerms, ["千与千寻", "Spirited Away"])
        XCTAssertEqual(candidates.map(\.infoHash), [hash])
    }
}

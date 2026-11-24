import XCTest
@testable import DriveCinemaCore

final class CoreTests: XCTestCase {
    func testFilenameMovieWithNoise() {
        XCTAssertEqual(FilenameParser.parse("流浪地球.2019.2160p.BluRay.x265.mkv"), ParsedFilename(title: "流浪地球", year: 2019))
        XCTAssertEqual(FilenameParser.parse("The.Matrix.1999.1080p.WEB-DL.mkv"), ParsedFilename(title: "The Matrix", year: 1999))
        XCTAssertEqual(FilenameParser.parse("Movie_1080p_x264.mp4").title, "Movie")
    }
    func testEpisodeFormats() {
        XCTAssertEqual(FilenameParser.parse("JOJO.S06E01.1080p.mkv"), ParsedFilename(title: "JOJO", season: 6, episode: 1))
        XCTAssertEqual(FilenameParser.parse("Show 1x02 WEB-DL.mkv"), ParsedFilename(title: "Show", season: 1, episode: 2))
        XCTAssertFalse(FilenameParser.parse("动漫 - 123.mkv").isEpisode)
    }
    func testEmptyAndUnicodeNames() {
        XCTAssertEqual(FilenameParser.parse("中文 长片名.mp4").title, "中文 长片名")
        XCTAssertFalse(FilenameParser.parse("S01E02.mkv").title.isEmpty)
        XCTAssertEqual(FilenameParser.parse("1917.2019.mkv"), ParsedFilename(title: "1917", year: 2019))
    }
    func testAnimeReleaseGroupAndEpisodeAreNotPartOfSearchTitle() {
        XCTAssertEqual(FilenameParser.parse("[ANi] FX 戰士久留美 - 02 [1080P].mkv"),
                       ParsedFilename(title: "FX 戰士久留美", season: 1, episode: 2))
        XCTAssertEqual(FilenameParser.parse("[SubsPlease] Show - 123v2 (1080p).mkv"),
                       ParsedFilename(title: "Show", season: 1, episode: 123))
        XCTAssertEqual(FilenameParser.parse("[ANi] Movie.2026.1080p.mkv"), ParsedFilename(title: "Movie", year: 2026))
        XCTAssertFalse(FilenameParser.parse("动漫 - 123.mkv").isEpisode)
    }
    func testUpdatingSeriesEpisodeFormatsAndParentFolderFallback() {
        XCTAssertEqual(FilenameParser.parse("庆余年2.第01集.4K.mp4"), ParsedFilename(title: "庆余年", season: 2, episode: 1))
        XCTAssertEqual(FilenameParser.parse("庆余年 第二季 第02集.mp4"), ParsedFilename(title: "庆余年", season: 2, episode: 2))
        XCTAssertEqual(FilenameParser.parse("庆余年.S02E03.2160p.mp4"), ParsedFilename(title: "庆余年", season: 2, episode: 3))
        XCTAssertEqual(FilenameParser.parse("繁花.EP01.2160p.WEB-DL.mp4"), ParsedFilename(title: "繁花", season: 1, episode: 1))
        XCTAssertEqual(FilenameParser.parse("繁花.E02.mp4"), ParsedFilename(title: "繁花", season: 1, episode: 2))
        XCTAssertEqual(FilenameParser.parse("[桜都字幕组] 葬送的芙莉莲 [01][1080P][简繁内封].mkv"),
                       ParsedFilename(title: "葬送的芙莉莲", season: 1, episode: 1))
        XCTAssertEqual(FilenameParser.parse("[Lilith-Raws] 葬送的芙莉莲 - 02 [Baha][WEB-DL][1080p].mp4"),
                       ParsedFilename(title: "葬送的芙莉莲", season: 1, episode: 2))
        XCTAssertEqual(FilenameParser.parse("[Nekomoe kissaten&LoliHouse] 葬送的芙莉莲 / Sousou no Frieren - 03 [WebRip 1080p].mkv"),
                       ParsedFilename(title: "葬送的芙莉莲", season: 1, episode: 3))
        XCTAssertEqual(FilenameParser.parse("[幻樱字幕组][2024年4月新番][怪兽8号][01][GB_MP4][1920X1080].mp4"),
                       ParsedFilename(title: "怪兽8号", season: 1, episode: 1))
        XCTAssertEqual(FilenameParser.parse("01.mp4", parentFolder: "庆余年.第二季.S02E01.2160p"),
                       ParsedFilename(title: "庆余年", season: 2, episode: 1))
        XCTAssertEqual(FilenameParser.parse("S02E02.mkv", parentFolder: "The.Last.of.Us.S02E02.1080p"),
                       ParsedFilename(title: "The Last of Us", season: 2, episode: 2))
        XCTAssertEqual(FilenameParser.seriesKey("庆余年 第二季"), FilenameParser.seriesKey("庆余年2"))
        XCTAssertEqual(FilenameParser.seriesKey("The.Last.of.Us!"), FilenameParser.seriesKey("the last of us"))
    }
    func testByteRanges() throws {
        XCTAssertEqual(try ByteRange.parse(nil, length: 100).header, "bytes=0-99")
        XCTAssertEqual(try ByteRange.parse("bytes=10-", length: 100).header, "bytes=10-99")
        XCTAssertEqual(try ByteRange.parse("bytes=-12", length: 100).header, "bytes=88-99")
        XCTAssertEqual(try ByteRange.parse("bytes=90-500", length: 100).count, 10)
        XCTAssertEqual(try ByteRange.parse("bytes=-500", length: 100).header, "bytes=0-99")
    }
    func testInvalidByteRanges() {
        for value in ["bytes=100-", "bytes=4-3", "bytes=0-1,4-5", "bytes=-0", "items=0-1", "bytes=a-4", "bytes=-", "bytes=-4-5"] {
            XCTAssertThrowsError(try ByteRange.parse(value, length: 100), value)
        }
        XCTAssertThrowsError(try ByteRange.parse(nil, length: 0))
    }
    func testContentRangeVerification() throws {
        let range = try ByteRange(lower: 10, upper: 19)
        XCTAssertTrue(range.matches(contentRange: "bytes 10-19/100", total: 100))
        XCTAssertFalse(range.matches(contentRange: "bytes 0-9/100", total: 100))
        XCTAssertFalse(range.matches(contentRange: "bytes 10-19/101", total: 100))
    }
    func testWatchedThresholdAndManualOverride() {
        XCTAssertFalse(ProgressPolicy.isWatched(position: 94, duration: 100, override: nil))
        XCTAssertTrue(ProgressPolicy.isWatched(position: 95, duration: 100, override: nil))
        XCTAssertFalse(ProgressPolicy.isWatched(position: 100, duration: 100, override: false))
        XCTAssertTrue(ProgressPolicy.isWatched(position: 0, duration: 100, override: true))
        XCTAssertEqual(ProgressPolicy.fraction(position: .infinity, duration: 100), 0)
        XCTAssertEqual(ProgressPolicy.timestamp(3661), "01:01:01")
    }
    func testDriveQueryEscaping() {
        XCTAssertEqual(DriveClient.escapedQuery("a'b\\c"), "a\\'b\\\\c")
    }

    func testParentFolderPreservesBareEpisodeMetadata() {
        let withParent = FilenameParser.parse("01.mkv", parentFolder: "庆余年.第二季.S02E01.2160p")
        XCTAssertEqual(withParent, ParsedFilename(title: "庆余年", season: 2, episode: 1))
        let withoutParent = FilenameParser.parse("01.mkv", parentFolder: nil)
        XCTAssertFalse(withoutParent.isEpisode)

        let markerWithParent = FilenameParser.parse("S02E02.mkv", parentFolder: "The.Last.of.Us.S02E02.1080p")
        XCTAssertEqual(markerWithParent, ParsedFilename(title: "The Last of Us", season: 2, episode: 2))
        let markerWithoutParent = FilenameParser.parse("S02E02.mkv", parentFolder: nil)
        XCTAssertEqual(markerWithoutParent.title, "S02E02")
    }

    func testEpisodeSeriesAliasStoreIsolatesCustomUserDefaults() {
        let suiteAName = "DriveCinema.test.aliasA." + UUID().uuidString
        let suiteBName = "DriveCinema.test.aliasB." + UUID().uuidString
        let suiteA = UserDefaults(suiteName: suiteAName)!
        let suiteB = UserDefaults(suiteName: suiteBName)!
        defer {
            suiteA.removePersistentDomain(forName: suiteAName)
            suiteB.removePersistentDomain(forName: suiteBName)
        }
        EpisodeSeriesAliasStore.record(aliases: ["Joy of Life"], targetKey: "acc:tv:93405", account: "acc", defaults: suiteA)
        let aliasesA = EpisodeSeriesAliasStore.aliases(account: "acc", defaults: suiteA)
        let aliasesB = EpisodeSeriesAliasStore.aliases(account: "acc", defaults: suiteB)
        XCTAssertEqual(aliasesA[FilenameParser.seriesKey("Joy of Life")], "acc:tv:93405")
        XCTAssertTrue(aliasesB.isEmpty)
    }

    func testDirectoryCacheRemoveDirectoryInvalidatesOnlyTargetParent() async {
        let cache = DriveDirectoryCache()
        let keyA = DriveDirectoryCache.Key(account: "acc", parent: "folderA", search: "", page: nil)
        let keyASearch = DriveDirectoryCache.Key(account: "acc", parent: "folderA", search: "ep", page: nil)
        let keyB = DriveDirectoryCache.Key(account: "acc", parent: "folderB", search: "", page: nil)
        let page = DrivePage(files: [], nextPageToken: nil)
        await cache.store(page, for: keyA)
        await cache.store(page, for: keyASearch)
        await cache.store(page, for: keyB)
        await cache.removeDirectory(account: "acc", parent: "folderA")
        let entryA = await cache.entry(for: keyA)
        let entryASearch = await cache.entry(for: keyASearch)
        let entryB = await cache.entry(for: keyB)
        XCTAssertNil(entryA)
        XCTAssertNil(entryASearch)
        XCTAssertNotNil(entryB)
    }
}

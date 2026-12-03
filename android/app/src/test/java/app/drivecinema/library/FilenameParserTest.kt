package app.drivecinema.library

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/** Same cases as the iOS `CoreTests`, so both apps group a library the same way. */
class FilenameParserTest {
    private fun parse(name: String, folder: String? = null) = FilenameParser.parse(name, folder)

    @Test fun moviesDropReleaseNoise() {
        assertEquals(ParsedFilename("流浪地球", year = 2019), parse("流浪地球.2019.2160p.BluRay.x265.mkv"))
        assertEquals(ParsedFilename("The Matrix", year = 1999), parse("The.Matrix.1999.1080p.WEB-DL.mkv"))
        assertEquals("Movie", parse("Movie_1080p_x264.mp4").title)
        assertEquals(ParsedFilename("1917", year = 2019), parse("1917.2019.mkv"))
        assertEquals("中文 长片名", parse("中文 长片名.mp4").title)
    }

    @Test fun episodeFormats() {
        assertEquals(ParsedFilename("JOJO", season = 6, episode = 1), parse("JOJO.S06E01.1080p.mkv"))
        assertEquals(ParsedFilename("Show", season = 1, episode = 2), parse("Show 1x02 WEB-DL.mkv"))
        assertFalse(parse("动漫 - 123.mkv").isEpisode)
        assertFalse(parse("S01E02.mkv").title.isEmpty())
        assertEquals(ParsedFilename("庆余年", season = 2, episode = 1), parse("庆余年2.第01集.4K.mp4"))
        assertEquals(ParsedFilename("庆余年", season = 2, episode = 2), parse("庆余年 第二季 第02集.mp4"))
        assertEquals(ParsedFilename("庆余年", season = 2, episode = 3), parse("庆余年.S02E03.2160p.mp4"))
        assertEquals(ParsedFilename("繁花", season = 1, episode = 1), parse("繁花.EP01.2160p.WEB-DL.mp4"))
        assertEquals(ParsedFilename("繁花", season = 1, episode = 2), parse("繁花.E02.mp4"))
    }

    @Test fun animeReleaseGroups() {
        assertEquals(ParsedFilename("FX 戰士久留美", season = 1, episode = 2), parse("[ANi] FX 戰士久留美 - 02 [1080P].mkv"))
        assertEquals(ParsedFilename("Show", season = 1, episode = 123), parse("[SubsPlease] Show - 123v2 (1080p).mkv"))
        assertEquals(ParsedFilename("Movie", year = 2026), parse("[ANi] Movie.2026.1080p.mkv"))
        assertEquals(ParsedFilename("葬送的芙莉莲", season = 1, episode = 1), parse("[桜都字幕组] 葬送的芙莉莲 [01][1080P][简繁内封].mkv"))
        assertEquals(ParsedFilename("葬送的芙莉莲", season = 1, episode = 2), parse("[Lilith-Raws] 葬送的芙莉莲 - 02 [Baha][WEB-DL][1080p].mp4"))
        assertEquals(ParsedFilename("葬送的芙莉莲", season = 1, episode = 3),
            parse("[Nekomoe kissaten&LoliHouse] 葬送的芙莉莲 / Sousou no Frieren - 03 [WebRip 1080p].mkv"))
        assertEquals(ParsedFilename("怪兽8号", season = 1, episode = 1), parse("[幻樱字幕组][2024年4月新番][怪兽8号][01][GB_MP4][1920X1080].mp4"))
        assertEquals(ParsedFilename("Sousou no Frieren", season = 2, episode = 3), parse("[Erai-raws] Sousou no Frieren 2nd Season - 03 [1080p].mkv"))
    }

    @Test fun bareEpisodesTakeTheFolderTitle() {
        assertEquals(ParsedFilename("庆余年", season = 2, episode = 1), parse("01.mp4", "庆余年.第二季.S02E01.2160p"))
        assertEquals(ParsedFilename("The Last of Us", season = 2, episode = 2), parse("S02E02.mkv", "The.Last.of.Us.S02E02.1080p"))
    }

    @Test fun seriesKeysIgnoreSeasonsAndSpelling() {
        assertEquals(FilenameParser.seriesKey("庆余年2"), FilenameParser.seriesKey("庆余年 第二季"))
        assertEquals(FilenameParser.seriesKey("the last of us"), FilenameParser.seriesKey("The.Last.of.Us!"))
        assertEquals(FilenameParser.seriesKey("Sousou no Frieren"), FilenameParser.seriesKey("Sousou no Frieren 2nd Season"))
    }
}

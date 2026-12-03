package app.drivecinema.library

import java.text.Normalizer
import java.util.Locale

data class ParsedFilename(
    val title: String,
    val year: Int? = null,
    val season: Int? = null,
    val episode: Int? = null,
) {
    val isEpisode: Boolean get() = episode != null
}

/** Port of the iOS `FilenameParser`: title, year, season and episode from a release file name. */
object FilenameParser {
    private const val CN = "零〇一二两三四五六七八九十百"
    private val ignoredEpisodes = setOf(264, 265, 420, 444, 480, 720)
    private const val TRIM = " ._[]()（）-"

    private fun rx(pattern: String) = Regex(pattern, RegexOption.IGNORE_CASE)

    fun chineseInt(text: String): Int? {
        text.toIntOrNull()?.let { return it }
        val digits = mapOf('零' to 0, '〇' to 0, '一' to 1, '二' to 2, '两' to 2, '三' to 3, '四' to 4,
            '五' to 5, '六' to 6, '七' to 7, '八' to 8, '九' to 9)
        var result = 0
        var current = 0
        for (ch in text) {
            when {
                digits.containsKey(ch) -> current = digits.getValue(ch)
                ch == '十' -> { result += (if (current == 0) 1 else current) * 10; current = 0 }
                ch == '百' -> { result += (if (current == 0) 1 else current) * 100; current = 0 }
                else -> return null
            }
        }
        result += current
        return result.takeIf { it > 0 }
    }

    private val metadataBrackets = listOf(
        "^(?:19|20)\\d{2}(?:[年.\\-_/\\s]*\\d{1,2}月?(?:新?番)?)?$",
        "^\\d{1,2}月新?番$",
        "^(?:国漫|日漫|美剧|日剧|韩剧|国产剧|英剧|番剧|动画|劇場版|剧场版|电影|连载|完结)$",
        "^(?:2160p|1080p|720p|480p|4k|x264|x265|hevc|avc|aac|flac|web-?dl|webrip|bdrip|bluray|remux|10bit|8bit|hdr|dv|gb|big5|chs|cht|mp4|mkv|baha|bilibili|cr|nf|amzn|dsnp|简繁.*|简日.*|双语.*|内封.*|内嵌.*|中字.*|国语.*|粤语.*|GB_.*|BIG5_.*|\\d{3,4}[xX]\\d{3,4})$",
    ).map(::rx)

    private fun isMetadataBracket(content: String) = content.trim().let { trimmed -> metadataBrackets.any { it.containsMatchIn(trimmed) } }

    private val episodeBracketMarker = rx("^(?:S\\d{1,2}[ ._-]*)?E(?:P)?[ ._-]*\\d{1,4}(?:v\\d+)?$")
    private val episodeBracketChinese = Regex("^第\\s*[0-9$CN]{1,6}\\s*[集话話期回]$")
    private val episodeBracketNumber = rx("^\\d{1,3}(?:v\\d+)?(?:[ _.-]*(?:END|完))?$")

    private fun isEpisodeBracket(content: String): Boolean {
        val trimmed = content.trim()
        if (episodeBracketMarker.containsMatchIn(trimmed) || episodeBracketChinese.containsMatchIn(trimmed)) return true
        episodeBracketNumber.find(trimmed)?.let { match ->
            val episode = match.value.takeWhile(Char::isDigit).toIntOrNull()
            if (episode != null && episode in 1..500 && episode !in ignoredEpisodes) return true
        }
        return false
    }

    /** The name without its extension, like `NSString.deletingPathExtension`. */
    fun stem(name: String): String {
        val dot = name.lastIndexOf('.')
        if (dot <= 0) return name
        val extension = name.substring(dot + 1)
        return if (extension.isNotEmpty() && extension.length <= 10 && extension.none { it == ' ' || it == '/' }) name.substring(0, dot) else name
    }

    private fun String.trimChars(chars: String) = trim { it in chars }

    private val bareMarker = rx("^(?:S\\d{1,2}[ ._-]*E(?:P)?\\d{1,4}|\\d{1,2}x\\d{1,3}|EP?[ ._-]*\\d{1,4}|第\\s*[0-9$CN]+\\s*[集话話期回]|\\d{1,4})$")
    private val folderSeasonContext = rx("(?:第\\s*[0-9零〇一二两三四五六七八九十]+\\s*季|(?:^|[._\\s-])(?:Season[ ._-]*\\d{1,2}|S\\d{1,2})(?:$|[._\\s-]))")

    fun parse(filename: String, parentFolder: String? = null): ParsedFilename {
        val parsed = parseSingle(filename)
        val folder = parentFolder?.trim()
        if (!folder.isNullOrEmpty()) {
            val cleanStem = stem(filename).trim()
            val titleIsBareMarker = parsed.isEpisode &&
                (parsed.title.equals(cleanStem, ignoreCase = true) || bareMarker.containsMatchIn(parsed.title))
            val bareNumber = if (!parsed.isEpisode) cleanStem.toIntOrNull() else null
            val folderParsed = parseSingle(folder)
            val folderTitle = folderParsed.title.trim()
            val folderHasSeriesContext = folderParsed.isEpisode || folderParsed.season != null || folderSeasonContext.containsMatchIn(folder)
            if (folderTitle.isNotEmpty() && !folderTitle.all(Char::isDigit)) {
                if (titleIsBareMarker) {
                    return ParsedFilename(folderTitle, parsed.year ?: folderParsed.year, folderParsed.season ?: parsed.season ?: 1, parsed.episode)
                }
                if (bareNumber != null && bareNumber in 1..500 && folderHasSeriesContext) {
                    return ParsedFilename(folderTitle, parsed.year ?: folderParsed.year, folderParsed.season ?: 1, bareNumber)
                }
            }
        }
        return parsed
    }

    private val leadingBracket = rx("^\\s*(?:\\[([^\\]]+)\\]|【([^】]+)】)\\s*(?:★[^★]+★\\s*)?")
    private val seasonEpisode = rx("(?:^|[._\\s\\[\\(（-]|(?<=[^A-Za-z0-9]))S(\\d{1,2})[ ._-]*E(?:P)?(\\d{1,4})(?:v\\d+)?(?=$|[._\\s\\]\\)）-]|(?=[^A-Za-z0-9]))")
    private val crossEpisode = rx("(?:\\b|[._\\s-])(\\d{1,2})x(\\d{1,3})(?:v\\d+)?(?:\\b|[._\\s-])")
    private val chineseEpisode = rx("[._\\s\\[\\(（-]*第\\s*([0-9]{1,4}|[$CN]{1,6})\\s*[集话話期回](?=$|[._\\s\\]\\)）-]|(?=[^A-Za-z0-9]))")
    private val epEpisode = rx("(?:^|[._\\s\\[\\(（-]|(?<=[^A-Za-z0-9]))(?:EP[ ._-]*(\\d{1,4})|E(\\d{2,3}))(?:v\\d+)?(?=$|[._\\s\\]\\)）-]|(?=[^A-Za-z0-9]))")
    private val dashEpisode = rx("\\s+-\\s+(\\d{1,4})(?:v\\d+)?(?=\\s|$|\\[|【|\\()")
    private val bracketEpisode = rx("\\s*(?:\\[|【)(\\d{1,3})(?:v\\d+)?(?:[ _.-]*(?:END|完))?(?:\\]|】)(?=\\s*(?:\\[|【|\\(|$))")
    private val chineseSeason = rx("[._\\s\\[\\(（-]*第\\s*([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})\\s*季(?=$|[._\\s\\]\\)）-]|(?=[^A-Za-z0-9]))")
    private val englishSeason = rx("(?:^|[._\\s\\[\\(（-])(?:Season[ ._-]*(\\d{1,2})|S(\\d{1,2})|(\\d{1,2})(?:st|nd|rd|th)[ ._-]*Season)(?=$|[._\\s\\]\\)）-])")
    private val yearPattern = Regex("(?:^|[ ._\\[(（-])((?:19|20)\\d{2})(?=$|[ ._\\])）-])")
    private val qualityPattern = rx("(?:^|[ ._\\[-])(?:2160p|1080p|720p|480p|4k|bluray|blu-ray|bdrip|brrip|webrip|web-dl|hdtv|x264|x265|h[ .]?264|h[ .]?265|hevc|avc|remux|aac|dts)(?:$|[ ._\\]-])")
    private val slash = Regex("\\s+/\\s+")
    private val trailingChineseSeason = Regex("^([\\u4e00-\\u9fff]{2,})\\s*([2-9])$")

    private fun parseSingle(filename: String): ParsedFilename {
        val original = stem(filename)
        var title = original
        var season: Int? = null
        var episode: Int? = null

        var hasReleaseGroup = false
        val extracted = mutableListOf<String>()
        while (true) {
            val match = leadingBracket.find(title) ?: break
            val inside = match.groupValues[1].ifEmpty { match.groupValues[2] }
            val remainder = title.substring(match.range.last + 1)
            if (!hasReleaseGroup) {
                hasReleaseGroup = true
                title = remainder
                continue
            }
            if (isEpisodeBracket(inside)) break
            if (isMetadataBracket(inside)) {
                title = remainder
                continue
            }
            if (remainder.trim().let { it.startsWith("[") || it.startsWith("【") }) {
                extracted += inside
                title = remainder
                continue
            }
            break
        }
        if (extracted.isNotEmpty()) {
            title = (extracted.firstOrNull { !isMetadataBracket(it) } ?: extracted[0]) + " " + title
        }

        val padded = " $title "
        val bracketMatch = bracketEpisode.find(title)
        when {
            seasonEpisode.find(padded) != null -> {
                val m = seasonEpisode.find(padded)!!
                season = m.groupValues[1].toIntOrNull(); episode = m.groupValues[2].toIntOrNull()
                title = padded.substring(0, m.range.first)
            }
            crossEpisode.find(padded) != null -> {
                val m = crossEpisode.find(padded)!!
                season = m.groupValues[1].toIntOrNull(); episode = m.groupValues[2].toIntOrNull()
                title = padded.substring(0, m.range.first)
            }
            chineseEpisode.find(padded) != null -> {
                val m = chineseEpisode.find(padded)!!
                season = 1; episode = chineseInt(m.groupValues[1])
                title = padded.substring(0, m.range.first)
            }
            epEpisode.find(padded) != null -> {
                val m = epEpisode.find(padded)!!
                season = 1; episode = m.groupValues[1].ifEmpty { m.groupValues[2] }.toIntOrNull()
                title = padded.substring(0, m.range.first)
            }
            hasReleaseGroup && dashEpisode.find(title) != null -> {
                val m = dashEpisode.find(title)!!
                season = 1; episode = m.groupValues[1].toIntOrNull()
                title = title.substring(0, m.range.first)
            }
            bracketMatch != null && (hasReleaseGroup || bracketMatch.range.first > 0) -> {
                val number = bracketMatch.groupValues[1].toIntOrNull()
                if (number != null && number in 1..500 && number !in ignoredEpisodes) {
                    season = 1; episode = number
                    title = title.substring(0, bracketMatch.range.first)
                }
            }
        }

        val chinese = chineseSeason.find(title)
        if (chinese != null) {
            val prefix = title.substring(0, chinese.range.first)
            val stated = chineseInt(chinese.groupValues[1])
            if (prefix.trimChars(TRIM).isNotEmpty() && stated != null) {
                season = stated
                if (episode != null) title = prefix
            }
        } else if (episode != null) {
            englishSeason.find(title)?.let { m ->
                val prefix = title.substring(0, m.range.first)
                val stated = (1..3).map { m.groupValues[it] }.firstOrNull { it.isNotEmpty() }?.toIntOrNull()
                if (prefix.trimChars(TRIM).isNotEmpty() && stated != null) {
                    season = stated
                    title = prefix
                }
            }
        }

        var year: Int? = null
        yearPattern.findAll(title).firstOrNull { title.substring(0, it.range.first).trimChars(TRIM).isNotEmpty() }?.let {
            year = it.groupValues[1].toInt()
            title = title.substring(0, it.range.first)
        }
        qualityPattern.find(title)?.let { title = title.substring(0, it.range.first) }
        slash.find(title)?.let { m -> title.substring(0, m.range.first).trim().takeIf { it.isNotEmpty() }?.let { title = it } }
        title = title.replace('.', ' ').replace('_', ' ').trim { it in " []()（）【】-" }
        title = title.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
        if (episode != null) {
            trailingChineseSeason.find(title)?.let { m ->
                val trailing = m.groupValues[2].toInt()
                if (season == null || season == 1 || season == trailing) {
                    title = m.groupValues[1]
                    season = trailing
                }
            }
        }
        return ParsedFilename(title.ifEmpty { original }, year, season, episode)
    }

    private val seasonSuffix = rx("(?:[._\\s\\[\\(（-]*第\\s*[0-9零〇一二两三四五六七八九十]{1,3}\\s*季|(?:\\b|[._\\s-])(?:Season[ ._-]*\\d{1,2}|S\\d{1,2}|\\d{1,2}(?:st|nd|rd|th)[ ._-]*Season)|(?<=[\\u4e00-\\u9fff]{2})\\s*[2-9])\\s*$")

    /** Folds a series title so its seasons and spellings share one key. */
    fun seriesKey(rawTitle: String): String {
        var value = rawTitle
        slash.find(value)?.let { m -> value.substring(0, m.range.first).trim().takeIf { it.isNotEmpty() }?.let { value = it } }
        value = seasonSuffix.replace(value, "")
        val folded = Normalizer.normalize(value, Normalizer.Form.NFD).replace(Regex("\\p{M}+"), "")
            .lowercase(Locale.ROOT).filter(Char::isLetterOrDigit)
        return folded.ifEmpty { rawTitle.lowercase(Locale.ROOT) }
    }
}

package app.drivecinema.library

import kotlinx.serialization.Serializable

@Serializable
data class LibraryRoot(val folderId: String, val name: String, val lastScannedAt: Long = 0)

@Serializable
data class IndexedFile(
    val id: String,
    val name: String,
    val rootId: String,
    val parentId: String? = null,
    val parentName: String? = null,
    val size: Long = 0,
    val modifiedTime: String? = null,
    val durationMillis: Long? = null,
    val discoveredAt: Long = 0,
)

@Serializable
data class WatchState(
    val positionMs: Long = 0,
    val durationMs: Long = 0,
    /** Set when the user marks a file watched or unwatched by hand. */
    val watchedOverride: Boolean? = null,
    val updatedAt: Long = 0,
) {
    val fraction: Float get() = if (durationMs > 0) (positionMs.toFloat() / durationMs).coerceIn(0f, 1f) else 0f
    /** Same rule as iOS: 95 % counts as watched unless overridden. */
    val watched: Boolean get() = watchedOverride ?: (durationMs > 0 && fraction >= 0.95f)
}

@Serializable
data class MediaMetadata(
    val tmdbId: Int,
    val series: Boolean,
    val title: String,
    val overview: String? = null,
    val posterPath: String? = null,
    val backdropPath: String? = null,
    val year: String? = null,
)

@Serializable
data class LibraryData(
    val roots: List<LibraryRoot> = emptyList(),
    val videos: List<IndexedFile> = emptyList(),
    val subtitles: List<IndexedFile> = emptyList(),
    val watch: Map<String, WatchState> = emptyMap(),
    /** Keyed by [LibraryEntry.key]. */
    val metadata: Map<String, MediaMetadata> = emptyMap(),
    /** Entries already searched on TMDB, so reopening the library does not search again. */
    val matchAttempted: Set<String> = emptySet(),
)

data class Episode(val file: IndexedFile, val season: Int?, val number: Int?) {
    val label: String get() = when {
        number == null -> file.name
        season != null && season != 1 -> "S%02dE%02d".format(season, number)
        else -> "第 $number 集"
    }
}

data class LibraryEntry(
    val key: String,
    val parsedTitle: String,
    val year: Int?,
    val isSeries: Boolean,
    val episodes: List<Episode>,
    val metadata: MediaMetadata?,
) {
    val title: String get() = metadata?.title ?: parsedTitle
    val latestDiscoveredAt: Long get() = episodes.maxOf { it.file.discoveredAt }
    val seasons: List<Int> get() = episodes.mapNotNull { it.season }.distinct().sorted()

    /** The file to play next: the first unwatched one, else the first. */
    fun next(watch: Map<String, WatchState>): Episode =
        episodes.firstOrNull { watch[it.file.id]?.watched != true } ?: episodes.first()

    companion object {
        fun key(parsed: ParsedFilename): String =
            if (parsed.isEpisode) "tv:" + FilenameParser.seriesKey(parsed.title)
            else "movie:" + FilenameParser.seriesKey(parsed.title) + ":" + (parsed.year ?: "")

        fun group(data: LibraryData): List<LibraryEntry> =
            data.videos.distinctBy { it.id }
                .map { it to FilenameParser.parse(it.name, it.parentName) }
                .groupBy { (_, parsed) -> key(parsed) }
                .map { (key, files) ->
                    val first = files.first().second
                    val episodes = files.map { (file, parsed) -> Episode(file, parsed.season, parsed.episode) }
                        .sortedWith(compareBy<Episode>({ it.season ?: 0 }, { it.number ?: 0 }, { it.file.name }))
                    LibraryEntry(key, first.title, files.firstNotNullOfOrNull { it.second.year }, first.isEpisode, episodes, data.metadata[key])
                }
                .sortedByDescending { it.latestDiscoveredAt }

        /** Subtitles next to a video and named after it ("Movie.srt", "Movie.zh.srt"). */
        fun subtitles(video: IndexedFile, all: List<IndexedFile>): List<IndexedFile> {
            val base = FilenameParser.stem(video.name).lowercase()
            return all.filter { sub ->
                sub.parentId == video.parentId && FilenameParser.stem(sub.name).lowercase().let { it == base || it.startsWith("$base.") }
            }
        }
    }
}

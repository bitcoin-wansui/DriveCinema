package app.drivecinema.tmdb

import app.drivecinema.library.MediaMetadata
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.IOException

@Serializable
private data class SearchResult(
    val id: Int,
    val title: String? = null,
    val name: String? = null,
    val overview: String? = null,
    @SerialName("poster_path") val posterPath: String? = null,
    @SerialName("backdrop_path") val backdropPath: String? = null,
    @SerialName("release_date") val releaseDate: String? = null,
    @SerialName("first_air_date") val firstAirDate: String? = null,
)

@Serializable
private data class SearchResponse(val results: List<SearchResult> = emptyList())

/** TMDB search with the user's own Read Access Token. */
class TmdbClient(private val http: OkHttpClient) {
    private val json = Json { ignoreUnknownKeys = true }

    suspend fun search(title: String, year: Int?, series: Boolean, token: String): List<MediaMetadata> = withContext(Dispatchers.IO) {
        val url = "https://api.themoviedb.org/3/search/${if (series) "tv" else "movie"}".toHttpUrl().newBuilder()
            .addQueryParameter("query", title)
            .addQueryParameter("language", "zh-CN")
            .apply { if (year != null) addQueryParameter(if (series) "first_air_date_year" else "year", year.toString()) }
            .build()
        val request = Request.Builder().url(url).header("Authorization", "Bearer $token").header("Accept", "application/json").build()
        http.newCall(request).execute().use { response ->
            if (response.code == 401) throw IOException("TMDB Token 无效，请在「设置」里重新填写。")
            if (!response.isSuccessful) throw IOException("TMDB 请求失败（HTTP ${response.code}）。")
            json.decodeFromString<SearchResponse>(response.body.string()).results.map {
                MediaMetadata(
                    tmdbId = it.id,
                    series = series,
                    title = it.title ?: it.name ?: title,
                    overview = it.overview?.takeIf(String::isNotBlank),
                    posterPath = it.posterPath,
                    backdropPath = it.backdropPath,
                    year = (it.releaseDate ?: it.firstAirDate)?.take(4)?.takeIf { y -> y.length == 4 },
                )
            }
        }
    }

    companion object {
        fun image(path: String?, size: String = "w342") = path?.let { "https://image.tmdb.org/t/p/$size$it" }
    }
}

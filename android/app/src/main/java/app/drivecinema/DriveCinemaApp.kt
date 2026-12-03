package app.drivecinema

import android.app.Application
import android.content.Context
import app.drivecinema.auth.GoogleDriveAuth
import app.drivecinema.drive.DriveClient
import app.drivecinema.library.LibraryRepository
import app.drivecinema.tmdb.TmdbClient
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

class DriveCinemaApp : Application() {
    lateinit var graph: AppGraph
        private set

    override fun onCreate() {
        super.onCreate()
        graph = AppGraph(this)
    }
}

/** App-wide services; one instance per process. */
class AppGraph(context: Context) {
    val scope = CoroutineScope(SupervisorJob())
    val http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .build()
    val settings = Settings(context)
    val auth = GoogleDriveAuth(context)
    val drive = DriveClient(http, auth)
    val tmdb = TmdbClient(http)
    val library = LibraryRepository(context, drive, tmdb, { settings.tmdbToken.value }, scope)
}

/** Preferences stored on this device only. */
class Settings(context: Context) {
    private val prefs = context.getSharedPreferences("settings", Context.MODE_PRIVATE)
    private val _tmdbToken = MutableStateFlow(prefs.getString("tmdbToken", "").orEmpty())
    val tmdbToken: StateFlow<String> = _tmdbToken.asStateFlow()
    private val _videoOnly = MutableStateFlow(prefs.getBoolean("videoOnly", false))
    val videoOnly: StateFlow<Boolean> = _videoOnly.asStateFlow()

    fun setTmdbToken(value: String) {
        _tmdbToken.value = value.trim()
        prefs.edit().putString("tmdbToken", value.trim()).apply()
    }

    fun setVideoOnly(value: Boolean) {
        _videoOnly.value = value
        prefs.edit().putBoolean("videoOnly", value).apply()
    }
}

val Context.graph: AppGraph get() = (applicationContext as DriveCinemaApp).graph

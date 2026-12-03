package app.drivecinema.ui

import android.app.Application
import android.content.Intent
import androidx.activity.result.IntentSenderRequest
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import app.drivecinema.auth.GoogleDriveAuth
import app.drivecinema.drive.DriveFile
import app.drivecinema.graph
import app.drivecinema.library.LibraryData
import app.drivecinema.library.LibraryEntry
import app.drivecinema.player.PlayItem
import app.drivecinema.player.PlaySubtitle
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.common.api.CommonStatusCodes
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

data class Folder(val id: String, val name: String)

class AppViewModel(app: Application) : AndroidViewModel(app) {
    private val graph = app.graph
    val account = graph.auth.account
    val library = graph.library.data
    val scanning = graph.library.scanning
    val libraryError = graph.library.error
    val tmdbToken = graph.settings.tmdbToken
    val videoOnly = graph.settings.videoOnly

    var connecting by mutableStateOf(false)
        private set
    var message by mutableStateOf<String?>(null)
    var tab by mutableStateOf(0)
    var detailKey by mutableStateOf<String?>(null)

    val folders = mutableStateListOf(Folder("root", ROOT_NAME))
    var folderItems by mutableStateOf<List<DriveFile>>(emptyList())
        private set
    var folderLoading by mutableStateOf(false)
        private set
    var folderError by mutableStateOf<String?>(null)
        private set
    private var folderJob: Job? = null

    init {
        viewModelScope.launch {
            account.map { it?.email }.distinctUntilChanged().collect { email ->
                graph.library.open(email)
                folders.clear(); folders += Folder("root", ROOT_NAME); folderItems = emptyList()
                if (email != null) {
                    if (graph.library.data.value.roots.isEmpty()) graph.library.addRoot("root", ROOT_NAME)
                    else graph.library.matchPosters()
                    loadFolder()
                }
            }
        }
    }

    fun connect(launchConsent: (IntentSenderRequest) -> Unit) {
        if (connecting) return
        connecting = true
        viewModelScope.launch {
            try {
                when (val start = graph.auth.start()) {
                    is GoogleDriveAuth.Start.Granted -> finish(start.result)
                    is GoogleDriveAuth.Start.NeedsConsent -> launchConsent(IntentSenderRequest.Builder(start.intent).build())
                }
            } catch (e: Exception) {
                connecting = false
                message = describe(e)
            }
        }
    }

    fun onConsentResult(data: Intent?) {
        viewModelScope.launch {
            try {
                finish(graph.auth.resultFrom(data))
            } catch (e: Exception) {
                connecting = false
                message = describe(e)
            }
        }
    }

    private suspend fun finish(result: com.google.android.gms.auth.api.identity.AuthorizationResult) {
        try {
            graph.auth.finish(result) { token ->
                val user = graph.drive.about(token)
                val email = user.emailAddress ?: throw IllegalStateException("Google 没有返回账号邮箱，请重试。")
                email to (user.displayName ?: email)
            }
        } finally {
            connecting = false
        }
    }

    private fun describe(e: Exception): String = when {
        e is ApiException && e.statusCode == CommonStatusCodes.CANCELED -> "已取消授权。"
        e is ApiException && e.statusCode == CommonStatusCodes.DEVELOPER_ERROR ->
            "Google 授权配置不匹配：这个安装包的包名或签名没有登记在 Google 项目里（见 Docs/GoogleCloud.md）。"
        e is ApiException && e.statusCode == CommonStatusCodes.API_NOT_CONNECTED -> "这台设备没有可用的 Google Play 服务，无法登录 Google。"
        e is ApiException -> "Google 授权失败（${e.statusCode}），请检查网络和 Google Play 服务后重试。"
        else -> e.message ?: "操作失败，请重试。"
    }

    fun signOut() = viewModelScope.launch {
        detailKey = null
        tab = 0
        graph.auth.signOut()
    }

    fun clearLibraryError() = graph.library.clearError()
    fun scanAll() = graph.library.scanAll()
    fun addRoot(id: String, name: String) = graph.library.addRoot(id, name)
    fun removeRoot(id: String) = graph.library.removeRoot(id)
    fun saveTmdbToken(value: String) {
        graph.settings.setTmdbToken(value)
        graph.library.matchPosters(force = true)
    }
    fun rematchPosters() = graph.library.matchPosters(force = true)
    fun setVideoOnly(value: Boolean) = graph.settings.setVideoOnly(value)
    fun setWatched(ids: Collection<String>, watched: Boolean) = graph.library.setWatched(ids, watched)

    /** The playlist for an entry, with each episode's subtitles, starting at `fileId`. */
    fun playback(entry: LibraryEntry, data: LibraryData): List<PlayItem> = entry.episodes.map { episode ->
        PlayItem(episode.file.id, episode.file.name, LibraryEntry.subtitles(episode.file, data.subtitles).map { PlaySubtitle(it.id, it.name) })
    }

    fun playback(file: DriveFile): List<PlayItem> {
        val base = file.name.substringBeforeLast('.').lowercase()
        val subtitles = folderItems.filter { it.isSubtitle && it.name.substringBeforeLast('.').lowercase().let { n -> n == base || n.startsWith("$base.") } }
        return listOf(PlayItem(file.id, file.name, subtitles.map { PlaySubtitle(it.id, it.name) }))
    }

    fun openFolder(folder: DriveFile) {
        folders += Folder(folder.id, folder.name)
        loadFolder()
    }

    fun folderBack(): Boolean {
        if (folders.size <= 1) return false
        folders.removeAt(folders.lastIndex)
        loadFolder()
        return true
    }

    fun loadFolder() {
        val folder = folders.last()
        folderJob?.cancel()
        folderLoading = true
        folderError = null
        folderJob = viewModelScope.launch {
            try {
                folderItems = graph.drive.allChildren(folder.id)
            } catch (e: Exception) {
                if (e !is kotlinx.coroutines.CancellationException) folderError = e.message ?: "读取失败，请重试。"
            } finally {
                if (folders.lastOrNull() == folder) folderLoading = false
            }
        }
    }

    companion object {
        const val ROOT_NAME = "我的云端硬盘"
    }
}

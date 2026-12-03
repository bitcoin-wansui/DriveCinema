package app.drivecinema.player

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.view.WindowManager
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.annotation.OptIn
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.lifecycleScope
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.ResolvingDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView
import app.drivecinema.drive.DriveClient
import app.drivecinema.graph
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

@Serializable
data class PlayItem(val id: String, val name: String, val subtitles: List<PlaySubtitle> = emptyList())

@Serializable
data class PlaySubtitle(val id: String, val name: String)

/**
 * Full-screen playback of Drive files (or one local file). Media3 issues its own range requests;
 * every request to Google gets the current access token, so Google credentials never appear in a URL.
 */
@OptIn(UnstableApi::class)
class PlayerActivity : ComponentActivity() {
    private lateinit var player: ExoPlayer
    private var retriedAuth = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        WindowInsetsControllerCompat(window, window.decorView).apply {
            hide(WindowInsetsCompat.Type.systemBars())
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        }

        val graph = graph
        val auth = graph.auth
        val google = ResolvingDataSource.Factory(DefaultDataSource.Factory(this, OkHttpDataSource.Factory(graph.http))) { spec ->
            if (spec.uri.host == "www.googleapis.com") spec.withAdditionalHeaders(mapOf("Authorization" to "Bearer " + auth.accessTokenBlocking()))
            else spec
        }
        player = ExoPlayer.Builder(this).setMediaSourceFactory(DefaultMediaSourceFactory(google)).build()
        setContentView(PlayerView(this).apply {
            player = this@PlayerActivity.player
            setShowSubtitleButton(true)
            setShowNextButton(true)
            setShowPreviousButton(true)
            keepScreenOn = true
        })

        val items = intent.getStringExtra(EXTRA_ITEMS)?.let { Json.decodeFromString<List<PlayItem>>(it) }
        val local = intent.data
        if (!items.isNullOrEmpty()) playDrive(items, intent.getIntExtra(EXTRA_START, 0))
        else if (local != null) player.setMediaItem(MediaItem.Builder().setUri(local).build())
        else return finish()
        player.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                val code = (error.cause as? HttpDataSource.InvalidResponseCodeException)?.responseCode
                if (code == 401 && !retriedAuth) {
                    // The cached token was rejected: get a new one and resume where playback stopped.
                    retriedAuth = true
                    lifecycleScope.launch {
                        runCatching {
                            val stale = auth.accessToken()
                            auth.accessToken(rejected = stale)
                        }
                        player.prepare()
                        player.play()
                    }
                    return
                }
                Toast.makeText(this@PlayerActivity, describe(error, code), Toast.LENGTH_LONG).show()
            }
        })
        player.prepare()
        player.playWhenReady = true
        if (!items.isNullOrEmpty()) trackProgress()
    }

    private fun playDrive(items: List<PlayItem>, start: Int) {
        val index = start.coerceIn(0, items.lastIndex)
        val state = graph.library.data.value.watch[items[index].id]
        val resume = if (state != null && !state.watched && state.positionMs > 5_000) state.positionMs else 0
        player.setMediaItems(items.map(::mediaItem), index, resume)
    }

    private fun mediaItem(file: PlayItem): MediaItem = MediaItem.Builder()
        .setUri(DriveClient.mediaUrl(file.id))
        .setMediaId(file.id)
        .setMediaMetadata(MediaMetadata.Builder().setTitle(file.name).build())
        .setSubtitleConfigurations(file.subtitles.mapIndexed { index, sub ->
            MediaItem.SubtitleConfiguration.Builder(Uri.parse(DriveClient.mediaUrl(sub.id)))
                .setMimeType(when (sub.name.substringAfterLast('.').lowercase()) {
                    "ass", "ssa" -> MimeTypes.TEXT_SSA
                    "vtt" -> MimeTypes.TEXT_VTT
                    else -> MimeTypes.APPLICATION_SUBRIP
                })
                .setLabel(sub.name)
                .setSelectionFlags(if (index == 0) C.SELECTION_FLAG_DEFAULT else 0)
                .build()
        })
        .build()

    /** Saves the position every five seconds and when leaving. */
    private fun trackProgress() = lifecycleScope.launch {
        while (isActive) {
            delay(5_000)
            if (player.isPlaying) saveProgress()
        }
    }

    private fun saveProgress() {
        val id = player.currentMediaItem?.mediaId ?: return
        val duration = player.duration.takeIf { it != C.TIME_UNSET } ?: 0
        graph.library.saveProgress(id, player.currentPosition.coerceAtLeast(0), duration)
    }

    private fun describe(error: PlaybackException, code: Int?): String = when {
        code == 403 -> "没有权限读取这个视频，或已达到 Google Drive 的下载限额。"
        code != null -> "读取视频失败（HTTP $code）。"
        error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED -> "网络连接失败，请检查网络后重试。"
        error.errorCode in PlaybackException.ERROR_CODE_DECODER_INIT_FAILED..PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED ->
            "这台设备不支持该视频的编码。"
        else -> "播放失败：${error.errorCodeName}"
    }

    override fun onStop() {
        if (intent.hasExtra(EXTRA_ITEMS)) saveProgress()
        player.pause()
        super.onStop()
    }

    override fun onDestroy() {
        player.release()
        super.onDestroy()
    }

    companion object {
        private const val EXTRA_ITEMS = "items"
        private const val EXTRA_START = "start"

        /** Plays `items` as a playlist from `start`; positions are saved to the library by file ID. */
        fun drive(context: Context, items: List<PlayItem>, start: Int) =
            Intent(context, PlayerActivity::class.java).putExtra(EXTRA_ITEMS, Json.encodeToString(items)).putExtra(EXTRA_START, start)

        fun local(context: Context, uri: Uri) =
            Intent(context, PlayerActivity::class.java).setData(uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }
}

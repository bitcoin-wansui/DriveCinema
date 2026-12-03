package app.drivecinema.library

import android.content.Context
import app.drivecinema.drive.DriveClient
import app.drivecinema.drive.DriveFile
import app.drivecinema.tmdb.TmdbClient
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import java.io.File
import java.security.MessageDigest

/** The connected account's library, saved as JSON in app storage. */
class LibraryRepository(
    private val context: Context,
    private val drive: DriveClient,
    private val tmdb: TmdbClient,
    private val tmdbToken: () -> String,
    private val scope: CoroutineScope,
) {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = false }
    private val saveLock = Mutex()
    private var account: String? = null

    private val _data = MutableStateFlow(LibraryData())
    val data: StateFlow<LibraryData> = _data.asStateFlow()
    private val _scanning = MutableStateFlow<Set<String>>(emptySet())
    val scanning: StateFlow<Set<String>> = _scanning.asStateFlow()
    private val _error = MutableStateFlow<String?>(null)
    val error: StateFlow<String?> = _error.asStateFlow()
    private var matchJob: Job? = null

    fun clearError() { _error.value = null }

    private fun file(account: String): File {
        val digest = MessageDigest.getInstance("SHA-256").digest(account.toByteArray()).joinToString("") { "%02x".format(it) }
        return File(context.filesDir, "library-${digest.take(16)}.json")
    }

    /** Switches to an account's library; `null` after signing out. */
    fun open(account: String?) {
        if (account == this.account) return
        this.account = account
        matchJob?.cancel()
        _scanning.value = emptySet()
        _data.value = account?.let { name -> runCatching { json.decodeFromString<LibraryData>(file(name).readText()) }.getOrNull() } ?: LibraryData()
    }

    private fun mutate(change: (LibraryData) -> LibraryData) {
        val owner = account ?: return
        _data.update(change)
        val snapshot = _data.value
        scope.launch(Dispatchers.IO) {
            saveLock.withLock {
                if (account == owner) {
                    val target = file(owner)
                    val temp = File(target.parentFile, target.name + ".tmp")
                    temp.writeText(json.encodeToString(LibraryData.serializer(), snapshot))
                    temp.renameTo(target)
                }
            }
        }
    }

    fun addRoot(folderId: String, name: String) {
        val existing = _data.value.roots.firstOrNull { it.folderId == folderId }
        if (existing == null) mutate { it.copy(roots = it.roots + LibraryRoot(folderId, name)) }
        scan(existing ?: LibraryRoot(folderId, name))
    }

    fun removeRoot(folderId: String) = mutate { data ->
        data.copy(
            roots = data.roots.filterNot { it.folderId == folderId },
            videos = data.videos.filterNot { it.rootId == folderId },
            subtitles = data.subtitles.filterNot { it.rootId == folderId },
        )
    }

    fun scanAll() = _data.value.roots.forEach(::scan)

    fun scan(root: LibraryRoot) {
        val owner = account ?: return
        if (root.folderId in _scanning.value) return
        _scanning.update { it + root.folderId }
        scope.launch {
            try {
                val (videos, subtitles) = walk(root)
                if (account != owner) return@launch
                val now = System.currentTimeMillis()
                mutate { data ->
                    val known = data.videos.associateBy { it.id }
                    val fresh = videos.map { it.copy(discoveredAt = known[it.id]?.discoveredAt ?: now) }
                    val freshIds = fresh.map { it.id }.toSet()
                    data.copy(
                        roots = data.roots.map { if (it.folderId == root.folderId) it.copy(lastScannedAt = now) else it },
                        videos = data.videos.filterNot { it.rootId == root.folderId || it.id in freshIds } + fresh,
                        subtitles = data.subtitles.filterNot { it.rootId == root.folderId } + subtitles,
                    )
                }
                matchPosters()
            } catch (e: Exception) {
                if (account == owner) _error.value = e.message ?: "扫描失败，请检查网络后重试。"
            } finally {
                _scanning.update { it - root.folderId }
            }
        }
    }

    /** Breadth-first walk of a folder, up to ten levels deep. */
    private suspend fun walk(root: LibraryRoot): Pair<List<IndexedFile>, List<IndexedFile>> {
        val videos = mutableListOf<IndexedFile>()
        val subtitles = mutableListOf<IndexedFile>()
        val queue = ArrayDeque(listOf(Triple(root.folderId, root.name, 0)))
        val seen = mutableSetOf<String>()
        while (queue.isNotEmpty()) {
            val (folderId, folderName, depth) = queue.removeFirst()
            if (!seen.add(folderId)) continue
            for (child in drive.allChildren(folderId)) {
                when {
                    child.isFolder && depth < 10 -> queue.addLast(Triple(child.id, child.name, depth + 1))
                    child.isVideo -> videos += child.indexed(root.folderId, folderId, folderName)
                    child.isSubtitle -> subtitles += child.indexed(root.folderId, folderId, folderName)
                }
            }
        }
        return videos to subtitles
    }

    private fun DriveFile.indexed(rootId: String, parentId: String, parentName: String) = IndexedFile(
        id = id, name = name, rootId = rootId, parentId = parentId,
        // The whole-Drive root carries no title; files at its top level have no folder context.
        parentName = parentName.takeIf { parentId != "root" },
        size = byteCount, modifiedTime = modifiedTime, durationMillis = videoMediaMetadata?.durationMillis?.toLongOrNull(),
    )

    /** Looks up TMDB once for each entry without metadata, when a token is saved. */
    fun matchPosters(force: Boolean = false) {
        val token = tmdbToken().trim()
        if (token.isEmpty() || matchJob?.isActive == true) return
        val owner = account ?: return
        matchJob = scope.launch {
            val pending = LibraryEntry.group(_data.value).filter { it.metadata == null && (force || it.key !in _data.value.matchAttempted) }
            for (entry in pending) {
                if (account != owner) return@launch
                val found = try {
                    tmdb.search(entry.parsedTitle, entry.year.takeUnless { entry.isSeries }, entry.isSeries, token).firstOrNull()
                } catch (e: Exception) {
                    _error.value = e.message
                    return@launch
                }
                mutate { data ->
                    data.copy(
                        metadata = if (found != null) data.metadata + (entry.key to found) else data.metadata,
                        matchAttempted = data.matchAttempted + entry.key,
                    )
                }
            }
        }
    }

    fun setMetadata(key: String, metadata: MediaMetadata) = mutate { it.copy(metadata = it.metadata + (key to metadata)) }

    fun saveProgress(fileId: String, positionMs: Long, durationMs: Long) = mutate { data ->
        val previous = data.watch[fileId] ?: WatchState()
        val duration = durationMs.takeIf { it > 0 } ?: previous.durationMs
        // Finishing a file marked unwatched by hand makes it watched again.
        val finished = duration > 0 && positionMs >= duration * 0.95
        val state = previous.copy(positionMs = positionMs, durationMs = duration,
            watchedOverride = previous.watchedOverride.takeUnless { it == false && finished }, updatedAt = System.currentTimeMillis())
        data.copy(watch = data.watch + (fileId to state))
    }

    fun setWatched(fileIds: Collection<String>, watched: Boolean) = mutate { data ->
        val now = System.currentTimeMillis()
        data.copy(watch = data.watch + fileIds.associateWith { id ->
            (data.watch[id] ?: WatchState()).copy(watchedOverride = watched, positionMs = if (watched) data.watch[id]?.positionMs ?: 0 else 0, updatedAt = now)
        })
    }
}

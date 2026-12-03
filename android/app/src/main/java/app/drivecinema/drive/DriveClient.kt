package app.drivecinema.drive

import app.drivecinema.auth.GoogleDriveAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.IOException

@Serializable
data class VideoMetadata(val width: Int? = null, val height: Int? = null, val durationMillis: String? = null)

@Serializable
data class DriveFile(
    val id: String,
    val name: String,
    val mimeType: String,
    val size: String? = null,
    val parents: List<String>? = null,
    val modifiedTime: String? = null,
    val videoMediaMetadata: VideoMetadata? = null,
) {
    val isFolder: Boolean get() = mimeType == FOLDER
    val extension: String get() = name.substringAfterLast('.', "").lowercase()
    val isVideo: Boolean get() = !isFolder && (mimeType.startsWith("video/") || extension in VIDEO_EXTENSIONS)
    val isSubtitle: Boolean get() = !isFolder && extension in SUBTITLE_EXTENSIONS
    val byteCount: Long get() = size?.toLongOrNull() ?: 0

    companion object {
        const val FOLDER = "application/vnd.google-apps.folder"
        val VIDEO_EXTENSIONS = setOf("mkv", "mp4", "m4v", "mov", "avi", "ts", "m2ts", "webm", "flv", "wmv", "rmvb", "mpg", "mpeg")
        val SUBTITLE_EXTENSIONS = setOf("srt", "ass", "ssa", "vtt")
    }
}

@Serializable
data class DrivePage(val files: List<DriveFile> = emptyList(), val nextPageToken: String? = null)

@Serializable
data class DriveUser(val displayName: String? = null, val emailAddress: String? = null, val permissionId: String? = null)

@Serializable
private data class About(val user: DriveUser)

class DriveException(val code: Int, message: String) : IOException(message)

/** Drive REST v3 with the signed-in account's token; retries once with a fresh token after a 401. */
class DriveClient(private val http: OkHttpClient, private val auth: GoogleDriveAuth) {
    private val json = Json { ignoreUnknownKeys = true }

    suspend fun list(parentId: String, pageToken: String? = null): DrivePage {
        val url = "$API/files".toHttpUrl().newBuilder()
            .addQueryParameter("q", "'${parentId.replace("'", "\\'")}' in parents and trashed = false")
            .addQueryParameter("fields", "nextPageToken,files($FIELDS)")
            .addQueryParameter("orderBy", "folder,name_natural")
            .addQueryParameter("pageSize", "1000")
            .addQueryParameter("supportsAllDrives", "true")
            .addQueryParameter("includeItemsFromAllDrives", "true")
            .apply { if (pageToken != null) addQueryParameter("pageToken", pageToken) }
            .build().toString()
        return json.decodeFromString(get(url))
    }

    suspend fun allChildren(parentId: String): List<DriveFile> {
        val all = mutableListOf<DriveFile>()
        var token: String? = null
        do {
            val page = list(parentId, token)
            all += page.files
            token = page.nextPageToken
        } while (token != null)
        return all
    }

    suspend fun about(token: String): DriveUser =
        json.decodeFromString<About>(get("$API/about?fields=user(displayName,emailAddress,permissionId)", token)).user

    private suspend fun get(url: String, suppliedToken: String? = null): String = withContext(Dispatchers.IO) {
        var token = suppliedToken ?: auth.accessToken()
        repeat(2) { attempt ->
            val request = Request.Builder().url(url).header("Authorization", "Bearer $token").build()
            http.newCall(request).execute().use { response ->
                val body = response.body.string()
                if (response.isSuccessful) return@withContext body
                if (response.code == 401 && attempt == 0 && suppliedToken == null) {
                    token = auth.accessToken(rejected = token)
                } else {
                    throw DriveException(response.code, describe(response.code, body))
                }
            }
        }
        throw DriveException(401, "Google 授权已失效，请重新连接 Google Drive。")
    }

    private fun describe(code: Int, body: String): String = when {
        code == 401 -> "Google 授权已失效，请重新连接 Google Drive。"
        code == 403 && "accessNotConfigured" in body -> "Google 项目没有启用 Drive API。"
        code == 403 && ("rateLimit" in body || "userRateLimit" in body) -> "Drive 请求过于频繁，请稍后再试。"
        code == 403 -> "没有读取这个文件的权限。"
        code == 404 -> "文件不存在或已被删除。"
        else -> "Drive 请求失败（HTTP $code）。"
    }

    companion object {
        const val API = "https://www.googleapis.com/drive/v3"
        private const val FIELDS = "id,name,mimeType,size,parents,modifiedTime,videoMediaMetadata(width,height,durationMillis)"
        fun mediaUrl(fileId: String) = "$API/files/$fileId?alt=media&supportsAllDrives=true"
    }
}

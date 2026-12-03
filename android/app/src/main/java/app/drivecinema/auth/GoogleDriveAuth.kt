package app.drivecinema.auth

import android.accounts.Account
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import com.google.android.gms.auth.GoogleAuthUtil
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withContext
import java.io.IOException

data class DriveAccount(val email: String, val name: String)

class NotConnectedException : IOException("请先连接 Google Drive。")

/**
 * Drive access through Google Play services' Authorization API. Play services identifies the app by
 * its package name and signing certificate (the Android OAuth client), so no client ID is compiled
 * in: an APK signed by someone else needs their own client in their own Google project.
 */
class GoogleDriveAuth(private val context: Context) {
    private val prefs = context.getSharedPreferences("google-account", Context.MODE_PRIVATE)
    private val client get() = Identity.getAuthorizationClient(context)
    private val _account = MutableStateFlow(prefs.getString("email", null)?.let { DriveAccount(it, prefs.getString("name", null) ?: it) })
    val account: StateFlow<DriveAccount?> = _account.asStateFlow()

    private val mutex = Mutex()
    private var token: String? = null
    private var tokenIssuedAt = 0L

    sealed interface Start {
        data class Granted(val result: AuthorizationResult) : Start
        data class NeedsConsent(val intent: PendingIntent) : Start
    }

    private fun request(email: String?) = AuthorizationRequest.builder()
        .setRequestedScopes(SCOPES.map(::Scope))
        .apply { if (email != null) setAccount(Account(email, "com.google")) }
        .build()

    /** First step of connecting: either already granted, or a consent screen to launch. */
    suspend fun start(): Start {
        val result = client.authorize(request(null)).await()
        val intent = result.pendingIntent
        return if (result.hasResolution() && intent != null) Start.NeedsConsent(intent) else Start.Granted(result)
    }

    fun resultFrom(data: Intent?): AuthorizationResult = client.getAuthorizationResultFromIntent(data)

    /** Stores the account the user granted access with; `user` comes from Drive's `about`. */
    suspend fun finish(result: AuthorizationResult, lookUp: suspend (String) -> Pair<String, String>): DriveAccount {
        val accessToken = result.accessToken ?: throw IOException("Google 没有返回访问令牌，请重试。")
        if (!result.grantedScopes.contains(DRIVE_READONLY)) throw IOException("尚未允许读取 Google Drive，请在授权页勾选全部权限。")
        val (email, name) = lookUp(accessToken)
        mutex.withLock {
            token = accessToken
            tokenIssuedAt = System.currentTimeMillis()
        }
        prefs.edit().putString("email", email).putString("name", name).apply()
        return DriveAccount(email, name).also { _account.value = it }
    }

    /**
     * A token for the connected account, refreshed silently by Play services. `rejected` is a token
     * Drive refused (401); it is cleared from Play services' cache so a new one is issued.
     */
    suspend fun accessToken(rejected: String? = null): String = mutex.withLock {
        val email = _account.value?.email ?: throw NotConnectedException()
        val current = token
        if (rejected == null && current != null && System.currentTimeMillis() - tokenIssuedAt < TOKEN_REUSE_MILLIS) return current
        if (rejected != null) withContext(Dispatchers.IO) { runCatching { GoogleAuthUtil.clearToken(context, rejected) } }
        val result = client.authorize(request(email)).await()
        if (result.hasResolution()) throw IOException("Google 授权需要重新确认，请在「设置」里重新连接 Google Drive。")
        val fresh = result.accessToken ?: throw IOException("Google 没有返回访问令牌，请重试。")
        token = fresh
        tokenIssuedAt = System.currentTimeMillis()
        fresh
    }

    /** Used by the player's loader threads, which cannot suspend. */
    fun accessTokenBlocking(): String = kotlinx.coroutines.runBlocking { accessToken() }

    suspend fun signOut() {
        val stale = mutex.withLock { token.also { token = null } }
        if (stale != null) withContext(Dispatchers.IO) { runCatching { GoogleAuthUtil.clearToken(context, stale) } }
        prefs.edit().clear().apply()
        _account.value = null
    }

    companion object {
        const val DRIVE_READONLY = "https://www.googleapis.com/auth/drive.readonly"
        val SCOPES = listOf(DRIVE_READONLY, "email", "profile")
        /** Google access tokens last an hour; renew well before that. */
        private const val TOKEN_REUSE_MILLIS = 45 * 60 * 1000L
    }
}

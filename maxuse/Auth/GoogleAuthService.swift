import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import GoogleSignIn
import GTMSessionFetcherCore
import Combine

@MainActor
final class GoogleAuthService: ObservableObject, AccessTokenProvider, DriveDirectoryCacheHost {
    static let driveScope = "https://www.googleapis.com/auth/drive.readonly"
    /// Existing scanned files need broader access to change their sharing permissions.
    /// Included in the unified login consent; old sessions can upgrade when needed.
    static let driveSharingScope = "https://www.googleapis.com/auth/drive"
    static let syncScope = DriveAppDataStore.scope
    @Published private(set) var accountID: String?
    /// Cross-platform sync of keys and watch history uses the hidden Drive appDataFolder.
    @Published private(set) var canSync = false
    @Published private(set) var canManageSharing = false
    @Published private(set) var displayName = ""
    @Published private(set) var isRestoring = true
    @Published private(set) var isConnecting = false
    private var refreshTask: Task<String, Error>?
    private var restoreTask: Task<Void, Never>?
    private var lastToken: String?
    private var epoch = 0
    /// Demo and screenshot identities have no Google session to restore.
    private var fixtureIdentity = false
    private var cachedClients: [String: DriveClient] = [:]
    private let sharedDirectoryCache = SharedDirectoryCacheBox()

    nonisolated func registerSharedDirectoryCache(_ cache: DriveDirectoryCache) {
        sharedDirectoryCache.register(cache)
    }

    var isConfigured: Bool {
        guard let client = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String else { return false }
        return client.hasSuffix(".apps.googleusercontent.com") && !client.contains("UNCONFIGURED") && !client.contains("YOUR_")
    }

    /// The last account is shown at once so its local library, directory and artwork caches are usable
    /// while Google refreshes the token. Drive requests wait in `accessToken` until this finishes.
    func restore() async {
        guard !fixtureIdentity else { return }
        let task: Task<Void, Never>
        if let restoreTask { task = restoreTask }
        else {
            if accountID == nil, isConfigured, let saved = Self.savedIdentity() {
                accountID = saved.accountID; displayName = saved.displayName
                canSync = saved.canSync; canManageSharing = saved.canManageSharing
            }
            task = Task { await restoreSession() }
            restoreTask = task
        }
        await task.value
    }

    private func restoreSession() async {
        defer { isRestoring = false; restoreTask = nil }
        guard isConfigured else { return }
        let capturedEpoch = epoch
        do {
            let user = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
            guard capturedEpoch == epoch else { return }
            update(user)
        } catch {
            // Offline: keep the saved identity; the next Drive request retries the restore.
            guard capturedEpoch == epoch, !Self.isNetworkFailure(error) else { return }
            // No saved session (normal first launch) or a revoked grant: show the sign-in screen.
            resetIdentity()
        }
    }

    private static func isNetworkFailure(_ error: Error) -> Bool {
        var failure: NSError? = error as NSError
        for _ in 0..<4 {
            guard let current = failure else { return false }
            if current.domain == NSURLErrorDomain { return true }
            if current.domain == "org.openid.appauth.general", current.code == -5 { return true }
            failure = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private struct SavedIdentity: Codable {
        let accountID: String
        let displayName: String
        let canSync: Bool
        let canManageSharing: Bool
    }
    /// Display state only; tokens stay in the Google SDK's Keychain storage.
    private static let identityKey = "auth.lastIdentity"
    private static func savedIdentity() -> SavedIdentity? {
        UserDefaults.standard.data(forKey: identityKey).flatMap { try? JSONDecoder().decode(SavedIdentity.self, from: $0) }
    }

    /// Connecting a content source does not create an App/cloud-download account.
    /// Sync, sharing and offline uploads request their extra permissions only when used.
    static let contentScopes = [driveScope]
    func connectDrive() async throws {
        guard !isConnecting else { return }
        guard isConfigured, let presenter = Self.presenter(),
              let clientID = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String else {
            throw CinemaError.configuration("Google Drive 连接配置不可用，请联系开发者。")
        }
        isConnecting = true; defer { isConnecting = false }
        // No server client or authorization-code exchange for browsing and playback.
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)
        let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter,
            hint: GIDSignIn.sharedInstance.currentUser?.profile?.email, additionalScopes: Self.contentScopes)
        update(result.user)
        try Task.checkCancellation()
        let scopes = result.user.grantedScopes ?? []
        guard scopes.contains(Self.driveScope) || scopes.contains(Self.driveSharingScope) else {
            throw CinemaError.configuration("尚未允许读取 Google Drive，无法浏览和播放云端视频。")
        }
    }


    /// Accounts signed in before sync existed grant the appDataFolder scope incrementally.
    func enableSync() async throws {
        guard !isConnecting else { throw CinemaError.configuration("正在连接 Google Drive，请稍后重试。") }
        guard let user = GIDSignIn.sharedInstance.currentUser, accountID != nil else { throw CinemaError.notSignedIn }
        if user.grantedScopes?.contains(Self.syncScope) == true { update(user); return }
        guard let presenter = Self.presenter() else { throw CinemaError.configuration("无法找到授权窗口，请稍后重试。") }
        isConnecting = true; defer { isConnecting = false }
        let result = try await user.addScopes([Self.syncScope], presenting: presenter)
        update(result.user)
        guard canSync else { throw CinemaError.configuration("尚未允许保存应用配置，多端同步未开启。") }
    }

    func enableVideoSharing(account: String) async throws {
        try await enableFullDriveAccess(account: account, denied: "未授予共享管理权限。你仍可在 Google Drive 中手动开启链接共享。")
    }

    /// Moving scanned files to the Drive trash needs the same full Drive scope as sharing.
    func enableDriveDeletion(account: String) async throws {
        try await enableFullDriveAccess(account: account, denied: "未授予 Drive 管理权限，无法把文件移到 Google Drive 回收站。")
    }

    private func enableFullDriveAccess(account: String, denied: String) async throws {
        guard !isConnecting else { throw CinemaError.configuration("正在连接 Google Drive，请稍后重试。") }
        guard let user = GIDSignIn.sharedInstance.currentUser, accountID == account, user.userID == account else { throw CinemaError.notSignedIn }
        if user.grantedScopes?.contains(Self.driveSharingScope) == true { return }
        guard let presenter = Self.presenter() else { throw CinemaError.configuration("无法找到授权窗口，请稍后重试。") }
        isConnecting = true; defer { isConnecting = false }
        let result = try await user.addScopes([Self.driveSharingScope], presenting: presenter)
        guard accountID == account, result.user.userID == account else { throw CinemaError.notSignedIn }
        update(result.user)
        guard result.user.grantedScopes?.contains(Self.driveSharingScope) == true else {
            throw CinemaError.configuration(denied)
        }
    }

    func client(for account: String) -> DriveClient {
        if let existing = cachedClients[account] { return existing }
        let created = DriveClient(tokens: AccountDriveTokens(auth: self, account: account),
                                  directoryCache: sharedDirectoryCache.resolve())
        cachedClients[account] = created
        return created
    }

    private func invalidateClients(keeping account: String? = nil) {
        for (key, client) in cachedClients where key != account {
            client.invalidate()
            cachedClients[key] = nil
        }
    }

    func signOut() {
        if !fixtureIdentity { GIDSignIn.sharedInstance.signOut() }
        resetIdentity()
    }

    private func resetIdentity() {
        epoch += 1
        refreshTask?.cancel(); refreshTask = nil; lastToken = nil
        invalidateClients()
        accountID = nil; displayName = ""; canSync = false; canManageSharing = false
        if !fixtureIdentity { UserDefaults.standard.removeObject(forKey: Self.identityKey) }
    }

    func revoke() async throws {
        if fixtureIdentity { signOut(); return }
        try await GIDSignIn.sharedInstance.disconnect()
        signOut()
    }

    func handle(_ url: URL) { _ = GIDSignIn.sharedInstance.handle(url) }

    /// Public sample library: isolated state, without a Google token.
    func signInForDemo() {
        fixtureIdentity = true
        accountID = DemoLibrary.account; displayName = "免登录演示账号"; isRestoring = false; canSync = true
    }

    #if DEBUG
    /// Screenshot fixtures only; never holds a token.
    func signInForPreview(accountID: String, name: String) {
        fixtureIdentity = true
        self.accountID = accountID; displayName = name; isRestoring = false
    }
    #endif

    @MainActor func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String {
        // Requests made with the saved identity wait for (or retry) the Google session restore.
        if GIDSignIn.sharedInstance.currentUser == nil, accountID != nil, !fixtureIdentity { await restore() }
        guard let user = GIDSignIn.sharedInstance.currentUser, let accountID, user.userID == accountID,
              (user.grantedScopes?.contains(Self.driveScope) == true || user.grantedScopes?.contains(Self.driveSharingScope) == true) else { throw CinemaError.notSignedIn }
        if let refreshTask { return try await refreshTask.value }
        // Concurrent 401s for the old token share one refresh, including late arrivals.
        if forceRefresh, let rejectedToken, let lastToken, rejectedToken != lastToken { return lastToken }
        let capturedEpoch = epoch
        let task = Task<String, Error> { @MainActor in
            if forceRefresh {
                guard let authorizer = user.fetcherAuthorizer as? GTMSessionFetcherAuthorizer,
                      authorizer.primeForRefresh?() == true else { throw CinemaError.notSignedIn }
                let request = NSMutableURLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files")!)
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    authorizer.authorizeRequest(request) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
                guard let authorization = request.value(forHTTPHeaderField: "Authorization"), authorization.hasPrefix("Bearer ") else {
                    throw CinemaError.notSignedIn
                }
                return String(authorization.dropFirst(7))
            }
            return try await user.refreshTokensIfNeeded().accessToken.tokenString
        }
        refreshTask = task
        do {
            let token = try await task.value
            guard capturedEpoch == epoch else { throw CinemaError.notSignedIn }
            refreshTask = nil; lastToken = token
            return token
        } catch {
            if capturedEpoch == epoch { refreshTask = nil }
            throw error
        }
    }

    private func update(_ user: GIDGoogleUser) {
        epoch += 1
        refreshTask?.cancel(); refreshTask = nil; lastToken = user.accessToken.tokenString
        invalidateClients(keeping: user.userID)
        accountID = user.userID
        canSync = user.grantedScopes?.contains(Self.syncScope) == true
        canManageSharing = user.grantedScopes?.contains(Self.driveSharingScope) == true
        displayName = user.profile?.name ?? "Google 账号"
        let saved = SavedIdentity(accountID: user.userID ?? "", displayName: displayName, canSync: canSync, canManageSharing: canManageSharing)
        if !saved.accountID.isEmpty, let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.identityKey)
        }
    }

    #if os(macOS)
    private static func presenter() -> NSWindow? {
        // A visible SwiftUI window can temporarily be neither key nor main when
        // sign-in is requested while the app is inactive.
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first {
            $0.isVisible && !$0.isMiniaturized && $0.canBecomeKey
        }
    }
    #else
    private static func presenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var controller = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        return controller
    }
    #endif
}

private final class SharedDirectoryCacheBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: DriveDirectoryCache?

    func register(_ cache: DriveDirectoryCache) {
        lock.lock(); defer { lock.unlock() }
        self.cache = cache
    }

    func resolve() -> DriveDirectoryCache {
        lock.lock(); defer { lock.unlock() }
        if let cache { return cache }
        let fallback = DriveDirectoryCache(directory: DriveDirectoryCache.defaultDirectory)
        cache = fallback
        return fallback
    }
}

/// A consent flow or account switch must never redirect a sharing mutation to another identity.
private struct AccountDriveTokens: AccessTokenProvider {
    let auth: GoogleAuthService
    let account: String
    @MainActor func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String {
        guard auth.accountID == account else { throw CinemaError.notSignedIn }
        let token = try await auth.accessToken(forceRefresh: forceRefresh, rejectedToken: rejectedToken)
        guard auth.accountID == account else { throw CinemaError.notSignedIn }
        return token
    }
}

/// Optional offline transfers need a server authorization code and write access.
extension GoogleAuthService: CloudDownloadAuthorizing {
    static let driveWriteScope = "https://www.googleapis.com/auth/drive.file"
    static let cloudDownloadScopes = [driveScope, driveWriteScope]
    static func hasCloudDownloadPermissions(_ scopes: [String]) -> Bool {
        // Google may normalize narrower Drive scopes when full Drive access is granted.
        scopes.contains(driveSharingScope) || (scopes.contains(driveScope) && scopes.contains(driveWriteScope))
    }
    func signIn(serverClientID: String) async throws -> String {
        guard !isConnecting else { throw CinemaError.configuration("正在连接 Google Drive，请稍后重试。") }
        guard isConfigured, serverClientID.hasSuffix(".apps.googleusercontent.com"),
              let presenter = Self.presenter(),
              let clientID = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String else {
            throw CinemaError.configuration("请先配置 Google 登录和服务器 Web OAuth 客户端。")
        }
        isConnecting = true; defer { isConnecting = false }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID, serverClientID: serverClientID)
        let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter,
            hint: GIDSignIn.sharedInstance.currentUser?.profile?.email, additionalScopes: Self.cloudDownloadScopes)
        update(result.user)
        try Task.checkCancellation()
        guard Self.hasCloudDownloadPermissions(result.user.grantedScopes ?? []),
              let code = result.serverAuthCode, !code.isEmpty else {
            throw CinemaError.configuration("云端下载授权尚未完成，请允许读取 Drive 和上传应用文件后重试。")
        }
        return code
    }
}

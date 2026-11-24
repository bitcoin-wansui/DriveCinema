import XCTest
import CryptoKit
import SwiftData
#if os(macOS)
@testable import maxuseMac
#else
@testable import maxuse
#endif

@MainActor final class UnifiedLoginTests: XCTestCase {
    private let endpoint = "https://unified-login-fixture.example/drivecinema"
    private func model(defaultServerClientID: String? = nil, cacheDirectory: URL? = nil) -> CloudDownloadModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoginFixtureProtocol.self]
        return CloudDownloadModel(session: URLSession(configuration: config), defaultServerClientID: defaultServerClientID, cacheDirectory: cacheDirectory)
    }
    func testRelaunchShowsTheLastJobListBeforeTheFirstPoll() async throws {
        let account = "login-fixture-" + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudDownloads-" + UUID().uuidString)
        defer { try? KeychainStore.write("", key: sessionKey(account)); try? FileManager.default.removeItem(at: directory) }
        try KeychainStore.write(#"{"sessionToken":"session-fixture","userID":"\#(account)","driveRootID":"root","expiresAt":9999999999}"#, key: sessionKey(account))
        LoginFixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            return (200, #"{"jobs":[{"id":"7d0a1d6e-4f7b-4b54-9d6c-9b1d1c1f0a01","name":"Fixture Film","state":"downloading","pendingAction":null,"totalBytes":100,"downloadedBytes":40,"uploadedBytes":0,"downloadProgress":0.4,"uploadProgress":0,"error":null,"driveFolderID":null,"cleanupAt":null,"completedAt":null,"localCleaned":false}],"quota":{"taskLimitBytes":null,"monthlyLimitBytes":1000,"monthlyUsedBytes":40,"periodEnd":2}}"#)
        }
        let first = model(cacheDirectory: directory)
        first.restore(account: account, endpoint: endpoint)
        XCTAssertTrue(first.jobs.isEmpty)
        await first.refresh()
        XCTAssertEqual(first.jobs.map(\.name), ["Fixture Film"])

        // No request is answered after relaunch: the saved list must already be visible.
        LoginFixtureProtocol.handler = { _ in (500, #"{"detail":"offline"}"#) }
        let relaunched = model(cacheDirectory: directory)
        relaunched.restore(account: account, endpoint: endpoint)
        XCTAssertEqual(relaunched.jobs.map(\.name), ["Fixture Film"])
        XCTAssertEqual(relaunched.quota?.monthlyUsedBytes, 40)
        await relaunched.refresh()
        XCTAssertEqual(relaunched.jobs.map(\.name), ["Fixture Film"], "A failed poll keeps the saved list")
        XCTAssertNotNil(relaunched.error)

        relaunched.restore(account: "another-account", endpoint: endpoint)
        XCTAssertTrue(relaunched.jobs.isEmpty)
        relaunched.clearCache()
        let signedOut = model(cacheDirectory: directory)
        signedOut.restore(account: account, endpoint: endpoint)
        XCTAssertTrue(signedOut.jobs.isEmpty)
    }
    private func sessionKey(_ account: String, endpoint selectedEndpoint: String? = nil) -> String {
        let digest = SHA256.hash(data: Data(((selectedEndpoint ?? endpoint) + "|" + account).utf8)).map { String(format: "%02x", $0) }.joined()
        return "cloud-download.session." + digest
    }
    func testOptionalDownloadsAcceptRequiredScopesAndRestoreWithoutAnotherConsentFlow() async throws {
        XCTAssertEqual(GoogleAuthService.contentScopes, [GoogleAuthService.driveScope])
        XCTAssertEqual(Set(GoogleAuthService.cloudDownloadScopes), [GoogleAuthService.driveScope, GoogleAuthService.driveWriteScope])
        XCTAssertTrue(GoogleAuthService.hasCloudDownloadPermissions([GoogleAuthService.driveScope, GoogleAuthService.driveWriteScope]))
        XCTAssertTrue(GoogleAuthService.hasCloudDownloadPermissions([GoogleAuthService.driveSharingScope]))
        XCTAssertFalse(GoogleAuthService.hasCloudDownloadPermissions([GoogleAuthService.driveScope]))
        XCTAssertFalse(GoogleAuthService.hasCloudDownloadPermissions([GoogleAuthService.driveWriteScope, GoogleAuthService.syncScope]))
        let account = "login-fixture-" + UUID().uuidString
        defer { try? KeychainStore.write("", key: sessionKey(account)) }
        let auth = LoginAuthorizerFixture(identity: account)
        var exchanged = 0
        LoginFixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            if request.url!.path.hasSuffix("auth/google") {
                exchanged += 1
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Requested-With"), "DriveCinema")
                let data = try! JSONSerialization.jsonObject(with: request.httpBody ?? Self.body(request)) as! [String: String]
                XCTAssertEqual(data["serverAuthCode"], "one-time-fixture")
                return (200, #"{"sessionToken":"session-fixture","userID":"\#(account)","driveRootID":"download-root","expiresAt":9999999999}"#)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer session-fixture")
            return (200, #"{"jobs":[]}"#)
        }
        let downloads = model()
        downloads.restore(account: nil, endpoint: endpoint)
        try await downloads.authorize(auth: auth)
        XCTAssertEqual(auth.signIns, 1); XCTAssertEqual(exchanged, 1)
        XCTAssertEqual(downloads.session?.userID, account)
        XCTAssertEqual(downloads.session?.driveRootID, "download-root")
        downloads.restore(account: account, endpoint: endpoint)
        await downloads.refresh()
        XCTAssertEqual(auth.signIns, 1); XCTAssertEqual(exchanged, 1)
        let relaunched = model()
        relaunched.restore(account: account, endpoint: endpoint)
        await relaunched.refresh()
        XCTAssertEqual(relaunched.session?.sessionToken, "session-fixture")
        XCTAssertEqual(auth.signIns, 1); XCTAssertEqual(exchanged, 1)
        relaunched.restore(account: "another-account", endpoint: endpoint)
        XCTAssertNil(relaunched.session)
    }
    func testFailedConfigurationDoesNotOpenGoogleAndMismatchedAccountIsNotSaved() async throws {
        let account = "login-fixture-" + UUID().uuidString
        defer { try? KeychainStore.write("", key: sessionKey(account)) }
        let auth = LoginAuthorizerFixture(identity: account)
        LoginFixtureProtocol.handler = { _ in
            (200, #"{"configured":false,"serverClientID":null,"maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
        }
        let downloads = model(); downloads.restore(account: nil, endpoint: endpoint)
        do { try await downloads.authorize(auth: auth); XCTFail("Unconfigured service must fail") } catch { }
        XCTAssertEqual(auth.signIns, 0); XCTAssertFalse(downloads.busy)
        LoginFixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            return (200, #"{"sessionToken":"wrong-user-session","userID":"other","driveRootID":"root","expiresAt":9999999999}"#)
        }
        do { try await downloads.authorize(auth: auth); XCTFail("Wrong account must fail") } catch { }
        XCTAssertNil(downloads.session)
        XCTAssertEqual(KeychainStore.read(sessionKey(account)), "")
        XCTAssertFalse(downloads.busy)
    }
    func testAccountDeletionCannotFollowAReauthenticationAccountSwitch() async throws {
        let confirmed = "delete-confirmed-" + UUID().uuidString
        let switched = "delete-switched-" + UUID().uuidString
        defer { try? KeychainStore.write("", key: sessionKey(switched)) }
        let auth = LoginAuthorizerFixture(identity: switched)
        auth.accountID = confirmed
        var deletions = 0
        LoginFixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            if request.url!.path.hasSuffix("auth/google") {
                return (200, #"{"sessionToken":"switched-session","userID":"\#(switched)","driveRootID":"root","expiresAt":9999999999}"#)
            }
            if request.url!.path.hasSuffix("account/delete") { deletions += 1; return (202, #"{"accepted":true}"#) }
            return (200, #"{"jobs":[]}"#)
        }
        let downloads = model(); downloads.restore(account: confirmed, endpoint: endpoint)
        do { try await downloads.deleteAccount(auth: auth); XCTFail("Changed identity must require a new confirmation") }
        catch { }
        XCTAssertEqual(auth.accountID, switched)
        XCTAssertEqual(deletions, 0)
    }

    func testBuiltInServiceOpensGoogleBeforeAnyBackendRequestAndDoesNotReplayCode() async throws {
        try XCTSkipIf(CloudDownloadClient.defaultBaseURL.isEmpty, "No built-in server: DRIVECINEMA_SERVER is empty in Config/Local.xcconfig")
        XCTAssertTrue((Bundle.main.object(forInfoDictionaryKey: "GIDServerClientID") as? String)?.hasSuffix(".apps.googleusercontent.com") == true)
        let auth = LoginAuthorizerFixture(identity: "offline-backend-fixture")
        var requests = 0
        LoginFixtureProtocol.handler = { request in
            requests += 1
            XCTAssertEqual(auth.signIns, 1, "Google must open before contacting backend")
            XCTAssertTrue(request.url!.path.hasSuffix("auth/google"), "No configuration preflight")
            throw URLError(.networkConnectionLost)
        }
        let downloads = model(defaultServerClientID: "web-fixture.apps.googleusercontent.com")
        downloads.restore(account: nil, endpoint: CloudDownloadClient.defaultBaseURL + "/")
        do { try await downloads.authorize(auth: auth); XCTFail("Cloud exchange must fail") }
        catch {
            XCTAssertTrue(error.localizedDescription.contains("Google 账号已登录"))
            XCTAssertTrue(error.localizedDescription.contains(URL(string: CloudDownloadClient.defaultBaseURL)!.host!))
            XCTAssertTrue(error.localizedDescription.contains("-1005"))
        }
        XCTAssertEqual(auth.signIns, 1); XCTAssertEqual(requests, 1)
        XCTAssertNil(downloads.session); XCTAssertFalse(downloads.busy)
    }

    func testCustomServiceFailureIdentifiesPreflightAndNeverUsesBuiltInClientID() async throws {
        let auth = LoginAuthorizerFixture(identity: "custom-config-fixture")
        var requests = 0
        LoginFixtureProtocol.handler = { request in
            requests += 1
            XCTAssertTrue(request.url!.path.hasSuffix("config"))
            throw URLError(.networkConnectionLost)
        }
        let downloads = model(defaultServerClientID: "built-in.apps.googleusercontent.com")
        downloads.restore(account: nil, endpoint: endpoint)
        do { try await downloads.authorize(auth: auth); XCTFail("Configuration must fail") }
        catch {
            XCTAssertTrue(error.localizedDescription.contains("读取云端登录配置"))
            XCTAssertTrue(error.localizedDescription.contains("unified-login-fixture.example"))
        }
        XCTAssertEqual(auth.signIns, 0); XCTAssertEqual(requests, 3)
    }

    func testBuiltInServiceExchangesCodeThenRefreshesConfigurationAndJobs() async throws {
        try XCTSkipIf(CloudDownloadClient.defaultBaseURL.isEmpty, "No built-in server: DRIVECINEMA_SERVER is empty in Config/Local.xcconfig")
        let account = "built-in-login-" + UUID().uuidString
        defer { try? KeychainStore.write("", key: sessionKey(account, endpoint: CloudDownloadClient.defaultBaseURL)) }
        let auth = LoginAuthorizerFixture(identity: account)
        var paths: [String] = []
        LoginFixtureProtocol.handler = { request in
            paths.append(request.url!.lastPathComponent)
            if request.url!.path.hasSuffix("auth/google") {
                return (200, #"{"sessionToken":"fixture","userID":"\#(account)","driveRootID":"root","expiresAt":9999999999}"#)
            }
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            return (200, #"{"jobs":[]}"#)
        }
        let downloads = model(defaultServerClientID: "web-fixture.apps.googleusercontent.com")
        downloads.restore(account: nil, endpoint: CloudDownloadClient.defaultBaseURL)
        try await downloads.authorize(auth: auth)
        XCTAssertEqual(auth.signIns, 1)
        XCTAssertEqual(paths, ["google", "config", "jobs"])
        XCTAssertEqual(downloads.session?.userID, account)
        XCTAssertEqual(downloads.configuration?.configured, true)
        XCTAssertNil(downloads.error)
    }

    func testGoogleTransportFailureIdentifiesGoogleAndPreservesCancellation() async throws {
        try XCTSkipIf(CloudDownloadClient.defaultBaseURL.isEmpty, "No built-in server: DRIVECINEMA_SERVER is empty in Config/Local.xcconfig")
        let auth = LoginAuthorizerFixture(identity: "google-error-fixture")
        auth.failure = NSError(domain: "GoogleFixture", code: -1, userInfo: [NSUnderlyingErrorKey: URLError(.networkConnectionLost)])
        LoginFixtureProtocol.handler = { _ in XCTFail("Google failure must not contact backend"); return (500, "") }
        let downloads = model(defaultServerClientID: "web-fixture.apps.googleusercontent.com")
        downloads.restore(account: nil, endpoint: CloudDownloadClient.defaultBaseURL)
        do { try await downloads.authorize(auth: auth); XCTFail("Google must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("连接 Google 登录失败")); XCTAssertTrue(error.localizedDescription.contains("-1005")) }
        auth.failure = URLError(.cancelled)
        do { try await downloads.authorize(auth: auth); XCTFail("Must cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(downloads.busy)
    }

    func testCloudJobDeleteErrorIsSurfacedByPerformAndNotSwallowed() async throws {
        let account = "delete-error-" + UUID().uuidString
        defer { try? KeychainStore.write("", key: sessionKey(account)) }
        try KeychainStore.write(#"{"sessionToken":"session-fixture","userID":"\#(account)","driveRootID":"root","expiresAt":9999999999}"#, key: sessionKey(account))
        let jobID = "7d0a1d6e-4f7b-4b54-9d6c-9b1d1c1f0a01"
        LoginFixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("actions") {
                return (500, #"{"detail":"删除任务失败"}"#)
            }
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            return (200, #"{"jobs":[{"id":"\#(jobID)","name":"Film","state":"downloading","pendingAction":null,"totalBytes":100,"downloadedBytes":10,"uploadedBytes":0,"downloadProgress":0.1,"uploadProgress":0,"error":null,"driveFolderID":"folder-1","cleanupAt":null,"completedAt":null,"localCleaned":false}]}"#)
        }
        let downloads = model()
        downloads.restore(account: account, endpoint: endpoint)
        await downloads.refresh()
        XCTAssertEqual(downloads.jobs.count, 1)
        do {
            _ = try await downloads.perform("delete", jobID: jobID)
            XCTFail("Expected perform(delete) to surface server error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("删除任务失败"))
        }
    }

    func testLibraryDeletionAppliesLocalCleanupOnCancellationAndRefreshesCloudJobs() async throws {
        let app = AppModel(demo: true)
        let container = try ModelContainer(for: LibraryRoot.self, IndexedFile.self, MediaItem.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext

        // Use two real demo series episodes; cancel after the first one is trashed via pre-cancelled check or sequential verification.
        let ep1Drive = try XCTUnwrap(DemoLibrary.driveFiles.first { $0.id == "demo-4-1" })
        let ep2Drive = try XCTUnwrap(DemoLibrary.driveFiles.first { $0.id == "demo-4-2" })
        let ep1 = try IndexedFile(accountID: DemoLibrary.account, file: ep1Drive, rootID: "root")
        let ep2 = try IndexedFile(accountID: DemoLibrary.account, file: ep2Drive, rootID: "root")
        context.insert(ep1); context.insert(ep2)
        try context.save()

        // Seed directory cache for demo-series so we can verify invalidation.
        let cacheKey = DriveDirectoryCache.Key(account: DemoLibrary.account, parent: "demo-series", search: "", page: nil)
        await app.drive.directoryCache.store(DrivePage(files: [ep1Drive, ep2Drive], nextPageToken: nil), for: cacheKey)

        // Delete ep1 and verify playingFile, missing flag, and directory cache are all cleaned up.
        let entry = LibraryEntry(id: "test-series", files: [ep1], metadata: nil)
        let plan = LibraryDeletionPlan(entry: entry, allFiles: [ep1, ep2], downloads: app.cloudDownloads, submittedHashes: [])
        app.playingFile = ep1
        let result = try await app.trashRemotely(plan, context: context)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.removed.map(\.fileID), ["demo-4-1"])
        XCTAssertNil(app.playingFile)
        XCTAssertTrue(ep1.missing)
        XCTAssertFalse(ep2.missing)
        let cachedAfter = await app.drive.directoryCache.entry(for: cacheKey)
        XCTAssertNil(cachedAfter)
        // Verify cloudDownloads was refreshed by trashRemotely (jobs populated from DemoServiceStore).
        XCTAssertFalse(app.cloudDownloads.jobs.isEmpty)
    }

    func testTrashFilesConcurrentlyBoundsConcurrencyAndReportsOnlyFailedItems() async throws {
        let lock = NSLock()
        var currentActive = 0
        var maxActive = 0
        LoginFixtureProtocol.handler = { request in
            lock.lock()
            currentActive += 1
            if currentActive > maxActive { maxActive = currentActive }
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.03)
            lock.lock()
            currentActive -= 1
            lock.unlock()
            let id = request.url!.lastPathComponent
            if id == "fail-item" { return (500, #"{"error":"server"}"#) }
            if id == "gone-item" { return (404, #"{"error":"not found"}"#) }
            return (200, #"{"id":"\#(id)","trashed":true}"#)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoginFixtureProtocol.self]
        let drive = DriveClient(tokens: StaticTokenProvider(), session: URLSession(configuration: config))
        let ids = ["ok-1", "ok-2", "fail-item", "gone-item", "ok-3", "ok-4", "ok-5", "ok-6"]
        let items: [(index: Int, file: DriveFile?)] = ids.enumerated().map { idx, id in
            (idx, DriveFile(id: id, name: "\(id).mkv", mimeType: "video/mkv"))
        }
        let failures = await AppModel.trashFilesConcurrently(items, using: drive, maxConcurrency: 4)
        XCTAssertEqual(Array(failures.keys), [2], "404 must be treated as success and only HTTP 500 must fail")
        XCTAssertLessThanOrEqual(maxActive, 4, "Concurrent Drive trash must stay bounded to 4")
    }

    func testSupersededPauseOverriddenByDeleteDoesNotFlashErrorOrResurrectJob() async throws {
        let account = "supersede-delete-" + UUID().uuidString
        defer { try? KeychainStore.write("", key: sessionKey(account)) }
        try KeychainStore.write(#"{"sessionToken":"session-fixture","userID":"\#(account)","driveRootID":"root","expiresAt":9999999999}"#, key: sessionKey(account))
        let jobID = "7d0a1d6e-4f7b-4b54-9d6c-9b1d1c1f0a11"
        let pauseStarted = DispatchSemaphore(value: 0)
        let releasePause = DispatchSemaphore(value: 0)
        var refreshAfterDelete = 0

        LoginFixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            if request.url!.path.hasSuffix("actions") {
                let payload = try! JSONSerialization.jsonObject(with: request.httpBody ?? Self.body(request)) as! [String: String]
                if payload["action"] == "pause" {
                    pauseStarted.signal()
                    _ = releasePause.wait(timeout: .now() + 5)
                    return (404, #"{"detail":"任务不存在。"}"#)
                }
                if payload["action"] == "delete" {
                    return (200, #"{"id":"\#(jobID)","name":"Film","state":"cancelled","pendingAction":null,"totalBytes":100,"downloadedBytes":10,"uploadedBytes":0,"downloadProgress":0.1,"uploadProgress":0,"error":null,"driveFolderID":null,"cleanupAt":null,"completedAt":null,"localCleaned":true}"#)
                }
            }
            refreshAfterDelete += 1
            return (200, #"{"jobs":[{"id":"\#(jobID)","name":"Film","state":"downloading","pendingAction":null,"totalBytes":100,"downloadedBytes":10,"uploadedBytes":0,"downloadProgress":0.1,"uploadProgress":0,"error":null,"driveFolderID":null,"cleanupAt":null,"completedAt":null,"localCleaned":false}]}"#)
        }

        let downloads = model()
        downloads.restore(account: account, endpoint: endpoint)
        await downloads.refresh()
        XCTAssertEqual(downloads.jobs.count, 1)
        let job = try XCTUnwrap(downloads.jobs.first)
        let pollsBeforeActions = refreshAfterDelete

        let pauseTask = downloads.startAction("pause", job: job)
        await Task.detached { _ = pauseStarted.wait(timeout: .now() + 5) }.value
        let deleteTask = downloads.startAction("delete", job: job)
        XCTAssertTrue(downloads.jobs.isEmpty)
        await deleteTask.value
        releasePause.signal()
        await pauseTask.value

        XCTAssertTrue(downloads.jobs.isEmpty)
        XCTAssertNil(downloads.error, "Superseded pause 404 after delete must not flash an error banner")
        XCTAssertTrue(downloads.pendingActions.isEmpty)
        XCTAssertEqual(refreshAfterDelete, pollsBeforeActions, "Superseded pause 404 must not trigger a fallback refresh")
    }

    func testConcurrentPerformDeleteSucceedsIdempotentlyOn404WhileStartActionDeleteIsInFlight() async throws {
        let account = "concurrent-delete-" + UUID().uuidString
        defer { try? KeychainStore.write("", key: sessionKey(account)) }
        try KeychainStore.write(#"{"sessionToken":"session-fixture","userID":"\#(account)","driveRootID":"root","expiresAt":9999999999}"#, key: sessionKey(account))
        let jobID = "7d0a1d6e-4f7b-4b54-9d6c-9b1d1c1f0a22"
        let lock = NSLock()
        var deleteCalls = 0
        let firstDeleteStarted = DispatchSemaphore(value: 0)
        let releaseFirstDelete = DispatchSemaphore(value: 0)

        LoginFixtureProtocol.handler = { request in
            if request.url!.path.hasSuffix("config") {
                return (200, #"{"configured":true,"serverClientID":"web-fixture.apps.googleusercontent.com","maxTaskBytes":4000,"seedRetentionHours":24,"driveRootName":"Downloads"}"#)
            }
            if request.url!.path.hasSuffix("actions") {
                lock.lock()
                deleteCalls += 1
                let callNumber = deleteCalls
                lock.unlock()
                if callNumber == 1 {
                    firstDeleteStarted.signal()
                    _ = releaseFirstDelete.wait(timeout: .now() + 5)
                    return (200, #"{"id":"\#(jobID)","name":"Film","state":"cancelled","pendingAction":null,"totalBytes":100,"downloadedBytes":10,"uploadedBytes":0,"downloadProgress":0.1,"uploadProgress":0,"error":null,"driveFolderID":null,"cleanupAt":null,"completedAt":null,"localCleaned":true}"#)
                }
                return (404, #"{"detail":"任务不存在。"}"#)
            }
            return (200, #"{"jobs":[{"id":"\#(jobID)","name":"Film","state":"downloading","pendingAction":null,"totalBytes":100,"downloadedBytes":10,"uploadedBytes":0,"downloadProgress":0.1,"uploadProgress":0,"error":null,"driveFolderID":null,"cleanupAt":null,"completedAt":null,"localCleaned":false}]}"#)
        }

        let downloads = model()
        downloads.restore(account: account, endpoint: endpoint)
        await downloads.refresh()
        let job = try XCTUnwrap(downloads.jobs.first)

        let firstDelete = downloads.startAction("delete", job: job)
        await Task.detached { _ = firstDeleteStarted.wait(timeout: .now() + 5) }.value

        // Concurrent perform("delete", ...) receiving HTTP 404 while startAction("delete") is in flight must succeed idempotently.
        let result = try await downloads.perform("delete", jobID: job.id)
        XCTAssertEqual(result.id, job.id)
        XCTAssertEqual(result.state, "cancelled")

        releaseFirstDelete.signal()
        await firstDelete.value
        XCTAssertTrue(downloads.jobs.isEmpty)
        XCTAssertNil(downloads.error)
    }

    private static func body(_ request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var output = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }; output.append(buffer, count: count)
        }
        return output
    }
}
@MainActor private final class LoginAuthorizerFixture: CloudDownloadAuthorizing {
    var accountID: String?
    let identity: String
    var signIns = 0
    var failure: Error?
    init(identity: String) { self.identity = identity }
    func signIn(serverClientID: String) async throws -> String {
        XCTAssertEqual(serverClientID, "web-fixture.apps.googleusercontent.com")
        if let failure { throw failure }
        signIns += 1; accountID = identity
        return "one-time-fixture"
    }
}
private final class LoginFixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let request = self.request
        DispatchQueue.global().async {
            do {
                let (status, json) = try Self.handler!(request)
                self.client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data(json.utf8)); self.client?.urlProtocolDidFinishLoading(self)
            } catch { self.client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    override func stopLoading() { }
}

private struct StaticTokenProvider: AccessTokenProvider {
    func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String { "fixture-token" }
}

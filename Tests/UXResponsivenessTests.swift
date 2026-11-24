import XCTest
@testable import DriveCinemaCore

final class UXResponsivenessTests: XCTestCase {
    private func makeJob(
        id: String,
        name: String = "Movie",
        state: String = "downloading",
        pendingAction: String? = nil,
        error: String? = nil,
        localCleaned: Bool = false,
        downloadRate: Int64? = 12_000
    ) -> CloudDownloadJob {
        CloudDownloadJob(
            id: id,
            name: name,
            state: state,
            pendingAction: pendingAction,
            totalBytes: 1_000_000,
            downloadedBytes: 250_000,
            uploadedBytes: 0,
            downloadProgress: 0.25,
            uploadProgress: 0,
            error: error,
            driveFolderID: state == "uploaded" ? "folder-\(id)" : nil,
            cleanupAt: nil,
            completedAt: state == "uploaded" ? 1_700_000_000 : nil,
            localCleaned: localCleaned,
            downloadRate: downloadRate,
            uploadRate: nil,
            infoHash: nil
        )
    }

    private func makeCloudClient(session: URLSession? = nil) throws -> CloudDownloadClient {
        if let session {
            return try CloudDownloadClient(baseURL: "https://download.example/drivecinema/", session: session)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return try CloudDownloadClient(baseURL: "https://download.example/drivecinema/", session: URLSession(configuration: config))
    }

    func testOptimisticDeleteAndAntiResurrectionPollingSequenceGuard() {
        let a = makeJob(id: "11111111-1111-4111-8111-111111111111", name: "Alpha")
        let b = makeJob(id: "22222222-2222-4222-8222-222222222222", name: "Beta")
        let c = makeJob(id: "33333333-3333-4333-8333-333333333333", name: "Gamma")

        var state = CloudDownloadListState()
        state.reset(jobs: [a, b, c])

        // Poll 1 starts BEFORE delete.
        let poll1 = state.beginPoll()

        // User taps Delete on Beta -> removed immediately.
        guard let op = state.beginDelete(jobID: b.id) else {
            XCTFail("Expected pending delete token")
            return
        }
        XCTAssertEqual(state.jobs.map(\.id), [a.id, c.id])
        // Duplicate delete while already in flight is a no-op.
        XCTAssertNil(state.beginDelete(jobID: b.id))

        // Poll 2 starts WHILE delete is still in flight.
        let poll2 = state.beginPoll()

        // Poll 1 resolves containing Beta -> must NOT resurrect Beta.
        let afterPoll1 = state.applyPoll([a, b, c], pollSeq: poll1)
        XCTAssertEqual(afterPoll1.map(\.id), [a.id, c.id])

        // Remote delete succeeds -> commit records deletedAtSeq > poll2.
        state.commitDelete(jobID: b.id, token: op.token)
        XCTAssertNil(state.pendingDeletes[b.id])
        XCTAssertNotNil(state.deletedAtSeq[b.id])
        XCTAssertGreaterThan(state.deletedAtSeq[b.id] ?? 0, poll2)

        // Poll 2 resolves still containing Beta -> must STILL NOT resurrect Beta.
        let afterPoll2 = state.applyPoll([a, b, c], pollSeq: poll2)
        XCTAssertEqual(afterPoll2.map(\.id), [a.id, c.id])

        // Poll 3 starts AFTER delete committed and returns [a, c] -> prunes deletedAtSeq.
        let poll3 = state.beginPoll()
        let afterPoll3 = state.applyPoll([a, c], pollSeq: poll3)
        XCTAssertEqual(afterPoll3.map(\.id), [a.id, c.id])
        XCTAssertNil(state.deletedAtSeq[b.id])
    }

    func testOptimisticDeleteRollbackRestoresPriorIndex() {
        let a = makeJob(id: "11111111-1111-4111-8111-111111111111", name: "Alpha")
        let b = makeJob(id: "22222222-2222-4222-8222-222222222222", name: "Beta")
        let c = makeJob(id: "33333333-3333-4333-8333-333333333333", name: "Gamma")

        var state = CloudDownloadListState()
        state.reset(jobs: [a, b, c])

        let opB = try! XCTUnwrap(state.beginDelete(jobID: b.id))
        XCTAssertEqual(state.jobs.map(\.id), [a.id, c.id])

        // Rollback puts Beta back at its original index (1).
        let restored = state.rollbackDelete(jobID: b.id, token: opB.token)
        XCTAssertEqual(restored?.id, b.id)
        XCTAssertEqual(state.jobs.map(\.id), [a.id, b.id, c.id])

        // Even if the list shrank while delete was in flight, rollback clamps safely.
        let opC = try! XCTUnwrap(state.beginDelete(jobID: c.id))
        let poll = state.beginPoll()
        state.applyPoll([a], pollSeq: poll)
        XCTAssertEqual(state.jobs.map(\.id), [a.id])
        let restoredC = state.rollbackDelete(jobID: c.id, token: opC.token)
        XCTAssertEqual(restoredC?.id, c.id)
        XCTAssertEqual(state.jobs.map(\.id), [a.id, c.id])
    }

    func testOptimisticNonDeleteMutationsPollingGuardAndRollback() {
        let downloading = makeJob(id: "11111111-1111-4111-8111-111111111111", state: "downloading", downloadRate: 50_000)
        let failed = makeJob(id: "22222222-2222-4222-8222-222222222222", state: "failed", error: "Tracker error", downloadRate: nil)
        let uploaded = makeJob(id: "33333333-3333-4333-8333-333333333333", state: "uploaded", localCleaned: false, downloadRate: nil)

        var state = CloudDownloadListState()
        state.reset(jobs: [downloading, failed, uploaded])

        let stalePoll = state.beginPoll()

        // Pause -> optimistic paused & cleared rate.
        let pauseOp = try! XCTUnwrap(state.beginMutation(action: "pause", jobID: downloading.id))
        XCTAssertEqual(state.jobs[0].state, "paused")
        XCTAssertNil(state.jobs[0].downloadRate)

        // Retry -> optimistic queued & cleared error.
        let retryOp = try! XCTUnwrap(state.beginMutation(action: "retry", jobID: failed.id))
        XCTAssertEqual(state.jobs[1].state, "queued")
        XCTAssertNil(state.jobs[1].error)

        // Cleanup -> optimistic localCleaned = true.
        let cleanupOp = try! XCTUnwrap(state.beginMutation(action: "cleanup", jobID: uploaded.id))
        XCTAssertTrue(state.jobs[2].localCleaned)

        // Stale poll resolves while mutations are in flight -> optimistic states survive.
        state.applyPoll([downloading, failed, uploaded], pollSeq: stalePoll)
        XCTAssertEqual(state.jobs[0].state, "paused")
        XCTAssertEqual(state.jobs[1].state, "queued")
        XCTAssertTrue(state.jobs[2].localCleaned)

        // Server responds to pause with pendingAction = "pause" while worker processes it.
        let pollDuringPost = state.beginPoll()
        let serverPausedPending = makeJob(id: downloading.id, state: "downloading", pendingAction: "pause", downloadRate: nil)
        state.commitMutation(jobID: downloading.id, token: pauseOp.token, serverJob: serverPausedPending)
        XCTAssertEqual(state.jobs[0].pendingAction, "pause")

        // Stale poll that started before commitMutation must NOT wipe out serverPausedPending.
        state.applyPoll([downloading, failed, uploaded], pollSeq: pollDuringPost)
        XCTAssertEqual(state.jobs[0].pendingAction, "pause")

        // Retry fails -> rollback restores original failed state and error.
        state.rollbackMutation(jobID: failed.id, token: retryOp.token)
        XCTAssertEqual(state.jobs[1].state, "failed")
        XCTAssertEqual(state.jobs[1].error, "Tracker error")

        // Commit cleanup and verify fresh poll accepts server truth.
        let serverCleaned = makeJob(id: uploaded.id, state: "uploaded", localCleaned: true, downloadRate: nil)
        state.commitMutation(jobID: uploaded.id, token: cleanupOp.token, serverJob: serverCleaned)
        let freshPoll = state.beginPoll()
        let finalPaused = makeJob(id: downloading.id, state: "paused", pendingAction: nil, downloadRate: nil)
        state.applyPoll([finalPaused, failed, serverCleaned], pollSeq: freshPoll)
        XCTAssertEqual(state.jobs[0].state, "paused")
        XCTAssertNil(state.jobs[0].pendingAction)
        XCTAssertTrue(state.jobs[2].localCleaned)
    }

    func testRecentlyAddedJobSurvivesStaleInFlightPoll() {
        let existing = makeJob(id: "11111111-1111-4111-8111-111111111111", name: "Existing")
        let added = makeJob(id: "22222222-2222-4222-8222-222222222222", name: "Added", state: "queued")

        var state = CloudDownloadListState()
        state.reset(jobs: [existing])

        let stalePoll = state.beginPoll()
        state.recordAdded(added)
        XCTAssertEqual(state.jobs.map(\.id), [added.id, existing.id])

        // Stale poll without `added` must NOT erase the newly added job.
        state.applyPoll([existing], pollSeq: stalePoll)
        XCTAssertEqual(state.jobs.map(\.id), [added.id, existing.id])

        // Subsequent poll includes `added` and reconciles normally.
        let nextPoll = state.beginPoll()
        state.applyPoll([added, existing], pollSeq: nextPoll)
        XCTAssertEqual(state.jobs.map(\.id), [added.id, existing.id])
    }

    func testPerformActionTreatsDelete404AsIdempotentSuccess() async throws {
        let client = try makeCloudClient()
        let jobID = "1b70a5b3-c911-4cf3-99b4-690127637a5c"

        MockURLProtocol.install { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/drivecinema/v1/jobs/\(jobID)/actions")
            return (404, [:], Data(#"{"detail":"任务不存在。"}"#.utf8))
        }

        let deleteOutcome = try await client.performAction("delete", jobID: jobID, token: "session-fixture")
        if case .alreadyDeleted = deleteOutcome {
            // Expected idempotent success.
        } else {
            XCTFail("Expected .alreadyDeleted for HTTP 404 on delete")
        }

        // Non-delete action on 404 still fails with the server's detail message.
        do {
            _ = try await client.performAction("pause", jobID: jobID, token: "session-fixture")
            XCTFail("Expected error for 404 on pause")
        } catch {
            XCTAssertEqual(error.localizedDescription, "任务不存在。")
        }

        // Delete on HTTP 500 still throws so callers roll back.
        MockURLProtocol.install { _ in (500, [:], Data(#"{"detail":"服务器内部错误"}"#.utf8)) }
        do {
            _ = try await client.performAction("delete", jobID: jobID, token: "session-fixture")
            XCTFail("Expected error for 500 on delete")
        } catch {
            XCTAssertEqual(error.localizedDescription, "服务器内部错误")
        }
    }

    func testCloudDownloadClientReusesSessionAndPreservesInjectedSession() async throws {
        // Owned session keeps stable identity across calls.
        let ownedClient = try CloudDownloadClient(baseURL: "https://download.example/drivecinema/")
        let firstID = ownedClient.sessionObjectIdentifier
        XCTAssertEqual(firstID, ownedClient.sessionObjectIdentifier)
        ownedClient.invalidate()

        // Injected session is reused and NOT invalidated by client.invalidate().
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let injectedSession = URLSession(configuration: config)
        defer { injectedSession.invalidateAndCancel() }

        let client = try makeCloudClient(session: injectedSession)
        XCTAssertEqual(client.sessionObjectIdentifier, ObjectIdentifier(injectedSession))
        client.invalidate()

        MockURLProtocol.install { _ in (200, [:], Data(#"{"jobs":[]}"#.utf8)) }
        let (jobs, _) = try await client.jobs(token: "session-fixture")
        XCTAssertTrue(jobs.isEmpty)
    }

    func testDriveClientSharesDirectoryCacheViaHostAndReusesSession() async throws {
        final class MockCacheHost: AccessTokenProvider, DriveDirectoryCacheHost, @unchecked Sendable {
            private let lock = NSLock()
            private var sharedCache: DriveDirectoryCache?
            func registerSharedDirectoryCache(_ cache: DriveDirectoryCache) {
                lock.lock(); defer { lock.unlock() }
                sharedCache = cache
            }
            func currentCache() -> DriveDirectoryCache? {
                lock.lock(); defer { lock.unlock() }
                return sharedCache
            }
            func accessToken(forceRefresh: Bool, rejectedToken: String?) async throws -> String { "token" }
        }

        let host = MockCacheHost()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let injectedSession = URLSession(configuration: config)
        defer { injectedSession.invalidateAndCancel() }

        let primaryCache = DriveDirectoryCache()
        let primaryClient = DriveClient(tokens: host, session: injectedSession, directoryCache: primaryCache)
        let registered = try XCTUnwrap(host.currentCache())
        XCTAssertTrue(registered === primaryCache)
        XCTAssertEqual(primaryClient.sessionObjectIdentifier, ObjectIdentifier(injectedSession))

        let perAccountClient = DriveClient(tokens: host, session: injectedSession, directoryCache: registered)
        let perAccountCache = await perAccountClient.directoryCache
        let primaryClientCache = await primaryClient.directoryCache
        XCTAssertTrue(perAccountCache === primaryClientCache)

        // Populate directory cache via primary client, evict via per-account client -> immediately gone from primary.
        let key = DriveDirectoryCache.Key(account: "acc-1", parent: "folder-1", search: "", page: nil)
        let file = DriveFile(id: "f1", name: "Movie.mkv", mimeType: "video/x-matroska", size: "100")
        await primaryClient.directoryCache.store(DrivePage(files: [file], nextPageToken: nil), for: key)
        let cachedBefore = await primaryClient.directoryCache.entry(for: key)
        XCTAssertNotNil(cachedBefore)

        await perAccountClient.directoryCache.removeDirectory(account: "acc-1", parent: "folder-1")
        let cachedAfter = await primaryClient.directoryCache.entry(for: key)
        XCTAssertNil(cachedAfter)

        // Owned session invalidation hook works without touching injected sessions.
        let ownedDriveClient = DriveClient(tokens: host)
        XCTAssertEqual(ownedDriveClient.sessionObjectIdentifier, ownedDriveClient.sessionObjectIdentifier)
        ownedDriveClient.invalidate()
        perAccountClient.invalidate()
        MockURLProtocol.install { _ in
            (200, [:], Data(#"{"id":"f1","name":"Movie.mkv","mimeType":"video/x-matroska","size":"100"}"#.utf8))
        }
        let fetched = try await primaryClient.file(id: "f1")
        XCTAssertEqual(fetched.id, "f1")
    }

    func testDriveSharingOneRTTPublishAndRevokeWithIdempotent404() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let client = DriveClient(tokens: MockTokens(), session: URLSession(configuration: config))

        let video = DriveFile(
            id: "video-1",
            name: "Movie.mkv",
            mimeType: "video/x-matroska",
            size: "100",
            capabilities: .init(canDownload: true, canShare: true),
            resourceKey: "rk_1",
            ownedByMe: true,
            copyRequiresWriterPermission: false
        )
        let initialState = DriveSharingState(file: video, permissions: [])

        // Publish using known state -> strictly 1 POST RTT, 0 GET RTTs.
        var methods: [String] = []
        MockURLProtocol.install { request in
            methods.append(request.httpMethod ?? "GET")
            return (200, [:], Data(#"{"id":"perm-1","type":"anyone","role":"reader","allowFileDiscovery":false}"#.utf8))
        }
        let created = try await client.publishVideo(using: initialState)
        XCTAssertEqual(created?.id, "perm-1")
        XCTAssertEqual(methods, ["POST"])

        let publishedState = initialState.adding(try XCTUnwrap(created))
        XCTAssertTrue(publishedState.isPublic)

        // Revoke using known state -> strictly 1 DELETE RTT, 0 GET RTTs.
        methods = []
        MockURLProtocol.install { request in
            methods.append(request.httpMethod ?? "GET")
            return (204, [:], Data())
        }
        try await client.revokePublishedVideo(using: publishedState, permissionID: "perm-1")
        XCTAssertEqual(methods, ["DELETE"])

        let revokedState = publishedState.removing(permissionID: "perm-1")
        XCTAssertFalse(revokedState.isPublic)

        // HTTP 404 on DELETE is treated as idempotent success.
        MockURLProtocol.install { _ in (404, [:], Data()) }
        try await client.revokePublishedVideo(using: publishedState, permissionID: "perm-1")

        // Inherited permission is rejected BEFORE issuing DELETE.
        let inherited = DrivePermission(id: "perm-inh", type: "anyone", role: "reader", permissionDetails: [.init(inherited: true)])
        let inheritedState = DriveSharingState(file: video, permissions: [inherited])
        MockURLProtocol.install { _ in
            XCTFail("Must not send network request for inherited permission")
            return (500, [:], Data())
        }
        do {
            try await client.revokePublishedVideo(using: inheritedState, permissionID: "perm-inh")
            XCTFail("Expected inherited permission rejection")
        } catch {
            // Expected.
        }
    }
}

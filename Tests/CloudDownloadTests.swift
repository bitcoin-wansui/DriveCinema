import XCTest
@testable import DriveCinemaCore

final class CloudDownloadTests: XCTestCase {
    private func client() throws -> CloudDownloadClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        return try CloudDownloadClient(baseURL: "https://download.example/drivecinema/", session: URLSession(configuration: config))
    }
    private let job = #"{"id":"1b70a5b3-c911-4cf3-99b4-690127637a5c","name":"Movie","state":"uploading","pendingAction":null,"totalBytes":100,"downloadedBytes":100,"uploadedBytes":40,"downloadProgress":1,"uploadProgress":0.4,"error":null,"driveFolderID":"folder","cleanupAt":null,"completedAt":null,"localCleaned":false}"#
    func testBackendPrefixAndSessionArePreservedAndDownloadIsNotUpload() async throws {
        MockURLProtocol.install { request in
            XCTAssertEqual(request.url?.absoluteString, "https://download.example/drivecinema/v1/jobs")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer session-fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Requested-With"), "DriveCinema")
            return (200, [:], Data(("{\"jobs\":[" + self.job + "]}").utf8))
        }
        let (jobs, quota) = try await client().jobs(token: "session-fixture")
        XCTAssertNil(quota)
        XCTAssertEqual(jobs.first?.downloadProgress, 1)
        XCTAssertEqual(jobs.first?.uploadProgress, 0.4)
        XCTAssertEqual(jobs.first?.state, "uploading")
    }
    func testAccountDeletionUsesAuthenticatedPostAndRequiresAcceptance() async throws {
        MockURLProtocol.install { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/drivecinema/v1/account/delete")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer deletion-fixture")
            return (202, [:], Data(#"{"accepted":true}"#.utf8))
        }
        try await client().deleteAccount(token: "deletion-fixture")
        MockURLProtocol.install { _ in (202, [:], Data(#"{"accepted":false}"#.utf8)) }
        do { try await client().deleteAccount(token: "deletion-fixture"); XCTFail("Must not report acceptance") }
        catch { }
    }
    func testAccountQuotaDecodesUnlimitedAsNil() async throws {
        MockURLProtocol.install { _ in
            (200, [:], Data(#"{"jobs":[],"quota":{"taskLimitBytes":null,"monthlyLimitBytes":21474836480,"monthlyUsedBytes":5,"periodStart":1,"periodEnd":2}}"#.utf8))
        }
        let quota = try await client().jobs(token: "session-fixture").quota
        XCTAssertEqual(quota, CloudDownloadQuota(taskLimitBytes: nil, monthlyLimitBytes: 21474836480, monthlyUsedBytes: 5, periodEnd: 2))
    }
    func testOAuthCodeExchangeAndConfigurationNeverCarryAdministrativeCredentials() async throws {
        MockURLProtocol.install { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            if request.url!.path.hasSuffix("config") {
                return (200, [:], Data(#"{"configured":true,"serverClientID":"web.apps.googleusercontent.com","maxTaskBytes":2147483648,"seedRetentionHours":24,"driveRootName":"DriveCinema 下载"}"#.utf8))
            }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/drivecinema/v1/auth/google")
            return (200, [:], Data(#"{"sessionToken":"fixture-session","userID":"alpha","driveRootID":"root","expiresAt":9999999999}"#.utf8))
        }
        let client = try client()
        let configuration = try await client.configuration()
        XCTAssertTrue(configuration.configured); XCTAssertEqual(configuration.seedRetentionHours, 24)
        let session = try await client.authorize(code: "one-time-fixture-code")
        XCTAssertEqual(session.userID, "alpha"); XCTAssertEqual(session.driveRootID, "root")
    }
    func testUnsafeBackendAddressesAndInvalidJobIDsAreRejectedBeforeRequest() async throws {
        for url in ["http://203.0.113.10:9091/transmission/rpc","https://user:pass@example.com","https://example.com/?token=secret"] {
            XCTAssertThrowsError(try CloudDownloadClient(baseURL: url))
        }
        MockURLProtocol.install { _ in XCTFail("Must not request invalid ID"); return (500, [:], Data()) }
        do { _ = try await client().action("cleanup", jobID: "../../other-user", token: "session"); XCTFail("Expected invalid ID") }
        catch { XCTAssertEqual(error.localizedDescription, CinemaError.invalidResponse.localizedDescription) }
    }
    func testBuildTimeServerSettingBecomesHTTPSAddressOrStaysEmpty() {
        XCTAssertEqual(CloudDownloadClient.serverURL(fromBuildSetting: "dc.example.com/drivecinema/"), "https://dc.example.com/drivecinema")
        XCTAssertEqual(CloudDownloadClient.serverURL(fromBuildSetting: "https://dc.example.com"), "https://dc.example.com")
        for unset in [nil, "", "  ", "$(DRIVECINEMA_SERVER)"] {
            XCTAssertEqual(CloudDownloadClient.serverURL(fromBuildSetting: unset), "")
        }
    }
    func testExpiredSessionDoesNotExposeBackendErrorBody() async throws {
        MockURLProtocol.install { _ in (401, [:], Data(#"{"detail":"secret-fixture"}"#.utf8)) }
        do { _ = try await client().jobs(token: "expired"); XCTFail("Expected expired session") }
        catch { XCTAssertTrue(error.localizedDescription.contains("重新授权")); XCTAssertFalse(error.localizedDescription.contains("secret-fixture")) }
    }
    func testLostConnectionRetriesReadsButNeverReplaysAnOAuthCode() async throws {
        var attempts = 0
        MockURLProtocol.install { _ in
            attempts += 1
            if attempts < 3 { throw URLError(.networkConnectionLost) }
            return (200, [:], Data(#"{"jobs":[]}"#.utf8))
        }
        let values = try await client().jobs(token: "fixture")
        XCTAssertTrue(values.jobs.isEmpty)
        XCTAssertEqual(attempts, 3)

        attempts = 0
        MockURLProtocol.install { _ in attempts += 1; throw URLError(.networkConnectionLost) }
        do { _ = try await client().authorize(code: "one-time-code"); XCTFail("Must fail without replaying code") }
        catch { XCTAssertEqual((error as NSError).code, NSURLErrorNetworkConnectionLost) }
        XCTAssertEqual(attempts, 1)
    }
    func testReadRetriesAreBoundedAndDoNotRetryHTTPFailuresOrCancellation() async throws {
        var attempts = 0
        MockURLProtocol.install { _ in attempts += 1; throw URLError(.networkConnectionLost) }
        do { _ = try await client().configuration(); XCTFail("Must stop retrying") } catch { }
        XCTAssertEqual(attempts, 3)
        attempts = 0
        MockURLProtocol.install { _ in attempts += 1; return (503, [:], Data()) }
        do { _ = try await client().configuration(); XCTFail("Must fail") } catch { }
        XCTAssertEqual(attempts, 1)
        attempts = 0
        MockURLProtocol.install { _ in attempts += 1; throw URLError(.cancelled) }
        do { _ = try await client().configuration(); XCTFail("Must cancel") } catch { }
        XCTAssertEqual(attempts, 1)
    }
}

final class TransferRateEstimatorTests: XCTestCase {
    private func job(_ state: String, downloaded: Int64, uploaded: Int64 = 0, serverRate: Int64? = nil) throws -> CloudDownloadJob {
        let rate = serverRate.map { #","downloadRate":\#($0)"# } ?? ""
        let json = #"{"id":"job","name":"Movie","state":"\#(state)","pendingAction":null,"totalBytes":1000000,"downloadedBytes":\#(downloaded),"uploadedBytes":\#(uploaded),"downloadProgress":0,"uploadProgress":0,"error":null,"driveFolderID":null,"cleanupAt":null,"completedAt":null,"localCleaned":false\#(rate)}"#
        return try JSONDecoder().decode(CloudDownloadJob.self, from: Data(json.utf8))
    }
    func testPastedTextSplitsIntoUniqueMagnetLinks() {
        let a = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40) + "&dn=One"
        let b = "MAGNET:?xt=urn:btih:" + String(repeating: "b", count: 40)
        let c = "magnet:?xt=urn:btih:" + String(repeating: "c", count: 40) + "&tr=udp%3A%2F%2Ftracker"
        let text = "下载这些：\n" + a + "\n\n  " + b + "，" + c + a + "\n" + b
        XCTAssertEqual(CloudDownloadClient.magnetLinks(in: text), [a, b, c])
        XCTAssertEqual(CloudDownloadClient.magnetLinks(in: "no links here"), [])
    }
    func testEstimatesFromPollsUntilServerReportsRate() throws {
        var estimator = TransferRateEstimator()
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertNil(try estimator.update([job("downloading", downloaded: 0)], now: start)["job"])
        XCTAssertEqual(try estimator.update([job("downloading", downloaded: 50_000)], now: start + 5)["job"], 10_000)
        XCTAssertEqual(try estimator.update([job("downloading", downloaded: 60_000, serverRate: 777)], now: start + 10)["job"], 777)
    }
    func testPhaseChangeRestartsAndFinishedJobsHaveNoRate() throws {
        var estimator = TransferRateEstimator()
        let start = Date(timeIntervalSince1970: 0)
        _ = try estimator.update([job("downloading", downloaded: 0)], now: start)
        XCTAssertNil(try estimator.update([job("uploading", downloaded: 1_000_000, uploaded: 0)], now: start + 5)["job"])
        XCTAssertEqual(try estimator.update([job("uploading", downloaded: 1_000_000, uploaded: 20_000)], now: start + 10)["job"], 4_000)
        XCTAssertNil(try estimator.update([job("uploaded", downloaded: 1_000_000, uploaded: 1_000_000)], now: start + 15)["job"])
    }
}

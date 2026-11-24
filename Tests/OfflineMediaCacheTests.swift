import XCTest
import CryptoKit
@testable import DriveCinemaCore

final class OfflineMediaCacheTests: XCTestCase {
    private func client() -> DriveClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return DriveClient(tokens: MockTokens(), session: URLSession(configuration: config))
    }
    private func file(_ data: Data) -> DriveFile {
        DriveFile(id: "offline-fixture",name: "Test.mkv",mimeType: "video/x-matroska",size: String(data.count),modifiedTime: "v1",
                  md5Checksum: Insecure.MD5.hash(data: data).map { String(format: "%02x",$0) }.joined())
    }
    private func serve(_ file: DriveFile,data: Data,failAfter: Int64? = nil,changed: Bool = false) {
        MockURLProtocol.install { request in
            guard let header = request.value(forHTTPHeaderField: "Range") else {
                var fresh = file
                if changed { fresh.modifiedTime = "v2" }
                return (200,[:],try JSONEncoder().encode(fresh))
            }
            let range = try ByteRange.parse(header,length: Int64(data.count))
            if let failAfter, range.lower >= failAfter { throw URLError(.notConnectedToInternet) }
            return (206,["Content-Range":"bytes \(range.lower)-\(range.upper)/\(data.count)"],
                    data.subdata(in: Int(range.lower)..<Int(range.upper+1)))
        }
    }
    func testCompletedCopyReopensAndReadsWithNoNetworkAndIsolatesAccountAndVersion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data((0..<9000).map { UInt8($0 % 251) }), file = file(data)
        let drive = client(), cache = OfflineMediaCache(directory: directory)
        serve(file,data: data)
        try await cache.download(account: "alpha",file: file,drive: drive) { _ in }
        MockURLProtocol.install { _ in XCTFail("Offline playback must not contact Drive, including metadata"); throw URLError(.notConnectedToInternet) }
        let reopened = OfflineMediaCache(directory: directory)
        let source = MediaDataSource(drive: drive,offline: reopened)
        let resolved = try await source.playbackFile(account: "alpha",file: file)
        XCTAssertEqual(resolved,file)
        try await PlaybackReadProbe.verify(source: source,account: "alpha",file: resolved)
        let tail = try await source.read(account: "alpha",file: resolved,range: ByteRange(lower: 8100,upper: 8999))
        XCTAssertEqual(tail,data.suffix(900))
        let anotherAccount = await reopened.contains(account: "beta",file: file)
        XCTAssertFalse(anotherAccount)
        var newer = file; newer.modifiedTime = "v2"
        let anotherVersion = await reopened.contains(account: "alpha",file: newer)
        XCTAssertFalse(anotherVersion)
        try await reopened.remove(account: "alpha",file: file)
        let remains = await reopened.contains(account: "alpha",file: file)
        XCTAssertFalse(remains)
    }
    func testInterruptedCopyResumesAfterReopeningWithoutRedownloadingConfirmedBytes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let block = 4*1024*1024
        let data = Data(repeating: 37,count: block+17), file = file(data), drive = client()
        let cache = OfflineMediaCache(directory: directory)
        serve(file,data: data,failAfter: Int64(block))
        do { try await cache.download(account: "alpha",file: file,drive: drive) { _ in }; XCTFail("Expected interruption") }
        catch { XCTAssertEqual((error as? URLError)?.code,.notConnectedToInternet) }
        let partialBytes = await cache.downloaded(account: "alpha",file: file)
        let complete = await cache.contains(account: "alpha",file: file)
        XCTAssertEqual(partialBytes,Int64(block)); XCTAssertFalse(complete)
        MockURLProtocol.install { request in
            if let header = request.value(forHTTPHeaderField: "Range") {
                XCTAssertEqual(header,"bytes=\(block)-\(block+16)")
                return (206,["Content-Range":"bytes \(block)-\(block+16)/\(data.count)"],Data(repeating: 37,count: 17))
            }
            return (200,[:],try JSONEncoder().encode(file))
        }
        let reopened = OfflineMediaCache(directory: directory)
        try await reopened.download(account: "alpha",file: file,drive: drive) { _ in }
        let ready = await reopened.contains(account: "alpha",file: file)
        XCTAssertTrue(ready)
    }
    func testChecksumMismatchAndRemoteReplacementNeverBecomePlayableCopies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data(repeating: 5,count: 100), file = file(data), drive = client()
        let cache = OfflineMediaCache(directory: directory)
        serve(file,data: Data(repeating: 6,count: data.count))
        do { try await cache.download(account: "alpha",file: file,drive: drive) { _ in }; XCTFail("Expected checksum mismatch") } catch { }
        var complete = await cache.contains(account: "alpha",file: file)
        XCTAssertFalse(complete)
        let bytes = await cache.downloaded(account: "alpha",file: file)
        XCTAssertEqual(bytes,0)
        serve(file,data: data,changed: true)
        do { try await cache.download(account: "alpha",file: file,drive: drive) { _ in }; XCTFail("Expected version mismatch") }
        catch { XCTAssertEqual(error.localizedDescription,CinemaError.fileChanged.localizedDescription) }
        complete = await cache.contains(account: "alpha",file: file)
        XCTAssertFalse(complete)
    }

    func testAccountRemovalKeepsOtherAccounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data(repeating: 3,count: 100), file = file(data), drive = client()
        let cache = OfflineMediaCache(directory: directory)
        serve(file,data: data)
        try await cache.download(account: "alpha",file: file,drive: drive) { _ in }
        try await cache.download(account: "beta",file: file,drive: drive) { _ in }
        try await cache.removeAccount("alpha")
        let alpha = await cache.contains(account: "alpha",file: file)
        let beta = await cache.contains(account: "beta",file: file)
        XCTAssertFalse(alpha); XCTAssertTrue(beta)
    }

    func testCancellationKeepsConfirmedBytesAndCanResume() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data(repeating: 1,count: 100), file = file(data), drive = client()
        let cache = OfflineMediaCache(directory: directory)
        serve(file,data: data)
        let work = Task {
            try await cache.download(account: "alpha",file: file,drive: drive) { bytes in
                if bytes == 100 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { try await work.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        let partial = await cache.downloaded(account: "alpha",file: file)
        let complete = await cache.contains(account: "alpha",file: file)
        XCTAssertEqual(partial,100); XCTAssertFalse(complete)
        try await cache.download(account: "alpha",file: file,drive: drive) { _ in }
        let ready = await cache.contains(account: "alpha",file: file)
        XCTAssertTrue(ready)
    }

    func testCachedMediaURLAndMediaSourceRangeHelpers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data((0..<8192).map { UInt8($0 % 251) }), file = file(data), drive = client()
        let cache = OfflineMediaCache(directory: directory)
        let source = MediaDataSource(drive: drive, offline: cache)

        let beforeURL = await cache.cachedMediaURL(account: "alpha", file: file)
        XCTAssertNil(beforeURL)

        serve(file, data: data)
        try await cache.download(account: "alpha", file: file, drive: drive) { _ in }

        let offlineURL = await source.cachedMediaURL(account: "alpha", file: file)
        let resolvedURL = try XCTUnwrap(offlineURL)
        XCTAssertEqual(try Data(contentsOf: resolvedURL), data)
        let wrongAccountURL = await source.cachedMediaURL(account: "beta", file: file)
        XCTAssertNil(wrongAccountURL)

        let ranges = await source.cachedRanges(account: "alpha", file: file)
        XCTAssertEqual(ranges, [try ByteRange(lower: 0, upper: Int64(data.count - 1))])
        let midCached = await source.isCached(account: "alpha", file: file, offset: 4096, length: 512)
        XCTAssertTrue(midCached)

        let stream = DriveMediaInputStream(source: source, account: "alpha", file: file)
        let streamURL = await stream.cachedMediaURL()
        XCTAssertEqual(streamURL, resolvedURL)
        let streamOffsetCached = await stream.isCached(offset: 1024, length: 256)
        XCTAssertTrue(streamOffsetCached)

        try await cache.remove(account: "alpha", file: file)
        let afterRemoveURL = await source.cachedMediaURL(account: "alpha", file: file)
        XCTAssertNil(afterRemoveURL)
    }

    func testVersionChangeDoesNotOrphanOldOfflineFilesOnRemoveOrRedownload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dataV1 = Data((0..<4096).map { UInt8($0 % 251) })
        let dataV2 = Data((0..<6144).map { UInt8(($0 + 7) % 251) })
        let fileV1 = file(dataV1)
        var fileV2 = file(dataV2)
        fileV2.modifiedTime = "v2"
        let drive = client(), cache = OfflineMediaCache(directory: directory)

        // Download v1, then call remove() with v2 (after Drive metadata updated): v1 files must be deleted cleanly.
        serve(fileV1, data: dataV1)
        try await cache.download(account: "alpha", file: fileV1, drive: drive) { _ in }
        let hasV1BeforeRemove = await cache.contains(account: "alpha", file: fileV1)
        let hasV2BeforeRemove = await cache.contains(account: "alpha", file: fileV2)
        XCTAssertTrue(hasV1BeforeRemove)
        XCTAssertFalse(hasV2BeforeRemove)

        try await cache.remove(account: "alpha", file: fileV2)
        let hasV1AfterRemove = await cache.contains(account: "alpha", file: fileV1)
        XCTAssertFalse(hasV1AfterRemove)
        let remainingAfterRemove = (try? FileManager.default.subpathsOfDirectory(atPath: directory.path))?.filter { $0.hasSuffix(".media") || $0.hasSuffix(".json") || $0.hasSuffix(".part") } ?? []
        XCTAssertTrue(remainingAfterRemove.isEmpty, "Removing by updated version must leave no orphaned files on disk")

        // Download v1, then re-download v2: v1 must be replaced (only one .media file on disk).
        serve(fileV1, data: dataV1)
        try await cache.download(account: "alpha", file: fileV1, drive: drive) { _ in }
        serve(fileV2, data: dataV2)
        try await cache.download(account: "alpha", file: fileV2, drive: drive) { _ in }
        let hasV1AfterReplace = await cache.contains(account: "alpha", file: fileV1)
        let hasV2AfterReplace = await cache.contains(account: "alpha", file: fileV2)
        XCTAssertFalse(hasV1AfterReplace)
        XCTAssertTrue(hasV2AfterReplace)
        let mediaFiles = (try? FileManager.default.subpathsOfDirectory(atPath: directory.path))?.filter { $0.hasSuffix(".media") } ?? []
        XCTAssertEqual(mediaFiles.count, 1, "Re-downloading a new version must replace the old .media file instead of orphaning it")
    }

    func testStalePartialFromOlderVersionIsNotReusedForNewerVersion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let block = 4 * 1024 * 1024
        let dataV1 = Data(repeating: 11, count: block + 32)
        let dataV2 = Data(repeating: 22, count: block + 64)
        let fileV1 = file(dataV1)
        var fileV2 = file(dataV2)
        fileV2.modifiedTime = "v2"
        let drive = client(), cache = OfflineMediaCache(directory: directory)

        // Interrupt v1 after 4 MiB.
        serve(fileV1, data: dataV1, failAfter: Int64(block))
        do { try await cache.download(account: "alpha", file: fileV1, drive: drive) { _ in }; XCTFail("Expected interruption") }
        catch { }
        let v1Partial = await cache.downloaded(account: "alpha", file: fileV1)
        let v2Partial = await cache.downloaded(account: "alpha", file: fileV2)
        XCTAssertEqual(v1Partial, Int64(block))
        XCTAssertEqual(v2Partial, 0, "A partial download from v1 must not report progress for v2")

        // Downloading v2 must start fresh from offset 0 and pass MD5 verification.
        serve(fileV2, data: dataV2)
        try await cache.download(account: "alpha", file: fileV2, drive: drive) { _ in }
        let v2Ready = await cache.contains(account: "alpha", file: fileV2)
        XCTAssertTrue(v2Ready)
    }

    func testLegacyVersionKeyedFilesAreCleanedUpOnRemoveAndDownload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dataV1 = Data((0..<2048).map { UInt8($0 % 251) })
        let dataV2 = Data((0..<3072).map { UInt8(($0 + 3) % 251) })
        let fileV1 = file(dataV1)
        var fileV2 = file(dataV2)
        fileV2.modifiedTime = "v2"
        let drive = client(), cache = OfflineMediaCache(directory: directory)

        struct LegacyReceipt: Codable { let account: String; let file: DriveFile }
        func writeLegacyCopy(account: String, file: DriveFile, data: Data) throws -> (URL, URL) {
            let accountHash = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
            let legacyStem = SHA256.hash(data: Data([file.id, file.version].joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
            let folder = directory.appendingPathComponent(accountHash, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let mediaURL = folder.appendingPathComponent(legacyStem + ".media")
            let jsonURL = folder.appendingPathComponent(legacyStem + ".json")
            try data.write(to: mediaURL)
            try JSONEncoder().encode(LegacyReceipt(account: account, file: file)).write(to: jsonURL)
            return (mediaURL, jsonURL)
        }

        // Legacy v1 files removed when remove() is called with v2.
        let (legacyMedia1, legacyJson1) = try writeLegacyCopy(account: "alpha", file: fileV1, data: dataV1)
        try await cache.remove(account: "alpha", file: fileV2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyMedia1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyJson1.path))

        // Legacy v1 files cleaned up when downloading v2.
        let (legacyMedia2, legacyJson2) = try writeLegacyCopy(account: "alpha", file: fileV1, data: dataV1)
        serve(fileV2, data: dataV2)
        try await cache.download(account: "alpha", file: fileV2, drive: drive) { _ in }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyMedia2.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyJson2.path))
        let v2Ready = await cache.contains(account: "alpha", file: fileV2)
        XCTAssertTrue(v2Ready)
    }

    func testStatusHelperAndOffActorMD5RemovalStayResponsiveAcrossFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dataA = Data((0..<(5 * 1024 * 1024)).map { UInt8($0 % 251) })
        let dataB = Data((0..<4096).map { UInt8(($0 + 1) % 251) })
        let fileA = DriveFile(id: "file-a", name: "A.mkv", mimeType: "video/x-matroska", size: String(dataA.count), modifiedTime: "v1",
                              md5Checksum: Insecure.MD5.hash(data: dataA).map { String(format: "%02x", $0) }.joined())
        let fileB = DriveFile(id: "file-b", name: "B.mkv", mimeType: "video/x-matroska", size: String(dataB.count), modifiedTime: "v1",
                              md5Checksum: Insecure.MD5.hash(data: dataB).map { String(format: "%02x", $0) }.joined())
        let drive = client(), cache = OfflineMediaCache(directory: directory)

        serve(fileB, data: dataB)
        try await cache.download(account: "alpha", file: fileB, drive: drive) { _ in }
        let statusB = await cache.status(account: "alpha", file: fileB)
        XCTAssertTrue(statusB.complete)
        XCTAssertEqual(statusB.downloaded, Int64(dataB.count))

        serve(fileA, data: dataA)
        let downloadA = Task {
            try await cache.download(account: "alpha", file: fileA, drive: drive) { _ in }
        }
        // Concurrently query status and remove fileB while fileA is downloading/hashing.
        let statusDuringA = await cache.status(account: "alpha", file: fileB)
        XCTAssertTrue(statusDuringA.complete)
        try await cache.remove(account: "alpha", file: fileB)
        let statusAfterRemoveB = await cache.status(account: "alpha", file: fileB)
        XCTAssertFalse(statusAfterRemoveB.complete)
        XCTAssertEqual(statusAfterRemoveB.downloaded, 0)

        try await downloadA.value
        let statusA = await cache.status(account: "alpha", file: fileA)
        XCTAssertTrue(statusA.complete)
        XCTAssertEqual(statusA.downloaded, Int64(dataA.count))
    }
}

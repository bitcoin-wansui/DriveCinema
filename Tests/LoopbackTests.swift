import XCTest
import Network
import os
@testable import DriveCinemaCore

final class LoopbackTests: XCTestCase {
    func testLoopbackRangeHeadAndRandomRoute() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let drive = DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
        MockURLProtocol.install { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-old")
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: 100)
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/100"], Data((range.lower...range.upper).map { UInt8($0) }))
        }
        let source = MediaDataSource(drive: drive)
        let server = LoopbackMediaServer(source: source, account: "test-account")
        try await server.start()
        let file = DriveFile(id: "test", name: "测试.mkv", mimeType: "video/x-matroska", size: "100")
        let url = try await server.register(file)
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertFalse(url.absoluteString.contains("test-account"))
        XCTAssertFalse(url.absoluteString.contains("test-old"))
        let session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: url)
        request.setValue("bytes=10-19", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(data, Data((10...19).map { UInt8($0) }))
        request.httpMethod = "HEAD"
        let (head, headResponse) = try await session.data(for: request)
        XCTAssertTrue(head.isEmpty)
        XCTAssertEqual((headResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), "10")
        let unknown = url.deletingLastPathComponent().appendingPathComponent("unknown")
        let (_, missing) = try await session.data(from: unknown)
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)
        request.httpMethod = "GET"; request.setValue("bytes=100-", forHTTPHeaderField: "Range")
        let (_, invalid) = try await session.data(for: request)
        XCTAssertEqual((invalid as? HTTPURLResponse)?.statusCode, 416)
        await server.stop()
        await source.clear()
    }

    func testLoopbackPausedClientContinuesBufferingSeekRetargetsAndStopTearsDown() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let totalLength = 10 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let requestLock = NSLock()
        var requestedRanges: [ByteRange] = []
        MockURLProtocol.install { request in
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(totalLength))
            requestLock.withLock { requestedRanges.append(range) }
            let body = Data(repeating: UInt8(range.lower / 1024 % 251), count: Int(range.count))
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(totalLength)"], body)
        }

        let drive = DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
        let source = MediaDataSource(drive: drive, streamCacheDirectory: tempDir, minimumFreeDiskBytes: 0)
        let server = LoopbackMediaServer(source: source, account: "test-account")
        try await server.start()
        let file = DriveFile(id: "loopback-paused", name: "movie.mp4", mimeType: "video/mp4", size: String(totalLength))
        let url = try await server.register(file)
        let port = try XCTUnwrap(url.port).description
        let path = url.path

        // Connect and request bytes=0-, read only the HTTP headers, then pause reading from socket.
        let conn1 = try await openLoopbackConnection(port: port)
        try await sendHTTPRequest(conn1, request: "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n")
        _ = try await receiveSomeBytes(conn1)

        // Even while conn1 stops pulling TCP data (simulating paused playback), loopback must keep caching ahead.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if await source.isCached(account: "test-account", file: file, offset: 8 * 1024 * 1024) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let midCached = await source.isCached(account: "test-account", file: file, offset: 8 * 1024 * 1024)
        XCTAssertTrue(midCached, "Loopback server must continue caching ahead when client stalls/pauses")
        conn1.cancel()

        // Now test seek retargeting + stop teardown on a larger file.
        let largeLength = 40 * 1024 * 1024
        requestLock.withLock { requestedRanges.removeAll() }
        MockURLProtocol.install { request in
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(largeLength))
            requestLock.withLock { requestedRanges.append(range) }
            Thread.sleep(forTimeInterval: 0.03)
            let body = Data(repeating: UInt8(range.lower / 1024 % 251), count: Int(range.count))
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(largeLength)"], body)
        }
        let largeFile = DriveFile(id: "loopback-seek", name: "seek.mp4", mimeType: "video/mp4", size: String(largeLength))
        let largeURL = try await server.register(largeFile)
        let conn2 = try await openLoopbackConnection(port: port)
        try await sendHTTPRequest(conn2, request: "GET \(largeURL.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=28000000-\r\n\r\n")
        _ = try await receiveSomeBytes(conn2)
        let seekDeadline = Date().addingTimeInterval(15)
        while Date() < seekDeadline {
            if await source.isCached(account: "test-account", file: largeFile, offset: 33 * 1024 * 1024) { break }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        let tailCached = await source.isCached(account: "test-account", file: largeFile, offset: 33 * 1024 * 1024)
        XCTAssertTrue(tailCached, "Seek request must retarget loopback prefetch to the new offset")
        conn2.cancel()

        await server.stop()
        let activeAfterStop = await server.activePrefetchCount
        XCTAssertEqual(activeAfterStop, 0)
        try await Task.sleep(nanoseconds: 100_000_000)
        let countAfterStop = requestLock.withLock { requestedRanges.count }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(requestLock.withLock { requestedRanges.count }, countAfterStop)
        await source.clear()
    }

    func testTailMetadataProbeDoesNotKillActiveSequentialPrefetch() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let totalLength = 20 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.install { request in
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(totalLength))
            Thread.sleep(forTimeInterval: 0.02)
            let body = Data(repeating: UInt8(range.lower / 1024 % 251), count: Int(range.count))
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(totalLength)"], body)
        }
        let drive = DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
        let source = MediaDataSource(drive: drive, streamCacheDirectory: tempDir, minimumFreeDiskBytes: 0)
        let server = LoopbackMediaServer(source: source, account: "test-account")
        try await server.start()
        let file = DriveFile(id: "loopback-tail-probe", name: "movie.mp4", mimeType: "video/mp4", size: String(totalLength))
        let url = try await server.register(file)
        let port = try XCTUnwrap(url.port).description

        // Connection 1 starts sequential playback at offset 0.
        let conn1 = try await openLoopbackConnection(port: port)
        try await sendHTTPRequest(conn1, request: "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n")
        _ = try await receiveSomeBytes(conn1)

        // Connection 2 performs a container tail probe (e.g. MP4 moov / MKV Cues in the last 512 KiB).
        let session = URLSession(configuration: .ephemeral)
        var tailRequest = URLRequest(url: url)
        let tailStart = totalLength - 512 * 1024
        tailRequest.setValue("bytes=\(tailStart)-", forHTTPHeaderField: "Range")
        let (tailData, tailResp) = try await session.data(for: tailRequest)
        XCTAssertEqual((tailResp as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(tailData.count, 512 * 1024)

        // Connection 1's sequential prefetch must continue uninterrupted even while Connection 1 is paused.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if await source.isCached(account: "test-account", file: file, offset: 12 * 1024 * 1024) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let midCached = await source.isCached(account: "test-account", file: file, offset: 12 * 1024 * 1024)
        XCTAssertTrue(midCached, "Near-EOF tail metadata probe must not cancel active sequential prefetch")
        conn1.cancel()
        await server.stop()
        await source.clear()
    }

    func testPrefetchRestartsAfterQuotaConstraintWhenPlaybackAdvances() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let totalLength = 24 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.install { request in
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(totalLength))
            let body = Data(repeating: UInt8(range.lower / 1024 % 251), count: Int(range.count))
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(totalLength)"], body)
        }
        let drive = DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
        let source = MediaDataSource(
            drive: drive,
            streamCacheDirectory: tempDir,
            streamCacheCapacity: 10 * 1024 * 1024,
            minimumFreeDiskBytes: 0,
            memoryCapacity: 4 * 1024 * 1024
        )
        let server = LoopbackMediaServer(source: source, account: "test-account")
        try await server.start()
        let file = DriveFile(id: "loopback-quota-restart", name: "movie.mp4", mimeType: "video/mp4", size: String(totalLength))
        let url = try await server.register(file)
        let port = try XCTUnwrap(url.port).description

        let conn = try await openLoopbackConnection(port: port)
        try await sendHTTPRequest(conn, request: "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n")
        var received = try await receiveSomeBytes(conn)
        // Wait for initial prefetch to hit the 10 MiB quota cap and pause.
        let pauseDeadline = Date().addingTimeInterval(10)
        while Date() < pauseDeadline {
            let active = await server.activePrefetchCount
            let front = await source.isCached(account: "test-account", file: file, offset: 4 * 1024 * 1024)
            if front && active == 0 { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let tailBeforeAdvance = await source.isCached(account: "test-account", file: file, offset: 20 * 1024 * 1024)
        XCTAssertFalse(tailBeforeAdvance)

        // Drain >= 17 MiB from the socket so advancePrefetchProtection clears the quota constraint and restarts prefetch.
        let targetBytes = 17 * 1024 * 1024 + 512
        while received.count < targetBytes {
            let chunk = try await receiveChunk(conn, maxLength: 1024 * 1024)
            guard !chunk.isEmpty else { break }
            received.append(chunk)
        }
        let restartDeadline = Date().addingTimeInterval(15)
        while Date() < restartDeadline {
            if await source.isCached(account: "test-account", file: file, offset: 20 * 1024 * 1024) { break }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        let tailAfterAdvance = await source.isCached(account: "test-account", file: file, offset: 20 * 1024 * 1024)
        XCTAssertTrue(tailAfterAdvance, "advancePrefetchProtection must restart prefetch after advancing past quota constraint")
        conn.cancel()
        await server.stop()
        await source.clear()
    }

    func testConnectionCapEvictsOldestInsteadOfRejectingNewSeek() async throws {
        let totalLength = 4 * 1024 * 1024
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.install { request in
            let range = try ByteRange.parse(request.value(forHTTPHeaderField: "Range"), length: Int64(totalLength))
            let body = Data((0..<Int(range.count)).map { UInt8((Int(range.lower) + $0) % 251) })
            return (206, ["Content-Range": "bytes \(range.lower)-\(range.upper)/\(totalLength)"], body)
        }
        let drive = DriveClient(tokens: MockTokens(), session: URLSession(configuration: configuration))
        let source = MediaDataSource(drive: drive)
        let server = LoopbackMediaServer(source: source, account: "test-account")
        try await server.start()
        let file = DriveFile(id: "loopback-cap", name: "movie.mp4", mimeType: "video/mp4", size: String(totalLength))
        let url = try await server.register(file)
        let port = try XCTUnwrap(url.port).description

        // Open 3 stalled connections occupying all 3 slots (simulating half-closed sockets on rapid seeks).
        var stalled: [NWConnection] = []
        for _ in 0..<3 {
            let conn = try await openLoopbackConnection(port: port)
            try await sendHTTPRequest(conn, request: "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n")
            _ = try await receiveSomeBytes(conn)
            stalled.append(conn)
        }

        // A 4th seek connection must evict the oldest connection and succeed instead of being rejected.
        let session = URLSession(configuration: .ephemeral)
        var seekRequest = URLRequest(url: url)
        seekRequest.setValue("bytes=100-199", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: seekRequest)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(data, Data((100..<200).map { UInt8($0 % 251) }))
        let serverError = await server.lastError
        XCTAssertNil(serverError)

        stalled.forEach { $0.cancel() }
        await server.stop()
        await source.clear()
    }

    func testRegisterLocalWithExplicitFileExtensionUsesIntendedExtensionAndMimeType() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("media")
        try Data((0..<64).map(UInt8.init)).write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }

        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens()))
        let server = LoopbackMediaServer(source: source, account: "local-test")
        try await server.start()
        let mediaURL = try await server.registerLocal(temp, fileExtension: "mp4")
        XCTAssertEqual(mediaURL.pathExtension, "mp4")

        let session = URLSession(configuration: .ephemeral)
        let (data, response) = try await session.data(from: mediaURL)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "video/mp4")
        XCTAssertEqual(data.count, 64)
        await server.stop()
    }

    private func openLoopbackConnection(port: String) async throws -> NWConnection {
        let endpointPort = try XCTUnwrap(NWEndpoint.Port(port))
        let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let finished = OSAllocatedUnfairLock(initialState: false)
            connection.stateUpdateHandler = { state in
                let shouldFinish: Bool = finished.withLock { done in
                    guard !done else { return false }
                    switch state {
                    case .ready, .failed, .cancelled:
                        done = true
                        return true
                    default:
                        return false
                    }
                }
                guard shouldFinish else { return }
                switch state {
                case .ready: continuation.resume()
                case .failed(let error): continuation.resume(throwing: error)
                case .cancelled: continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "test.loopback.client"))
        }
        return connection
    }

    private func sendHTTPRequest(_ connection: NWConnection, request: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func receiveSomeBytes(_ connection: NWConnection) async throws -> Data {
        try await receiveChunk(connection, maxLength: 512)
    }

    private func receiveChunk(_ connection: NWConnection, maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }
}

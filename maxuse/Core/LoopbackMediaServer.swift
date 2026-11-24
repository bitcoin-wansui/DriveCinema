import Foundation
@preconcurrency import Network
import OSLog

// The Google token stays in URLSession. LAN access is explicitly enabled for one casting session.
actor LoopbackMediaServer {
    enum Binding: Sendable { case loopback, localNetwork(address: String) }
    private enum Media {
        case drive(DriveFile)
        case local(URL, Int64, String)
        var length: Int64 { switch self { case .drive(let file): return file.byteCount; case .local(_, let size, _): return size } }
        var contentType: String { switch self { case .drive(let file): return MediaContentType.forExtension(file.fileExtension); case .local(_, _, let ext): return MediaContentType.forExtension(ext) } }
    }
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var connectionOrder: [UUID] = []
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var routes: [String: Media] = [:]
    private var pages: [String: Data] = [:]
    private struct PrefetchState {
        let generation: UUID
        var start: Int64
        var frontier: Int64
        var protectedFrom: Int64
        var task: Task<Void, Never>
    }
    private enum PrefetchStop {
        case completedToEOF(fromStart: Int64)
        case constrained(atOffset: Int64)
        case ramWindowReached(endOffset: Int64)
    }
    private var prefetchStates: [String: PrefetchState] = [:]
    private var prefetchStoppedReason: [String: PrefetchStop] = [:]
    private let binding: Binding
    private let startupTimeoutNanoseconds: UInt64
    private var host = "127.0.0.1"
    private let source: MediaDataSource
    private let account: String
    private let queue = DispatchQueue(label: "DriveCinema.loopback", qos: .userInitiated)
    private var port: UInt16?
    private let chunkSize: Int64 = 4 * 1024 * 1024
    private(set) var lastError: String?
    private var requestCount = 0
    private var bytesSent: Int64 = 0
    private var expiresAt: Date?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "DriveCinema", category: "MediaRead")

    func diagnosticSummary() -> String {
        "本地请求：\(requestCount)；已发送：\(bytesSent) 字节；读取错误：\(lastError ?? "无")"
    }

    init(source: MediaDataSource, account: String, binding: Binding = .loopback, startupTimeoutNanoseconds: UInt64 = 10_000_000_000) {
        self.source = source; self.account = account; self.binding = binding
        self.startupTimeoutNanoseconds = startupTimeoutNanoseconds
    }

    func start() async throws {
        try Task.checkCancellation()
        guard listener == nil else { return }
        switch binding {
        case .loopback: host = "127.0.0.1"
        case .localNetwork(let address):
            guard LocalNetworkAddress.isPrivateIPv4(address) else { throw CinemaError.configuration("投屏需要连接有局域网 IPv4 地址的 Wi-Fi 或以太网。") }
            host = address
            expiresAt = Date().addingTimeInterval(6 * 60 * 60)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        parameters.allowLocalEndpointReuse = false
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let readiness = ListenerReadiness(continuation)
                    let deadline = Task {
                        try? await Task.sleep(nanoseconds: startupTimeoutNanoseconds)
                        if !Task.isCancelled {
                            readiness.finish(CinemaError.configuration("局域网播放服务启动超时，请允许本地网络访问并检查 Wi-Fi 后重试。"))
                            listener.cancel()
                        }
                    }
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready: deadline.cancel(); readiness.finish(nil)
                        case .failed(let error): deadline.cancel(); readiness.finish(error)
                        case .cancelled: deadline.cancel(); readiness.finish(CancellationError())
                        default: break
                        }
                    }
                    listener.start(queue: queue)
                }
            } onCancel: { listener.cancel() }
            try Task.checkCancellation()
            guard self.listener === listener, let boundPort = listener.port else { throw CancellationError() }
            port = boundPort.rawValue
        } catch {
            listener.cancel()
            if self.listener === listener { self.listener = nil; port = nil }
            throw error
        }
    }

    func register(_ file: DriveFile) throws -> URL {
        guard file.isVideo, file.capabilities?.canDownload != false else { throw CinemaError.permission("此文件不能作为视频读取。") }
        guard file.byteCount > 0 else { throw CinemaError.configuration("文件大小未知，无法建立可拖动的播放源。") }
        let path = "/\(UUID().uuidString)/media.\(file.fileExtension)"
        let url = try routeURL(path)
        routes[path] = .drive(file)
        return url
    }

    func registerLocal(_ url: URL, fileExtension: String? = nil) throws -> URL {
        guard url.isFileURL, let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]).fileSize,
              size > 0, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CinemaError.invalidResponse }
        let ext = (fileExtension?.isEmpty == false ? fileExtension! : url.pathExtension).lowercased()
        let path = "/\(UUID().uuidString)/media" + (ext.isEmpty ? "" : ".\(ext)")
        let result = try routeURL(path)
        routes[path] = .local(url, Int64(size), ext)
        return result
    }

    func registerPage(mediaURL: URL, title: String, position: Double) throws -> URL {
        guard routes[mediaURL.path] != nil else { throw CinemaError.invalidResponse }
        let path = "/\(UUID().uuidString)/watch"
        let result = try routeURL(path)
        let start = position.isFinite ? max(0, min(position, Double(Int32.max))) : 0
        let src = MediaContentType.escapeHTML(mediaURL.path) + "#t=\(Int(start))"
        let html = """
        <!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(MediaContentType.escapeHTML(title)) · DriveCinema</title>
        <style>body{margin:0;background:#111;color:#eee;font:16px system-ui;text-align:center}video{width:100%;max-height:80vh}p,h1{padding:0 20px}h1{font-size:20px}</style>
        <h1>\(MediaContentType.escapeHTML(title))</h1><video controls playsinline preload="metadata" src="\(src)"></video>
        <p>点击播放。浏览器不支持此视频时，请在 VLC 等播放器中打开视频链接。</p><p><a style="color:#ff9d42" href="\(MediaContentType.escapeHTML(mediaURL.path))">视频链接</a></p>
        <p>发送设备需要保持 DriveCinema 在前台并连接同一局域网。停止局域网播放后链接失效。</p></html>
        """
        pages[path] = Data(html.utf8)
        return result
    }

    private func routeURL(_ path: String) throws -> URL {
        guard let port else { throw CinemaError.configuration("局域网播放服务未启动。") }
        return URL(string: "http://\(host):\(port)\(path)")!
    }

    func stop() {
        listener?.cancel(); listener = nil; port = nil
        jobs.values.forEach { $0.cancel() }; jobs.removeAll()
        prefetchStates.values.forEach { $0.task.cancel() }; prefetchStates.removeAll()
        prefetchStoppedReason.removeAll()
        connections.values.forEach { $0.cancel() }; connections.removeAll()
        connectionOrder.removeAll()
        routes.removeAll(); pages.removeAll()
    }

    var activePrefetchCount: Int { prefetchStates.count }

    private func accept(_ connection: NWConnection) {
        // At most three in-flight 4 MiB reads, plus the shared bounded media cache.
        // Evict the oldest connection so rapid seeks or half-closed sockets never drop the new active request.
        while connections.count >= 3 {
            if let oldest = connectionOrder.first {
                disconnect(oldest)
            } else if let any = connections.keys.first {
                disconnect(any)
            } else {
                break
            }
        }
        let id = UUID()
        connections[id] = connection
        connectionOrder.append(id)
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { await self?.disconnect(id) } }
            if case .cancelled = state { Task { await self?.disconnect(id) } }
        }
        connection.start(queue: queue)
        jobs[id] = Task { [weak self] in await self?.serve(connection, id: id) }
    }

    private func disconnect(_ id: UUID) {
        connectionOrder.removeAll { $0 == id }
        jobs.removeValue(forKey: id)?.cancel()
        connections.removeValue(forKey: id)?.cancel()
    }

    private func serve(_ connection: NWConnection, id: UUID) async {
        defer { disconnect(id) }
        var headersSent = false
        do {
            let headerDeadline = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if !Task.isCancelled { await self?.disconnect(id) }
            }
            defer { headerDeadline.cancel() }
            let request = try await receiveHeaders(connection)
            headerDeadline.cancel()
            if let expiresAt, expiresAt < .now { try await sendStatus(connection, code: 410); return }
            let lines = request.components(separatedBy: "\r\n")
            let first = (lines.first ?? "").split(separator: " ")
            guard first.count == 3 else { try await sendStatus(connection, code: 400); return }
            let method = String(first[0])
            guard ["GET", "HEAD"].contains(method) else { try await sendStatus(connection, code: 405); return }
            let path = String(first[1])
            if let page = pages[path] {
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.count)\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; media-src 'self'\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
                try await send(connection, data: Data(header.utf8))
                if method != "HEAD" { try await send(connection, data: page) }
                return
            }
            guard let file = routes[path] else { try await sendStatus(connection, code: 404); return }
            requestCount += 1
            var headers: [String: String] = [:]
            for line in lines.dropFirst() where line.contains(":") {
                let pieces = line.split(separator: ":", maxSplits: 1)
                guard pieces.count == 2 else { continue }
                let key = pieces[0].lowercased()
                guard headers[key] == nil else { try await sendStatus(connection, code: 400); return }
                headers[key] = pieces[1].trimmingCharacters(in: .whitespaces)
            }
            let range: ByteRange
            do { range = try ByteRange.parse(headers["range"], length: file.length) }
            catch {
                try await sendStatus(connection, code: 416, extra: "Content-Range: bytes */\(file.length)\r\n")
                return
            }
            let partial = headers["range"] != nil
            logger.notice("Local request: method=\(method, privacy: .public) range=\(range.lower, privacy: .public)-\(range.upper, privacy: .public)")
            var response = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\nAccept-Ranges: bytes\r\nContent-Length: \(range.count)\r\nContent-Type: \(file.contentType)\r\nConnection: close\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\ntransferMode.dlna.org: Streaming\r\ncontentFeatures.dlna.org: DLNA.ORG_OP=01;DLNA.ORG_CI=0\r\n"
            if partial { response += "Content-Range: bytes \(range.lower)-\(range.upper)/\(file.length)\r\n" }
            if method == "HEAD" { try await send(connection, data: Data((response + "\r\n").utf8)); return }
            let isStreamingRequest = !partial || range.upper == file.length - 1 || range.count >= 256 * 1024
            let isTailProbe = range.lower > 0 && (file.length - range.lower) <= chunkSize
            var startedPrefetch = false
            var offset = range.lower
            while offset <= range.upper {
                try Task.checkCancellation()
                // Deliver the first bytes promptly instead of delaying the HTTP handshake for 4 MiB.
                let readSize: Int64 = headersSent ? chunkSize : 256 * 1024
                let part = try ByteRange(lower: offset, upper: min(offset + readSize - 1, range.upper))
                let data: Data
                switch file {
                case .drive(let drive):
                    let protectedFrom: Int64? = (isStreamingRequest && !isTailProbe) ? offset : nil
                    data = try await source.read(account: account, file: drive, range: part, protectedFrom: protectedFrom)
                case .local(let url, _, _):
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(part.lower))
                    data = try handle.read(upToCount: Int(part.count)) ?? Data()
                    guard data.count == Int(part.count) else { throw CinemaError.incompleteRange }
                }
                try Task.checkCancellation()
                if !headersSent {
                    try await send(connection, data: Data((response + "\r\n").utf8))
                    headersSent = true
                }
                try await send(connection, data: data)
                bytesSent += Int64(data.count)
                logger.debug("Chunk delivered: bytes=\(data.count, privacy: .public)")
                offset = part.upper + 1
                if case .drive(let drive) = file, isStreamingRequest {
                    if !startedPrefetch {
                        startedPrefetch = true
                        schedulePrefetch(path: path, file: drive, from: offset, requestStart: range.lower)
                    } else {
                        advancePrefetchProtection(path: path, file: drive, offset: offset, requestStart: range.lower)
                    }
                }
            }
        } catch is CancellationError { /* A seek or closing playback cancels the old connection. */ }
        catch {
            if connections[id] != nil {
                // Never include a full URL, token, filename or SDK error body in diagnostics.
                let code = (error as NSError).code
                lastError = (error as? CinemaError)?.localizedDescription ?? "网络读取中断（\(code)），请检查 VPN 或网络后重试。"
                logger.error("Read failed: \(self.lastError ?? "未知错误", privacy: .public)")
                if !headersSent { try? await sendStatus(connection, code: 502) }
            }
        }
    }

    private func receiveHeaders(_ connection: NWConnection) async throws -> String {
        var data = Data()
        while data.count <= 16_384 {
            let piece: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { content, _, complete, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let content, !content.isEmpty { continuation.resume(returning: content) }
                    else { continuation.resume(throwing: complete ? CinemaError.cancelled : CinemaError.invalidResponse) }
                }
            }
            data.append(piece)
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                guard let text = String(data: data[..<end.lowerBound], encoding: .utf8) else { throw CinemaError.invalidResponse }
                return text
            }
        }
        throw CinemaError.invalidResponse
    }

    private func send(_ connection: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func sendStatus(_ connection: NWConnection, code: Int, extra: String = "") async throws {
        try await send(connection, data: Data("HTTP/1.1 \(code) Error\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8))
    }

    private func schedulePrefetch(path: String, file: DriveFile, from startOffset: Int64, requestStart: Int64) {
        guard startOffset < file.byteCount, listener != nil else { return }
        let isNearEOFTailProbe = requestStart > 0 && (file.byteCount - requestStart) <= chunkSize
        if var existing = prefetchStates[path] {
            if requestStart >= existing.start && requestStart <= existing.frontier + chunkSize * 2 {
                existing.protectedFrom = max(existing.protectedFrom, requestStart)
                prefetchStates[path] = existing
                return
            }
            // Do not let a container tail metadata probe (MP4 moov / MKV Cues) cancel an active sequential prefetch.
            if isNearEOFTailProbe && existing.start < requestStart {
                return
            }
        }
        prefetchStates.removeValue(forKey: path)?.task.cancel()
        prefetchStoppedReason[path] = nil
        let generation = UUID()
        let source = source
        let account = account
        let chunkSize = chunkSize
        let task = Task(priority: .utility) { [weak self] in
            _ = await self?.runPrefetch(
                path: path, file: file, startOffset: startOffset, generation: generation,
                source: source, account: account, chunkSize: chunkSize
            )
        }
        prefetchStates[path] = PrefetchState(
            generation: generation,
            start: requestStart,
            frontier: startOffset,
            protectedFrom: requestStart,
            task: task
        )
    }

    private func advancePrefetchProtection(path: String, file: DriveFile, offset: Int64, requestStart: Int64) {
        if var state = prefetchStates[path] {
            state.protectedFrom = max(state.protectedFrom, offset)
            prefetchStates[path] = state
            return
        }
        guard offset < file.byteCount, listener != nil else { return }
        let isNearEOFTailProbe = requestStart > 0 && (file.byteCount - requestStart) <= chunkSize
        guard !isNearEOFTailProbe else { return }
        switch prefetchStoppedReason[path] {
        case .completedToEOF(let fromStart) where fromStart <= offset:
            return
        case .constrained(let constrainedAt) where offset >= constrainedAt && offset - constrainedAt < 16 * 1024 * 1024:
            return
        case .ramWindowReached(let endOffset) where offset + 32 * 1024 * 1024 < endOffset:
            return
        case .ramWindowReached(let endOffset):
            schedulePrefetch(path: path, file: file, from: max(offset, endOffset), requestStart: offset)
        default:
            schedulePrefetch(path: path, file: file, from: offset, requestStart: offset)
        }
    }

    private func runPrefetch(path: String, file: DriveFile, startOffset: Int64, generation: UUID,
                             source: MediaDataSource, account: String, chunkSize: Int64) async {
        defer {
            if prefetchStates[path]?.generation == generation {
                prefetchStates[path] = nil
            }
        }
        let maxOffset = source.hasDiskCache ? file.byteCount : min(file.byteCount, startOffset + 64 * 1024 * 1024)
        var cursor = startOffset
        var retry = 0
        while cursor < maxOffset, !Task.isCancelled {
            guard let current = prefetchStates[path], current.generation == generation, listener != nil else { return }
            let upper = min(cursor + chunkSize - 1, maxOffset - 1)
            guard let range = try? ByteRange(lower: cursor, upper: upper) else { return }
            do {
                let result = try await source.cacheAhead(
                    account: account, file: file, range: range,
                    protectedFrom: current.protectedFrom, returnData: false
                )
                try Task.checkCancellation()
                guard var updated = prefetchStates[path], updated.generation == generation else { return }
                retry = 0
                switch result {
                case .offline:
                    prefetchStoppedReason[path] = .completedToEOF(fromStart: 0)
                    return
                case .cached:
                    cursor = range.upper + 1
                    updated.frontier = max(updated.frontier, cursor)
                    prefetchStates[path] = updated
                case .downloaded(_, let outcome, _):
                    cursor = range.upper + 1
                    updated.frontier = max(updated.frontier, cursor)
                    prefetchStates[path] = updated
                    if outcome == .skippedLowDiskSpace || outcome == .skippedQuotaFull {
                        prefetchStoppedReason[path] = .constrained(atOffset: updated.protectedFrom)
                        return
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard Self.isRetryablePrefetchError(error) else { return }
                retry += 1
                if retry > 3 { return }
                try? await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(retry - 1)) * 1_000_000_000))
            }
        }
        if !Task.isCancelled, let finalState = prefetchStates[path], finalState.generation == generation {
            if cursor >= file.byteCount {
                prefetchStoppedReason[path] = .completedToEOF(fromStart: finalState.start)
            } else if !source.hasDiskCache && cursor >= maxOffset {
                prefetchStoppedReason[path] = .ramWindowReached(endOffset: maxOffset)
            }
        }
    }

    private static func isRetryablePrefetchError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let cinema = error as? CinemaError {
            switch cinema {
            case .rateLimited, .incompleteRange: return true
            case .http(let status): return status >= 500 || status == 429
            case .configuration, .notSignedIn, .permission, .invalidResponse, .invalidRange, .fileChanged, .cancelled:
                return false
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return false }
        return true
    }
}

private final class ListenerReadiness: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ error: Error?) {
        lock.lock()
        let pending = continuation; continuation = nil
        lock.unlock()
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
}

import Foundation
import Darwin

enum SSDPDiscovery {
    /// iOS physical devices need Apple's multicast entitlement for this optional discovery method.
    /// Manual DLNA device URLs and Bonjour Chromecast discovery do not depend on this scan.
    static func locations(timeout: TimeInterval = 3) async throws -> [URL] {
        let work = Task.detached(priority: .utility) { try scan(timeout: timeout) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
    private static func scan(timeout: TimeInterval) throws -> [URL] {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw CinemaError.configuration("无法启动 DLNA 发现，请使用设备地址连接。") }
        defer { Darwin.close(descriptor) }
        var wait = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout.size(ofValue: wait)))
        var ttl: UInt8 = 2
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &destination.sin_addr)
        let query = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n".utf8)
        let sent = query.withUnsafeBytes { bytes in
            withUnsafePointer(to: &destination) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard sent >= 0 else { throw CinemaError.configuration("系统未允许自动发现 DLNA 设备。可使用 Chromecast 或输入电视设备描述地址连接。") }
        let end = Date().addingTimeInterval(max(0.2, min(timeout, 8)))
        var output: Set<URL> = []
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < end {
            try Task.checkCancellation()
            let count = recvfrom(descriptor, &buffer, buffer.count, 0, nil, nil)
            if count > 0, let text = String(bytes: buffer.prefix(count), encoding: .utf8), let url = location(in: text) {
                output.insert(url)
                if output.count >= 32 { break }
            }
        }
        return output.sorted { $0.absoluteString < $1.absoluteString }
    }
    static func location(in response: String) -> URL? {
        guard response.hasPrefix("HTTP/1.1 200") else { return nil }
        let candidates = response.components(separatedBy: "\r\n").compactMap { line -> String? in
            let fields = line.split(separator: ":", maxSplits: 1)
            guard fields.count == 2, fields[0].lowercased() == "location" else { return nil }
            return fields[1].trimmingCharacters(in: .whitespaces)
        }
        guard candidates.count == 1 else { return nil }
        return try? LocalNetworkAddress.deviceURL(candidates[0])
    }
}

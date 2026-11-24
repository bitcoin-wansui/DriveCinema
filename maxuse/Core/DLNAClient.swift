import Foundation

struct DLNADevice: Identifiable, Equatable, Sendable {
    let name: String
    let controlURL: URL
    let serviceType: String
    var id: String { controlURL.absoluteString }
}

struct DLNAPosition: Sendable {
    let position: Double
    let duration: Double
}

/// HTTP/SOAP control stays on a specific LAN device. No Google credential is sent to a renderer.
final class DLNAClient: @unchecked Sendable {
    private let session: URLSession
    init(session: URLSession? = nil) {
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 8; config.timeoutIntervalForResource = 15
            config.connectionProxyDictionary = [:]
            self.session = URLSession(configuration: config, delegate: LocalDeviceRedirectPolicy(), delegateQueue: nil)
        }
    }

    func device(at url: URL) async throws -> DLNADevice {
        _ = try LocalNetworkAddress.deviceURL(url.absoluteString)
        let data = try await perform(URLRequest(url: url))
        return try Self.parseDevice(data, descriptionURL: url)
    }

    static func parseDevice(_ data: Data, descriptionURL: URL) throws -> DLNADevice {
        _ = try LocalNetworkAddress.deviceURL(descriptionURL.absoluteString)
        let document = try XMLValues.parse(data)
        guard let service = document.services.first(where: {
            guard let type = $0["serviceType"] else { return false }
            return type.range(of: #"^urn:schemas-upnp-org:service:AVTransport:[1-3]$"#, options: .regularExpression) != nil
        }), let type = service["serviceType"], let path = service["controlURL"], !path.isEmpty else {
            throw CinemaError.configuration("此设备没有提供 DLNA 视频播放服务，请先在电视或接收端 App 开启 DLNA。")
        }
        let base = document.values["URLBase"].flatMap(URL.init(string:)) ?? descriptionURL
        guard let control = URL(string: path, relativeTo: base)?.absoluteURL,
              control.host == descriptionURL.host else { throw CinemaError.invalidResponse }
        _ = try LocalNetworkAddress.deviceURL(control.absoluteString)
        let name = document.values["friendlyName"] ?? "DLNA 电视"
        return DLNADevice(name: name, controlURL: control, serviceType: type)
    }

    func load(_ device: DLNADevice, mediaURL: URL, title: String, contentType: String) async throws {
        _ = try LocalNetworkAddress.deviceURL(mediaURL.absoluteString)
        let escape = MediaContentType.escapeHTML
        let metadata = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>\(escape(title))</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo=\"http-get:*:\(escape(contentType)):*\">\(escape(mediaURL.absoluteString))</res></item></DIDL-Lite>"
        _ = try await action(device, "SetAVTransportURI", arguments: [("InstanceID", "0"), ("CurrentURI", mediaURL.absoluteString), ("CurrentURIMetaData", metadata)])
        try await play(device)
    }

    func play(_ device: DLNADevice) async throws { _ = try await action(device, "Play", arguments: [("InstanceID", "0"), ("Speed", "1")]) }
    func pause(_ device: DLNADevice) async throws { _ = try await action(device, "Pause", arguments: [("InstanceID", "0")]) }
    func stop(_ device: DLNADevice) async throws { _ = try await action(device, "Stop", arguments: [("InstanceID", "0")]) }
    func seek(_ device: DLNADevice, to position: Double) async throws {
        _ = try await action(device, "Seek", arguments: [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", ProgressPolicy.timestamp(position))])
    }
    func position(_ device: DLNADevice) async throws -> DLNAPosition {
        let data = try await action(device, "GetPositionInfo", arguments: [("InstanceID", "0")])
        let values = try XMLValues.parse(data).values
        guard let position = Self.seconds(values["RelTime"]) else { throw CinemaError.invalidResponse }
        return DLNAPosition(position: position, duration: Self.seconds(values["TrackDuration"]) ?? 0)
    }
    static func seconds(_ value: String?) -> Double? {
        let parts = (value ?? "").split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let hours = Double(parts[0]), let minutes = Double(parts[1]), let seconds = Double(parts[2]),
              hours.isFinite, hours >= 0, minutes.isFinite, (0..<60).contains(minutes),
              seconds.isFinite, (0..<60).contains(seconds) else { return nil }
        let total = hours * 3600 + minutes * 60 + seconds
        return total.isFinite ? total : nil
    }

    private func action(_ device: DLNADevice, _ action: String, arguments: [(String, String)]) async throws -> Data {
        _ = try LocalNetworkAddress.deviceURL(device.controlURL.absoluteString)
        guard device.serviceType.range(of: #"^urn:schemas-upnp-org:service:AVTransport:[1-3]$"#, options: .regularExpression) != nil else { throw CinemaError.invalidResponse }
        let fields = arguments.map { "<\($0.0)>\(MediaContentType.escapeHTML($0.1))</\($0.0)>" }.joined()
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(device.serviceType)\">\(fields)</u:\(action)></s:Body></s:Envelope>"
        var request = URLRequest(url: device.controlURL)
        request.httpMethod = "POST"; request.httpBody = Data(xml.utf8)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(device.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        let data = try await perform(request)
        // A number of receivers return HTTP 200 even for a SOAP Fault.
        if !data.isEmpty { _ = try XMLValues.parse(data) }
        return data
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let (bytes, raw) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = raw as? HTTPURLResponse else { throw CinemaError.invalidResponse }
        guard (200...299).contains(response.statusCode) else {
            throw CinemaError.configuration("电视拒绝了 DLNA 请求（HTTP \(response.statusCode)）。请检查接收端是否开启、视频格式是否支持。")
        }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < 1024 * 1024 else { throw CinemaError.invalidResponse }
            data.append(byte)
        }
        return data
    }
}

private final class LocalDeviceRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

private final class XMLValues: NSObject, XMLParserDelegate {
    var values: [String: String] = [:]
    var services: [[String: String]] = []
    private var service: [String: String]?
    private var text = ""
    private var hasFault = false
    static func parse(_ data: Data) throws -> XMLValues {
        guard data.count <= 1024 * 1024 else { throw CinemaError.invalidResponse }
        let text = String(decoding: data, as: UTF8.self)
        guard text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              text.range(of: "<!ENTITY", options: .caseInsensitive) == nil else { throw CinemaError.invalidResponse }
        let result = XMLValues()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = result
        guard parser.parse(), !result.hasFault, result.values["errorCode"] == nil else {
            throw CinemaError.configuration("电视返回了无效响应或拒绝了播放控制，请检查接收端状态和视频格式。")
        }
        return result
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name.split(separator: ":").last == "Fault" { hasFault = true }
        if name == "service" { service = [:] }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let key = String(name.split(separator: ":").last ?? Substring(name))
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            if values[key] == nil { values[key] = value }
            if service != nil { service?[key] = value }
        }
        if name == "service", let completed = service { services.append(completed); service = nil }
        text = ""
    }
}

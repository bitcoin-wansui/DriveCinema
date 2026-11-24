import XCTest
@testable import DriveCinemaCore

final class CastingTests: XCTestCase {
    private let deviceDescription = Data("""
    <?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><URLBase>http://192.168.1.20:8000/</URLBase><device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName>客厅电视 &amp; Box</friendlyName>
    <serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/upnp/control/AVTransport</controlURL></service></serviceList>
    </device></root>
    """.utf8)

    func testLocalAddressAndSSDPRejectInternetAndMalformedLocations() throws {
        for value in ["192.168.1.20", "10.0.0.2", "172.16.2.3", "172.31.255.254", "169.254.1.2"] { XCTAssertTrue(LocalNetworkAddress.isPrivateIPv4(value)) }
        for value in ["127.0.0.1", "8.8.8.8", "172.32.1.2", "239.255.255.250", "192.168.1.999", "192.168.1", "localhost", "::1"] { XCTAssertFalse(LocalNetworkAddress.isPrivateIPv4(value)) }
        let response = "HTTP/1.1 200 OK\r\nLocation: http://192.168.1.20:8000/description.xml\r\n\r\n"
        XCTAssertEqual(SSDPDiscovery.location(in: response)?.host, "192.168.1.20")
        XCTAssertNil(SSDPDiscovery.location(in: response + "Location: http://192.168.1.30/device.xml\r\n"))
        XCTAssertNil(SSDPDiscovery.location(in: response.replacingOccurrences(of: "192.168.1.20", with: "8.8.8.8")))
        for url in ["http://8.8.8.8/device.xml", "http://user:password@192.168.1.20/device.xml", "file:///etc/passwd", "http://localhost/device.xml"] { XCTAssertThrowsError(try LocalNetworkAddress.deviceURL(url)) }
    }

    func testDLNADeviceDescriptionResolvesOnlySameLocalDevice() throws {
        let url = URL(string: "http://192.168.1.20:8000/description.xml")!
        let device = try DLNAClient.parseDevice(deviceDescription, descriptionURL: url)
        XCTAssertEqual(device.name, "客厅电视 & Box")
        XCTAssertEqual(device.controlURL.absoluteString, "http://192.168.1.20:8000/upnp/control/AVTransport")
        for altered in [String(decoding: deviceDescription, as: UTF8.self).replacingOccurrences(of: "/upnp/control/AVTransport", with: "http://8.8.8.8/control"),
                        String(decoding: deviceDescription, as: UTF8.self).replacingOccurrences(of: "AVTransport:1", with: "ContentDirectory:1")] {
            XCTAssertThrowsError(try DLNAClient.parseDevice(Data(altered.utf8), descriptionURL: url))
        }
        XCTAssertThrowsError(try DLNAClient.parseDevice(Data("<root>broken".utf8), descriptionURL: url))
    }

    func testDLNAControlUsesSOAPWithEscapedMetadataAndNoGoogleToken() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        let client = DLNAClient(session: URLSession(configuration: config))
        let device = try DLNAClient.parseDevice(deviceDescription, descriptionURL: URL(string: "http://192.168.1.20:8000/description.xml")!)
        var actions = [String]()
        MockURLProtocol.install { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.url?.host, "192.168.1.20")
            let action = request.value(forHTTPHeaderField: "SOAPAction") ?? ""
            actions.append(action)
            if action.contains("SetAVTransportURI") {
                let body = String(decoding: self.body(request), as: UTF8.self)
                XCTAssertTrue(body.contains("http://192.168.1.10:3000/random/media.mp4"))
                XCTAssertTrue(body.contains("A &amp;amp; B &amp;lt;test&amp;gt;"))
                XCTAssertFalse(body.contains("<dc:title>A & B <test>"))
            }
            if action.contains("GetPositionInfo") {
                return (200, [:], Data("<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><RelTime>00:02:03</RelTime><TrackDuration>01:30:00</TrackDuration></s:Body></s:Envelope>".utf8))
            }
            return (200, [:], Data("<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"/>".utf8))
        }
        try await client.load(device, mediaURL: URL(string: "http://192.168.1.10:3000/random/media.mp4")!, title: "A & B <test>", contentType: "video/mp4")
        try await client.seek(device, to: 123); try await client.pause(device)
        let position = try await client.position(device)
        XCTAssertEqual(position.position, 123); XCTAssertEqual(position.duration, 5400)
        try await client.stop(device)
        XCTAssertEqual(actions.map { $0.components(separatedBy: "#").last! }, ["SetAVTransportURI\"", "Play\"", "Seek\"", "Pause\"", "GetPositionInfo\"", "Stop\""])
    }

    func testLocalMediaServerSupportsBrowserPageRangeMimeAndStop() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        try Data((0..<100).map(UInt8.init)).write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens()))
        let server = LoopbackMediaServer(source: source, account: "local-test")
        try await server.start()
        let media = try await server.registerLocal(temp)
        let page = try await server.registerPage(mediaURL: media, title: "<script>not executable</script>", position: 20)
        let session = URLSession(configuration: .ephemeral)
        let (html, pageResponse) = try await session.data(from: page)
        XCTAssertEqual((pageResponse as? HTTPURLResponse)?.statusCode, 200)
        let text = String(decoding: html, as: UTF8.self)
        XCTAssertTrue(text.contains("&lt;script&gt;")); XCTAssertTrue(text.contains("#t=20")); XCTAssertFalse(text.contains("<script>"))
        XCTAssertFalse(text.contains("local-test")); XCTAssertFalse(text.contains(temp.path))
        var request = URLRequest(url: media); request.setValue("bytes=90-99", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.data(for: request)
        XCTAssertEqual(bytes, Data((90..<100).map(UInt8.init)))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "video/mp4")
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        request.httpMethod = "HEAD"
        let (head, headers) = try await session.data(for: request)
        XCTAssertTrue(head.isEmpty); XCTAssertEqual((headers as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), "10")
        request.httpMethod = "POST"
        let (_, unsupported) = try await session.data(for: request)
        XCTAssertEqual((unsupported as? HTTPURLResponse)?.statusCode, 405)
        await server.stop()
        do { _ = try await session.data(from: media); XCTFail("Stopped session must be unreachable") } catch { }
    }

    func testServerRejectsPublicBindAndRestrictedVideo() async throws {
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens()))
        let internet = LoopbackMediaServer(source: source, account: "test", binding: .localNetwork(address: "8.8.8.8"))
        do { try await internet.start(); XCTFail("Must reject public interface") } catch { }
        let local = LoopbackMediaServer(source: source, account: "test")
        try await local.start()
        let restricted = DriveFile(id: "private", name: "Private.mp4", mimeType: "video/mp4", size: "100", capabilities: .init(canDownload: false))
        do { _ = try await local.register(restricted); XCTFail("Must respect canDownload") } catch { }
        await local.stop()
    }

    func testSOAPFaultWithSuccessfulHTTPStatusAndInvalidProgressAreRejected() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MockURLProtocol.self]
        let client = DLNAClient(session: URLSession(configuration: config))
        let device = try DLNAClient.parseDevice(deviceDescription, descriptionURL: URL(string: "http://192.168.1.20/description.xml")!)
        MockURLProtocol.install { _ in
            (200, [:], Data("<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><s:Fault><faultstring>Unsupported</faultstring></s:Fault></s:Body></s:Envelope>".utf8))
        }
        do { try await client.pause(device); XCTFail("HTTP 200 is not sufficient for a successful SOAP command") } catch { }
        for value in ["NOT_IMPLEMENTED", "1:bad:2:3", "00::01", "00:00:60", "00:60:00", "1e308:00:00", "-1:00:00"] {
            XCTAssertNil(DLNAClient.seconds(value), value)
        }
        MockURLProtocol.install { _ in
            (200, [:], Data("<Envelope><RelTime>NOT_IMPLEMENTED</RelTime><TrackDuration>01:00:00</TrackDuration></Envelope>".utf8))
        }
        do { _ = try await client.position(device); XCTFail("Unknown position must not be saved as zero") } catch { }
    }

    func testCancelledListenerStartupDoesNotLeaveAReusableDeadListener() async throws {
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens()))
        let server = LoopbackMediaServer(source: source, account: "local")
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await server.start()
        }
        do { try await work.value; XCTFail("Cancelled startup must fail") } catch { }
        try await server.start()
        let file = DriveFile(id: "fixture", name: "fixture.mp4", mimeType: "video/mp4", size: "100")
        let url = try await server.register(file)
        XCTAssertEqual(url.host, "127.0.0.1")
        await server.stop()
    }

    func testUnavailableLocalInterfaceStartupTerminatesAndClearsListener() async throws {
        let address = "192.168.255.254"
        guard !LocalNetworkAddress.available().contains(address) else { throw XCTSkip("Test address is assigned") }
        let source = MediaDataSource(drive: DriveClient(tokens: MockTokens()))
        let server = LoopbackMediaServer(source: source, account: "local", binding: .localNetwork(address: address), startupTimeoutNanoseconds: 50_000_000)
        do { try await server.start(); XCTFail("An unavailable interface must not start") } catch { }
        let file = DriveFile(id: "fixture", name: "fixture.mp4", mimeType: "video/mp4", size: "100")
        do { _ = try await server.register(file); XCTFail("Failed startup must not advertise a URL") } catch { }
        await server.stop()
    }

    private func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var output = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while true { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; output.append(buffer, count: count) }
        return output
    }
}

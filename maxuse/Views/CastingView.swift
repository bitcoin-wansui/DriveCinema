import SwiftUI
import CoreImage.CIFilterBuiltins

struct CastingView: View {
    @ObservedObject var casting: CastingModel
    let file: IndexedFile?
    let localURL: URL?
    let position: Double
    let onRemoteStarted: () -> Void
    let onReturnToLocal: (Double) -> Void
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var addresses: [String] = []
    @State private var deviceURL = ""
    @State private var work: Task<Void, Never>?
    private var resume: Double { casting.isRemote ? casting.position : position }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(file?.name ?? localURL?.lastPathComponent ?? "当前视频").lineLimit(3)
                    Text("电视与发送设备需连接同一局域网，并允许 DriveCinema 访问本地网络。请保持 App 在前台。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let error = casting.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                    if casting.busy { ProgressView("正在连接…") }
                }
                if let name = casting.activeName {
                    Section("正在播放 · \(name)") {
                        if casting.isRemote {
                            Text("\(ProgressPolicy.timestamp(casting.position)) / \(ProgressPolicy.timestamp(casting.duration))").monospacedDigit()
                            HStack {
                                Button { work = Task { await casting.seek(to: max(0, casting.position - 15)) } } label: { Image(systemName: "gobackward.15") }.accessibilityLabel("投屏后退15秒")
                                Spacer()
                                Button { work = Task { await casting.toggle() } } label: { Label(casting.paused ? "继续" : "暂停", systemImage: casting.paused ? "play.fill" : "pause.fill") }
                                Spacer()
                                Button { work = Task { await casting.seek(to: casting.position + 15) } } label: { Image(systemName: "goforward.15") }.accessibilityLabel("投屏前进15秒")
                            }
                            Button("停止投屏，回到本机") {
                                let position = casting.position; casting.stop(); onReturnToLocal(position)
                            }
                        } else {
                            Button("停止局域网播放", role: .destructive) { casting.stop() }
                        }
                    }.disabled(casting.busy)
                }
                Section("Chromecast / 支持 Google Cast 的电视") {
                    Button { casting.discover() } label: {
                        Label(casting.scanning ? "正在搜索…" : "搜索投屏设备", systemImage: "arrow.clockwise")
                    }.disabled(casting.scanning || casting.busy)
                    ForEach(casting.renderers) { renderer in
                        Button(renderer.name, systemImage: "tv") {
                            work = Task {
                                if await casting.cast(renderer, app: app, file: file, localURL: localURL, resume: resume) { onRemoteStarted() }
                            }
                        }.disabled(casting.busy)
                    }
                    if !casting.scanning && casting.renderers.isEmpty { Text("未发现设备。请打开电视的投屏接收功能，确认路由器没有开启设备隔离，VPN 允许局域网访问。").font(.footnote).foregroundStyle(.secondary) }
                }
                Section("局域网连接") {
                    if addresses.isEmpty {
                        Text("尚未找到 Wi-Fi 或以太网的局域网 IPv4 地址。").foregroundStyle(.secondary)
                    } else {
                        Picker("发送设备地址", selection: $address) { ForEach(addresses, id: \.self) { Text($0).tag($0) } }
                    }
                    Button("刷新网络地址") { refreshAddresses() }
                    Button("生成局域网播放链接") {
                        work = Task { _ = await casting.startLAN(app: app, file: file, localURL: localURL, address: address, resume: resume) }
                    }.disabled(casting.busy || address.isEmpty)
                    if let page = casting.pageURL, let media = casting.mediaURL {
                        LocalPlaybackQRCode(url: page).frame(maxWidth: .infinity)
                        ShareLink(item: page) { Label("分享浏览器播放页面", systemImage: "square.and.arrow.up") }
                        Text(page.absoluteString).font(.footnote).textSelection(.enabled)
                        Button("复制原视频播放地址") { CinemaPlatform.copy(media.absoluteString) }
                        Text("同一局域网的设备可扫码或打开链接；VLC 等播放器可打开原视频地址。链接仅提供当前视频，停止后失效。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("DLNA 电视 / 接收端") {
                    if let message = casting.discoveryMessage { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    ForEach(casting.devices) { device in
                        Button(device.name, systemImage: "tv") {
                            work = Task {
                                if await casting.castDLNA(device, app: app, file: file, localURL: localURL, address: address, resume: resume) { onRemoteStarted() }
                            }
                        }.disabled(casting.busy || address.isEmpty)
                    }
                    TextField("设备描述 URL（http://电视IP:端口/description.xml）", text: $deviceURL, axis: .vertical)
                        .cinemaURLInput().accessibilityLabel("DLNA 设备描述地址")
                    Button("添加 DLNA 设备") { work = Task { await casting.addDevice(deviceURL) } }.disabled(casting.busy || deviceURL.isEmpty)
                    Text("设备描述地址由电视或接收端提供。DLNA 和局域网链接发送原视频，能否播放取决于接收端支持的封装、音轨和编码；此模式不转码，外挂字幕不会自动投送。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .cinemaForm().navigationTitle("投屏与局域网播放").cinemaInlineTitle()
            .toolbar {
                Button(casting.busy ? "取消连接" : "完成") {
                    if casting.busy { work?.cancel(); casting.stop() }
                    dismiss()
                }
            }
        }
        .tint(CinemaTheme.orange).cinemaSheetSize().interactiveDismissDisabled(casting.busy)
        .onAppear { refreshAddresses() }
        .onDisappear { work?.cancel(); casting.stopDiscovery() }
    }
    private func refreshAddresses() {
        addresses = LocalNetworkAddress.available()
        if !addresses.contains(address) { address = addresses.first ?? "" }
    }
}

private final class QRCodeRenderer: @unchecked Sendable {
    static let shared = QRCodeRenderer()
    private let context = CIContext()

    func renderCGImage(for url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return nil }
        return context.createCGImage(output, from: output.extent)
    }
}

private struct LocalPlaybackQRCode: View {
    let url: URL
    @State private var qr: CinemaImage?

    var body: some View {
        Group {
            if let qr {
                Image(cinemaImage: qr).interpolation(.none).resizable().scaledToFit()
                    .frame(width: 180, height: 180).padding(12).background(.white)
                    .accessibilityLabel("局域网播放二维码")
            } else {
                ProgressView()
                    .frame(width: 180, height: 180).padding(12)
            }
        }
        .task(id: url) {
            let target = url
            let cg = await Task.detached(priority: .userInitiated) {
                QRCodeRenderer.shared.renderCGImage(for: target)
            }.value
            guard !Task.isCancelled else { return }
            if let cg {
                #if os(macOS)
                qr = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                #else
                qr = UIImage(cgImage: cg)
                #endif
            } else {
                qr = nil
            }
        }
    }
}

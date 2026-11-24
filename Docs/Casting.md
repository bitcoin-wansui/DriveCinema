# 电视投屏与局域网播放

2026-10-20 实现于 iOS / macOS 共用的播放器。入口为播放器右上角电视按钮。

## 路径

1. Chromecast：使用当前随包 VLCKit 的 `VLCRendererDiscoverer` 与 `setRendererItem`。为远端新建独立 VLC 播放器，在第一次 `play` 前设置 renderer；不对正在运行的本地播放器更换 renderer。本地暂停，远端继续读取同一视频并保存观看进度。iOS 仅选择系统 Bonjour 发现模块，避免依赖原始 UDP 组播。
2. DLNA：读取设备 XML 的 AVTransport 服务，校验 description / URLBase / controlURL 都位于同一私有 IPv4 主机，以 SOAP 控制媒体和进度。HTTP 客户端不发送 Google token，不跟随重定向，响应限 1 MiB，XML 禁止 DTD / 实体。可以 SSDP 发现或手动输入设备提供的 description URL。
3. 局域网：显式开启绑定 Wi-Fi / 以太网私有 IPv4 地址的临时 HTTP 服务，只注册选中的 Drive 视频或本地文件，提供浏览器 `<video>` 页面、二维码及原视频 URL。读取通过现有分段 Drive 客户端完成；Range / HEAD 与 MIME 支持电视和播放器拖动。每条路由使用随机 UUID，不暴露目录或 token；新请求六小时后过期。默认 LoopbackMediaServer 仍仅绑定 127.0.0.1。

停止投屏、退出播放器和 App 进入后台均撤销会话、取消读取并关闭 HTTP listener。需要保持发送设备在前台；未添加仅为维持后台 HTTP 服务而使用的后台运行权限。局域网地址采用 HTTP，只在用户主动启用且信任的局域网使用。

## 限制与授权

- `NSLocalNetworkUsageDescription` 和 `_googlecast._tcp` 已加入 Info.plist。iOS 本地网络权限由系统在首次网络操作时请求，不能通过 Google 登录一并授予。
- iPhone 真机发送 SSDP 组播需要 Apple 的 `com.apple.developer.networking.multicast` 授权。本工程尚未取得；没有把未批准的 entitlement 写进工程以破坏现有签名。手动 DLNA、Chromecast Bonjour 和 LAN HTTP 不依赖它。Apple 批准后才能把 DLNA 自动发现当成真机保证能力。
- DLNA / LAN HTTP 发送原文件，不做转码或自动外挂字幕传输。接收端需支持文件封装、音轨和视频编码；浏览器通常优先使用兼容 MP4。Chromecast 的媒体处理由 VLCKit 提供，需要实测具体电视。
- 安卓电视需要启用兼容的 Google Cast 或 DLNA 接收服务；厂商专有的投屏协议不自动等于这两种协议。
- 暂不处理仅 IPv6、VPN 虚拟接口、公网绑定、跨网远程访问及长时间后台发送。客户端隔离、Wi-Fi 地址变化和防火墙可能阻断连接。
- 真实电视的设备发现、画面、声音、字幕、拖动及长时间播放尚未完成硬件验收。

## 依据

- [VLCKit Renderer Discoverer](https://videolan.videolan.me/VLCKit/interface_v_l_c_renderer_discoverer.html) 与随包 3.7.x 公开头文件。
- [VideoLAN Bonjour 发现模块](https://github.com/videolan/vlc/blob/master/modules/services_discovery/bonjour.m)。
- [Google Cast 本地网络与 Bonjour 配置说明](https://developers.google.com/cast/docs/ios_sender)；本轮复用 VLCKit，不添加 Google Cast SDK。
- [Apple 本地网络隐私](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)、[组播要求](https://developer.apple.com/forums/thread/663875)、[申请组播 entitlement](https://developer.apple.com/contact/request/networking-multicast)。
- [UPnP AVTransport 标准](https://openconnectivity.org/wp-content/uploads/2015/11/UPnP-av-AVTransport-Service.pdf)。

## 验证

`swift test` 运行 79 项核心测试；两端定向运行 CastingIntegrationTests、PlaybackProbeTests、UnifiedLoginTests 和 VideoSharingTests，iOS 额外运行 PlayerInteractionTests：macOS 22 项、iOS 28 项。验证范围包括 DLNA 模拟设备与 SOAP 序列、URL / XML 校验、HTTP Range 与 HEAD、随机路由和停止关闭、随包 renderer 发现模块、从局域网绑定地址读回合成 MP4 字节、MP4/MKV 真实 VLC 解码、暂停拖动字幕和 320 / 393 点窄屏截图。


## 复查修复

- DLNA 控制请求按会话排队；停止时先关闭旧 HTTP 源，等待在途控制返回和 Stop 完成，再允许新会话加载，防止迟到的旧请求停止新视频。
- 连接、恢复进度、暂停、跳转和设备搜索的异步返回均检查会话标识；退出 / 取消 / 进入后台后不再恢复旧会话或覆盖新会话的界面。
- SOAP HTTP 200 不再等同于执行成功；检测 Fault。未知或格式错误的电视时间不再作为零进度写回片库。
- 网络 listener 启动支持取消与十秒超时，失败清理后允许重试；连接页提供主动取消按钮。
- 本机退出前先保存最后进度，再解绑回调；Chromecast 返回本机使用最终远端进度，恢复播放时重新激活 iOS 音频会话。
- 进入后台时也会取消尚未完成的连接；本地视频准备期间暂不允许发起投屏，避免两个准备任务相互覆盖。

验证新增延迟 Seek / Pause / Stop 交错、停止后旧 URL 不可读、未知电视进度、HTTP 200 SOAP Fault、启动取消与错误接口超时、五秒定时保存前退出的真实播放器进度，以及退出播放器前连续分享链接。真实电视兼容与 Google 两账号验收仍须使用实际设备和账号完成。

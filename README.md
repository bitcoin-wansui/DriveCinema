# DriveCinema

把自己的 Google Drive 变成私人影视库：iPhone / iPad / Mac 原生播放器（SwiftUI + VLCKit），外加一个可以自己部署的云端下载服务。

- **App**：直接读取你 Drive 里的视频，不经过任何中转服务器。用 TMDB 补全中文海报和简介，同一部剧的多集自动合并。支持 MKV、多音轨、外挂字幕、倍速、拖动预览、离线缓存、投屏，播放进度在多台设备间同步。
- **云端下载服务（可选）**：把磁力链接 / 种子交给你自己的服务器，用 Transmission 下载，完成后上传到你自己的 Google Drive，再由 App 自动入库。用 Docker 一条命令启动。

DriveCinema 是播放器和下载工具，**不提供、也不内置任何影视资源或片源**。请只播放和下载你有权获取的内容。

<p>
<img src="Docs/images/ios-home.jpg" width="200" alt="影视库首页">
<img src="Docs/images/ios-detail.jpg" width="200" alt="剧集详情">
<img src="Docs/images/ios-files.jpg" width="200" alt="Drive 文件">
<img src="Docs/images/ios-cloud-downloads.jpg" width="200" alt="云端下载">
</p>

![Mac 版播放 Google Drive 里的视频](Docs/images/mac-drive-playback.jpg)

## 安装

两种方式任选：

- **直接安装**：到 [Releases](https://github.com/bitcoin-wansui/DriveCinema/releases) 下载 iPhone / iPad 的 `.ipa`（未签名，用 Sideloadly、AltStore 等工具自己签名安装）、Mac 的 `.dmg`（已签名公证）或 Android 的 `.apk`。安装包使用作者的 Google 应用，不需要自己配置 Google Cloud。步骤和限制见 [Docs/Install.md](Docs/Install.md)。
- **自己编译**：用你自己的 Google 应用，所有功能都可用，包括连接自己部署的云端下载服务。按下面的「快速开始」操作，Google 部分详见 [Docs/GoogleCloud.md](Docs/GoogleCloud.md)。

Android 版（`android/`，Kotlin + Jetpack Compose）已有浏览 Drive、影视库、海报和播放，其余功能分阶段补上，见 [android/README.md](android/README.md)。

## 功能

| | |
| --- | --- |
| 影视库 | 递归扫描「我的云端硬盘」或指定文件夹；TMDB 中文资料、Logo、演员；优先使用目录里的 `poster.jpg` / `fanart.jpg`；剧集按季集合并；收藏、评分、已看 |
| 播放 | VLCKit 解码 MKV / MP4 等；音轨、内嵌和外挂字幕（SRT / ASS / VTT）、字幕延迟、倍速、画面比例；拖动时预览画面；看到 95% 自动标记已看 |
| 离线 | 「提前缓存」把整部影片存到本机，断点续传，离线也能看 |
| 同步 | 播放进度、已看、收藏、评分、影视目录和 TMDB Token 存在你 Drive 的应用专用隐藏空间，同一 Google 账号的 iPhone 和 Mac 自动同步 |
| 分享与投屏 | 生成 App 播放链接分享单个视频；Chromecast、DLNA，或在局域网用浏览器 / VLC 打开 |
| 云端下载 | 磁力链接 / 种子 → 你的服务器下载 → 上传到你的 Drive「DriveCinema 下载」→ 自动入库；分开显示下载 / 上传进度，有单任务和每月流量上限 |
| 片源索引（可选） | App 不内置片源。自行填写一个兼容 TorrentClaw API 的索引服务后，才会出现「浏览」页、片库搜索中的片源、「追加剧集」和看完自动下载下一集 |
| AI（MCP） | 服务器提供 MCP 端点，Claude 等 AI 工具可用你创建的令牌管理云端下载；App 本身不调用 AI |

macOS 版是同一份代码，有侧边栏和快捷键（`⌘1`–`⌘4` 切换页面，空格暂停，`←` / `→` 跳 15 秒，`F` 全屏）。

## 组成

```text
iPhone / Mac App ──(Google 授权，直接读写)──▶ 你的 Google Drive
       │                                          ▲
       │ HTTPS（可选）                              │ 上传下载好的文件
       ▼                                          │
云端下载服务（Server/，Docker）── Transmission ──────┘
```

| 目录 | 内容 |
| --- | --- |
| `maxuse/` | App 源码（iOS / iPadOS 18+、macOS 15+），`maxuse/Core` 是平台无关的核心逻辑 |
| `android/` | Android App（Kotlin / Jetpack Compose / Media3，Android 8.0+），见 [android/README.md](android/README.md) |
| `Server/` | 云端下载服务（Python / FastAPI + Transmission），见 [Server/README.md](Server/README.md) |
| `Config/` | 编译配置；你的 Key 放在不入库的 `Config/Local.xcconfig` |
| `Docs/` | 各功能的实现细节：[Details.md](Docs/Details.md)、[分享](Docs/DriveSharing.md)、[投屏](Docs/Casting.md)、[下载节点](Docs/DownloadNode-VPS.md) |

## 快速开始

只想在自己的设备上看 Drive 里的视频，做第 1、3、4 步就够了。要用云端下载，再加第 2 步。

### 1. 配置 Google Cloud

DriveCinema 用你自己的 Google Cloud 项目访问 Drive，不经过开发者的服务器。下面是简要步骤，每一步的截图位置、权限说明和常见报错见 [Docs/GoogleCloud.md](Docs/GoogleCloud.md)。

1. 在 [Google Cloud 控制台](https://console.cloud.google.com/) 新建项目，在 API Library 启用 **Google Drive API**。
2. **Google Auth Platform → Branding / Audience**：填写应用名称和邮箱，用户类型选 External，状态保持 Testing，把要使用的 Google 账号加进 **Test users**。
3. **Data Access** 加入这些权限：`drive.readonly`（浏览与播放）、`drive.file`（云端下载上传）、`drive.appdata`（多端同步）；要用「公开与分享」再加 `drive`。
4. **Clients → Create client**：
   - **iOS** 类型，Bundle ID 填你在第 3 步里设置的 `DRIVECINEMA_BUNDLE_ID`。记下 Client ID。Mac 版也用这个客户端。
   - 要用云端下载，再建一个 **Web application** 类型，下载它的 JSON（含 client secret，只放在服务器上）。

Testing 状态下，登录时 Google 会提示「此应用未经 Google 验证」，继续即可；勾选全部权限：

<img src="Docs/images/mac-google-consent.jpg" width="560" alt="Google 授权页">

> Testing 状态的项目，Google 签发的离线授权大约 7 天后失效，到时在 App 里重新连接一次即可。长期使用可以把项目发布为 In production（未经验证时仍会显示警告，并有用户数上限）。

### 2. 部署云端下载服务（可选）

需要一台能跑 Docker 的 Linux 服务器。用自带的 Caddy 自动申请 HTTPS 证书时，还需要一个解析到这台服务器的域名，并开放 80、443 端口；BT 端口 51413（TCP / UDP）开放后下载更快。

```sh
git clone https://github.com/bitcoin-wansui/DriveCinema.git
cd DriveCinema/Server
./setup.sh dc.example.com                                     # 生成 .env：域名和随机的 Transmission 密码
cp ~/client_secret_xxx.json config/google-web-client.json     # 第 1 步下载的 Web 客户端 JSON
docker compose up -d
curl https://dc.example.com/health                            # {"status":"ok","googleConfigured":true}
```

已有反向代理或 Cloudflare Tunnel 时，用 `./setup.sh`（不带域名），把 HTTPS 转发到本机 `127.0.0.1:9191`。App 只接受 HTTPS 地址。配额、管理命令、备份和升级见 [Server/README.md](Server/README.md)。

### 3. 编译 App

需要 macOS 和 Xcode 27（iOS 18 / macOS 15 SDK）。

```sh
python3 Scripts/setup_dependencies.py                     # 下载并校验 iOS 版 VLCKit（不入库）
python3 Scripts/setup_dependencies.py --platform macos    # Mac 版需要
cp Config/Local.xcconfig.example Config/Local.xcconfig
open maxuse.xcodeproj
```

在 `Config/Local.xcconfig` 填写自己的配置。这个文件不进 Git，编译时自动加载，不需要在 App 里再手动输入：

| 键 | 说明 |
| --- | --- |
| `DRIVECINEMA_BUNDLE_ID`、`DRIVECINEMA_TEAM_ID` | 签名用的 Bundle ID 和 Apple 开发者 Team ID |
| `GOOGLE_CLIENT_ID`、`GOOGLE_REVERSED_CLIENT_ID` | 第 1 步的 iOS 客户端 ID，以及倒序写法 `com.googleusercontent.apps.xxx` |
| `DRIVECINEMA_SERVER` | 可选，云端下载服务地址，只写主机和路径，如 `dc.example.com`（xcconfig 会把 `//` 当注释） |
| `GOOGLE_SERVER_CLIENT_ID` | 可选，Web 客户端 ID；留空时 App 从服务器的 `/v1/config` 读取 |
| `TMDB_ACCESS_TOKEN` | 可选，[TMDB API Read Access Token](https://www.themoviedb.org/settings/api) |
| `TORRENTCLAW_SERVER`、`TORRENTCLAW_API_KEY` | 可选，片源索引地址（只写主机）和 Key；留空则不启用浏览、片源搜索和自动追更 |

带 Key 的值会编进 App，只适合自己用的构建。这些值都可以在 App 的设置里覆盖。

选择 `maxuse` scheme 运行到 iPhone / iPad，或用 `maxuseMac` 运行 Mac 版。也可以直接把 Mac 版装到「应用程序」：

```sh
./Scripts/install_macos.sh
```

### 4. 开始使用

1. 在影视库或「设置」里连接 Google Drive。没有影视目录时会自动扫描整个「我的云端硬盘」，也可以在「文件」里只添加指定文件夹。
2. 没在 `Local.xcconfig` 里写 TMDB Token 的话，到「设置 → TMDB」填上，海报和简介会自动补全；匹配错了在详情页「⋯ → 纠正匹配」。
3. 云端下载：「设置 → 云端下载服务」填服务地址（已在配置里写好的可跳过），在「云端下载」页授权后添加磁力链接或种子。下载好的文件出现在 Drive 的「DriveCinema 下载」里，并自动加入影视库。
4. 片源索引（可选）：在「设置 → 片源索引」填写地址后，「浏览」页、片库搜索中的片源和「追加剧集」才会出现。

<p>
<img src="Docs/images/mac-drive-files.jpg" width="49%" alt="浏览 Drive 文件夹">
<img src="Docs/images/mac-share.jpg" width="49%" alt="公开与分享">
<img src="Docs/images/mac-cloud-downloads.jpg" width="49%" alt="云端下载">
<img src="Docs/images/mac-settings.jpg" width="49%" alt="设置">
</p>

<p>
<img src="Docs/images/ios-next-episode.jpg" width="200" alt="追加剧集">
<img src="Docs/images/ios-add-download.jpg" width="200" alt="添加下载">
<img src="Docs/images/ios-browse.jpg" width="200" alt="浏览（需配置片源索引）">
</p>

不想先配置 Google？首页和设置里的「免登录体验全部功能」会用内置的原创示例视频和本机模拟服务走一遍所有页面；「播放本地视频」可以直接打开手机或电脑上的文件。

## 开发

```sh
swift test                                                    # Core
(cd android && ./gradlew :app:testDebugUnitTest)                # Android
(cd Server && python3 -m venv .venv && .venv/bin/pip install -r requirements.txt pytest && .venv/bin/python -m pytest -q)
xcodebuild test -project maxuse.xcodeproj -scheme maxuse \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' -derivedDataPath .build/xcode-signed
xcodebuild test -project maxuse.xcodeproj -scheme maxuseMac \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode-macos
```

iOS 模拟器测试需要签名（填好 `DRIVECINEMA_TEAM_ID`），否则读写 Keychain 的用例会报 -34018。各功能的实现方式和已知限制见 [Docs/Details.md](Docs/Details.md)。

打包发布用的安装包（未签名 IPA、签名并公证的 Mac dmg，输出到 `Artifacts/release/`）：

```sh
python3 Scripts/package_release.py ios
python3 Scripts/package_release.py mac --notary-profile <notarytool 配置名>
python3 Scripts/package_release.py android                     # 需要 android/keystore.properties
```

脚本使用 `Config/Local.xcconfig` 里的 Google 客户端，并清空云端下载服务器、片源索引和所有预设 Key，安装包里不会带上个人配置。

## 许可

本项目代码以 [MIT](LICENSE) 许可发布。依赖保留各自的许可：VLCKit / MobileVLCKit 为 LGPL 2.1（由脚本下载，不随仓库分发；安装包里以动态库形式附带），Google Sign-In 及其依赖为 Apache 2.0（`Vendor/Google`）。

This product uses the TMDB API but is not endorsed or certified by TMDB.

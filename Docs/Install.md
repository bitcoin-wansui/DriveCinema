# 安装作者打包的版本

不想自己编译的话，到 [Releases](https://github.com/bitcoin-wansui/DriveCinema/releases) 下载安装包：

| 平台 | 文件 | 说明 |
| --- | --- | --- |
| iPhone / iPad | `DriveCinema-<版本>.ipa` | 未签名，需要自己签名安装，见下文 |
| Mac（macOS 15 及以上） | `DriveCinema-<版本>-mac.dmg` | 已签名并经过 Apple 公证，打开后把 DriveCinema 拖进「应用程序」即可 |
| Android 8.0 及以上 | `DriveCinema-<版本>.apk` | 已签名，下载后直接安装（需要允许「安装未知应用」） |

安装包使用作者的 Google 应用登录，**不需要自己配置 Google Cloud**。安装包里没有预设云端下载服务器、片源索引或任何 Key。

## iPhone / iPad：自己签名安装 IPA

iOS 不允许直接安装未签名的 App，需要用你自己的 Apple ID 签名。任选一种工具：

| 工具 | 适合 | 有效期 |
| --- | --- | --- |
| [Sideloadly](https://sideloadly.io/)（Windows / Mac） | 电脑用数据线装一次 | 免费 Apple ID 7 天，付费开发者账号 1 年 |
| [AltStore](https://altstore.io/) | 电脑上运行 AltServer，手机在同一 Wi-Fi 下自动续签 | 7 天，自动续签 |
| [SideStore](https://sidestore.io/) | 首次用电脑安装，之后在手机上自己续签 | 7 天，自动续签 |
| 付费 Apple 开发者账号 | 用上面任一工具登录付费账号 | 1 年 |
| [TrollStore](https://github.com/opa334/TrollStore) | 只支持部分 iOS 版本 | 永久 |

以 Sideloadly 为例：

1. 用数据线连接 iPhone，在 Sideloadly 里拖入 `DriveCinema-<版本>.ipa`，填入 Apple ID，点 **Start**。
2. 第一次安装后，在 iPhone 的 **设置 → 通用 → VPN 与设备管理** 里信任你的 Apple ID。
3. iOS 16 及以上还要打开 **设置 → 隐私与安全性 → 开发者模式**，按提示重启。

注意：

- 免费 Apple ID 签名的 App 7 天后无法打开，重新签名安装即可，片库和观看记录不会丢失（同一个 Apple ID 签名时）。
- 签名工具可能修改 Bundle ID。Google 登录按回调地址识别 App，一般不受影响。换用另一个 Apple ID 签名后，App 的本机数据和登录状态不会延续，重新连接 Google Drive 即可；开启过多端同步的话，观看记录会从 Drive 恢复。
- 免费 Apple ID 同时最多签名 3 个 App。

## Mac

打开 dmg，把 DriveCinema 拖进「应用程序」。安装包经过 Apple 公证，双击即可打开。

## Android

下载 apk 后点开安装，系统询问时允许浏览器或文件管理器「安装未知应用」。手机需要有 Google Play 服务才能登录 Google。Android 版目前支持浏览 Drive、影视库、海报和播放，多端同步、云端下载等功能还在开发，见 [android/README.md](../android/README.md)。

## 第一次登录 Google

在影视库或「设置」里点 **连接 Google Drive**：

1. 作者的 Google 应用正在等待 Google 审核，登录页会显示「Google 尚未验证此应用」。点 **高级 → 转至 DriveCinema（不安全）** 继续。
2. 勾选列出的全部权限。浏览和播放只需要读取 Drive；多端同步在开启时再单独请求。App 不会修改或删除 Drive 里已有的文件。

DriveCinema 直接用你的授权访问你自己的 Drive，视频、凭据和观看记录都不经过作者的服务器。各项权限的用途见登录页上的隐私政策链接，以及 [GoogleCloud.md](GoogleCloud.md#4-数据访问权限data-access)。

> 通过 Google 验证前，作者的 Google 应用最多只能有 100 个用户。满员后新用户无法登录，可以按 [GoogleCloud.md](GoogleCloud.md) 用自己的 Google 应用编译。

## 安装包的限制

- **云端下载**：Google 要求 App 和云端下载服务器的 OAuth 客户端属于同一个 Google 项目，安装包用的是作者的项目，所以连不上你自己部署的服务器。要用云端下载，请用自己的 Google 项目编译 App 并部署服务器，见 [GoogleCloud.md](GoogleCloud.md) 和 [Server/README.md](../Server/README.md)。
- **片源索引**：没有内置，在「设置 → 片源索引」填写兼容 TorrentClaw API 的服务地址后才会出现浏览和追更。
- **TMDB 海报资料**：在「设置 → TMDB」填写自己的 [Read Access Token](https://www.themoviedb.org/settings/api)。

## 许可

DriveCinema 以 MIT 许可发布。安装包内含 VLCKit（LGPL 2.1，[源码](https://code.videolan.org/videolan/VLCKit)）与 Google Sign-In（Apache 2.0），App 的「设置 → 关于」里有完整的第三方许可文本。

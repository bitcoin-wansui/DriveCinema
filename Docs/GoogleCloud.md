# 配置自己的 Google 应用

从源码编译 DriveCinema 时，App 用**你自己的** Google Cloud 项目登录和访问 Drive，数据不经过作者。下载 [Releases](https://github.com/bitcoin-wansui/DriveCinema/releases) 里的安装包则不需要这一步，安装包使用作者的 Google 应用（见 [Install.md](Install.md)）。

整个过程在 [Google Cloud 控制台](https://console.cloud.google.com/) 完成，不需要付费，大约 10 分钟。下面的菜单名以 2026 年的控制台为准（左侧 **Google Auth Platform**，旧版叫「OAuth 同意屏幕」）。

## 需要准备的东西

| 用途 | 在 Google 那边建什么 | 填到哪里 |
| --- | --- | --- |
| iPhone / iPad / Mac App 登录 | iOS 类型的 OAuth 客户端 | `Config/Local.xcconfig` 的 `GOOGLE_CLIENT_ID`、`GOOGLE_REVERSED_CLIENT_ID` |
| 云端下载服务（可选） | Web 类型的 OAuth 客户端（同一个项目） | 服务器的 `Server/config/google-web-client.json` |
| Android App | Android 类型的 OAuth 客户端（同一个项目） | `android/drivecinema.properties` 的 `applicationId`，见文末 |

**所有客户端必须建在同一个项目里。** 云端下载时，App 先在手机上取得一次性授权码，再交给服务器用 Web 客户端换取凭据；Google 只允许同一项目里的客户端这样配合。

## 1. 新建项目并启用 Drive API

1. 控制台顶部的项目选择器 → **新建项目**，名称随意（如 `drivecinema`）。
2. 左侧 **API 和服务 → 库**，搜索 **Google Drive API**，点 **启用**。

没有启用 Drive API 时，登录能成功，但浏览文件会报 `403 accessNotConfigured`。

## 2. 品牌信息（Branding）

**Google Auth Platform → Branding**：

- **应用名称**：登录页上显示的名字，如 `DriveCinema`。
- **用户支持邮箱**、**开发者联系邮箱**：填自己的邮箱。
- 应用首页、隐私政策链接、域名：自己用（Testing 状态）可以不填；要发布给别人用（In production）时需要填写，并验证域名所有权。

## 3. 受众（Audience）

- **用户类型**选 **External**（个人 Gmail 账号只能选这个）。
- **发布状态**保持 **Testing**，在 **Test users** 里加入要登录 App 的 Google 账号（最多 100 个）。不在名单里的账号登录时会看到「Access blocked / 已屏蔽访问」。

Testing 状态的限制：

- 每次登录都会显示「Google 尚未验证此应用」，点 **高级 → 转至 DriveCinema（不安全）** 继续即可。
- 授权约 **7 天**后失效。App 会提示重新连接；云端下载服务器保存的离线授权同样过期，需要在 App 的「云端下载」页重新授权。

想摆脱 7 天限制，可以在 Audience 页点 **Publish app** 改为 In production。未通过 Google 验证时仍会显示警告，并且整个项目最多只能有 100 个用户；只给自己和家人用，这样就够了。

## 4. 数据访问权限（Data Access）

**Google Auth Platform → Data Access → Add or remove scopes**，勾选或手动粘贴下面这些：

| 权限 | 用途 | 何时请求 |
| --- | --- | --- |
| `https://www.googleapis.com/auth/drive.readonly` | 浏览目录、读取视频、字幕和图片 | 首次连接 Drive |
| `https://www.googleapis.com/auth/drive.appdata` | 在 Drive 的应用专用隐藏空间保存观看记录和设置，实现多端同步 | 在设置里开启多端同步时 |
| `https://www.googleapis.com/auth/drive.file` | 云端下载把文件上传到你 Drive 的「DriveCinema 下载」目录 | 开启云端下载时 |
| `https://www.googleapis.com/auth/drive` | 公开分享选中的视频、把片库里的文件移到 Drive 回收站 | 第一次分享或删除时 |

`openid`、`email`、`profile` 由 Google 登录自动带上，不用添加。App 每一项都在用到时才单独请求，登录页上请勾选列出的全部权限。

## 5. 创建 iOS 客户端（iPhone、iPad、Mac 共用）

**Google Auth Platform → Clients → Create client**：

1. **Application type** 选 **iOS**。
2. **Bundle ID** 填你在 `Config/Local.xcconfig` 里的 `DRIVECINEMA_BUNDLE_ID`，如 `com.yourname.drivecinema`。App Store ID、Team ID 留空。
3. 创建后得到 **Client ID**，形如 `123456789012-abcdefg.apps.googleusercontent.com`。

写进 `Config/Local.xcconfig`（这个文件不进 Git）：

```xcconfig
DRIVECINEMA_BUNDLE_ID = com.yourname.drivecinema
GOOGLE_CLIENT_ID = 123456789012-abcdefg.apps.googleusercontent.com
// 把 Client ID 的两段倒过来写，用作登录回调的 URL Scheme
GOOGLE_REVERSED_CLIENT_ID = com.googleusercontent.apps.123456789012-abcdefg
```

Mac 版用同一个 iOS 客户端，不需要另建。

## 6. 创建 Web 客户端（只有部署云端下载服务时才需要）

1. 同样在 **Clients → Create client**，**Application type** 选 **Web application**，名称如 `drivecinema-server`。不用填 JavaScript 来源和重定向 URI。
2. 创建后点 **Download JSON**。这个文件里有 client secret，**只放在服务器上**：

```sh
cp ~/Downloads/client_secret_xxx.json Server/config/google-web-client.json
```

App 会从服务器的 `/v1/config` 读到这个 Web 客户端的 ID。也可以在 `Local.xcconfig` 里写 `GOOGLE_SERVER_CLIENT_ID` 预填。服务器的部署见 [Server/README.md](../Server/README.md)。

## 7. 编译并登录

```sh
python3 Scripts/setup_dependencies.py
python3 Scripts/setup_dependencies.py --platform macos   # 需要 Mac 版时
open maxuse.xcodeproj
```

运行后在影视库或「设置」里点 **连接 Google Drive**。Google 显示未验证警告时选「继续」，勾选全部权限。

## 常见问题

| 现象 | 原因与处理 |
| --- | --- |
| 「Access blocked: … has not completed the Google verification process」 | 登录的账号不在 Test users 里，回到第 3 步添加 |
| 「Error 400: redirect_uri_mismatch」或登录后回不到 App | `GOOGLE_REVERSED_CLIENT_ID` 写错了，必须是 Client ID 倒过来的完整写法 |
| 「Error 401: invalid_client」 | `GOOGLE_CLIENT_ID` 和项目里的 iOS 客户端对不上，或用了 Web 客户端的 ID |
| 浏览文件报 403 `accessNotConfigured` | 第 1 步没有启用 Google Drive API |
| 能登录但看不到文件，提示没有读取权限 | 登录页上没有勾选 Drive 权限；在 [Google 账号的第三方连接](https://myaccount.google.com/connections) 里移除 DriveCinema 后重新连接 |
| 每隔一周要重新登录 | Testing 状态的正常现象，见第 3 步 |
| 云端下载授权时报 `invalid_grant` 或 `unauthorized_client` | 服务器的 Web 客户端和 App 的 iOS 客户端不在同一个项目 |

## Android 客户端

Android 版通过 Google Play 服务授权，Google 按 **包名 + 签名证书** 识别 App，代码和配置里都不用填客户端 ID。

1. 在 `android/drivecinema.properties`（从 `.example` 复制）里写自己的包名，如 `applicationId=com.yourname.drivecinema`。
2. 查签名证书的 SHA-1。Debug 包用本机的调试证书：

   ```sh
   keytool -list -v -keystore ~/.android/debug.keystore -alias androiddebugkey -storepass android | grep SHA1
   ```

   Release 包用 `android/keystore.properties` 里的 keystore：`keytool -list -v -keystore <keystore 文件> -alias <别名>`。
3. **Clients → Create client**，类型选 **Android**，填包名和 SHA-1。Debug 和 Release 的证书不同，各建一个客户端。
4. 第 1 步启用的 Drive API、第 3 步的 Test users、第 4 步的权限对 Android 同样适用。

| 现象 | 原因与处理 |
| --- | --- |
| 「Google 授权配置不匹配」（错误码 10） | 包名或 SHA-1 和项目里的 Android 客户端对不上，或客户端建在了别的项目 |
| 「这台设备没有可用的 Google Play 服务」 | 设备或模拟器没有 Google Play；模拟器请选带 Google Play 的系统镜像 |

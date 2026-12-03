# DriveCinema for Android

原生 Android 版（Kotlin + Jetpack Compose + AndroidX Media3），最低 Android 8.0（API 26）。和 iOS 版一样直接用你的授权读取 Google Drive，不经过任何中转服务器。

## 第一阶段已有的功能

| | |
| --- | --- |
| 登录 | Google Play 服务的授权接口，只请求 `drive.readonly`（以及账号邮箱和名字） |
| 文件 | 浏览「我的云端硬盘」和共享盘里的文件夹，直接播放视频，把文件夹加入影视库 |
| 影视库 | 递归扫描影视目录；文件名解析与 iOS 共用同一套规则（`FilenameParser`，测试用例相同），电影按片名和年份、剧集按剧名合并；继续观看、最近添加、搜索 |
| 海报 | 填写自己的 TMDB Read Access Token 后自动补全海报、简介 |
| 播放 | Media3 ExoPlayer：拖动、字幕（内嵌，以及同目录同名的 SRT / ASS / VTT）、音轨选择、剧集连播；断点续看，看到 95% 自动标记已看 |
| 本地视频 | 用系统文件选择器打开手机里的视频 |

片库和观看记录保存在本机。之后的阶段：与 iOS / Mac 的多端同步（同一份 Drive 应用专用文件）、云端下载、离线缓存、投屏、公开分享、免登录体验。

已知限制：解码依赖手机自带的解码器，部分机型不支持的音频编码（如 DTS、TrueHD）会没有声音；iOS 版用的 VLC 没有这个问题。

## 编译

需要 JDK 17 以上和 Android SDK（compileSdk 37）。用 Android Studio 打开 `android/` 目录，或者命令行：

```sh
cd android
echo "sdk.dir=$HOME/Library/Android/sdk" > local.properties    # Android Studio 会自动生成
cp drivecinema.properties.example drivecinema.properties       # 填自己的 applicationId
./gradlew :app:testDebugUnitTest :app:assembleDebug
```

Google 登录靠 **包名 + 签名证书** 识别 App，代码里没有客户端 ID。所以要在自己的 Google Cloud 项目里建一个 Android 类型的 OAuth 客户端，填 `drivecinema.properties` 里的 `applicationId` 和签名证书的 SHA-1，步骤见 [Docs/GoogleCloud.md](../Docs/GoogleCloud.md#android-客户端)。Debug 包用本机的 `~/.android/debug.keystore` 签名：

```sh
keytool -list -v -keystore ~/.android/debug.keystore -alias androiddebugkey -storepass android | grep SHA1
```

设备需要 Google Play 服务；没有 Play 服务的模拟器或手机无法登录。

## 发布

`keystore.properties`（从 `keystore.properties.example` 复制）指定发布用的 keystore，然后在仓库根目录：

```sh
python3 Scripts/package_release.py android
```

签名后的 APK 在 `Artifacts/release/DriveCinema-<版本>.apk`。用发布 keystore 的 SHA-1 在维护者的 Google 项目里登记 Android 客户端，下载这个 APK 的人就能直接用维护者的 Google 应用登录。

## 结构

| 位置 | 内容 |
| --- | --- |
| `auth/GoogleDriveAuth.kt` | Play 服务授权、访问令牌缓存与刷新 |
| `drive/DriveClient.kt` | Drive REST v3：列目录、账号信息、媒体地址 |
| `library/` | 文件名解析、片库模型与分组、扫描与本机存储（JSON） |
| `tmdb/TmdbClient.kt` | TMDB 搜索 |
| `player/PlayerActivity.kt` | 全屏播放；每个发往 Google 的请求在加载线程上带当前令牌，令牌不进 URL |
| `ui/` | Compose 界面：连接、影视库、详情、文件、设置 |

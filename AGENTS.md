# DriveCinema

开源项目，不上架 App Store，安装包发布在 GitHub Releases。说明见 `README.md`（App 与快速开始）、`Docs/Install.md`（作者打包的安装包）、`Docs/GoogleCloud.md`（配置自己的 Google 应用）、`Server/README.md`（云端下载服务）、`Docs/Details.md`（实现细节）。

## 验证

```sh
swift test                                                    # Core（maxuse/Core，测试在 Tests/）
(cd Server && .venv/bin/python -m pytest -q)                  # 云端下载服务
(cd android && ./gradlew :app:testDebugUnitTest :app:assembleDebug)   # Android（JDK 17+）
xcodebuild test -project maxuse.xcodeproj -scheme maxuse \
  -destination 'platform=iOS Simulator,id=<模拟器 ID>' -derivedDataPath .build/xcode-signed
xcodebuild test -project maxuse.xcodeproj -scheme maxuseMac \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode-macos
```

- iOS 模拟器测试不要加 `CODE_SIGNING_ALLOWED=NO`：读写 Keychain 的用例会报 -34018。
- `ScreenshotTourTests` 把各主要页面截图写到 `.build/shots/latest`，改界面后用它目视检查。
- App 测试目标（`maxuseTests/`）按目录自动收录文件，新增测试文件无需改工程。
- 播放相关用例偶发整批失败（模拟器容器内找不到测试视频），先原样重跑一次再判断。
- Android 的文件名解析 `android/.../library/FilenameParser.kt` 是 iOS `FilenameParser` 的移植，测试用例相同；改其中一边的规则时两边一起改。Android 登录按包名 + 签名证书识别，没有 Google Play 服务的模拟器无法登录。

## 发布安装包

```sh
python3 Scripts/package_release.py ios                                 # 未签名 IPA，用户自己签名安装
python3 Scripts/package_release.py mac --notary-profile <配置名>        # Developer ID 签名、公证、装订的 dmg
```

- 安装包用 `Config/Local.xcconfig` 里的 Google 客户端；脚本清空云端下载服务器、片源索引和全部预设 Key，并在打包后检查 Info.plist，安装包里不能带个人配置或服务器地址。
- 发版前改 `MARKETING_VERSION`（iOS 和 Mac 两个 target），成品在 `Artifacts/release/`。
- Mac 版由 Xcode 自动签名为 Developer ID，公证前先执行一次 `xcrun notarytool store-credentials <配置名> --apple-id <Apple ID> --team-id <Team ID>`。
- 改动权限、登录流程或安装方式时，同步更新 `Docs/GoogleCloud.md` 和 `Docs/Install.md`。

## 约定

- 个人配置只放在不入库的文件里：`Config/Local.xcconfig`（Google 客户端、Bundle ID / Team、服务地址、TMDB 等 Key）、`Server/.env`、`Server/config/`。入库文件里不要出现个人的 Key、域名、邮箱、服务器 IP、Google 项目号或账号 ID，示例一律用 `example.com` 一类占位。
- App 不内置片源索引：`TORRENTCLAW_SERVER` 默认留空，不要加默认地址。
- `Server/` 改动只在仓库内完成，部署由人执行；维护者自己服务器的部署笔记在本地的 `Server/README.local.md`。
- 本地素材不提交（已在 `.gitignore`）：`AppStore/`、`Marketing/`、`Server/public/`、`Server/deploy/publish_*.py`、`Docs/Validation.md`、`*.local.md`。
- 截图放 `Docs/images/`，提交前给邮箱、头像、账号名等个人信息打码。

## 宣传片

工程在 `Marketing/PromoFilm/`，画面由代码逐帧渲染（Chrome + ffmpeg），说明见其中的 `README.md`。

```sh
cd Marketing/PromoFilm
./build.sh [h|v] [real|orig]      # 横 / 竖版，真实影视 / 原创片库；成片在 out/
python3 render.py --sheet 16      # 抽帧拼图到 review/，改完画面先看这个；加 --v 看竖版
```

- 四种组合共用一条时间线和一份音轨，时间点与字幕在 `film/scenes.js` 开头，片库内容在 `film/lib.js`。
- 声音听不到时用 `sfx/probe.py`（频谱图、基频）和 `sfx/levels.py`（逐事件响度）核对，不要只凭下载量选素材。

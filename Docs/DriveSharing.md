# Google Drive 视频分享研究与实现

研究日期：2026-10-20。目标：用户逐个选择自己的视频公开，其他用户在 DriveCinema 内播放。

## 可行性

现有 iOS / macOS App 用 `files.get?alt=media`、HTTP Range 与 VLCKit 播放原文件，可以复用；观看者使用自己的 Google OAuth，不需要分享者的 token，也不需要云端视频代理。Google 官方支持 [Range 下载](https://developers.google.com/workspace/drive/api/guides/manage-downloads)。

公开采用 `type=anyone, role=reader, allowFileDiscovery=false`，即持链接可读，不主动出现在搜索中。链接可以转发，公开不是限人邀请；Drive 界面可能显示文件所有者的姓名和邮箱。参见 [共享语义](https://support.google.com/drive/answer/2494822)、[权限管理](https://developers.google.com/workspace/drive/api/guides/manage-sharing)。

已有的 `drive.readonly` 只能读取；`drive.file` 不覆盖通过全盘扫描发现的全部既有文件。公开既有视频需要 `drive`，或另做 Google Picker 单文件授权。2026-11-04 起普通连接仅请求 `drive.readonly`；首次公开时在分享入口增量请求 `drive`。同步与云端下载另行请求各自权限。旧授权不会自动缩减，可撤销 Google 连接后重新授权。此 scope 能管理整个 Drive，Google 同意页会展示真实授权范围；应用逻辑仍仅修改当前用户确认的视频。发布前需在 Google Cloud 配置该 scope 并核实 OAuth 审核要求。[scope 文档](https://developers.google.com/workspace/drive/api/guides/api-specific-auth)、[permissions.create](https://developers.google.com/workspace/drive/api/reference/rest/v3/permissions/create)。

部分链接需要 `resourceKey`，必须从导入到持久化、元数据读取、Range 读取和重定向全程保留，并通过 `X-Goog-Drive-Resource-Keys` 发送。[官方说明](https://developers.google.com/workspace/drive/api/guides/resource-keys)。

Google Drive 有播放 / 下载限额、组织外部共享政策和下载限制。原文件播放要求 `canDownload`；禁止下载的文件不能用原文件播放器，不能绕过此限制。Drive 网页还受转码和网页支持格式影响，本轮主要面向 App 播放。[播放限制](https://support.google.com/drive/answer/2423694)。

## 流程与边界

- 文件列表和影片详情提供单视频“公开与分享”，不支持公开文件夹或整库；仅所有者可在 App 创建公开权限。
- 先读取真实共享状态；公开操作由用户点击触发，在分享入口获得增量授权后创建 anyone reader。已有公开权限直接复用，不覆盖原有设置。
- 本机按账号和文件记录本 App 创建的 permission ID。只撤回该记录对应的直接 anyone reader 权限；原有、继承或在其他设备创建的权限转 Google Drive 管理。删除后重新检查，不把“删除一条权限”误报为“完全私有”。本机清理或换设备后仍可在 Drive 撤回。
- 分享 `drivecinema://watch?file=…&resourcekey=…`；安装 App 的设备可打开，未安装时需先安装；同时可分享标准 Drive 链接。普通 HTTPS Drive 链接可粘贴导入，不配置 Universal Links。
- 接收者登录自己的 Google 账号，导入链接后读取视频信息，检查下载能力和可读性，保存到本账号片库并播放。链接入口也可以打开该账号已有权限的非公开视频；链接本身不授予额外访问权。
- 不公开字幕、封面、父目录，不把分享者凭据发给接收者。外部字幕可由接收者另行导入。
- 停止公开只影响后续 Drive 请求，已下载的数据、其他明确授权及 Google 权限传播延迟不受本 App 控制。

## 验证

使用模拟 Drive 响应验证权限创建 / 复用 / 撤回、禁止目录共享、resource key 全链路传递、链接验证和 Range / 401 回归；编译 iOS 与 macOS。真实两账号 OAuth 同意、公开播放、停止公开后第二账号访问失败需使用用户主动选择的视频验收；开发过程不改变真实 Drive 权限。

本地验证命令：

```sh
swift test
xcodebuild test -project maxuse.xcodeproj -scheme maxuseMac \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode-macos \
  -only-testing:maxuseMacTests/VideoSharingTests -only-testing:maxuseMacTests/UnifiedLoginTests
xcodebuild test -project maxuse.xcodeproj -scheme maxuse \
  -destination 'platform=iOS Simulator,id=AFA8A6C6-E22B-4FF9-A863-AF94EC715A57' -derivedDataPath .build/xcode-ios \
  -only-testing:maxuseTests/VideoSharingTests -only-testing:maxuseTests/UnifiedLoginTests
```

验证包含重复导入不重复建档、保留进度和收藏、导入失败不写入、切换账号不误写、播放中收到链接时等待播放器关闭，以及 320 / 393 点宽表单截图。模拟器的 App URL scheme 注册已触发系统打开确认；该确认不代表真实 Google 视频已播放。
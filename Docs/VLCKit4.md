# VLCKit 4 与当前 VLCKit 3 的差异

2026-11-22 整理。项目目前使用 MobileVLCKit 3.7.4（iOS）和 VLCKit 3.7.3（macOS）。VLCKit 4 仍是预发布版本（最新标签 4.0.0-a25，没有正式版）。下表依据上游更新说明整理，**没有在本项目上运行或验证过 VLCKit 4**。

## 与本项目相关的变化

| VLCKit 4 的变化 | 对本项目的意义 |
|---|---|
| 新的输出时钟，默认由音频输出驱动；上游说明为「音频偏早或偏晚时不再重采样或丢弃缓冲」 | 对应下文实测到的倍速切换音频中断。变速这一具体场景在 4 上是否消失尚未验证 |
| 内置画中画（iOS 与 macOS），画面仍由 VLC 渲染 | 2026-10-26 撤回画中画，是因为 3 只能经视频回调绕开 VLC 渲染器，字幕不叠加、HDR / 色彩空间处理丢失 |
| 时间与进度按实际输出的画面 / 声音上报，支持亚秒级跳转 | 3 的时间约 250 毫秒刷新一次，并滞后于实际输出；进度条和拖动预览可以更准 |
| iOS、macOS 等平台合并为一个框架 | 现在分别固定并校验两个二进制，之后只需维护一个 |
| 可同时显示两条字幕轨 | 可做双语字幕 |
| 新的 Apple 音频输出（AVSampleBuffer） | 上游称音画同步更细，AirPlay 的暂停 / 拖动 / 停止表现更好，支持空间音频 |
| 新的音轨 / 字幕选择接口、元数据接口，事件机制重写，移除 3 中已废弃的全部接口 | 迁移成本，见下 |

## 在 VLCKit 3 上实测的倍速切换中断

iOS 18.6 模拟器，6 秒合成 MP4（H.264 + AAC），经 `DriveMediaInputStream` 播放，读取 libVLC 日志。每次变速 libVLC 3 都按时钟漂移重新同步音频输出：

| 切换 | libVLC 日志 | 时长 |
|---|---|---|
| 1× → 2× | `playback way too late: flushing buffers`（丢弃已排队音频） | 约 0.34 秒 |
| 2× → 1× | `playback way too early: playing silence`（插入静音） | 约 0.33 秒 |
| 1× ↔ 1.5× | 同上 | 约 0.23 秒 |

- `network-caching` / `file-caching`、`clock-jitter` / `clock-synchro`、`no-audio-time-stretch` 均不改变结果。
- 分 5–12 步渐变到目标倍速，中断缩短到约 0.1–0.15 秒但不能消除，过渡期间有重采样带来的音调波动，变速多耗约 1 秒。试验代码未保留。
- 真机上的中断时长未测。

## 迁移代价

- **稳定性**：仍是 alpha，近期每个预发布版本的说明都包含崩溃修复，用于 App Store 送审有风险。
- **播放层需要移植**：`VLCPlaybackEngine`、拖动预览（`VLCScrubPreview`）、首帧封面（`FrameCaptureBridge`）、Chromecast 投屏都直接使用 3 的接口，需逐个移植并重跑 iOS / macOS 播放测试。
- **体积**：4 的全平台下载包约 900 MB，打进 App 后的增量未测。

## 结论

暂不整体迁移。若要确认倍速中断在 4 上是否消失，可在独立分支只接最小播放路径，用同一测试视频和同一日志口径对比后再决定。

来源：[VLCKit NEWS](https://github.com/videolan/vlckit/blob/master/NEWS)、[VLC NEWS（3.0 → 4.0）](https://github.com/videolan/vlc/blob/master/NEWS)、[VLCKit 标签](https://github.com/videolan/vlckit/tags)。

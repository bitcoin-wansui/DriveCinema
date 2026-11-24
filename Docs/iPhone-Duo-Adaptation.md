# iPhone Duo 适配手册（可复用于其他 App）

调研日期：2026-10-22。适用于原生 SwiftUI / UIKit 项目；文中的 DriveCinema 结论来自本仓库源码检查。其他框架可复用检查方法，但需要在各自原生容器层落地。

## 1. 先确定适配目标和工具链

Apple 区分不同 SDK 的呈现方式：iOS 26 及更早构建存在兼容留白；iOS 27 构建可利用更多内屏空间；iOS 27.1 及更新 SDK 启用完整边到边布局及侧向工具栏行为。应以 Xcode 27.1 和 Duo 模拟器作为正式验收环境。**升级编译 SDK 与提高最低支持系统版本是两件事**：现有 App 可以保留旧系统回退路径。[官方准备指南](https://developer.apple.com/iphone-duo/prepare/)

开始迁移其他 App 时，先记录：

```sh
xcodebuild -version
xcodebuild -showsdks
xcrun simctl list devices available
```

同时核对部署目标、支持方向、设备族和第三方播放器 / 地图 / 摄像头 SDK。不要为了得到“大屏布局”直接把最低系统版本升到 27.1。

本次环境只有 **Xcode 27.0 / iOS 27.0 SDK**，没有 Duo 模拟器。下面的新 API 示例来自 Apple 文档和讲座，未在本机 27.1 工具链编译；本项目的普通 iPhone / macOS 测试不能替代 Duo 原生验收。

## 2. 每个 App 都先做一轮代码扫描

在应用源码目录运行，排除 Vendor、Pods、生成目录：

```sh
rg -n 'UIScreen\.main|nativeBounds|userInterfaceIdiom|UIDevice\.current\.orientation|statusBarOrientation|interfaceOrientation' AppSources
rg -n 'horizontalSizeClass|verticalSizeClass|supportedInterfaceOrientations|UIRequiresFullScreen' AppSources Config
rg -n 'ignoresSafeArea|safeAreaInsets|\.frame\(width:|\.position\(|\.offset\(' AppSources
rg -n 'UIWindow\(|connectedScenes|requestGeometryUpdate|\.id\(' AppSources
```

这些命中是审查入口，不是必须全部删除的错误。例如按钮的固定点击尺寸通常合理；把整页宽度固定为某一款 iPhone 的宽度则需要修改。

审查时逐项回答：

| 问题 | 修改原则 | 验证方式 |
| --- | --- | --- |
| 尺寸是否来自全屏单例？ | 使用当前视图 / 窗口的可用空间 | 分屏与连续缩放 |
| 是否在启动时只读取一次尺寸？ | 每次布局时重新计算 | 同一页面反复收合 |
| 是否把 phone / pad 当布局开关？ | 根据可用宽高及内容需求选择布局 | iPhone 大窗口、iPad 小窗口 |
| 是否把旋转方向当窗口形状？ | 比较容器宽高 | 横向设备中的窄分屏 |
| 是否假设安全区只在顶部和底部？ | 内容尊重四边安全区 | Duo 内外屏、横竖栏切换 |
| 重排是否重建播放器或编辑器？ | 状态所有者与视图身份保持稳定 | 记录播放时间、选中项、输入内容 |

Apple 建议修复屏幕单例、方向和设备类别假设，并用 Device Hub、窗口缩放以及 Duo 模拟器验证。支持相应工具链时，可通过 `xcrun agent skills export` 导出 Xcode 的适配检查 skill；此命令在本机未执行。[官方扫描与测试建议](https://developer.apple.com/iphone-duo/prepare/)

## 3. 可立即复用的基础实现

以下是项目通用实现建议，不依赖 Duo 新 API。

### SwiftUI：根据容器布局，状态由稳定的父级持有

```swift
struct AdaptiveBrowser: View {
    @State private var selectedID: String?
    // 此阈值是产品选择，需按内容测试，不是 Duo 的硬件尺寸。
    private let wideThreshold: CGFloat = 720

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width >= wideThreshold {
                HStack {
                    ItemList(selection: $selectedID)
                    ItemDetail(id: selectedID)
                }
            } else {
                ItemList(selection: $selectedID)
            }
        }
    }
}
```

`ItemList` / `ItemDetail` 是需要替换的业务视图。对标准主从导航，优先考虑 `NavigationSplitView`。不要把播放器模型分别创建在宽 / 窄两个分支里；把 `@StateObject` 放在共同父级或稳定会话中，再传给子视图。也不要用窗口宽度或折叠角度作为整个页面的 `.id(...)`。

网格可使用 `.adaptive(minimum:)` 计算列数；内容型按钮可用 `ViewThatFits` 在完整文字与紧凑表示之间切换。断点前后都要测，尤其是长中文标题和辅助功能字号。

### UIKit：在当前容器的布局生命周期中更新

```swift
override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let available = view.safeAreaLayoutGuide.layoutFrame
    updateLayout(in: available) // 项目自己的布局方法
}
```

使用 Auto Layout 时，更新约束或布局配置，不需要每帧手工设置所有子视图 frame。显示倍率从当前 `traitCollection.displayScale` 获取；绑定窗口时使用对应 `UIWindowScene`，不要在多窗口 App 中无条件取 `connectedScenes.first`。

### 图片与播放器

- 背景可铺满容器，按钮、时间、字幕菜单和拖动气泡应在安全区域内。
- 海报 `fill` 在宽屏会裁切，Logo 和包含文字的图片通常更适合 `fit`；按内容类型决定。
- 预览气泡的位置先在本地坐标系计算，再按实际容器边界限制；不能用整块屏幕宽度。
- 宽度变化时重新布局视频表面；暂停时也要确认最后一帧能重绘。
- 布局变化不应触发重新下载图片、重新创建解码器或重复打开文件。资源缓存键使用资源身份和版本，不使用视图宽度或折叠角度。

## 4. Xcode 27.1 阶段：工具栏与折叠区域

### 侧向导航栏 / 工具栏

优先把操作放进 `NavigationStack`、`NavigationSplitView`、`TabView` 等系统导航容器。Apple 的侧向栏会重新组织操作；工具项提供标题和符号，让系统选择表示形式。不要把自定义横向大按钮条当成系统工具栏，也不要手动把所有按钮旋转 90°。[官方工具栏讲座](https://developer.apple.com/videos/play/tech-talks/111462/)

审查自定义 `ToolbarItem`：关闭 / 返回、主要操作、次要操作是否各自有合适 placement；数量过多时是否仍能在溢出菜单找到；仅文字或包含复杂控件的项目是否需要保留横向表示。设置页、搜索页、sheet 内的栏也要单独测试。

### 折痕、遮挡区域和双区域布局

Apple 提供 reserved regions 表达折叠分区和摄像头遮挡，并提供 `ArrangementView` / `UIArrangementViewController` 布置两个相关区域。折叠角度适合交互效果，布局优先使用区域信息和系统容器。[官方自适应布局讲座](https://developer.apple.com/videos/play/tech-talks/111463/)

下面是按官方 API 改写的最小示意。**需要 27.1 SDK 编译，并添加旧系统回退；不能直接复制到本机 27.0 构建中。**

```swift
@available(iOS 27.1, *)
struct FoldAwareContent: View {
    var body: some View {
        GeometryReader { proxy in
            let divisions = proxy.reservedRegions(kind: .division)
            // 业务方法：根据区域 frame 安排关键按钮，避免跨越折痕。
            MainCanvas(divisionFrames: divisions.map(\.frame))
        }
    }
}
```

`MainCanvas` 为业务占位视图。需要查询摄像头遮挡时改用 `.occlusion`。普通连续列表保留自然滚动；视频 + 控制区这类关系明确的内容可评估 arrangement。不要把 arrangement 当作导航容器替代品。[区域与 arrangement 的适用范围](https://developer.apple.com/videos/play/tech-talks/111463/)

对播放器，本项目建议的下一阶段设计是：平放时维持沉浸视频；半折时让画面与控制区域落在各自可用分区，进度预览跟随控制区。区域尺寸变化只改变布局，继续使用同一个播放会话。这是本项目的设计方案，尚未实现 Duo 专有布局。

## 5. 状态、分屏与多窗口

折叠、旋转、分屏都可能在操作过程中发生。建议把导航路径、搜索词、选中条目、编辑草稿和播放会话与布局选择解耦。

如需多窗口，明确每个窗口独立的状态：一个窗口的关闭不应停止另一个窗口的播放；旋转请求针对发起操作的 scene；共享图片缓存可以放在应用级，导航和播放控制不宜全局只有一份。

Apple 的多场景能力在 Duo 不同显示状态下可能动态变化，创建窗口时需要处理失败。`onHingeChange` / `UIHingeInteraction` 可用于铰链交互，scene accessories 用于特定跨显示场景；普通 App 不需要为基础适配强行加入这些能力。[官方多显示与场景讲座](https://developer.apple.com/videos/play/tech-talks/111464/)

## 6. 可复用的验收表

这些是建议执行的测试，不表示已在本项目全部完成。宽度是测试取样，不是设备规格。

| 场景 | 操作 | 通过标准 |
| --- | --- | --- |
| 窄外屏 / 大字号 | 进入首页、设置、详情、搜索 | 无横向溢出，关键操作可达 |
| 内屏展开 | 从外屏打开当前页面 | 同一条目、同一搜索词、同一导航位置 |
| 连续调整尺寸 | 320 → 393 → 760 → 1024 → 393 点 | 无状态清空、重复网络任务或卡死 |
| 半折与方向切换 | 操作播放 / 暂停 / 拖动 | 控件和预览避开保留区域 |
| 与其他 App 分屏 | 调整各自可用空间 | 每个窗口按自身容器布局 |
| sheet / 菜单 / 键盘 | 保持弹窗打开后折叠 | 可关闭、可确认、焦点与输入保留 |
| 视频播放中折叠 | 包含暂停后折叠、恢复播放 | 进度连续、视频表面未被销毁 |
| 重开与断网 | 加载海报后退出、离线重开 | 命中磁盘缓存；未缓存资源正常降级 |
| VoiceOver / RTL | 导航、调整进度、展开菜单 | 标签清楚、顺序合理、无不可达按钮 |

最终保留 Duo 模拟器 / 真机截图及测试记录。普通 `UIHostingController` 改尺寸能发现部分布局问题，但不能证明侧向栏、折痕区域或内外屏切换正确。

## 7. DriveCinema 本次审查结果与后续顺序

| 源码位置 | 当前情况 | 后续动作 |
| --- | --- | --- |
| `ContentView.swift` | iOS 使用系统 TabView + NavigationStack | 用 27.1 检查侧向栏；暂不增加多播放窗口 |
| `LibraryView.swift` | 首页按 GeometryReader 的宽度切换布局 | Duo 实测 700 点断点和宽屏海报裁切 |
| `MediaDetailView.swift` | 容器宽度约束、可滚动详情 | 复测超长文本、弹窗与侧向安全区域 |
| `PlayerView.swift` | 解码器由稳定 StateObject 持有；尺寸变化可重绘 | 新增区域 API 后安排半折控制区；旋转 scene 来源待改 |
| 进度预览 | 本次补齐首次拖动立即启动、示例视频来源及窄区域宽度限制 | 在 Duo 确认区域与气泡坐标一致 |
| `DriveArtworkLoader.swift` | 本次加入内存 + 磁盘海报缓存及首帧回退 | 保持缓存与布局独立；真机长片性能待测 |
| 工程配置 | iOS 18 起、支持 iPhone / iPad，多方向配置 | 保留部署目标；使用 27.1 SDK 重新编译验收 |

推荐执行顺序：基础尺寸 / 状态审查 → 27.1 编译 → 系统栏回归 → 自定义播放器区域适配 → 全姿态测试 → 准备商店素材。不要把“27.0 已编译通过”标记成“Duo 已完成适配”。

## 8. 发布资料

Apple 2026-10-05 的公告要求使用 Xcode 27.1 准备 Duo，并说明从 **2027 年 4 月起**提交的 App / 游戏需要提供 Duo 截图。发布前再次查看最新规则和截图规格，避免把本文调研日期之后的变动遗漏。[提交公告](https://developer.apple.com/news/?id=kkphp5qo)

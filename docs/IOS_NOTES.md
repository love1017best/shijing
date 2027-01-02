# iOS 端开发备忘（App / 折叠屏 / 离线缓存 / 小组件）

> 面向修改 `ios/` 的开发者与 Agent，只记录当前生效的设计约束与容易复发的平台陷阱。模块划分见 `docs/ARCHITECTURE.md`。

## 1. 构建、签名与验证环境

- **Xcode 路径**：本机 `xcode-select` 指向命令行工具，`desktop/scripts/common.zsh` 自动探测最新版 `/Applications/Xcode*.app`；手动执行 `xcodebuild` / `xcrun` 时显式加 `DEVELOPER_DIR=/Applications/Xcode-27.3.0.app/Contents/Developer`（按实际版本目录）。
- **严格并发与共享代码**：`ios/project.yml` 全局启用 `SWIFT_STRICT_CONCURRENCY: complete`，主 App、小组件、单元测试与 Release 构建均须保持 0 警告。`Shared/Models.swift`、`Shared/APIClient.swift`、`Shared/CoreLogic.swift` 保持纯 Swift/Foundation，供 `go test` 中的 `TestIOSContract` 与 `TestIOSCoreLogic` 通过 `xcrun swiftc` 编译运行。
- **本地化**：`project.yml` 的 `developmentLanguage` 保持 `zh-Hans`，避免系统控件与日期退回英文。
- **免费签名限制**：
  - 7 天过期、无 APNs 推送、无 App Groups、无用户自定义设备名权限（`UIDevice.current.name` 仅返回通用机型名，用户输入的名称存 UserDefaults 复用）。
  - 团队 ID 仅放在 gitignore 的 `ios/ShiJing/Local.xcconfig`，严禁写入 `project.yml` 或提交进工程文件。
  - App、小组件与快捷指令通过共享钥匙串（`ShiJingKeychainGroup`）共享令牌、`CurrentMac`、`OfflinePrefs` 与通知去重水位。**写入共享钥匙串后绝不可对 `group: nil` 调用 `SecItemDelete`**（省略组名会删除进程有权访问的全部组条目）；旧条目迁移须先通过 `kSecReturnAttributes` 获取精确组名后再删。
- **Release 构包**：真机安装使用 Release 配置（剥符号，且主 App 排除仅供 Debug `-demoWidgets` 使用的 `WidgetViews.swift`）；任何引用 `WidgetViews` 的 App 代码须包在 `#if DEBUG` 中。
- **模拟器验证范围与操作**：
  - 小版本只验 **iPhone Duo 内外屏 × 横竖屏**（共四种），验完 `xcrun simctl shutdown` 释放内存；普通 iPhone 与 iPad 仅在用户明确要求时验证。
  - Duo 截图指定屏幕：外屏 `--display=1`、内屏 `--display=3`。展开/合上在 Device Hub 中操作；**禁止执行 `simctl io … screenConfig power off`**（会导致 SpringBoard 崩溃）。
  - 常用 Debug 启动参数：`-demo`、`-demoRunning`、`-demoOffline`、`-demoAll`、`-demoSelect`、`-demoPreview`、`-demoInfo`、`-demoFullscreen`、`-demoConfirmDelete`、`-demoPending`、`-demoSettings`、`-demoPhoneGroup`、`-demoMacGroup`、`-demoLibraryPage`、`-demoRecords`（配合 `-demoLog` / `-demoDeletions` / `-demoExcluded`）、`-demoAbout`、`-demoPair`、`-demoScan`、`-demoWidgets`、`-demoExpiring`、`-demoLastRun`（配合 `First` / `Sim` / `Stopped` / `Failed` / `Archive`）。

## 2. 布局、导航与 iPhone Duo 适配

- **系统标签栏与外屏特性**：
  - iPhone Duo 外屏（真机 457×678 / 模拟器 466×678）系统报 `regular` 尺寸类，浮动标签栏固定占右侧 84pt 安全区。禁止覆写 `horizontalSizeClass`（会触发系统崩溃），普通页面不加 `ignoresSafeArea` 以免内容被标签栏遮挡。
  - iPad 顶部标签栏沿用系统原生样式，不自绘顶栏。
- **列表页宽度与底色**：
  - 设置页与记录页均为三栏分页 `SegmentedPagerView`（顶部分段控件放 `.safeAreaInset(edge: .top)`），列表保持单栏，通过 `contentWidthCap(max: 680)` 的 `contentMargins(..., for: .scrollContent)` 收窄内容（窄屏保底 `baseInset = 20`，用 `GeometryReader` 实时量宽），并在页面根视图铺 `.background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())`。
- **概览页与缩略图网格**：
  - 概览页只放状态与核心操作，不放可改设置；连接徽标常驻显示（`.live` 显示 9pt 绿点，其他状态附带状态文字）；横幅轮播每 10 秒换图，前台判断使用 `UIApplication.shared.applicationState`（避免在长生命周期 Task 中读到过时的 `scenePhase`）。
  - 概览的 `WallGrid`（`rows != nil`）使用固定行列 `VStack(HStack)`，不使用 `LazyVGrid`（List 内懒加载格子易错位）；每格由 `Color.clear.aspectRatio(16/10, .fit)` 定尺寸、挂 `.id(w.id)`，且 `WallImage` 异步回写前校验 `loadedKey == targetKey`，防止首次布局列数变化时串图。
  - 概览 `WallGrid` 默认 `minThumb = 96`（`WallGridLayoutLogic`），保证 Duo 外屏竖屏（可用宽 313–322pt）稳定一行 3 张；「全部壁纸」页保持 `minThumb = 120` 与 `LazyVGrid`。
- **弹层与悬浮样式**：
  - `confirmationDialog` 必须挂在触发它的按钮或单个格子上（regular 宽度上按挂载视图定位 popover）；扫码/配对/手动输入等 `fullScreenCover`/`sheet` 挂在 `SetupView` / `AddMacView` 稳定容器上（`NearbyFlow`），不可挂在会因 Bonjour 刷新而重建的 List 行或 Section 上。
  - 大图预览（`previewing`）与「全部壁纸」导航状态挂在 `DashboardView` 上，避免转屏重建子视图丢失状态。
  - 所有悬浮毛玻璃块统一使用 `Glass.swift`（`glassBackground(in:tint:)`），深色底图上配合 `tint` 压暗；分享原图直接经 `SharePresenter` 调 `present(UIActivityViewController)`。
  - 删除记录页筛选保持多选胶囊标签（空选 = 全部），按天折叠使用自定义 Section Header 按钮与箭头。

## 3. 大图预览（`WallPreview`）

- **版式与遮挡避让**：
  - 整页 `.ignoresSafeArea()` 铺满，安全区与版式判定全部使用 `WindowMetrics` 探针报告的窗口尺寸（`layoutSize`，弹跳转输入框期间锁定 `jumpLayout`），不依赖 SwiftUI `onGeometryChange` 临时尺寸，也不使用 `ViewThatFits`。
  - 三套操作按钮版式：普通手机竖屏（底部 `actionRow`）、宽屏竖放（顶部 `topActions`，Duo 内屏竖放宽 < 700 时与状态栏并排并避让右上 `reservedRegions(.occlusion)`）、侧栏竖列（Duo 内屏横放、外屏竖/横放、普通手机横放）。
  - 侧栏竖列：`columnOnRight` 实时计算（竖放恒右，横放按 `reservedRegions(.occlusion)` 摄像头所在半屏换边）；离屏边 24pt；横放小屏隐藏状态栏，Duo 内屏横放与外屏竖放保留状态栏并从状态栏/摄像头遮挡区下沿起排。
  - 侧栏模式下 `FilmStrip` 传入缩窄 `inset` 并在内部 `.clipped()` 裁切越界滚动内容。
- **翻页、缩放与动态清晰度**：
  - 自写三页槽位（`PageSlot` 按文件名定身份），手势与缩放数学集中在 `Shared/CoreLogic.swift` 的 `PreviewGestureLogic`。
  - 大图按当前画布物理像素经 `ImageDecodeCapLogic` 裁顶解码；折叠屏展开或双指放大时无缝升级清晰度（升级中保留旧图不闪灰），合回外屏或缩小复用已有高清图不降级重解。

## 4. 网络连接、离线缓存与离线队列

- **连接与安全**：
  - 拿到桌面 TLS 指纹后强制 HTTPS + HTTP/2 并校验叶证书指纹（`TLSPinSessionPool`），不匹配报 `APIError.tlsFingerprintMismatch` 且不降级明文；旧配对设备首次连上自动回填指纹。
  - 视图层发请求统一经 `session.request { ... }`，网络层失败立即 `noteNetworkFailure` 转 `.offline`，401 一律转 `.unpaired`；结合 `NWPathMonitor` 与 `OfflineMode`（手动/蜂窝离线）实时切换状态，断连时经 `MacRelocator` 按 `sid` 自动重定位新局域网地址。
  - 后台恢复通过 `ForegroundRecoveryLogic` 显式跟踪是否进过 `.background` 及 `.inactive` 停留时长（不依赖 `oldPhase == .background`），回前台或手动「立即重试」时调用 `start(force: true)` 重置 `URLSession` 连接池、重建 `NWPathMonitor` 并清空重定位冷却；`APIClient.events` 对首帧建连单独限 10 秒超时，网络层失败同样清理连接池，避免后台挂起后残留的半开 HTTP/2 连接阻塞重连。
- **离线缓存（按 Mac 分目录、单队列单上限、高清互斥二选一）**：
  - 目录：`Application Support/拾景/images/<macID>/<prefix>-<safeName>`（排除出备份）；换批时 `keepOnly` 清理旧批次，不跨批次建子目录。
  - 高清缓存模式（`HighResCacheMode`，复用 UserDefaults 键 `cacheOriginals`）：「原图（`.original`）」与「预览图（`.image`，2732w）」**互斥二选一，绝不重复落盘**。
  - 读盘顺序（`preferredDiskFile`）：查看 `.image` 始终优先命中原图并按屏幕像素流式下采样；原图模式下前台在线预览未缓存壁纸仅缓存进内存，不落盘 `.image`；写入原图（`writeDisk` / `installOriginal`）、应用启动（`deduplicateOverlappingHighRes`）与在线切换模式时自动清理互斥旧档（离线切换模式暂留旧档待重连替换）。
  - 后台队列（`ImageStore+Prefetch.swift`）3 路并发，按「缩略图 → 横幅 → 当前模式高清图」顺序存入，全局上限覆盖所有 Mac 目录合计；前台按需加载限 6 路并发；自动预取受 `PrefetchPolicy` 约束（低电量 / 高温 / 低数据自动暂缓，手动「补齐」`force: true` 覆盖）。磁盘清理与占用统计放 `Task.detached`，统计与预取前均先 `await waitForClear()`。
  - `OfflineStore` 的快照与三路记录缓存（配合服务端 ETag/304）统一排在同一条串行 `writeQueue` 上落盘与清理。
- **离线操作队列**：
  - 离线「移出」「不再选」「删除原图」按 Mac 存入 UserDefaults 并从本地列表隐藏；连回后「移出」「不再选」逐条消费重放（取出即落盘，失败放回队首，重放前先 `refreshWalls(force: true)`）。
  - 「删除原图」不可撤销，不自动重放，需连上后在「待处理操作」页人工逐张或批量确认。

## 5. 小组件（`ios/ShiJingWidget/`）

- `StatusWidget` 支持主屏幕与锁屏三种尺寸，`PhotoWidget` 仅做主屏幕尺寸；两者通过 `shijing://wall/<文件名>` 深链直达大图预览。
- **渲染内存红线**：背景图下采样解码严格**封顶 1000px**（超过阈值易致小组件渲染进程 OOM，表现为橙色渐变 + 灰色占位块）。
- **时间线预算与缓存池**：`TimelineMaker` 整体限时 20 秒（避免超时被系统终止）；缓存放小组件 `Caches`（`WidgetCache`），容量与换图间隔由 `WidgetEnergyPolicy` 分级控制，离线时在本地池轮换并按退避周期重试。
- **着色 / 透明模式**：`showsBackground` 同时检查 `showsWidgetContainerBackground && widgetRenderingMode == .fullColor`；非全彩时在内容层绘制原色壁纸（`widgetAccentedRenderingMode(.fullColor)`）并叠原色 `UIImage` 渐暗遮罩。
- **双 Target 共享文件**：`WidgetViews.swift` 是唯一同时编进 Debug App 与小组件的视图文件，两边共用的小组件辅助类型放这里。拉取真机小组件容器日志：`xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.love1017best.shijing.ios.widget --source . --destination <目录>`。

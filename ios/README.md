# 拾景 iOS 遥控端

使用 SwiftUI 开发的原生 iPhone / iPad 应用，在局域网里遥控 Mac 上的拾景：查看实时进度、换一批壁纸、停止运行，浏览当前壁纸并移出 / 不再选 / 删除原图。筛选和复制都在 Mac 上执行。

- 最低 iOS 17。
- 界面按实际宽度排版：窄屏显示一栏；宽屏（横屏、展开的大屏、分屏的宽半边、iPad）上方是状态卡，下面分左右两栏。切换、添加 Mac 在标题菜单里。
- 两个 target：App（`ShiJing`）和主屏幕小组件（`ShiJingWidget`）。两边都编译 `ShiJing/Shared/` 里的代码（接口、模型、钥匙串、快捷指令操作、完成通知）。
- 免费签名没有 App Groups，App 和小组件通过**钥匙串共享**交换数据（`keychain-access-groups`，组名 `<团队前缀>com.love1017best.shijing.shared`，写在两边 Info.plist 的 `ShiJingKeychainGroup` 里），配对令牌和当前选中的 Mac（`CurrentMac`）都存在这个组里。
- 接口定义在 `desktop/remote*.go`，两边的状态结构（`RemoteState`）字段一一对应，改一边要同步另一边；`desktop/contract_test.go` 在运行 `go test` 时自动编译 `Shared/Models.swift` 和 `Shared/APIClient.swift` 做两端契约测试。

## 安装到自己的手机（免费 Apple ID 即可）

需要完整的 Xcode（App Store 免费下载），只有命令行工具无法签名安装。

1. 在 Xcode › Settings › Accounts 里登录自己的 Apple ID。
2. 用 Xcode 打开 `ios/ShiJing.xcodeproj`，在 ShiJing target → Signing & Capabilities → Team 里选自己的 Personal Team。
   Xcode 会把团队 ID 写进工程文件。把它移到 `ios/ShiJing/Local.xcconfig`（已加入 gitignore，内容只有一行 `DEVELOPMENT_TEAM = 团队ID`），再在 `ios/` 下运行 `xcodegen`，重新生成的工程文件里就去掉了团队 ID。这一步只需要做一次。
   如果提示 bundle id 已被占用，把 `com.love1017best.shijing.ios` 改成其他名字，小组件的 `….ios.widget` 和钥匙串组名也一起改。
3. 用数据线把 iPhone 连到 Mac，在 Xcode 顶部选中这台手机，点运行；也可以使用下面的命令行。
4. 第一次安装：在手机上打开「设置 › 隐私与安全性 › 开发者模式」并重启确认；安装后在「设置 › 通用 › VPN 与设备管理」里信任自己的开发者证书。

在这个仓库里开发时使用 `desktop/scripts/install-local.sh`：它重新安装 Mac 端，并把 iOS 版安装到所有连接的 iPhone / iPad 上（见根目录 CLAUDE.md「两个会话并行开发」）。

一键续签免费签名并重新安装到已连接的手机或平板，运行 `desktop/scripts/renew-ios.sh`（内部复用 `install-ios.sh --refresh-signing`）：

```bash
desktop/scripts/renew-ios.sh                      # 一键续签并重装最新发布版到所有已连接的设备
desktop/scripts/renew-ios.sh --device Pad         # 只重装名称含「Pad」的设备
desktop/scripts/renew-ios.sh --current            # 用当前工作区代码续签并重装
desktop/scripts/renew-ios.sh --status             # 只查看当前签名到期时间，不执行续签
```

平时只装机（不强制续签，剩余不足 2 天时自动刷新）也可以使用 `desktop/scripts/install-ios.sh`：

```bash
desktop/scripts/install-ios.sh                    # GitHub 上最新发布的版本（签名不足 2 天自动刷新）
desktop/scripts/install-ios.sh --refresh-signing  # 提前强制刷新免费签名并重装
desktop/scripts/install-ios.sh --current          # 当前工作区的代码（包括未提交的改动）
desktop/scripts/install-ios.sh --device Pad       # 只安装到名称含「Pad」的设备；省略时安装到所有连接的设备
```

默认安装最新发布的 tag：脚本在临时 worktree 里检出这个 tag 再构建，构建内容只包含这个 tag 的代码，安装完删除临时 worktree。`/Applications` 里的 Mac 版保持原样。设备需要解锁、信任这台电脑并打开开发者模式。当本机缓存的描述文件剩余不足 2 天或传入 `--refresh-signing` 时，脚本会先备份旧文件再向 Apple 重新签发 7 天描述文件（拉取失败时自动恢复备份）；拉取新描述文件要求 Xcode 中已登录 Apple ID。

手动逐步安装（脚本会自动探测本机最新版 Xcode；手动运行命令时，若 `xcode-select` 仍指向命令行工具，按实际安装路径设置 `DEVELOPER_DIR`）：

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer   # 按本机实际 Xcode 路径填写（如 Xcode-27.3.0.app）
xcrun devicectl list devices                     # 查看手机的 Identifier
cd ios
xcodebuild -project ShiJing.xcodeproj -scheme ShiJing -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build -allowProvisioningUpdates build
xcrun devicectl device install app --device <Identifier> build/Build/Products/Release-iphoneos/拾景.app
xcrun devicectl device process launch --device <Identifier> com.love1017best.shijing.ios
```

免费账号的限制：

- 安装的应用 **7 天后过期**，过期后无法启动。用 Xcode 再运行一次即可续签，数据和配对保留。
- 同一个 Apple ID 最多同时安装 3 个自签名应用。
- App 和小组件扩展各需要一个 App ID；免费账号 7 天内最多注册 10 个 App ID。
- 没有远程推送。完成通知只在两种情况下发出：App 切到后台后仍保持连接的约 30 秒内（系统给的后台时间），或小组件刷新时发现这次已经换完。回到前台时自动重连并显示最新状态。
- 到期时间读取自安装包里的 `embedded.mobileprovision`，剩余不到 2 天时概览顶部提醒，到期前一天发本地通知。

## 开发

工程文件由 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 根据 `project.yml` 生成。增删源文件或修改 `project.yml` 后运行：

```bash
brew install xcodegen   # 只需要安装一次
cd ios && xcodegen
```

| 文件 | 内容 |
|---|---|
| `ShiJingApp.swift` | 入口：没有配对时显示 `SetupView`，否则显示三个标签页；前后台切换时断开 / 重连；本地通知 |
| `MacListView.swift` / `PairView.swift` | 首次配对页、添加 / 管理 Mac、附近的 Mac 和手动输入地址 / 输入配对码 |
| `QRScan.swift` | 扫描电脑上的配对二维码 |
| `DashboardView.swift` | 概览：横幅卡（点击进入幻灯片）、状态、步骤、进度、换一批 / 停止、配置方案、上一轮对比、签名到期提醒、待删除原图入口 |
| `SlideshowView.swift` / `SlideshowChrome.swift` | 幻灯片模式：全屏交叉淡入淡出播图、四向安全区/遮挡区避让与防息屏 / 液态玻璃状态胶囊、时钟与文件名卡片、宽/紧凑控制条（点卡片或「整理」跳到当前图的大图预览） |
| `ProfilesSection.swift` | 配置方案分组：概览页和设置页共用的方案切换与切换并换一批界面 |
| `PendingQueueView.swift` | 「待删除原图」队列页：查看电脑上排队的待删除原图，逐条或全部取消 |
| `SettingsSection.swift` / `SettingsComponents.swift` / `OfflineCacheSection.swift` | 「设置」标签（电脑上的拾景 / 这台设备 / 关于三栏）、配置方案、图库目录二级页、通用设置组件与离线缓存分区 |
| `RecordsPage.swift` | 「记录」标签：运行日志、删除记录（含待删除原图入口）、不再选（按钮 / 左滑 / 长按恢复）三栏，以及离线时读取缓存的逻辑 |
| `QueuedActionsView.swift` | 「待处理操作」页：离线时记下的移出、不再选、删除原图 |
| `WallpapersView.swift` / `WallActions.swift` | 缩略图网格、「全部壁纸」页、撤销移出、统一的壁纸整理操作定义与按钮 |
| `WallPreview.swift` / `WallPreviewChrome.swift` / `WallPreviewComponents.swift` | 大图预览、自适应顶底侧栏壳层、缩放与底部缩略图条 |
| `RemoteSession.swift` / `RemoteConnection.swift` / `RemoteSession+Actions.swift` | 单台 Mac 的会话状态 / 连接状态机、SSE 事件流、网络监测与 Bonjour 重定位 / 换批、设置、撤销、壁纸整理与存相册操作 |
| `RemoteSession+Queue.swift` | 离线操作队列：保存、连接后逐条处理、确认删除原图 |
| `OfflineMode.swift` / `Shared/OfflinePrefs.swift` | 离线模式：手动离线、使用蜂窝网络时离线；设置存在共享钥匙串，小组件也读 |
| `ConnectionUI.swift` | 连接异常时的整页提示、断开 / 重连时的状态徽标 |
| `OfflineStore.swift` | 离线快照（最后一次连接时的状态和壁纸列表）和记录页的三份缓存，带同步时间 |
| `ImageStore.swift` / `ImageStore+Disk.swift` / `ImageStore+Prefetch.swift` | 图片内存缓存与前台 6 路并发加载 / 按 Mac 分目录磁盘缓存、清理与占用统计 / 后台 3 路并发预取队列 |
| `AppSupport.swift` | Application Support/拾景 下各子目录的位置 |
| `Glass.swift` | 悬浮块的玻璃背景（iOS 26 使用系统液态玻璃，更早的系统使用 `.ultraThinMaterial`） |
| `SigningExpiry.swift` | 免费签名到期时间 |
| `AppShortcuts.swift` | Siri、聚焦和操作按钮里可直接使用的快捷指令 |
| `RemoteSessionDemo.swift` | Debug 构建的演示数据（`-demo*` 启动参数，截图用） |
| `Shared/APIClient.swift` / `Shared/Models.swift` | 接口客户端 / 数据结构（App 和小组件共用） |
| `Shared/CoreLogic.swift` | 纯逻辑模块：离线队列演进、图片缓存淘汰、小组件缓存池清理、断线重连退避与幻灯片播放规则（可脱离 Xcode 由 `go test` 编译运行单测） |
| `Shared/MacRelocator.swift` | Mac 局域网地址变化时按 Bonjour `sid` 自动发现新地址并更新连接（App、小组件、快捷指令共用） |
| `Shared/SharedKeychain.swift` | 共享钥匙串：令牌、`CurrentMac` |
| `Shared/Intents.swift` | 换一批 / 停止 / 状态三个 App Intent（快捷指令和小组件按钮使用） |
| `Shared/RunNotifier.swift` / `Shared/WidgetReload.swift` | 完成通知（按 Mac 隔离去重水位）/ 触发小组件时间线刷新 |
| `Discovery.swift` | Bonjour（`_shijing._tcp`）发现和解析 |
| `MacStore.swift` | 配对过的 Mac（UserDefaults），选中的那台同步写入共享钥匙串 |
| `../ShiJingWidget/ShiJingWidget.swift` | 两种小组件（「拾景」/「拾景壁纸」）、控制中心按钮、时间线和离线缓存 |
| `../ShiJingWidget/WidgetViews.swift` | 小组件各尺寸的界面（App 的 Debug 构建也编译它，供 `-demoWidgets` 演示页使用） |

没有安装 Xcode 时，可以用命令行工具做类型检查。iOS 专有的修饰符包在 `#if os(iOS)` 里，所以能用 macOS SDK 检查：

```bash
cd ios/ShiJing
swiftc -typecheck -swift-version 5 -parse-as-library -target arm64-apple-macos15 \
  -sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk *.swift Shared/*.swift
```

需要使用 26.x 的 SDK：27.x 的 SwiftUI 把 `@State` 改成了宏，命令行工具里缺少对应的宏插件。

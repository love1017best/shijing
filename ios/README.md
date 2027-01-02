# 拾景 iOS 遥控端

使用 SwiftUI 开发的原生 iPhone / iPad 应用，在局域网里遥控 Mac 上的拾景：查看实时进度、换一批壁纸、停止运行，浏览当前壁纸并移出 / 不再选 / 删除原图。筛选和复制都在 Mac 上执行。

- 最低 iOS 17，全局开启 Swift 严格并发检查（`SWIFT_STRICT_CONCURRENCY: complete`）。
- 界面按实际窗口宽高自适应排版：窄屏与竖屏单栏；矮宽屏（普通 iPhone 横屏、iPhone Duo 外屏横屏）左右双栏独立滚动，左栏为紧凑横幅、右栏为当前壁纸网格；高宽屏（iPhone Duo 内屏横屏、iPad）顶部固定宽横幅，下方分左右两栏。切换、添加 Mac 和手动切换离线模式都在概览标题菜单里。
- 两个 target：App（`ShiJing`）和主屏幕小组件（`ShiJingWidget`），另有单元测试 target `ShiJingTests`。App 与小组件共同编译 `ShiJing/Shared/` 里的代码（接口客户端、模型、纯逻辑、钥匙串、快捷指令操作、完成通知、离线偏好与 Bonjour 重定位）。
- 免费签名没有 App Groups，App 和小组件通过**钥匙串共享**交换数据（`keychain-access-groups`，组名 `<团队前缀>com.love1017best.shijing.shared`，写在两边 Info.plist 的 `ShiJingKeychainGroup` 里），配对令牌、当前选中的 Mac（`CurrentMac`）、离线模式偏好（`OfflinePrefs`）与按 Mac 隔离的通知去重水位都存在这个组里。
- 局域网通信默认使用桌面端自签名 TLS（ECDSA P-256，证书 SHA-256 指纹钉扎）与 HTTP/2 加密传输，旧版已配对设备首次连接自动回填指纹升级。接口定义在 `desktop/remote*.go`，两边的状态结构（`RemoteState`）字段一一对应，改一边要同步另一边；`desktop/contract_test.go` 与 `desktop/ios_logic_test.go` 在运行 `go test` 时自动编译 `Shared/Models.swift`、`Shared/APIClient.swift` 和 `Shared/CoreLogic.swift` 做两端契约与纯逻辑校验。

## 安装到自己的手机（免费 Apple ID 即可）

需要完整的 Xcode（App Store 免费下载），只有命令行工具无法签名安装。

1. 在 Xcode › Settings › Accounts 里登录自己的 Apple ID。
2. 用 Xcode 打开 `ios/ShiJing.xcodeproj`，在 ShiJing target → Signing & Capabilities → Team 里选自己的 Personal Team。
   Xcode 会把团队 ID 写进工程文件。把它移到 `ios/ShiJing/Local.xcconfig`（已加入 gitignore，内容只有一行 `DEVELOPMENT_TEAM = 团队ID`），再在 `ios/` 下运行 `xcodegen`，重新生成的工程文件里就去掉了团队 ID。这一步只需要做一次。
   如果提示 bundle id 已被占用，把 `com.love1017best.shijing.ios` 改成其他名字，小组件的 `….ios.widget` 和钥匙串组名也一起改。
3. 用数据线把 iPhone 连到 Mac，在 Xcode 顶部选中这台手机，点运行；也可以使用下面的命令行。
4. 第一次安装：在手机上打开「设置 › 隐私与安全性 › 开发者模式」并重启确认；安装后在「设置 › 通用 › VPN 与设备管理」里信任自己的开发者证书。

在这个仓库里开发时使用 `desktop/scripts/install-local.sh`：它重新安装 Mac 端，并把 iOS 版安装到所有连接的 iPhone / iPad 上（见根目录 CLAUDE.md「两个会话并行开发」）。

单独装机或续签 7 天免费签名使用 `desktop/scripts/install-ios.sh` 与 `desktop/scripts/renew-ios.sh`（后者等价于 `install-ios.sh --refresh-signing`）：

```bash
desktop/scripts/install-ios.sh                    # 安装最新发布版到所有已连接设备（签名不足 2 天自动刷新）
desktop/scripts/renew-ios.sh                      # 强制刷新 7 天免费签名并重装最新发布版
desktop/scripts/renew-ios.sh --status             # 查看当前签名到期时间
# 两个脚本均支持 --current（使用当前工作区代码）和 --device <关键字>（筛选设备名，如 --device Pad）
```

默认在临时 worktree 中检出最新发布的 tag 构建，完成后自动清理，不影响 `/Applications` 中的 Mac 版。设备需已解锁、信任电脑并开启开发者模式；刷新描述文件前会自动备份旧文件，失败时回滚，要求 Xcode 已登录 Apple ID。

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

| 模块 / 文件 | 职责 |
|---|---|
| `ShiJingApp.swift`、`MacListView.swift`、`PairView.swift`、`QRScan.swift`、`Discovery.swift`、`MacStore.swift` | 入口与前后台连接恢复、多台 Mac 管理、Bonjour 发现、配对码与二维码配对 |
| `DashboardView.swift`、`DashboardComponents.swift`、`LastRunCard.swift`、`ProfilesSection.swift`、`ConnectionUI.swift` | 概览（单栏 / 矮宽双栏 / 高宽双栏自适应）、横幅轮播、上一轮对比与状态摘要、配置方案切换与连接状态徽标 |
| `SlideshowView.swift`、`SlideshowChrome.swift`、`Glass.swift` | 全屏幻灯片播图、四向安全区/遮挡区避让与液态玻璃浮层样式 |
| `WallpapersView.swift`、`WallActions.swift`、`PhotoLibrarySaver.swift`、`WallPreview*.swift` | 缩略图网格与「全部壁纸」页、壁纸整理操作、原图存相册（保留 EXIF）以及大图预览（缩放平移、滑动震动、自适应工具栏与缩略图条） |
| `SettingsSection.swift`、`SettingsComponents.swift`、`OfflineCacheSection.swift`、`RecordsPage.swift`、`RecordsCache.swift` | 「设置」三栏（电脑端 / 设备端 / 关于）与离线缓存配置；「记录」三栏（运行日志 / 删除记录 / 不再选）及 ETag 离线副本 |
| `PendingQueueView.swift`、`QueuedActionsView.swift`、`OfflineMode.swift`、`OfflineStore.swift` | 电脑端待删原图队列、手机离线待处理操作队列、离线模式开关与离线快照持久化 |
| `RemoteSession*.swift`、`RemoteConnection.swift`、`SessionFeedback.swift` | 单台 Mac 会话状态与高频状态切片、SSE 连接状态机、网络监测与后台连接恢复、远端操作、离线队列与操作反馈浮层 |
| `ImageStore*.swift`、`AppSupport.swift` | 内存缓存与前台 6 路并发加载、按 Mac 分目录磁盘缓存（原图与预览图互斥二选一）、后台 3 路预取（低电量 / 高温 / 低数据自动暂缓） |
| `SigningExpiry.swift`、`AppShortcuts.swift`、`RemoteSessionDemo.swift` | 免费签名到期检测、Siri / 快捷指令入口与 Debug 演示模式（`-demo*`） |
| `Shared/` | App 与小组件共用层：`APIClient`（TLS 指纹钉扎与连接池）、`Models`、`CoreLogic`（纯逻辑）、`MacRelocator`、`SharedKeychain`、`OfflinePrefs`、`Intents`、`RunNotifier`、`WidgetReload` |
| `../ShiJingWidget/` | 「拾景」与「拾景壁纸」小组件、控制中心按钮、时间线与独立离线缓存（`WidgetViews.swift` 同时编入 Debug App 供 `-demoWidgets` 演示） |
| `../ShiJingTests/` | XCTest 单元测试套件（状态切片、离线队列、图片缓存与预取策略、前台恢复、预览与布局规则） |

日常验证与构建请使用 Xcode（`xcodebuild test` / `xcodebuild build`）；脱离 Xcode 时，`Shared/Models.swift`、`Shared/APIClient.swift` 与 `Shared/CoreLogic.swift` 仍随 `cd desktop && go test ./...` 在 macOS 上自动编译并运行契约与纯逻辑单测。GitHub Actions（`.github/workflows/ci.yml`）在 `xcode-27` 镜像上自动运行 `ShiJingTests` 与 Release 通用构建检查。

# 桌面端开发备忘（macOS / Core / 遥控服务端）

> 面向修改 `desktop/` 的开发者与 Agent，只记录当前生效的设计约束与容易复发的平台陷阱。模块分层与调用链见 `docs/ARCHITECTURE.md`。

## 1. NAS（SMB / NFS）与核心流水线（`desktop/core/`）

- **SMB 硬链接限制**：`/Volumes/Media0` 为 `smbfs`，协议层面不支持硬链接。硬链接要求两端位于同一挂载点（同一 `st_dev`）；归档仅在建链阶段通过 `translateSourceForArchive` 将源路径从 `ArchiveSMBRoot` 映射为 `ArchiveNFSRoot`（NFS 同卷支持硬链接，不支持时降级为软链接），扫描与复制始终使用 SMB 路径。macOS 在 SMB 上创建的软链接为苹果私有编码，Windows 无法识别。
- **元数据权限错误隔离**：NAS 文件常带 `SF_ARCHIVED` 等 flags，复制后还原元数据可能返回权限错误，此时文件内容已写入成功，视为复制成功。
- **清空目录顺序与方式**：先完成扫描、采样并确认选出图片，再清空目标目录；未选出图片时报错并保留原壁纸目录。清空目录使用 `clearDirectoryContents` 仅删内部条目，避免网络卷或 Finder 占用时删目录本身触发 `Resource busy`。
- **并发网络 I/O 约束**：
  - SMB 延迟主要来自冷缓存下的逐文件 `lstat` 与打开读头；性能剖析必须区分冷/热缓存。
  - `walk` 与 `dirMtime` 并发执行，回调仍按先序在调用方 goroutine 中顺序产出；`planCopies` 在并发复制前串行分配全部目标名与归档名（`taken` 集合），防止同名冲突。
  - 并发段通过 `rep.synced()` 保护调用方 `Reporter`；后台 worker 不调用 `Reporter.Stop`，停止时由主循环置内部 `abandon` 标志。
- **增量筛选与 EXIF 方向**：
  - `dirMtime` 仅统计有效图片文件的修改时间，跳过 `._*` 与 `@eaDir` 等噪声条目。
  - `ImageVerdict` 先用纯 Go `exifOrientation` 读取 JPEG APP1 / TIFF IFD0 方向（支持大 TIFF `io.ReadSeeker` 定位），方向 5–8 互换宽高后再判定；排查方向问题使用 PIL 或 `exifOrientation`，避免采信 `sips -g orientation`。
  - 模拟筛选将不合格但未删除的图片记入增量状态的 `rejected`，采样阶段经 `CopyOptions.Rejected` 排除。
  - 更改图片判定规则时递增 `sorter.go` 的 `verdictRules`，促使旧增量缓存整体失效重扫。
- **平衡采样**：`sampleBalanced` 第一轮按叶子目录各选 1 张前先打乱叶子目录顺序，确保目录数大于采样数时每轮结果随机。
- **刷新系统壁纸**：macOS 壁纸缓存容器受系统保护无法直接删除，流程末尾通过 `core.RefreshWallpaper`（`killall WallpaperAgent`）促使扩展重新读取目录；配置键沿用 `clear_wallpaper_cache`。测试 `TestMain` 将其替换为空函数，避免测试重启系统壁纸服务。
- **原子落盘与跨进程锁**：
  - 数据目录（`~/Library/Application Support/拾景/`）内全部状态文件统一用 `core.WriteFileAtomic` 写入；`config.json` 损坏时先 `core.BackupBadConfig` 备份再退回默认值。
  - `RunPipeline` 与待删原图执行前对 `run.lock` 加非阻塞 `flock`（加锁失败返回 `core.ErrBusy`），锁文件保留不删。
- **未挂载时的「删除原图」排队**：
  - 卷未挂载时 `os.Remove` 同样返回 `ENOENT`。删除原图先检查 `sourceUnmounted` 与父目录是否存在（`dirMissing`），确认卷离线再入 `pending_deletes.json` 队列（仅 `os.IsPermission` 弹窗报错）。
  - 队列记录路径、大小与 mtime 指纹；仅在所有图库目录均挂载且完成初始探测后执行，执行前指纹不匹配则跳过并记日志。

## 2. 桌面端 GUI（MyGo）与图像处理

- **MyGo 维护与布局**：
  - 依赖 MyGo v0.11.x，升级前查阅 `desktop/.agents/skills/mygo-maintenance/SKILL.md` 并用 `go tool mygo migrate-ui .` 预览迁移。`App.Run` 在打包版会重设 `debug.SetCrashOutput`，须在 `App.WhenReady` 中再次调用 `diag.InstallCrashOutput()` 以保持崩溃日志落在数据目录。
  - `Row` 默认垂直居中，撑满高度需显式 `.AlignItems(ui.Stretch)`；`Segmented` 默认撑满整行，按内容宽度需外包 `Row`。
  - 窗口采用 `TitleBarHiddenInset` + `VibrancySidebar`，侧边栏与内容区顶部保留 `DragWindow()` 拖拽区；侧边栏背景保持透明以透出毛玻璃。
  - 强调色为橙色（浅色 `#E45C00` / 深色 `#E56900`），调整需同步 iOS `Assets.xcassets/AccentColor`。
- **禁止 cgo**：`mygo build` 默认 `CGO_ENABLED=0`。ImageIO 解码与直出 JPEG 编码在 `desktop/internal/imagedec` 中通过 `purego` 实现（`SystemDecode` / `SystemEncodeJPEG`），失败时回退 Go 标准编解码。
- **主线程、定时调度与自动保存**：
  - 界面状态仅在主线程修改，后台 goroutine 一律通过 `app.update` 回主线程；日志与进度每 80 ms 合批刷新。
  - 幻灯片轮播、横幅自动切换与定时换壁纸统一复用 `scheduler.go` 的单事件调度器（空闲时完全阻塞休眠、0 空闲唤醒），避免为周期性界面任务新增独立 `time.Ticker`。
  - 设置项在每帧 `view()` 末尾经 `autosave()` 做 `reflect.DeepEqual` 变更检测后落盘；设置写入统一收口至 `app.applySettings`。
  - 「换上时间」与「上次运行」读取 `ui_state.json`（文件复制会保留原图 mtime，不可用文件 mtime 代替）；图库统计使用 `a.lastGood`。
- **壁纸列表、横幅轮播与大图预览**：
  - 壁纸列表以 `walls.all`（`shuffleStable` 稳定随机序）为唯一数据源；移出或删除横幅图时由 `dropWall` 清空 `hero` / `heroPath` / `slide` 并递增 `wallsGen` 重选。
  - 换批完成后在 `startRun` 结束的 `a.update` 中立即调用 `a.loadWallpapers()`，确保窗口隐藏时仍能推进 `walls_rev` 通知手机端。
  - 缩略图与横幅使用数据目录 `thumbs/` 磁盘缓存，`pruneThumbCache` 保留集合必须包含浏览页的 `browseThumbWidth`（240）。
  - 大图预览由 `pumpPreview` 串行预解当前及相邻数张（不落盘），关闭即清空 `a.big`。预览快捷键与 `⌘Z` 需在 `Modal` 回调中注册 `c.Shortcut`；可改快捷键集中定义在 `shortcuts.go` 的 `keyActions`（受 `TestDefaultShortcutsDoNotClash` 约束）。
  - 整理操作（`removeWallpaper` / `deleteOriginal` / `undoRemove`）统一返回 `error`（区分弹窗 `actionErr` 与提示条 `softErr`），由桌面 `a.report(err)` 或遥控接口分别呈现；仅采样目录图片在界面与服务端均禁止删除原图。
- **关窗后台与菜单栏**：
  - 关闭窗口隐藏主窗并切为 `ActivationPolicyAccessory`；呼出窗口统一调用 `showMain`；退出时在 `OnBeforeQuit` 置 `quitting = true` 放行 `OnClose`。
  - 菜单栏图标不设常驻菜单，点击时即时构建 `trayItems()` 并弹出，保证状态最新。
- **测试与截图**：
  - MyGo 字体图集 `scene.Atlas` 为进程级共享状态，使用 `ui.NewTester` 的界面测试保持串行；纯逻辑测试使用 `newHeadlessApp(t)` 并启用 `t.Parallel()`。
  - 按标签查找输入框使用 `AccessByRole`（文本框 `RoleTextField`，`NumberInput` 为 `RoleGroup`）；界面测试将 `app.scanWallpapers` 置 nil，避免读取真实目录。
  - README 截图通过 `SHOTS_DIR=... go test -run TestScreenshots` 生成，仅使用程序绘制的示意风景与虚拟路径。

## 3. 遥控服务端（`desktop/remote*.go`）

- **服务与 Bonjour**：仅在 `remote_enabled` 开启时监听（默认端口 52819，占用时随机）；通过包装了 stdin 退出守护的 `dns-sd -R` 广播 `_shijing._tcp`（TXT 含 `sid` 服务器 UUID 与 `fp` 证书指纹）。
- **自签名 TLS + HTTP/2**：`remotetls.go` 持久化 10 年期 ECDSA P-256 自签名证书（`remote_tls.crt/key`，`0600`），`dualListener` 同端口嗅探首字节 `0x16` 同时兼容 HTTPS+HTTP/2 与明文 HTTP/1.1。客户端提前断连产生的良性 TLS 握手 EOF/reset 错误已过滤，异常错误落入 `diaglog`。
- **快照与状态同步**：读接口直接消费主线程 `publishRemote` 发布的快照（经 `remoteStamp` 去重后推送 SSE）；写接口通过 `remoteServer.onMain` 切主线程执行，**必须在 `fn` 之后先 `publishRemote` 再返回响应**。遥控触发换批前在后台重新 `probeMount`。
- **配对与设备管理**：设备按客户端持久 UUID 识别（同设备重配覆盖原记录，重名自动编号）；令牌仅存 SHA-256（`remote_devices.json`，`0600`，持 `rs.mu` 经 `saveDevicesLocked` 原子写盘）；在线计数 `rs.online` 以令牌哈希为键，避免改名后状态卡死。
- **大图缓存与条件请求**：`/image` 使用 `decodeSem` 限 2 路并发并配 24 条 / 16 MB 有界 LRU（换批、移出或停服时清空）；`/api/deletions`、`/api/log`、`/api/excluded` 支持 ETag/304，`writeRawJSON` 对 `>= 1024` 字节响应启用 gzip。
- **跨端契约与错误文案**：修改 `desktop/remote*.go` 结构体或接口时同步更新 `ios/ShiJing/Shared/Models.swift`、`APIClient.swift` 并运行 `TestIOSContract`；运行中拒绝整理的 409 文案「正在换壁纸，等换完再整理」被 iOS 端用于判定暂缓，改措辞需两端同步。

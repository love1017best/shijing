# CLAUDE.md

面向在本仓库工作的 Agent 的核心开发规范与索引。按需查阅专题文档，改动某端前先读对应备忘：

- 架构与模块分工：`docs/ARCHITECTURE.md`
- 桌面端、NAS（SMB/NFS）、MyGo 与遥控服务端备忘：`docs/DESKTOP_NOTES.md`
- iOS 端、iPhone Duo 适配、离线缓存与小组件备忘：`docs/IOS_NOTES.md`
- 功能参数与手动安装命令：`README.md`、`ios/README.md`

## 项目概览

个人壁纸库管理工具「拾景」（bundle id `com.love1017best.shijing`）：从挂载在 NAS 的大型图片库（`/Volumes/Media0`）筛选、随机/平衡采样并同步到本地 `~/Pictures/Wallpapers0`，并支持局域网手机遥控。

- **桌面端（`desktop/`）**：Go + [MyGo](https://mygo.egoist.dev/) 原生 macOS 应用；领域核心在 `desktop/core/`（仅依赖 Go 标准库与 `golang.org/x/image`），GUI（`app.go`）与 CLI（`cmd/wallpaper`）共用 `core.RunPipeline`。
- **iOS 端（`ios/`）**：SwiftUI（iOS 17+，XcodeGen `project.yml`），含主 App 与主屏幕小组件（`ShiJingWidget`），通过局域网 HTTPS/HTTP2 + SSE 遥控桌面端。

## 两个会话并行开发

macOS 端和 iOS 端可能由不同会话共用同一工作区（同在 `main` 上），务必遵守：

- **只提交自己改动的文件**：使用 `git add <具体路径>` / `git commit -- <具体路径>`，禁止 `git add -A`、`git commit -a`、`git stash`，不碰、不还原不认识的工作区改动。
- **跨端接口同步**：修改 `desktop/remote*.go` 与 `ios/ShiJing/Shared/Models.swift` / `APIClient.swift` 任一侧时同步另一侧（字段 snake_case、时间一律 Unix 秒）；仅改一侧时在提交说明和回复里明确提示。
- **统一通过脚本构建、安装、发布**（共用 `.git/shijing-build.lock` 排队防冲突）：
  - `desktop/scripts/install-local.sh`：构建 macOS 并安装到 `/Applications/拾景.app`（用本机 `Apple Development` 证书重签以保 TCC 授权），同时为已连接的 iPhone / iPad 增量构建并安装 iOS 版。
  - `desktop/scripts/install-ios.sh` / `renew-ios.sh`：单独安装或一键刷新 7 天免费签名并重装 iOS 真机。
  - `desktop/scripts/release.sh`：正式发版（见下）。
- **禁止直接运行 `build/` 下的 `.app`**，预览或验证均通过脚本安装到 `/Applications` 后启动。

## 版本号规则

- 格式 `vX.Y.Z`（`desktop/mygo.json` 写不带 `v` 的数字，起点 `v0.2.100`）。
- **macOS 与 iOS 永远使用同一版本号，每次发布两端一起发**（无论哪一端有改动）。
- `Z` 由 `release.sh` 调用 `bump-version.sh` 自动递增（同步 `desktop/mygo.json`、`ios/project.yml` 并重生成工程，受 `desktop/version_test.go` 校验）。功能提交不要改版本号，不要手动跑 `bump-version.sh` 或打 tag。
- `X.Y` 仅在用户明确要求大迭代时提升。

## 发布规则（用户规定）

- **改完验证通过后直接提交并自动发版（已持久授权）**：每次有要交付的代码改动，完成验证后直接提交自己改动的文件并执行 `desktop/scripts/release.sh` 发版，同时自动同步安装到本机 Mac 及已连接的 iOS 设备；不要停下来询问「是否提交/发版」，也不要先装本地预览再等确认（仅当验证未通过，或用户明确要求「先别发」时停止）。纯文档改动无需发版。
- **只用 `desktop/scripts/release.sh` 发布**：
  ```bash
  desktop/scripts/release.sh --macos "- macOS 改动" --ios "- iOS 改动"
  ```
  未改动的一端不传，说明里的多条用真实换行。脚本会自动加锁、同步 `origin/main`、在临时 worktree 中升 `Z`、运行 Go 竞态测试 / 无 cgo 构建 / `mygo vet` / iOS 单元测试、构建通用版与 arm64 两个 dmg、`git push --atomic origin HEAD:main v<版本>`、创建 GitHub Release 并安装到本机 Mac 与已连接的 iOS 设备。
- **禁止 `git push --tags`**：本地存有历史 tag，会误推到公开仓库。
- **公开仓库隐私红线**：严禁提交个人信息、真实壁纸、密钥或苹果签名团队 ID（`DEVELOPMENT_TEAM` 仅保留在 gitignore 的 `ios/ShiJing/Local.xcconfig`）。

## 核心红线速查

- **桌面端**：
  - 始终 `CGO_ENABLED=0` 构建（禁用 cgo，ImageIO 通过 `desktop/internal/imagedec` 的 `purego` 调用）。
  - 数据目录（`~/Library/Application Support/拾景/`）状态文件一律经 `core.WriteFileAtomic` 落盘；执行流水线与待删原图前持 `run.lock`。
  - 验证命令：`cd desktop && CGO_ENABLED=0 go test -race ./... && go tool mygo vet . && CGO_ENABLED=0 go build ./...`（在 macOS 上会自动跑跨端契约测试 `TestIOSContract` 与纯逻辑单测 `TestIOSCoreLogic`）。
- **iOS 端**：
  - 保持 `SWIFT_STRICT_CONCURRENCY: complete` 0 警告（主 App、小组件、单元测试与 Release 构建）。
  - 模拟器日常只验 **iPhone Duo 内外屏 × 横竖屏**（验完 `xcrun simctl shutdown` 释放内存）；普通 iPhone / iPad 仅在用户明确要求时验证。
  - 手动调用 `xcodebuild` / `xcrun` 时指定 `DEVELOPER_DIR` 为本机最新版 `/Applications/Xcode*.app/Contents/Developer`。
- **界面与文案**：
  - 平实直接、无 AI 味与防御性语气；界面不出现「NAS」「数据目录」「2732 宽」「硬链接」等实现黑话，使用「图库」「原图」「数据文件夹」等用户术语。
  - 明确区分「移出」（仅删壁纸文件夹副本）与「删除原图」（删除图库原图，不可撤销）；功能说明收进标题旁的问号气泡（桌面 `helpDot` / iOS `HelpLabel`）。
  - 术语一致：「已连接 / 未连接 / 无法连接」「已更换 N 张壁纸」「正在更换壁纸」「此操作会删除原图」「优先选未更换过的」「待处理操作」；改文案时同步两端与测试断言。

## 调试小抄

- 本机 shell 中 `cp` / `rm` 为交互别名，脚本和非交互命令使用 `command cp -f` / `command rm -f`；`ls` 为 `eza` 别名。
- 查应用运行状态：`lsappinfo list | grep -A6 com.love1017best.shijing`（`ps` 会转义中文路径）。
- 查卷协议：`mount | grep Media0`；查文件 `SF_ARCHIVED`（`65536`）：`python3 -c "import os; print(os.stat(path).st_flags)"`。

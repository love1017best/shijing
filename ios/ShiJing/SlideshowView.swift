import SwiftUI
import UIKit

/// 全屏幻灯片模式：从概览横幅点击进入，纯黑背景配交叉淡入淡出切图，
/// 左下角常驻液态玻璃时钟与文件名卡片（点击跳转到常规大图预览进行整理），
/// 底部自动隐藏的液态玻璃控制条提供播放控制、间隔、随机、填充方式与防息屏开关。
/// HUD 浮层组件拆在 `SlideshowChrome.swift`，纯切图/顺序/格式化规则在 `Shared/CoreLogic.swift` 的 `SlideshowLogic`。
struct SlideshowView: View {
    let session: RemoteSession
    let startName: String
    /// 点击时钟/文件名卡片或「整理」按钮时调用：关闭幻灯片并打开当前图的常规大图预览。
    let onOpenPreview: (Wallpaper) -> Void

    private static let hudHideDelay: TimeInterval = 3.5

    @AppStorage("slideshowIntervalSec") var intervalSec = SlideshowLogic.defaultInterval
    @AppStorage("slideshowShuffle") var shuffle = false
    /// 0 = 自动（横屏铺满、竖屏完整显示），1 = 始终铺满，2 = 始终完整显示
    @AppStorage("slideshowFitMode") var fitMode = 0
    @AppStorage("slideshowShowInfo") var showInfo = true
    @AppStorage("slideshowKeepAwake") var keepAwake = true

    @State var current: String
    @State private var shownImage: UIImage?
    /// 当前展示大图对应的解码像素上限（折叠屏展开时自动静默升级清晰度）
    @State private var shownImageCap = 0
    @State private var loadFailed = false
    @State private var wallNames: [String] = []
    @State private var order: [String] = []
    @State private var prefetchTask: Task<Void, Never>?
    @State private var stepTask: Task<Void, Never>?
    @State var playing = true
    @State private var showHUD = true
    @State private var hudToken = 0
    @State private var playToken = 0
    /// 物理全屏画布尺寸（用于铺满图片与在窗口尺寸尚未回传前兜底）
    @State private var canvasSize = CGSize.zero
    /// 窗口安全区、窗口尺寸与界面方向：整页 ignoresSafeArea 后，安全区靠 WindowMetrics 从窗口精确读取，
    /// 避免 Duo 外屏 fullScreenCover 受首页浮动标签栏影响把内容区挤偏，也避免转屏读到旧安全区。
    @State var windowSafe = UIEdgeInsets.zero
    @State private var windowSize = CGSize.zero
    @State private var windowOrientation: UIInterfaceOrientation = .unknown
    /// 系统报告的四向与侧边纵贯遮挡区（iOS 27.1+）：覆盖普通 iPhone 横屏整侧灵动岛/刘海、
    /// Duo 外屏竖屏/内屏横屏竖排状态栏、内屏竖屏灵动岛实时活动，以及横屏落在角上的前置摄像头挖孔。
    struct OcclusionInsets: Equatable {
        var topRightWidth: CGFloat = 0
        var topRightBottom: CGFloat = 0
        var topLeftWidth: CGFloat = 0
        var topCenterBottom: CGFloat = 0
        var bottomLeftWidth: CGFloat = 0
        var bottomRightWidth: CGFloat = 0
        /// 普通直板 iPhone 横屏纵贯超过半屏高的侧边遮挡（灵动岛 / 刘海）
        var fullLeftWidth: CGFloat = 0
        var fullRightWidth: CGFloat = 0
    }
    @State var occlusion = OcclusionInsets()
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    init(session: RemoteSession, startName: String, onOpenPreview: @escaping (Wallpaper) -> Void) {
        self.session = session
        self.startName = startName
        self.onOpenPreview = onOpenPreview
        _current = State(initialValue: startName)
    }

    var walls: [Wallpaper] { session.walls }
    var activeList: [String] {
        let names = wallNames.isEmpty ? walls.map(\.name) : wallNames
        return SlideshowLogic.activeList(all: names, shuffle: shuffle, order: order)
    }
    var currentIndex: Int {
        activeList.firstIndex(of: current) ?? 0
    }
    var currentWall: Wallpaper? {
        session.wall(named: current) ?? walls.first
    }
    private var layoutSize: CGSize {
        windowSize != .zero ? windowSize : canvasSize
    }
    private var targetImageCap: Int {
        let pixelSize = CGSize(width: layoutSize.width * displayScale, height: layoutSize.height * displayScale)
        let effective = (pixelSize.width > 0 && pixelSize.height > 0)
            ? pixelSize
            : ImageStore.shared.currentScreenPixelSize()
        return ImageDecodeCapLogic.maxPixel(for: .image, screenPixelSize: effective)
            ?? ImageKind.image.targetWidth ?? 2732
    }
    var layout: SlideshowLayout {
        SlideshowLayout(
            size: layoutSize,
            safeInsets: windowSafe,
            orientation: windowOrientation,
            occlusion: occlusion
        )
    }
    private var isLandscape: Bool { layout.isLandscape }
    var shouldFill: Bool {
        SlideshowLogic.shouldFill(fitMode: fitMode, isLandscape: isLandscape)
    }
    var isWide: Bool { layout.isWide }
    var compactSideBySide: Bool { layout.compactSideBySide }
    var topPillLeading: CGFloat { layout.topPillLeading }
    var topPillInsets: (top: CGFloat, trailing: CGFloat) { layout.topPillInsets }

    var body: some View {
        ZStack {
            // 1. 物理全屏纯黑底 + 交叉淡入淡出图片画布 + 遮挡区探测
            GeometryReader { geo in
                ZStack {
                    Color.black
                    if let img = shownImage {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: shouldFill ? .fill : .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .id(current)
                            .transition(.opacity)
                    } else if loadFailed {
                        VStack(spacing: 8) {
                            Image(systemName: session.offline ? "icloud.slash" : "photo.badge.exclamationmark")
                                .font(.largeTitle)
                            Text(session.offline ? "当前没有已缓存的图片" : "无法读取图片")
                                .font(.headline)
                        }
                        .foregroundStyle(.white.opacity(0.72))
                    } else {
                        ProgressView().tint(.white)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                // 双击和单击互斥：避免双击切换填充方式时第一下触发单击造成控制条闪烁
                .gesture(
                    ExclusiveGesture(
                        TapGesture(count: 2).onEnded {
                            toggleFit()
                            pokeHUD()
                        },
                        TapGesture().onEnded {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                showHUD.toggle()
                            }
                            if showHUD { hudToken += 1 }
                        }
                    )
                )
                .simultaneousGesture(swipeGesture)
                .onGeometryChange(for: CGSize.self) { $0.size } action: {
                    if $0 != canvasSize { canvasSize = $0 }
                }
                .onGeometryChange(for: OcclusionInsets.self) { proxy in
                    guard #available(iOS 27.1, *) else { return OcclusionInsets() }
                    let w = proxy.size.width, h = proxy.size.height
                    guard w > 0, h > 0 else { return OcclusionInsets() }
                    var out = OcclusionInsets()
                    for rect in proxy.reservedRegions(kind: .occlusion).map(\.frame) {
                        guard !rect.isEmpty, rect.width < w * 0.85 else { continue }
                        let rightBiased = rect.maxX > w * 0.75 && rect.minX > (w - rect.maxX) + 20
                        let leftBiased = rect.minX < w * 0.25 && (w - rect.maxX) > rect.minX + 20
                        // 普通 iPhone 横屏的灵动岛/刘海纵贯超过半屏高（甚至 100% 屏高），单独记录为侧边纵贯遮挡
                        if rect.height >= h * 0.5, rect.width < w * 0.45 {
                            if leftBiased {
                                out.fullLeftWidth = max(out.fullLeftWidth, max(0, rect.maxX))
                            } else if rightBiased {
                                out.fullRightWidth = max(out.fullRightWidth, max(0, w - rect.minX))
                            }
                            continue
                        }
                        guard rect.height < h * 0.85 else { continue }
                        // 顶部遮挡：区分靠右（Duo 竖排状态栏/灵动岛/右上角摄像头）、靠左和居中（普通 iPhone 灵动岛）
                        if rect.minY < 120 {
                            if rightBiased {
                                out.topRightWidth = max(out.topRightWidth, max(0, w - rect.minX))
                                out.topRightBottom = max(out.topRightBottom, rect.maxY)
                            } else if leftBiased {
                                out.topLeftWidth = max(out.topLeftWidth, max(0, rect.maxX))
                            } else {
                                out.topCenterBottom = max(out.topCenterBottom, rect.maxY)
                            }
                        }
                        // 底部角落遮挡：如 Duo 外屏横屏落在左下角或右下角的前置摄像头
                        if rect.maxY > h - 160 {
                            if leftBiased {
                                out.bottomLeftWidth = max(out.bottomLeftWidth, max(0, rect.maxX))
                            } else if rightBiased {
                                out.bottomRightWidth = max(out.bottomRightWidth, max(0, w - rect.minX))
                            }
                        }
                    }
                    return out
                } action: { o in
                    if o != occlusion { occlusion = o }
                }
            }

            // 2. 右上角状态与页码胶囊（按窗口安全区与遮挡区动态避让，随 HUD 显示/隐藏）
            if showHUD {
                statusPill
                    .transition(.opacity)
            }

            // 3. 底部液态玻璃信息卡（时钟 + 文件名）与自动隐藏控制胶囊
            let lay = layout
            VStack(spacing: 12) {
                Spacer()
                if lay.sideBySide {
                    // 足够宽（iPad、Duo 内/外屏横屏、普通 iPhone 横屏）：信息卡靠左、控制条同排不重叠
                    // 分层 layoutPriority 避免 HStack 与 Spacer 平分提议宽度把按钮或文件名压扁
                    HStack(alignment: .bottom, spacing: lay.compactSideBySide ? 10 : 12) {
                        if showInfo {
                            infoCard
                                .layoutPriority(1)
                        } else {
                            Spacer(minLength: 0)
                        }
                        if showInfo {
                            Spacer(minLength: 0)
                        }
                        if showHUD {
                            wideControlBar(compact: lay.compactSideBySide)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                        if !showInfo {
                            Spacer(minLength: 0)
                        }
                    }
                } else {
                    // 窄屏竖放（普通 iPhone 竖屏、Duo 外屏竖屏）：上下分层排布，绝不遮挡
                    VStack(alignment: .leading, spacing: 12) {
                        if showInfo {
                            infoCard
                        }
                        if showHUD {
                            Group {
                                if lay.useWideControlBar {
                                    wideControlBar(compact: false)
                                } else {
                                    compactControlBar
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                }
            }
            .padding(.leading, lay.bottomLeading)
            .padding(.trailing, lay.bottomTrailing)
            .padding(.bottom, lay.bottomPadding)
        }
        .ignoresSafeArea()
        .background(WindowMetrics { insets, size, orientation in
            if insets != windowSafe { windowSafe = insets }
            if size != windowSize { windowSize = size }
            if orientation != windowOrientation { windowOrientation = orientation }
        }.allowsHitTesting(false))
        .preferredColorScheme(.dark)
        .statusBarHidden(!showHUD || layout.hideStatusBarInLandscape)
        .persistentSystemOverlays(showHUD ? .automatic : .hidden)
        .onAppear {
            session.coverDepth += 1
            let names = session.walls.map(\.name)
            guard !names.isEmpty else {
                dismiss()
                return
            }
            wallNames = names
            if !names.contains(current) {
                current = names[0]
            }
            rebuildOrderIfNeeded(keeping: current)
            syncIdleTimer()
            hudToken += 1
        }
        .onDisappear {
            session.coverDepth = max(0, session.coverDepth - 1)
            stepTask?.cancel()
            stepTask = nil
            prefetchTask?.cancel()
            prefetchTask = nil
            setIdleTimerDisabled(false)
        }
        .onChange(of: playing) { syncIdleTimer() }
        .onChange(of: keepAwake) { syncIdleTimer() }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            syncIdleTimer()
        }
        .onChange(of: scenePhase) {
            syncIdleTimer()
            // 仅在真正切到后台时暂停播放；拉下控制/通知中心（.inactive）由播放 .task 和 syncIdleTimer 自动暂挂并在返回后恢复
            if scenePhase == .background {
                playing = false
            }
        }
        .onChange(of: session.isRunning) {
            if session.isRunning { dismiss() }
        }
        .onChange(of: session.walls) { _, newWalls in
            if newWalls.isEmpty {
                dismiss()
                return
            }
            let names = newWalls.map(\.name)
            let currentRemoved = !names.contains(current)
            wallNames = names
            if currentRemoved {
                stepTask?.cancel()
                prefetchTask?.cancel()
                rebuildOrderIfNeeded(keeping: names[0])
                stepTask = Task { await loadInitialOrFallback(startingAt: nil, animated: true) }
            } else {
                rebuildOrderIfNeeded(keeping: current)
            }
        }
        // 首张图片载入：若起点已不在当前列表或离线未缓存，自动顺延到下一张有效且已缓存的图；全都没有则给出明确提示而非永久转圈
        .task {
            await loadInitialOrFallback(startingAt: current, animated: false)
        }
        // 折叠屏展开等屏幕像素上限升高时，静默按新档位重解当前展示图，不打断播放也不闪黑
        .task(id: "\(current)|\(targetImageCap)") {
            let cap = targetImageCap
            let name = current
            guard shownImage != nil,
                  ImageDecodeCapLogic.needsUpgrade(loadedCap: shownImageCap, targetCap: cap) else { return }
            guard let upgraded = await ImageStore.shared.load(session, name, .image, maxPixel: cap),
                  !Task.isCancelled,
                  current == name else { return }
            shownImage = upgraded
            shownImageCap = cap
        }
        // 自动播放循环：间隔 / 播放状态 / 手动切图变化时重置倒计时；自动切图不递增 playToken，避免取消自身预取任务
        .task(id: "\(playing)|\(intervalSec)|\(shuffle)|\(playToken)|\(scenePhase == .active)") {
            guard playing, scenePhase == .active else { return }
            let sec = SlideshowLogic.normalizedInterval(intervalSec)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(sec))
                if Task.isCancelled || !playing || scenePhase != .active { return }
                await step(1, resetTimer: false)
            }
        }
        // 控制条自动隐藏倒计时（暂停时保持可见）
        .task(id: "\(showHUD)|\(playing)|\(hudToken)") {
            guard showHUD, playing else { return }
            try? await Task.sleep(for: .seconds(Self.hudHideDelay))
            if Task.isCancelled || !playing { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                showHUD = false
            }
        }
    }

    // MARK: - 手势与切图逻辑

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { v in
                let dx = v.translation.width
                let dy = v.translation.height
                if abs(dx) > abs(dy) && abs(dx) > 45 {
                    triggerStep(dx < 0 ? 1 : -1)
                    pokeHUD()
                } else if dy > 110 && abs(dy) > abs(dx) * 1.4 {
                    dismiss()
                }
            }
    }

    func openCurrentForOrganize() {
        setIdleTimerDisabled(false)
        if let w = currentWall {
            onOpenPreview(w)
        } else {
            dismiss()
        }
    }

    func pokeHUD() {
        if !showHUD {
            withAnimation(.easeInOut(duration: 0.25)) { showHUD = true }
        }
        hudToken += 1
    }

    func toggleFit() {
        fitMode = SlideshowLogic.toggledFitMode(currentlyFilled: shouldFill)
    }

    func cycleInterval() {
        intervalSec = SlideshowLogic.nextInterval(after: intervalSec)
    }

    func rebuildOrderIfNeeded(keeping name: String) {
        let names = wallNames.isEmpty ? walls.map(\.name) : wallNames
        order = SlideshowLogic.buildOrder(all: names, shuffle: shuffle, keeping: name)
    }

    /// 手动切图入口：取消上一个未完成的切图加载，防止慢网下旧请求晚到覆写新目标。
    func triggerStep(_ delta: Int) {
        stepTask?.cancel()
        stepTask = Task { await step(delta) }
    }

    /// 向前或向后切图：离线遇到未缓存图片时自动跳过，载入完成后再平滑淡入淡出。
    /// `resetTimer` 仅在手动切图时为 true，自动播放切图不递增 `playToken`，且下一张预取在独立任务里运行不会被重置取消。
    func step(_ delta: Int, resetTimer: Bool = true) async {
        for candidate in SlideshowLogic.stepCandidates(in: activeList, current: current, delta: delta) {
            if await loadAndShow(name: candidate, animated: true) {
                if resetTimer { playToken += 1 }
                schedulePrefetchNext(from: candidate)
                return
            }
        }
    }

    /// 从 `startingAt`（或列表首项）起依次尝试载入可显示的壁纸；离线遇到未缓存项自动顺延。
    private func loadInitialOrFallback(startingAt start: String?, animated: Bool) async {
        let list = activeList
        guard !list.isEmpty else {
            dismiss()
            return
        }
        for candidate in SlideshowLogic.fallbackCandidates(in: list, startingAt: start) {
            if Task.isCancelled { return }
            if await loadAndShow(name: candidate, animated: animated) {
                schedulePrefetchNext(from: candidate)
                return
            }
        }
        if !Task.isCancelled {
            if session.wall(named: current) == nil, let first = activeList.first {
                current = first
            }
            shownImage = nil
            shownImageCap = 0
            loadFailed = true
        }
    }

    @discardableResult
    private func loadAndShow(name: String, animated: Bool) async -> Bool {
        // 已被移出或标记删除的壁纸不进入幻灯片展示（即使本地磁盘仍保留其缩略图/大图缓存供待处理页预览）
        guard session.wall(named: name) != nil else { return false }
        let cap = targetImageCap
        var loadedCap = cap
        var img = await ImageStore.shared.load(session, name, .image, maxPixel: cap)
        if img == nil {
            img = await ImageStore.shared.load(session, name, .hero)
            loadedCap = 0
        }
        guard let img, !Task.isCancelled, session.wall(named: name) != nil else { return false }
        loadFailed = false
        shownImageCap = loadedCap
        if animated {
            withAnimation(.easeInOut(duration: 0.7)) {
                current = name
                shownImage = img
            }
        } else {
            current = name
            shownImage = img
        }
        return true
    }

    private func schedulePrefetchNext(from name: String) {
        guard let next = SlideshowLogic.nextName(in: activeList, after: name) else { return }
        let cap = targetImageCap
        prefetchTask?.cancel()
        prefetchTask = Task {
            _ = await ImageStore.shared.load(session, next, .image, maxPixel: cap)
        }
    }

    // MARK: - 防息屏与图片桥接

    private func syncIdleTimer() {
        let active = playing && keepAwake && scenePhase == .active && !ProcessInfo.processInfo.isLowPowerModeEnabled
        setIdleTimerDisabled(active)
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        UIApplication.shared.isIdleTimerDisabled = disabled
    }
}

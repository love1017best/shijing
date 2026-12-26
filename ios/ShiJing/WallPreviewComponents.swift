import SwiftUI
import UIKit

/// 预览里的一页：位置（-1 左 / 0 当前 / 1 右）和那张壁纸。身份是文件名，翻页时图不会被重建。
struct PageSlot: Identifiable {
    let d: Int
    let w: Wallpaper
    var id: String { w.name }
}

/// 预览里的一页：按屏幕形状决定铺满还是完整显示，再叠上缩放和平移。
struct PreviewPage: View {
    let session: RemoteSession
    let wall: Wallpaper
    let size: CGSize
    /// 完整显示时上下要让开的距离（顶栏、底栏）；铺满时不让，图片铺到整屏
    var fitInsets: (top: CGFloat, bottom: CGFloat) = (0, 0)
    /// 离线缩略图提示条距离底边的留白（常态浮在底栏上方，全屏避开底部横条）
    var offlineHintBottom: CGFloat = 24
    var flipped = false
    var scale: CGFloat = 1
    var offset: CGSize = .zero
    @State private var image: UIImage?
    /// 当前 `image` 对应的壁纸名与清晰度像素上限：折叠屏展开或双指放大时仅向更高清晰度无缝升级，
    /// 合回外屏或缩小归位时保留已有高清图，避免闪灰或重复解码。
    @State private var loadedName: String?
    @State private var loadedCap = 0
    /// 加载过了（成功或失败）：失败时给一句明确的话，不再一直转圈
    @State private var tried = false
    /// 重新加载一次（切到后台再回来时，正在下载的这次会被系统掐断，回来要重试）
    @State private var retry = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    private var wantsFullDetail: Bool {
        scale > PreviewGestureLogic.resetZoomThreshold
    }

    private var targetCap: Int {
        let pixelSize = CGSize(width: size.width * displayScale, height: size.height * displayScale)
        let effectiveSize = (pixelSize.width > 0 && pixelSize.height > 0)
            ? pixelSize
            : ImageStore.shared.currentScreenPixelSize()
        return ImageDecodeCapLogic.previewMaxPixel(
            screenPixelSize: effectiveSize,
            wantsFullDetail: wantsFullDetail
        )
    }

    var body: some View {
        let cap = targetCap
        ZStack {
            if let img = displayedImage(cap: cap) {
                let fill = Self.prefersFill(img.size, in: size) != flipped
                let s = Self.fitted(img.size, in: Self.box(size, fill: fill, insets: fitInsets), fill: fill)
                let shift = fill ? 0 : (fitInsets.top - fitInsets.bottom) / 2
                Image(uiImage: img)
                    .resizable()
                    .frame(width: s.width, height: s.height)
                    .scaleEffect(scale)
                    .offset(x: offset.width, y: offset.height + shift)
            } else if tried {
                VStack(spacing: 8) {
                    Image(systemName: session.offline ? "icloud.slash" : "photo.badge.exclamationmark")
                        .font(.largeTitle)
                    Text(session.offline ? "这张图片尚未缓存" : "无法读取这张图片").font(.headline)
                    if session.offline {
                        Text("连接电脑后整批图片会自动保存到手机上").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .overlay(alignment: .bottom) {
            // 离线、大图还没缓存，但缩略图在：先拿缩略图垫着，顺便说明一下（不然看着像糊了）
            if tried, session.offline, bigImage(cap: cap) == nil, thumbImage != nil {
                Text("离线 · 大图尚未缓存，当前显示缩略图")
                    .font(.caption2)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .glassBackground(in: Capsule())
                    .padding(.bottom, offlineHintBottom)
            }
        }
        .task(id: "\(wall.name)|\(cap)|\(session.offline ? "offline" : "online")|\(retry)") {
            let name = wall.name
            if loadedName != name {
                loadedName = nil
                loadedCap = 0
                image = nil
            }
            if loadedName == name, image != nil,
               !ImageDecodeCapLogic.needsUpgrade(loadedCap: loadedCap, targetCap: cap) {
                tried = true
                return
            }
            if let hit = ImageStore.shared.cached(session, name, .image, maxPixel: cap) {
                image = hit
                loadedName = name
                loadedCap = cap
                tried = true
                return
            }
            let upgrading = (loadedName == name && image != nil)
            if !upgrading {
                tried = false
            }
            let loaded = await ImageStore.shared.load(session, name, .image, maxPixel: cap)
            guard !Task.isCancelled, wall.name == name else { return }
            if let loaded {
                image = loaded
                loadedName = name
                loadedCap = cap
            } else if !upgrading {
                image = nil
                loadedName = nil
                loadedCap = 0
            }
            tried = true
        }
        .onChange(of: scenePhase) { _, phase in
            // 切回前台：上次正在下载的话可能被系统掐断、落成「读不了这张图」，重试一次
            if phase == .active, tried, bigImage(cap: targetCap) == nil { retry += 1 }
        }
    }

    /// 内存里或磁盘上的大图（离线时可能是上次看过的）。
    private func bigImage(cap: Int) -> UIImage? {
        if loadedName == wall.name, let image { return image }
        return ImageStore.shared.cached(session, wall.name, .image, maxPixel: cap)
            ?? ImageStore.shared.cached(session, wall.name, .image)
    }

    private func displayedImage(cap: Int) -> UIImage? {
        bigImage(cap: cap) ?? thumbImage
    }

    private var thumbImage: UIImage? {
        ImageStore.shared.cached(session, wall.name, .thumb)
    }

    /// 内存里已有的图：大图优先，没有就先用缩略图垫着。
    @MainActor
    static func image(_ session: RemoteSession, _ wall: Wallpaper) -> UIImage? {
        ImageStore.shared.cached(session, wall.name, .image) ?? ImageStore.shared.cached(session, wall.name, .thumb)
    }

    /// 屏幕横着（iPhone Duo 内屏、手机横放）时铺满，看着更有冲击力；
    /// 但要裁掉超过三成（比如超宽图）就还是完整显示。竖屏（外屏）一律完整显示。
    static func prefersFill(_ img: CGSize, in box: CGSize) -> Bool {
        guard box.width > box.height, img.width > 0, img.height > 0, box.height > 0 else { return false }
        let a = img.width / img.height, b = box.width / box.height
        return 1 - min(a / b, b / a) <= 0.3
    }

    /// 图片可用的区域：完整显示时扣掉上下让开的部分。
    static func box(_ size: CGSize, fill: Bool, insets: (top: CGFloat, bottom: CGFloat)) -> CGSize {
        fill ? size : CGSize(width: size.width, height: max(size.height - insets.top - insets.bottom, size.height / 3))
    }

    /// 按图片比例放进 box：fill 时铺满（多出的部分裁掉），否则完整显示。
    static func fitted(_ img: CGSize, in box: CGSize, fill: Bool) -> CGSize {
        guard img.width > 0, img.height > 0 else { return box }
        let k = fill ? max(box.width / img.width, box.height / img.height)
                     : min(box.width / img.width, box.height / img.height)
        return CGSize(width: img.width * k, height: img.height * k)
    }
}

/// 底部缩略图条：拖动时当前大图跟着变（像「照片」底部那条），点一张直接跳过去。
struct FilmStrip: View {
    let session: RemoteSession
    let current: String
    /// 屏幕正中的横坐标（全局坐标）
    let screenMidX: CGFloat?
    /// 左右两端需要裁切让开的宽度（按钮列所在侧、普通 iPhone 横屏左灵动岛）
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let onSelect: (String) -> Void
    @State private var pos: String?
    /// 正在跟着大图滚动（不是手指拖的），这段时间里滚过的缩略图不算选中
    @State private var following = false
    /// 延时解除 following 的任务：连续翻页时取消上一次，避免过早复位引发回跳
    @State private var followTask: Task<Void, Never>?

    private static let thumb = CGSize(width: 44, height: 30)

    var body: some View {
        // 用 GeometryReader 在第一次布局时就拿到位置：两边留白要靠它算，否则一打开当前那张不在正中间
        GeometryReader { geo in
            // 当前那张对齐屏幕正中（不是这条自己的正中：内屏侧边有传感器区，这条会让开一块）
            let f = geo.frame(in: .global)
            let w = max(f.width - leadingInset - trailingInset, 0)
            let start = f.minX + leadingInset
            let targetMidX = screenMidX ?? (start + w / 2)
            let mid = min(max(targetMidX - start, Self.thumb.width / 2), max(w - Self.thumb.width / 2, Self.thumb.width / 2))
            strip(width: w, mid: mid)
                .frame(width: w)
                .clipped() // 水平 ScrollView 不自己裁掉越界的滚动内容，得手动裁到条的宽度
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: Self.thumb.height + 8)
        .onAppear { pos = current }
        .onChange(of: current) { _, new in
            guard pos != new else { return }
            following = true
            withAnimation(.easeOut(duration: 0.25)) { pos = new }
            followTask?.cancel()
            followTask = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                following = false
            }
        }
        .onDisappear {
            followTask?.cancel()
            followTask = nil
        }
        .onChange(of: pos) { _, new in
            if let new, new != current, !following { onSelect(new) }
        }
        .accessibilityHidden(true) // 读屏用顶部的编号和左右滑就够了
    }

    private func strip(width: CGFloat, mid: CGFloat) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 3) {
                ForEach(session.walls) { w in
                    WallImage(session: session, wall: w)
                        .frame(width: Self.thumb.width, height: Self.thumb.height)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay {
                            if w.name == current {
                                RoundedRectangle(cornerRadius: 4).strokeBorder(.white, lineWidth: 2)
                            } else {
                                // 用轻量 0.5pt 暗边替代逐格 `.shadow`，快速拖动胶片条时不做离屏阴影渲染
                                RoundedRectangle(cornerRadius: 4).strokeBorder(.black.opacity(0.45), lineWidth: 0.5)
                            }
                        }
                        .scaleEffect(w.name == current ? 1.12 : 1)
                        .onTapGesture { onSelect(w.name) }
                        .id(w.name)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 3)
        }
        .scrollIndicators(.hidden)
        .contentMargins(.leading, mid - Self.thumb.width / 2, for: .scrollContent)
        .contentMargins(.trailing, width - mid - Self.thumb.width / 2, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $pos, anchor: UnitPoint(x: width > 0 ? mid / width : 0.5, y: 0.5))
    }
}

/// 报告窗口的安全区和大小。大图预览整页 `ignoresSafeArea` 铺满屏幕，页面里的安全区是 0，
/// 顶栏底栏的留白得按窗口的安全区自己算；版式的宽窄、横竖也按窗口大小判断
/// （页面上当场量到的尺寸在弹提示框、弹键盘时会变一下，见 layoutSize）。
/// 窗口布局（首次出现、转屏）时读一次、再 `async` 回主线程报出去——在布局过程中直接改 SwiftUI 的状态会报「during view update」。
struct WindowMetrics: UIViewRepresentable {
    let onChange: (UIEdgeInsets, CGSize, UIInterfaceOrientation) -> Void

    init(onChange: @escaping (UIEdgeInsets, CGSize) -> Void) {
        self.onChange = { insets, size, _ in onChange(insets, size) }
    }

    init(onChange: @escaping (UIEdgeInsets, CGSize, UIInterfaceOrientation) -> Void) {
        self.onChange = onChange
    }

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ probe: Probe, context: Context) { probe.onChange = onChange }

    final class Probe: UIView {
        /// 线程安全地保存防抖任务与通知令牌，允许 deinit 在非隔离上下文安全清理。
        private final class Cleanup: @unchecked Sendable {
            private let lock = NSLock()
            private var work: DispatchWorkItem?
            private var observer: NSObjectProtocol?

            func setWork(_ newWork: DispatchWorkItem?) {
                lock.lock()
                let prev = work
                work = newWork
                lock.unlock()
                prev?.cancel()
            }

            func hasObserver() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return observer != nil
            }

            func setObserver(_ newObserver: NSObjectProtocol?) {
                lock.lock()
                let prev = observer
                observer = newObserver
                lock.unlock()
                if let prev {
                    NotificationCenter.default.removeObserver(prev)
                }
            }

            func clearAll() {
                setWork(nil)
                setObserver(nil)
            }
        }

        var onChange: ((UIEdgeInsets, CGSize, UIInterfaceOrientation) -> Void)?
        private let cleanup = Cleanup()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                cleanup.clearAll()
            } else {
                if !cleanup.hasObserver() {
                    // 锁屏解锁回到前台后主动复读一次窗口尺寸与安全区，避免锁屏方向不同造成残留旧尺寸
                    let obs = NotificationCenter.default.addObserver(
                        forName: UIApplication.didBecomeActiveNotification,
                        object: nil,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.report()
                        }
                    }
                    cleanup.setObserver(obs)
                }
                report()
            }
        }
        override func layoutSubviews() { super.layoutSubviews(); report() }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); report() }

        deinit {
            cleanup.clearAll()
        }

        /// 在下一轮主线程循环里再读窗口：布局进行中读到的可能还是转屏前的大小和安全区。
        /// 转屏动画结束后再读一次，外屏从横放转回竖放时，只读一次偶尔停在横放的尺寸上，
        /// 整列按横放贴顶、压到状态栏和摄像头上（v0.4.18 用户反馈）。取消旧防抖任务避免多次布局堆积回调。
        private func report() {
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.send() }
            let work = DispatchWorkItem { [weak self] in self?.send() }
            cleanup.setWork(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }

        private func send() {
            guard let window else { return }
            let orientation = window.windowScene?.interfaceOrientation ?? .unknown
            onChange?(window.safeAreaInsets, window.bounds.size, orientation)
        }
    }
}

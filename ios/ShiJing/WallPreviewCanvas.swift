import SwiftUI
import UIKit

/// 大图预览的独立手势画布：把 60–120Hz 拖动/缩放/平移状态与静态预模糊背景隔离在子视图里，
/// 手势过程中不触发外层顶栏、底栏、缩略图条和按钮重算。
struct PreviewCanvas: View {
    let session: RemoteSession
    let current: String
    @Binding var chrome: Bool
    @Binding var showsInfo: Bool
    @Binding var dismissing: Bool
    @Binding var screenMidX: CGFloat?
    @Binding var screenSize: CGSize
    @Binding var cameraFrame: CGRect
    @Binding var topRightOcclusion: WallPreview.TopRightOcclusion
    let topBarBottom: CGFloat
    let bottomBarTop: CGFloat?
    let windowSafeBottom: CGFloat
    let onNavigate: (String) -> Void
    let onDismiss: () -> Void

    @State private var axis: PreviewGestureLogic.Axis?
    @State private var dragX: CGFloat = 0
    @State private var dragY: CGFloat = 0
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var pinching = false
    @State private var panStart: CGSize?
    @State private var flipped = false
    @State private var dismissed = false
    @State private var pageGen = 0
    @State private var canvasSize: CGSize = .zero
    /// 系统打断手势（锁屏、下拉通知/控制中心、切后台）时 SwiftUI 不会调用 `.onEnded`，
    /// 但一定会把 `@GestureState` 复位为 false，借此检测并恢复被中断的拖动/缩放。
    @GestureState private var isDragging = false
    @GestureState private var isPinching = false
    /// 后台预模糊好的低分辨率氛围背景图，避免手势帧上实时执行全屏 `.blur(radius: 40)`
    @State private var backdrop: UIImage?
    @Environment(\.scenePhase) private var scenePhase

    private var walls: [Wallpaper] { session.walls }
    private var index: Int? { session.wallIndex(named: current) }
    private var wall: Wallpaper? { index.map { walls[$0] } }
    private var dragProgress: CGFloat { min(max(dragY, 0) / 400, 1) }
    private var zoomed: Bool { scale > PreviewGestureLogic.minZoomThreshold }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                Color.black
                if let backdrop {
                    Image(uiImage: backdrop)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .overlay(Color.black.opacity(0.45))
                        .clipped()
                        .opacity(1 - dragProgress)
                } else {
                    Color.black.opacity(1 - dragProgress * 0.85)
                }
                pages(size)
                    .scaleEffect(1 - dragProgress * 0.25)
                    .offset(y: max(dragY, 0))
            }
            .frame(width: size.width, height: size.height)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midX } action: {
                if $0 != screenMidX { screenMidX = $0 }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                if $0 != canvasSize { canvasSize = $0 }
                if $0 != screenSize { screenSize = $0 }
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                if #available(iOS 27.1, *) {
                    let size = proxy.size
                    let regions = proxy.reservedRegions(kind: .occlusion)
                    let edges = regions.map(\.frame).filter {
                        !$0.isEmpty && $0.width < size.width / 2
                            && abs($0.midX - size.width / 2) > size.width * 0.2
                    }
                    return edges.max { abs($0.midX - size.width / 2) < abs($1.midX - size.width / 2) } ?? .zero
                }
                return .zero
            } action: { f in
                if f != cameraFrame { cameraFrame = f }
            }
            .onGeometryChange(for: WallPreview.TopRightOcclusion.self) { proxy in
                if #available(iOS 27.1, *) {
                    let size = proxy.size
                    let regions = proxy.reservedRegions(kind: .occlusion).map(\.frame).filter {
                        !$0.isEmpty && $0.maxX > size.width / 2 && $0.minY < size.height / 2
                            && $0.width < size.width * 0.85
                    }
                    let bottom = regions.filter { $0.midX > size.width / 2 }.map(\.maxY).max()
                    let topMinX = regions.filter { $0.minY < 100 }.map(\.minX).min()
                    let topWidth = topMinX.map { max(0, size.width - $0) } ?? 0
                    return WallPreview.TopRightOcclusion(bottom: bottom, topWidth: topWidth)
                }
                return WallPreview.TopRightOcclusion()
            } action: { o in
                if o != topRightOcclusion { topRightOcclusion = o }
            }
            .contentShape(Rectangle())
            .gesture(
                ExclusiveGesture(
                    TapGesture(count: 2).onEnded {
                        guard !session.isBlockingInteraction else { return }
                        doubleTap()
                    },
                    TapGesture().onEnded {
                        guard !session.isBlockingInteraction else { return }
                        withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() }
                    }
                )
            )
            .simultaneousGesture(dragGesture(size))
            .simultaneousGesture(magnifyGesture(size))
        }
        .onChange(of: session.isBlockingInteraction) { _, blocking in
            if blocking {
                cancelInFlightGestures(animated: false)
            }
        }
        .onChange(of: current) { _, _ in
            pageGen &+= 1
            resetZoom()
            flipped = false
        }
        .onChange(of: isDragging) { was, active in
            // 正常松手时 `.onEnded` 已把 axis 清为 nil；若仍非 nil 说明手势被系统取消（锁屏、下拉系统栏等）
            if was, !active, axis != nil {
                cancelInFlightGestures(animated: true)
            }
        }
        .onChange(of: isPinching) { was, active in
            if was, !active, pinching {
                cancelInFlightGestures(animated: true)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 锁屏 / 进后台或刚解锁回前台时立刻清理残留的拖动/缩放/下拉关闭态，避免解锁后卡在半缩偏移画面且隐藏顶底栏
            if phase != .active || axis != nil || dismissing || dragY != 0 || pinching {
                cancelInFlightGestures(animated: false)
            }
        }
        // `.fullScreenCover` 内部的 `@Environment(\.scenePhase)` 在部分 iOS 版本上可能滞后或漏报，
        // 同时监听 UIKit 生命周期通知确保锁屏、拉下系统栏与解锁回前台一定及时复位。
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            cancelInFlightGestures(animated: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if axis != nil || dismissing || dragX != 0 || dragY != 0 || pinching {
                cancelInFlightGestures(animated: false)
            }
        }
        .task(id: current) {
            let name = current
            let store = ImageStore.shared
            let thumb: UIImage?
            if let img = store.cached(session, name, .thumb) {
                thumb = img
            } else {
                thumb = await store.load(session, name, .thumb)
            }
            guard !Task.isCancelled, current == name else { return }
            guard let thumb else {
                backdrop = nil
                return
            }
            let blurred = await Task.detached(priority: .userInitiated) {
                ImageStore.blurredBackdrop(from: thumb)
            }.value
            guard !Task.isCancelled, current == name else { return }
            backdrop = blurred ?? thumb
        }
    }

    @ViewBuilder
    private func pages(_ size: CGSize) -> some View {
        let n = walls.count
        if let i = index {
            let slots = PreviewGestureLogic.pageSlots(count: n, dragX: dragX)
            let pages = slots.map { PageSlot(d: $0, w: walls[PreviewGestureLogic.wrappedIndex(current: i, delta: $0, count: n)]) }
            let hideNeighbors = dismissing || dragY > 0
            ZStack {
                ForEach(pages) { p in
                    let d = p.d
                    PreviewPage(session: session, wall: p.w, size: size,
                                fitInsets: fitInsets(size),
                                offlineHintBottom: offlineHintBottom(size),
                                flipped: d == 0 && flipped,
                                scale: d == 0 ? scale : 1,
                                offset: d == 0 ? offset : .zero)
                        .offset(x: CGFloat(d) * (size.width + PreviewGestureLogic.pageGap) + dragX)
                        .opacity(d == 0 || !hideNeighbors ? 1 : 0)
                }
            }
        }
    }

    private func fitInsets(_ size: CGSize) -> (top: CGFloat, bottom: CGFloat) {
        guard chrome, let b = bottomBarTop, !dismissing else { return (0, 0) }
        return (topBarBottom, max(0, size.height - b))
    }

    private func offlineHintBottom(_ size: CGSize) -> CGFloat {
        if chrome, let b = bottomBarTop, !dismissing {
            return max(0, size.height - b) + 8
        }
        return max(windowSafeBottom + 12, 24)
    }

    private func step(_ d: Int) {
        guard let i = index, !walls.isEmpty else { return }
        onNavigate(walls[PreviewGestureLogic.wrappedIndex(current: i, delta: d, count: walls.count)].name)
        resetZoom()
        flipped = false
    }

    private func resetZoom() {
        scale = 1
        baseScale = 1
        offset = .zero
        baseOffset = .zero
    }

    private func doubleTap() {
        withAnimation(.spring(duration: 0.3)) {
            if zoomed {
                resetZoom()
            } else {
                flipped.toggle()
            }
        }
    }

    private func setAxis(_ next: PreviewGestureLogic.Axis?) {
        axis = next
        let isDismiss = next == .dismiss
        if dismissing != isDismiss { dismissing = isDismiss }
    }

    private func cancelInFlightGestures(animated: Bool) {
        guard !dismissed else { return }
        pageGen &+= 1
        let needsReset = axis != nil || dismissing || dragX != 0 || dragY != 0 || pinching || panStart != nil
        guard needsReset else { return }
        setAxis(nil)
        pinching = false
        panStart = nil
        let reset = {
            dragX = 0
            dragY = 0
            let settled = settledZoom(for: canvasSize)
            if settled.didReset {
                resetZoom()
            } else {
                scale = settled.scale
                offset = settled.offset
                baseScale = scale
                baseOffset = offset
            }
        }
        if animated {
            withAnimation(.spring(duration: 0.28)) { reset() }
        } else {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { reset() }
        }
    }

    private var appIsActive: Bool {
        scenePhase == .active && UIApplication.shared.applicationState == .active
    }

    private func dragGesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($isDragging) { _, active, _ in active = true }
            .onChanged { v in
                // 锁屏/解锁过渡态、删除原图阻塞或系统浮层接管期间忽略残余触摸，防止误入下拉关闭态
                guard appIsActive, !session.isBlockingInteraction else { return }
                let t = v.translation
                if axis == nil {
                    pageGen &+= 1
                    setAxis(PreviewGestureLogic.decideAxis(
                        translation: t,
                        zoomed: zoomed,
                        pinching: pinching,
                        chrome: chrome,
                        showsInfo: showsInfo
                    ))
                }
                switch axis {
                case .page:
                    dragX = t.width
                case .dismiss:
                    dragY = t.height
                case .pan:
                    guard !pinching else { return }
                    if panStart == nil {
                        panStart = t
                        baseOffset = offset
                    }
                    let s = panStart ?? .zero
                    offset = CGSize(width: baseOffset.width + t.width - s.width,
                                    height: baseOffset.height + t.height - s.height)
                default:
                    break
                }
            }
            .onEnded { v in
                let ended = axis
                setAxis(nil)
                panStart = nil
                switch ended {
                case .page:
                    finishPage(v, size)
                case .dismiss:
                    if PreviewGestureLogic.shouldDismiss(
                        translationY: v.translation.height,
                        predictedEndY: v.predictedEndTranslation.height
                    ) {
                        dismissed = true
                        setAxis(.dismiss)
                        onDismiss()
                    } else {
                        withAnimation(.spring(duration: 0.3)) { dragY = 0 }
                    }
                case .levels:
                    let next = PreviewGestureLogic.nextLevelState(
                        current: .init(chrome: chrome, showsInfo: showsInfo),
                        translationY: v.translation.height,
                        predictedEndY: v.predictedEndTranslation.height
                    )
                    withAnimation(.spring(duration: 0.35)) {
                        chrome = next.chrome
                        showsInfo = next.showsInfo
                    }
                case .pan:
                    guard !pinching else { return }
                    let target = clamped(offset, size)
                    withAnimation(.spring(duration: 0.3)) { offset = target }
                    baseOffset = target
                default:
                    break
                }
            }
    }

    private func finishPage(_ v: DragGesture.Value, _ size: CGSize) {
        let w = size.width
        let d = PreviewGestureLogic.pageStepDelta(
            wallCount: walls.count,
            canvasWidth: w,
            translationX: v.translation.width,
            predictedEndX: v.predictedEndTranslation.width
        )
        guard d != 0 else {
            withAnimation(.spring(duration: 0.3)) { dragX = 0 }
            return
        }
        pageGen &+= 1
        let gen = pageGen
        withAnimation(.easeOut(duration: 0.2)) {
            dragX = -CGFloat(d) * (w + PreviewGestureLogic.pageGap)
        } completion: {
            guard pageGen == gen else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                step(d)
                dragX = 0
            }
        }
    }

    private func magnifyGesture(_ size: CGSize) -> some Gesture {
        MagnifyGesture()
            .updating($isPinching) { _, active, _ in active = true }
            .onChanged { v in
                guard appIsActive, !session.isBlockingInteraction else { return }
                if !pinching {
                    pinching = true
                    if axis == .page { withAnimation(.spring(duration: 0.2)) { dragX = 0 } }
                    setAxis(.pan)
                    baseOffset = offset
                    baseScale = scale
                }
                let updated = PreviewGestureLogic.pinchUpdate(
                    baseScale: baseScale,
                    baseOffset: baseOffset,
                    magnification: v.magnification,
                    startLocation: v.startLocation,
                    canvasSize: size
                )
                scale = updated.scale
                offset = updated.offset
                panStart = nil
            }
            .onEnded { _ in
                pinching = false
                setAxis(nil)
                let settled = settledZoom(for: size)
                withAnimation(.spring(duration: 0.3)) {
                    if settled.didReset {
                        resetZoom()
                    } else {
                        scale = settled.scale
                        offset = settled.offset
                    }
                }
                baseScale = scale
                baseOffset = offset
            }
    }

    private func baseFittedImageSize(in size: CGSize) -> CGSize {
        guard let wall, let img = PreviewPage.image(session, wall) else { return .zero }
        let fill = PreviewPage.prefersFill(img.size, in: size) != flipped
        return PreviewPage.fitted(img.size, in: PreviewPage.box(size, fill: fill, insets: fitInsets(size)), fill: fill)
    }

    private func clamped(_ o: CGSize, _ size: CGSize) -> CGSize {
        let base = baseFittedImageSize(in: size)
        guard base != .zero else { return .zero }
        return PreviewGestureLogic.clampedOffset(o, baseImageSize: base, scale: scale, canvasSize: size)
    }

    private func settledZoom(for size: CGSize) -> PreviewGestureLogic.ZoomSettle {
        let base = size == .zero ? .zero : baseFittedImageSize(in: size)
        return PreviewGestureLogic.settleZoom(scale: scale, offset: offset, baseImageSize: base, canvasSize: size)
    }
}

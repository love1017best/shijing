import SwiftUI
import UIKit

/// 大图预览：左右滑翻看壁纸文件夹里的全部图片（首尾相接，和桌面一样），双指缩放，
/// 底部缩略图条可以拖着快速找图，点顶部编号可以输入编号跳转。
/// 上下滑分两级（用户要求）：上滑一次显示文件名（顶栏和缩略图条都在），再上滑进入全屏（全部藏起来只剩图）；
/// 全屏下滑回到常态（顶栏和缩略图条回来），文件名开着时下滑也是回到常态，常态下滑（图跟着手指）才关闭预览。
/// 缩略图条不会在收文件名的时候莫名其妙消失。操作完停在原位置，看到的就是下一张。
///
/// 按钮照各设备的系统相册（v0.3.163，对着 Duo、iPad、iPhone 上的相册截图定的）：只有图标、不带文字。
/// 宽屏（Duo 内屏、iPad）放在顶部一排——左边关闭、撤销、编号，右边分享和整理操作；宽屏横放（Duo 内屏、
/// 外屏）时按钮收到右边一竖列，像相册横放那样。普通 iPhone 和 Duo 外屏放不下这一排，还是底部一排：
/// 左边分享、中间一块玻璃装三个整理操作、右边红色的删除。
///
/// 翻页是自己写的（只摆上一张、当前、下一张三页，跟着手指移动），不用 TabView(.page) / 分页 ScrollView：
/// 首尾循环、缩放后单指平移、往下拖关闭都要和翻页抢同一个拖动手势，放在一起判断方向最省事。
/// TabView 还会按扣掉安全区的宽度分页，iPhone Duo 内屏横放时侧边有传感器区，每页比屏幕窄（踩过）。
struct WallPreview: View {
    let session: RemoteSession
    @State var current: String
    @State var confirmDelete: Wallpaper?
    @State private var chrome = true
    /// 文件名（和原图路径）：上滑显示，下滑收起。关闭、分享和四个整理操作常驻，不用上滑
    @State var showsInfo = false
    /// 正在向下拖关闭（仅在状态切换瞬间改变，不随 60–120Hz 手势位移刷新顶栏/底栏/缩略图条）
    @State private var dismissing = false
    /// 当前这张图本地是否存有原图缓存（异步查询，避免在 body 热路径同步调 FileManager.fileExists）
    @State var hasCachedOriginal = false

    @State var screenMidX: CGFloat?
    /// 整页量到的尺寸（图片排版用）
    @State private var screenSize = CGSize.zero
    /// 窗口的大小：判断版式（宽屏 / 右边一列 / 是否横放）只认它，见 layoutSize
    @State private var windowSize = CGSize.zero
    /// 前置摄像头（被占用的那块玻璃）在页面里的位置：iPhone Duo 外屏竖放时在右上，横放时跟着设备转到左边或右边。
    /// 右边那一列按钮就放在这同一侧，和摄像头、状态栏对齐（`reservedRegions(kind: .occlusion)`，iOS 27.1 起）
    @State var cameraFrame: CGRect = CGRect(x: 0, y: 0, width: 0, height: 0)
    /// 右上角遮挡区（前置摄像头、状态栏、灵动岛里的实时活动）：
    /// - `bottom`：右半屏上半部分所有遮挡区的最低处（外屏竖放让开竖排状态栏，内屏竖放落到下方时也要让开）
    /// - `topWidth`：顶栏高度内遮挡区从屏右缘往左占的宽度（内屏竖放避让状态栏和灵动岛）
    struct TopRightOcclusion: Equatable {
        var bottom: CGFloat?
        var topWidth: CGFloat = 0
    }
    @State var topRightOcclusion = TopRightOcclusion()
    /// 顶栏下沿、底栏上沿（全局坐标）：竖屏完整显示时图片放在两者之间，不被底栏挡住
    @State var topBarBottom: CGFloat = 0
    /// 窗口的安全区：整页 `ignoresSafeArea` 铺满之后，页面里量到的安全区是 0，所以从窗口上取。
    /// 靠一层探针视图（`WindowMetrics`）在窗口布局完时报告——直接在 SwiftUI 的
    /// `onGeometryChange` 里读窗口 insets，转屏时读到的是转屏前那一份（SwiftUI 先布局、
    /// UIKit 后更新窗口 insets），横屏会一直用竖屏的 82pt（踩过）。
    @State var windowSafe = UIEdgeInsets.zero
    /// 窗口当前界面方向：在 iOS 27.1 以前无 `reservedRegions` 时，用于分辨普通 iPhone 横屏灵动岛在左还是在右。
    @State var windowOrientation: UIInterfaceOrientation = .unknown
    @State var bottomBarTop: CGFloat?
    @State var jumping = false
    /// 打开输编号提示框那一刻的版式尺寸（见 layoutSize）
    @State var jumpLayout = CGSize.zero
    @State var jumpText = ""
    /// 用户主动切图（左右滑翻页、拖动/点选缩略图条、编号跳转）计数，驱动常驻的滑动震动反馈
    @State private var swipeFeedbackTick = 0
    @AppStorage(WallPreview.swipeHapticsKey) private var swipeHaptics = true
    @Environment(\.dismiss) var dismiss

    /// 文件名开着还是收着：关预览时记住，下次打开还是上次的样子
    private static let infoOpenKey = "previewInfoOpen"
    /// 大图预览滑动切图时是否触发震动反馈（本机设置，默认开启）
    static let swipeHapticsKey = "previewSwipeHaptics"

    /// 判断一次切图是否应触发滑动震动反馈（用于视图与单元测试共享规则）。
    static func shouldTriggerSwipeHaptic(from oldName: String, to newName: String, enabled: Bool) -> Bool {
        enabled && oldName != newName
    }

    /// 读取本机「滑动震动反馈」设置（未写入时默认开启）。
    static func isSwipeHapticsEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: swipeHapticsKey) as? Bool ?? true
    }

    init(session: RemoteSession, startName: String) {
        self.session = session
        _current = State(initialValue: startName)
        let remembered = UserDefaults.standard.bool(forKey: Self.infoOpenKey)
        _showsInfo = State(initialValue: remembered)
        #if DEBUG
        // 截图用：-demoInfo 打开时直接显示文件名，-demoFullscreen 直接进全屏
        if ProcessInfo.processInfo.arguments.contains("-demoInfo") {
            _showsInfo = State(initialValue: true)
        }
        if ProcessInfo.processInfo.arguments.contains("-demoFullscreen") {
            _chrome = State(initialValue: false)
        }
        #endif
    }

    var walls: [Wallpaper] { session.walls }
    var index: Int? { session.wallIndex(named: current) }
    var wall: Wallpaper? { index.map { walls[$0] } }

    /// 判断版式用的尺寸：窗口的大小，不是页面当场量到的 `screenSize`。
    /// Duo 内屏输编号跳转时要弹提示框、弹数字键盘，这期间 SwiftUI 量到的尺寸会变一下，
    /// 右边那一列按钮就跑到顶部一排去、删除按钮正好落在灵动岛上（v0.3.175 用户反馈）。
    /// 窗口大小只在转屏、窗口拉伸时变；还没探针读数时退回当场量到的尺寸。
    /// 输编号的提示框弹着的这段时间干脆按打开之前的尺寸算（`jumpLayout`）：
    /// 跳转只是换一张图，不该让按钮挪位置。
    var layoutSize: CGSize {
        if jumping, jumpLayout != .zero { return jumpLayout }
        return windowSize == .zero ? screenSize : windowSize
    }

    /// 当前窗口与遮挡区对应的版式决策（区分普通直板 iPhone 横屏与 Duo 内/外屏）。
    var layout: WallPreviewLayout {
        WallPreviewLayout(
            size: layoutSize,
            safeInsets: windowSafe,
            orientation: windowOrientation,
            cameraFrame: cameraFrame,
            topRightOcclusion: topRightOcclusion,
            hasUndo: session.undoName != nil
        )
    }

    /// 顶部提示气泡的上边距：有顶栏时落在编号胶囊正下方，全屏时避开状态栏与灵动岛。
    private var noticeTopPadding: CGFloat {
        if chrome, topBarBottom > 0 { return topBarBottom + 8 }
        return max(windowSafe.top + 12, 28)
    }

    /// 宽屏（Duo 内屏、iPad）：按钮照系统相册放到顶部一排。普通 iPhone（402 宽）放不下
    /// 一排按钮加编号，还是底部一排。
    var wide: Bool { layout.wide }

    /// 按钮列放右边还是左边（只有一竖列那几种版式才用得上）。
    /// 普通 iPhone 横屏固定在右侧（避免跑到左侧被灵动岛遮挡）；
    /// Duo 竖放固定在右侧，横放随角落前置摄像头所在侧调整。
    var columnOnRight: Bool { layout.columnOnRight }

    /// 侧边一竖列：Duo 内屏横放、外屏横放和竖放，以及普通 iPhone 横放。
    var sideColumn: Bool { layout.sideColumn }

    /// 侧列放不下常规尺寸时的小一号（如 iPhone SE 横放高 375）。
    var tightColumn: Bool { layout.tightColumn }

    /// 横放、右边一竖列，屏幕小（Duo 外屏、普通手机横放）。这些形状下系统自己就不画状态栏，
    /// 我们也不显示。Duo 内屏横放例外（屏幕高 669）：系统相册在那里保留右上角那块状态栏
    /// （时间、电量、信号竖着排），按钮列从它下面开始排——所以不能一律藏掉。
    private var hideStatusBarInLandscape: Bool {
        sideColumn && layoutSize.width > layoutSize.height && layoutSize.height < 640
    }

    var body: some View {
        ZStack(alignment: .top) {
            PreviewCanvas(
                session: session,
                current: current,
                chrome: $chrome,
                showsInfo: $showsInfo,
                dismissing: $dismissing,
                screenMidX: $screenMidX,
                screenSize: $screenSize,
                cameraFrame: $cameraFrame,
                topRightOcclusion: $topRightOcclusion,
                topBarBottom: topBarBottom,
                bottomBarTop: bottomBarTop,
                windowSafeBottom: windowSafe.bottom,
                onNavigate: { navigate(to: $0) },
                onDismiss: { dismiss() }
            )
            // 顶栏底栏浮在图上
            if chrome {
                // 顶栏、底栏、右边那一列都放进同一个 ZStack：overlay 给子视图的高度提案不一定等于整屏，
                // 侧列想贴顶时被压到中间偏下（v0.3.168 内屏横放踩过，改了 `.frame(alignment:)` 也不动）。
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        topBar
                        Spacer()
                        if let wall { bottomBar(wall) }
                    }
                    // 底部让开小横条（整页铺满了，安全区得自己留）
                    .padding(.bottom, max(24, windowSafe.bottom + 12))

                    // 宽屏横放：按钮照系统相册收到一竖列，放在前置摄像头那一侧（和状态栏对齐）
                    if sideColumn, let wall {
                        HStack(spacing: 0) {
                            if !columnOnRight {
                                sideButtons(wall)
                                Spacer(minLength: 0)
                            } else {
                                Spacer(minLength: 0)
                                sideButtons(wall)
                            }
                        }
                        .frame(maxHeight: .infinity)
                    }
                }
                .opacity(dismissing ? 0 : 1)
                .ignoresSafeArea(.keyboard) // 输入编号时底栏别被键盘顶上去
                .transition(.opacity)
            }
        }
        // 整页铺满：全屏页的内容区会被首页那条浮动标签栏挤窄 84pt（只有 382 宽），
        // 顶栏底栏跟着一起缩的话编号不在屏幕正中、按钮整排偏左
        .ignoresSafeArea()
        // 窗口的安全区、大小和方向（转屏后会自己重报，见 WindowMetrics）
        .background(WindowMetrics { insets, size, orientation in
            if insets != windowSafe { windowSafe = insets }
            if size != windowSize { windowSize = size }
            if orientation != windowOrientation { windowOrientation = orientation }
        }.allowsHitTesting(false))
        .overlay(alignment: .top) { NoticeBubble(text: session.notice).padding(.top, noticeTopPadding) }
        .overlay { BlockingProgressOverlay(progress: session.blockingProgress) }
        .interactiveDismissDisabled(session.isBlockingInteraction)
        .presentationBackground(.clear)
        .preferredColorScheme(.dark)
        // 隐藏顶栏底栏时状态栏也藏掉；小屏横放（外屏、普通手机）也一样：系统本来就不显示，
        // 留着会压到右边那一列上。Duo 内屏横放不藏——系统相册在那里照样显示，列从它下面开始。
        .statusBarHidden(!chrome || dismissing || hideStatusBarInLandscape)
        // 删除确认不挂在这一层：iPad、Duo 这种 regular 宽度上确认框是 popover，挂整页会飘到屏幕中间，
        // 和按下那颗删除按钮差很远。改挂在每个版式的删除按钮上（见 topActions / sideButtons / actionRow）。
        .alert("操作没有完成", isPresented: Binding(
            get: { session.actionError != nil },
            set: { if !$0 { session.actionError = nil } })
        ) {
            Button("好") {}
        } message: {
            Text(session.actionError ?? "")
        }
        .alert("跳到第几张", isPresented: $jumping) {
            TextField("1–\(walls.count)", text: $jumpText).keyboardType(.numberPad)
            Button("跳转") {
                if let n = Int(jumpText), (1...walls.count).contains(n) { navigate(to: walls[n - 1].name) }
            }
            Button("取消", role: .cancel) {}
        }
        .onChange(of: session.walls) { old, new in
            // 当前这张被移出了：停在原来的位置（就是下一张），删光了就关掉
            guard session.wall(named: current) == nil else { return }
            if new.isEmpty {
                dismiss()
                return
            }
            let oldIdx = old.firstIndex { $0.name == current } ?? 0
            go(to: new[min(oldIdx, new.count - 1)].name)
        }
        // 挂在常驻外层而非 FilmStrip 上：隐藏 UI 全屏滑动翻页时同样生效，受「滑动震动反馈」开关控制
        .sensoryFeedback(.selection, trigger: swipeFeedbackTick) { old, new in
            swipeHaptics && new != old
        }
        .sensoryFeedback(.success, trigger: session.walls.count) { old, new in new < old }
        // 关掉预览：记住操作列表是开着还是收着，下次打开还是这个样子
        .onDisappear {
            session.coverDepth = max(0, session.coverDepth - 1)
            UserDefaults.standard.set(showsInfo, forKey: Self.infoOpenKey)
        }
        .onAppear {
            session.coverDepth += 1
            demoOpenDialogs()
        }
        .task(id: "\(current)|\(session.offline)") {
            guard session.offline else {
                hasCachedOriginal = false
                return
            }
            let macID = session.macID.uuidString
            let name = current
            let exists = await Task.detached(priority: .userInitiated) {
                ImageStore.cachedOriginal(macID: macID, name: name) != nil
            }.value
            guard !Task.isCancelled, current == name else { return }
            hasCachedOriginal = exists
        }
    }

    /// 截图用：模拟器里点不动按钮，用启动参数直接把删除确认框弹出来，看它弹在哪
    private func demoOpenDialogs() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-demoConfirmDelete") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { confirmDelete = wall }
        }
        #endif
    }

    func go(to name: String) {
        current = name
    }

    /// 用户主动切换图片（左右滑、缩略图条、输入编号跳转）：切图并按设置触发震动反馈。
    func navigate(to name: String) {
        let shouldBuzz = Self.shouldTriggerSwipeHaptic(from: current, to: name, enabled: swipeHaptics)
        current = name
        if shouldBuzz {
            swipeFeedbackTick &+= 1
        }
    }
}

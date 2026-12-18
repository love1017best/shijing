import XCTest
@testable import 拾景

@MainActor
final class PreviewAndLogicTests: XCTestCase {
    func testPreviewPageGeometry() {
        // 横屏 + 16:9 图（比例接近）优先铺满；超宽图（裁切超过 30%）改完整显示；竖屏一律完整显示
        XCTAssertTrue(PreviewPage.prefersFill(CGSize(width: 3840, height: 2160), in: CGSize(width: 951, height: 669)))
        XCTAssertFalse(PreviewPage.prefersFill(CGSize(width: 5120, height: 1440), in: CGSize(width: 951, height: 669)))
        XCTAssertFalse(PreviewPage.prefersFill(CGSize(width: 3840, height: 2160), in: CGSize(width: 402, height: 874)))
        XCTAssertFalse(PreviewPage.prefersFill(.zero, in: CGSize(width: 951, height: 669)))

        // box 在完整显示时扣掉上下安全区，且至少保留 1/3 高度；铺满时不扣
        let fullBox = PreviewPage.box(CGSize(width: 400, height: 900), fill: true, insets: (100, 120))
        XCTAssertEqual(fullBox, CGSize(width: 400, height: 900))
        let fitBox = PreviewPage.box(CGSize(width: 400, height: 900), fill: false, insets: (100, 120))
        XCTAssertEqual(fitBox, CGSize(width: 400, height: 680))
        let clampedBox = PreviewPage.box(CGSize(width: 400, height: 300), fill: false, insets: (150, 150))
        XCTAssertEqual(clampedBox.height, 100)

        // fitted 按比例缩放
        let fittedContain = PreviewPage.fitted(CGSize(width: 4000, height: 2000), in: CGSize(width: 400, height: 400), fill: false)
        XCTAssertEqual(fittedContain.width, 400, accuracy: 0.01)
        XCTAssertEqual(fittedContain.height, 200, accuracy: 0.01)

        let fittedFill = PreviewPage.fitted(CGSize(width: 4000, height: 2000), in: CGSize(width: 400, height: 400), fill: true)
        XCTAssertEqual(fittedFill.width, 800, accuracy: 0.01)
        XCTAssertEqual(fittedFill.height, 400, accuracy: 0.01)
    }

    func testFolderNameExtraction() {
        XCTAssertEqual(
            AllWallpapersView.folderName(of: TestFixtures.makeWall("1.jpg", source: "/Volumes/Media0/系列A/子目录B/1.jpg")),
            "系列A/子目录B"
        )
        XCTAssertEqual(
            AllWallpapersView.folderName(of: TestFixtures.makeWall("2.jpg", source: "/Volumes/Media0/A/B/C/D/2.jpg")),
            "C/D"
        )
        XCTAssertEqual(
            AllWallpapersView.folderName(of: TestFixtures.makeWall("3.jpg", source: "/Volumes/Media0/单层/3.jpg")),
            "单层"
        )
        XCTAssertNil(AllWallpapersView.folderName(of: TestFixtures.makeWall("4.jpg", source: nil)))
        XCTAssertNil(AllWallpapersView.folderName(of: TestFixtures.makeWall("5.jpg", source: "")))
    }

    func testWallActionAvailabilityAndEnablement() {
        let mac = TestFixtures.makeMac()
        let session = RemoteSession(mac: mac, store: MacStore())
        session.connection = .live
        session.state = TestFixtures.makeState(running: false)

        let normal = TestFixtures.makeWall("normal.jpg", source: "/Volumes/Media0/a/normal.jpg", sampleOnly: false)
        let sampleOnly = TestFixtures.makeWall("sample.jpg", source: "/Volumes/Media0/b/sample.jpg", sampleOnly: true)
        let legacy = TestFixtures.makeWall("legacy.jpg", source: nil, sampleOnly: nil)

        // 可用性
        XCTAssertTrue(WallActionKind.delete.isAvailable(for: normal))
        XCTAssertFalse(WallActionKind.delete.isAvailable(for: sampleOnly))
        XCTAssertTrue(WallActionKind.exclude.isAvailable(for: sampleOnly))
        XCTAssertFalse(WallActionKind.exclude.isAvailable(for: legacy))
        XCTAssertFalse(WallActionKind.delete.isAvailable(for: legacy))
        XCTAssertTrue(WallActionKind.remove.isAvailable(for: legacy))

        // 在线空闲 vs 在线运行中
        XCTAssertTrue(WallActionKind.remove.isEnabled(session, normal))
        session.state = TestFixtures.makeState(running: true)
        XCTAssertFalse(WallActionKind.remove.isEnabled(session, normal), "电脑换壁纸期间在线整理应禁用")

        // 离线时允许移出/不再选/删除入队；保存原图仅在已有本地原图缓存时启用
        session.connection = .offline("已断开")
        XCTAssertTrue(WallActionKind.remove.isEnabled(session, normal), "离线整理不受旧运行态阻塞")
        XCTAssertFalse(WallActionKind.save.isEnabled(session, normal, hasCachedOriginal: false))
        XCTAssertTrue(WallActionKind.save.isEnabled(session, normal, hasCachedOriginal: true))
    }

    func testSlideshowLogicAndProfileSummary() {
        let all = ["a.jpg", "b.jpg", "c.jpg", "d.jpg"]
        let shuffled = SlideshowLogic.buildOrder(all: all, shuffle: true, keeping: "c.jpg")
        XCTAssertEqual(shuffled.first, "c.jpg")
        XCTAssertEqual(Set(shuffled), Set(all))

        XCTAssertEqual(SlideshowLogic.nextName(in: all, after: "d.jpg"), "a.jpg")
        XCTAssertEqual(SlideshowLogic.stepCandidates(in: all, current: "b.jpg", delta: 1), ["c.jpg", "d.jpg", "a.jpg"])
        XCTAssertEqual(SlideshowLogic.stepCandidates(in: all, current: "b.jpg", delta: -1), ["a.jpg", "d.jpg", "c.jpg"])
        // 随机播放列表必须自动过滤掉已不在当前有效列表中的壁纸（如离线标记删除）
        let remaining = ["a.jpg", "c.jpg", "d.jpg"]
        XCTAssertEqual(
            SlideshowLogic.activeList(all: remaining, shuffle: true, order: ["b.jpg", "d.jpg", "a.jpg", "c.jpg"]),
            ["d.jpg", "a.jpg", "c.jpg"]
        )
        // 起点已失效或单张列表时的回退候选顺序
        XCTAssertEqual(SlideshowLogic.fallbackCandidates(in: remaining, startingAt: "b.jpg"), ["a.jpg", "c.jpg", "d.jpg"])
        XCTAssertEqual(SlideshowLogic.fallbackCandidates(in: remaining, startingAt: "c.jpg"), ["c.jpg", "d.jpg", "a.jpg"])
        XCTAssertEqual(SlideshowLogic.fallbackCandidates(in: ["only.jpg"], startingAt: "deleted.jpg"), ["only.jpg"])
        XCTAssertEqual(SlideshowLogic.fallbackCandidates(in: [], startingAt: "a.jpg"), [])
        XCTAssertEqual(SlideshowLogic.nextInterval(after: 10), 20)
        XCTAssertEqual(SlideshowLogic.nextInterval(after: 60), 5)
        XCTAssertEqual(SlideshowLogic.intervalLabel(60), "1分")
        XCTAssertEqual(SlideshowLogic.displayTitle("sunset.4k.jpg"), "sunset.4k")
        XCTAssertEqual(SlideshowLogic.displayTitle(".hidden"), ".hidden")
        XCTAssertTrue(SlideshowLogic.shouldFill(fitMode: 0, isLandscape: true))
        XCTAssertFalse(SlideshowLogic.shouldFill(fitMode: 0, isLandscape: false))
        XCTAssertEqual(SlideshowLogic.toggledFitMode(currentlyFilled: true), 2)

        let presets = [ResolutionPreset(label: "4K", w: 3840, h: 2160)]
        let p4k = ConfigProfile(name: "日常", sampleCount: 300, minWidth: 3840, minHeight: 2160, libraryDirs: 3, mode: "copy", willDelete: false)
        let pCustom = ConfigProfile(name: "自定义", sampleCount: 100, minWidth: 2000, minHeight: 1200, libraryDirs: 1, mode: "copy", willDelete: true)
        XCTAssertEqual(p4k.summary(presets: presets), "3 个图库 · 300 张 · 4K")
        XCTAssertEqual(pCustom.summary(presets: presets), "1 个图库 · 100 张 · 2000×1200")
    }

    func testWallPreviewLayoutStandardPhoneVsDuo() {
        let noTopRight = WallPreview.TopRightOcclusion()

        // 1. 普通 iPhone 横屏（灵动岛在左侧，如 iPhone 18 Pro 向左横屏 874×402）
        //    按钮列应固定在右侧且贴边 24pt，垂直居中，不被左侧灵动岛拉过去
        let phoneLandscapeLeft = WallPreviewLayout(
            size: CGSize(width: 874, height: 402),
            safeInsets: UIEdgeInsets(top: 0, left: 62, bottom: 20, right: 62),
            orientation: .landscapeRight,
            cameraFrame: CGRect(x: 0, y: 2, width: 54, height: 402),
            topRightOcclusion: noTopRight
        )
        XCTAssertTrue(phoneLandscapeLeft.sideColumn)
        XCTAssertTrue(phoneLandscapeLeft.isStandardPhoneLandscape)
        XCTAssertTrue(phoneLandscapeLeft.columnOnRight)
        XCTAssertTrue(phoneLandscapeLeft.sideColumnCentered)
        XCTAssertFalse(phoneLandscapeLeft.tightColumn)
        XCTAssertEqual(phoneLandscapeLeft.sideColumnEdgePadding, 24)
        XCTAssertEqual(phoneLandscapeLeft.filmStripSideInset, 84)
        XCTAssertEqual(phoneLandscapeLeft.oppositeSideInset, 66)
        XCTAssertEqual(phoneLandscapeLeft.filmStripLeadingInset, 66)
        XCTAssertEqual(phoneLandscapeLeft.filmStripTrailingInset, 84)
        XCTAssertEqual(phoneLandscapeLeft.bottomContentLeadingExtra, 46)
        XCTAssertEqual(phoneLandscapeLeft.bottomContentTrailingExtra, 64)

        // 1b. 普通 iPhone 横屏出现「撤销」按钮时（高 402 < 470）自动切换紧凑列避免贴边
        let phoneLandscapeWithUndo = WallPreviewLayout(
            size: CGSize(width: 874, height: 402),
            safeInsets: UIEdgeInsets(top: 0, left: 62, bottom: 20, right: 62),
            orientation: .landscapeRight,
            cameraFrame: CGRect(x: 0, y: 2, width: 54, height: 402),
            topRightOcclusion: noTopRight,
            hasUndo: true
        )
        XCTAssertTrue(phoneLandscapeWithUndo.tightColumn)
        XCTAssertEqual(phoneLandscapeWithUndo.filmStripSideInset, 78)

        // 2. 普通 iPhone 横屏（灵动岛在右侧，如 iPhone 18 Pro 向右横屏 874×402）
        //    按钮列仍在右侧，但避开整个右侧灵动岛区域（occlusion 54 + 12 = 66，safe 62 + 4 = 66）
        let phoneLandscapeRight = WallPreviewLayout(
            size: CGSize(width: 874, height: 402),
            safeInsets: UIEdgeInsets(top: 0, left: 62, bottom: 20, right: 62),
            orientation: .landscapeLeft,
            cameraFrame: CGRect(x: 820, y: 2, width: 54, height: 402),
            topRightOcclusion: noTopRight
        )
        XCTAssertTrue(phoneLandscapeRight.isStandardPhoneLandscape)
        XCTAssertTrue(phoneLandscapeRight.columnOnRight)
        XCTAssertEqual(phoneLandscapeRight.sideColumnEdgePadding, 66)
        XCTAssertEqual(phoneLandscapeRight.filmStripSideInset, 126)
        XCTAssertEqual(phoneLandscapeRight.oppositeSideInset, 0)
        XCTAssertEqual(phoneLandscapeRight.filmStripLeadingInset, 0)
        XCTAssertEqual(phoneLandscapeRight.filmStripTrailingInset, 126)

        // 3. 普通 iPhone 横屏（iOS 27.1 以前无 occlusion 数据，靠 orientation 区分左右）
        let legacyLeftIsland = WallPreviewLayout(
            size: CGSize(width: 852, height: 393),
            safeInsets: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
            orientation: .landscapeRight,
            cameraFrame: .zero,
            topRightOcclusion: noTopRight
        )
        XCTAssertTrue(legacyLeftIsland.isStandardPhoneLandscape)
        XCTAssertTrue(legacyLeftIsland.columnOnRight)
        XCTAssertEqual(legacyLeftIsland.sideColumnEdgePadding, 24)

        let legacyRightIsland = WallPreviewLayout(
            size: CGSize(width: 852, height: 393),
            safeInsets: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
            orientation: .landscapeLeft,
            cameraFrame: .zero,
            topRightOcclusion: noTopRight
        )
        XCTAssertTrue(legacyRightIsland.columnOnRight)
        XCTAssertEqual(legacyRightIsland.sideColumnEdgePadding, 63)

        // 4. iPhone SE 横屏（667×375，无灵动岛且高度 < 380 用小一号按钮）
        let seLandscape = WallPreviewLayout(
            size: CGSize(width: 667, height: 375),
            safeInsets: .zero,
            orientation: .landscapeLeft,
            cameraFrame: .zero,
            topRightOcclusion: noTopRight
        )
        XCTAssertTrue(seLandscape.isStandardPhoneLandscape)
        XCTAssertTrue(seLandscape.tightColumn)
        XCTAssertTrue(seLandscape.columnOnRight)
        XCTAssertEqual(seLandscape.sideColumnEdgePadding, 24)
        XCTAssertEqual(seLandscape.filmStripSideInset, 78)

        // 5. 普通 iPhone 竖屏（402×874）：底部一排，非侧列
        let phonePortrait = WallPreviewLayout(
            size: CGSize(width: 402, height: 874),
            safeInsets: UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0),
            orientation: .portrait,
            cameraFrame: .zero,
            topRightOcclusion: noTopRight
        )
        XCTAssertFalse(phonePortrait.sideColumn)
        XCTAssertFalse(phonePortrait.wide)
        XCTAssertEqual(phonePortrait.filmStripSideInset, 0)

        // 6. iPhone Duo 外屏横放：摄像头在左上角时列跟到左侧（贴顶、离边 24pt）；在右下角时列在右侧
        let duoOuterLeftCam = WallPreviewLayout(
            size: CGSize(width: 678, height: 457),
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 84),
            orientation: .landscapeRight,
            cameraFrame: CGRect(x: 20, y: 20, width: 37, height: 37),
            topRightOcclusion: noTopRight
        )
        XCTAssertTrue(duoOuterLeftCam.sideColumn)
        XCTAssertFalse(duoOuterLeftCam.isStandardPhoneLandscape)
        XCTAssertFalse(duoOuterLeftCam.columnOnRight)
        XCTAssertFalse(duoOuterLeftCam.sideColumnCentered)
        XCTAssertEqual(duoOuterLeftCam.sideColumnEdgePadding, 24)
        XCTAssertEqual(duoOuterLeftCam.filmStripSideInset, 84)

        let duoOuterRightCam = WallPreviewLayout(
            size: CGSize(width: 678, height: 466),
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 84),
            orientation: .landscapeLeft,
            cameraFrame: CGRect(x: 620, y: 410, width: 37, height: 37),
            topRightOcclusion: noTopRight
        )
        XCTAssertFalse(duoOuterRightCam.isStandardPhoneLandscape)
        XCTAssertTrue(duoOuterRightCam.columnOnRight)
        XCTAssertFalse(duoOuterRightCam.sideColumnCentered)
        XCTAssertEqual(duoOuterRightCam.sideColumnEdgePadding, 24)

        // 7. iPhone Duo 外屏竖放（457×678）：右侧居中、离边 24pt
        let duoOuterPortrait = WallPreviewLayout(
            size: CGSize(width: 457, height: 678),
            safeInsets: UIEdgeInsets(top: 30, left: 0, bottom: 21, right: 84),
            orientation: .portrait,
            cameraFrame: CGRect(x: 400, y: 20, width: 37, height: 37),
            topRightOcclusion: WallPreview.TopRightOcclusion(bottom: 174, topWidth: 84)
        )
        XCTAssertTrue(duoOuterPortrait.sideColumn)
        XCTAssertFalse(duoOuterPortrait.isStandardPhoneLandscape)
        XCTAssertTrue(duoOuterPortrait.columnOnRight)
        XCTAssertTrue(duoOuterPortrait.sideColumnCentered)
        XCTAssertEqual(duoOuterPortrait.sideColumnEdgePadding, 24)

        // 8. iPhone Duo 内屏横放（951×669）：右侧贴状态栏下方、不居中
        let duoInnerLandscape = WallPreviewLayout(
            size: CGSize(width: 951, height: 669),
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 84),
            orientation: .landscapeLeft,
            cameraFrame: CGRect(x: 867, y: 0, width: 84, height: 124.5),
            topRightOcclusion: WallPreview.TopRightOcclusion(bottom: 124.5, topWidth: 84)
        )
        XCTAssertTrue(duoInnerLandscape.sideColumn)
        XCTAssertFalse(duoInnerLandscape.isStandardPhoneLandscape)
        XCTAssertTrue(duoInnerLandscape.columnOnRight)
        XCTAssertFalse(duoInnerLandscape.sideColumnCentered)
        XCTAssertEqual(duoInnerLandscape.sideColumnEdgePadding, 24)

        // 9. iPhone Duo 内屏竖放（669×951）与 iPad（1194×834）：顶部一排
        let duoInnerPortrait = WallPreviewLayout(
            size: CGSize(width: 669, height: 951),
            safeInsets: UIEdgeInsets(top: 82, left: 0, bottom: 34, right: 0),
            orientation: .portrait,
            cameraFrame: .zero,
            topRightOcclusion: WallPreview.TopRightOcclusion(bottom: 82, topWidth: 111)
        )
        XCTAssertTrue(duoInnerPortrait.wide)
        XCTAssertFalse(duoInnerPortrait.sideColumn)

        let ipadLandscape = WallPreviewLayout(
            size: CGSize(width: 1194, height: 834),
            safeInsets: UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0),
            orientation: .landscapeLeft,
            cameraFrame: .zero,
            topRightOcclusion: noTopRight
        )
        XCTAssertTrue(ipadLandscape.wide)
        XCTAssertFalse(ipadLandscape.sideColumn)
    }

    func testDashboardLayoutModeResolution() {
        // 普通 iPhone 横屏（宽 667–832、高 290–350）与 Duo 外屏横屏（扣 84pt 标签栏后约 585–594×386）走矮宽双栏
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 750, height: 306)), .compactWide)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 832, height: 344)), .compactWide)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 667, height: 294)), .compactWide)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 594, height: 392)), .compactWide)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 585, height: 386)), .compactWide)

        // 高宽屏（标准 iPad 竖/横屏、Duo 内屏横屏）保持顶部固定大横幅 + 下方两栏
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 867, height: 585)), .wide)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 820, height: 1080)), .wide)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 1133, height: 640)), .wide)

        // 竖屏手机、Duo 外/内屏竖屏、iPad mini 竖屏（744pt）与窄分屏保持单栏收窄列表
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 744, height: 1000)), .stacked)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 720, height: 900)), .stacked)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 402, height: 700)), .stacked)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 373, height: 580)), .stacked)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: CGSize(width: 669, height: 800)), .stacked)
        XCTAssertEqual(DashboardLayoutMode.resolve(size: .zero), .stacked)
    }

    func testSlideshowLayout() {
        let zeroOcc = SlideshowView.OcclusionInsets()

        // 1. 普通 iPhone 横屏（灵动岛在左侧 874×402）：左侧避开灵动岛，右侧只留 20pt，底栏单排紧凑并排
        let phoneLeft = SlideshowLayout(
            size: CGSize(width: 874, height: 402),
            safeInsets: UIEdgeInsets(top: 0, left: 62, bottom: 20, right: 62),
            orientation: .landscapeRight,
            occlusion: SlideshowView.OcclusionInsets(fullLeftWidth: 54)
        )
        XCTAssertTrue(phoneLeft.isStandardPhoneLandscape)
        XCTAssertEqual(phoneLeft.bottomLeading, 70)
        XCTAssertEqual(phoneLeft.bottomTrailing, 20)
        XCTAssertTrue(phoneLeft.sideBySide)
        XCTAssertTrue(phoneLeft.compactSideBySide)
        XCTAssertTrue(phoneLeft.hideStatusBarInLandscape)
        XCTAssertEqual(phoneLeft.topPillLeading, 70)
        XCTAssertEqual(phoneLeft.topPillInsets.trailing, 20)

        // 2. 普通 iPhone 横屏（灵动岛在右侧 874×402）：右侧避开灵动岛，左侧只留 20pt
        let phoneRight = SlideshowLayout(
            size: CGSize(width: 874, height: 402),
            safeInsets: UIEdgeInsets(top: 0, left: 62, bottom: 20, right: 62),
            orientation: .landscapeLeft,
            occlusion: SlideshowView.OcclusionInsets(fullRightWidth: 54)
        )
        XCTAssertTrue(phoneRight.isStandardPhoneLandscape)
        XCTAssertEqual(phoneRight.bottomLeading, 20)
        XCTAssertEqual(phoneRight.bottomTrailing, 70)
        XCTAssertEqual(phoneRight.topPillLeading, 20)
        XCTAssertEqual(phoneRight.topPillInsets.trailing, 70)

        // 3. 普通 iPhone 竖屏（402×874）：窄屏上下堆叠，不隐藏状态栏
        let phonePortrait = SlideshowLayout(
            size: CGSize(width: 402, height: 874),
            safeInsets: UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0),
            orientation: .portrait,
            occlusion: zeroOcc
        )
        XCTAssertFalse(phonePortrait.isStandardPhoneLandscape)
        XCTAssertFalse(phonePortrait.sideBySide)
        XCTAssertFalse(phonePortrait.hideStatusBarInLandscape)

        // 4. iPhone Duo 外屏横放（678×457）：不归类普通 iPhone，宽 ≥ 600 采用紧凑并排
        let duoOuterLandscape = SlideshowLayout(
            size: CGSize(width: 678, height: 457),
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 84),
            orientation: .landscapeRight,
            occlusion: SlideshowView.OcclusionInsets(topLeftWidth: 57)
        )
        XCTAssertFalse(duoOuterLandscape.isStandardPhoneLandscape)
        XCTAssertEqual(duoOuterLandscape.bottomLeading, 20)
        XCTAssertEqual(duoOuterLandscape.bottomTrailing, 20)
        XCTAssertTrue(duoOuterLandscape.sideBySide)
        XCTAssertTrue(duoOuterLandscape.compactSideBySide)
        XCTAssertTrue(duoOuterLandscape.hideStatusBarInLandscape)

        // 5. iPhone Duo 内屏横放（951×669）：高 ≥ 640 保留状态栏，常规并排
        let duoInnerLandscape = SlideshowLayout(
            size: CGSize(width: 951, height: 669),
            safeInsets: UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 84),
            orientation: .landscapeLeft,
            occlusion: SlideshowView.OcclusionInsets(topRightWidth: 84, topRightBottom: 124.5)
        )
        XCTAssertFalse(duoInnerLandscape.isStandardPhoneLandscape)
        XCTAssertTrue(duoInnerLandscape.sideBySide)
        XCTAssertFalse(duoInnerLandscape.compactSideBySide)
        XCTAssertFalse(duoInnerLandscape.hideStatusBarInLandscape)
        XCTAssertEqual(duoInnerLandscape.topPillInsets.trailing, 96)

        // 6. iPad 横屏（1194×834）：宽屏常规并排
        let ipadLandscape = SlideshowLayout(
            size: CGSize(width: 1194, height: 834),
            safeInsets: UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0),
            orientation: .landscapeLeft,
            occlusion: zeroOcc
        )
        XCTAssertFalse(ipadLandscape.isStandardPhoneLandscape)
        XCTAssertTrue(ipadLandscape.sideBySide)
        XCTAssertFalse(ipadLandscape.compactSideBySide)
        XCTAssertFalse(ipadLandscape.hideStatusBarInLandscape)
    }

    func testTLSFingerprintNormalizationAndQRParse() throws {
        let validUpper = String(repeating: "A1", count: 32)
        let validLower = validUpper.lowercased()
        XCTAssertEqual(normalizeTLSFingerprint("  \(validUpper)\n"), validLower)
        XCTAssertNil(normalizeTLSFingerprint(nil))
        XCTAssertNil(normalizeTLSFingerprint(""))
        XCTAssertNil(normalizeTLSFingerprint("short"))
        XCTAssertNil(normalizeTLSFingerprint(String(repeating: "g", count: 64)))

        // 旧版二维码不含 fp，解析后 tlsFingerprint 为 nil
        let legacy = try XCTUnwrap(QRScanView.parse("shijing://pair?h=192.168.1.20&p=52819&c=123456"))
        XCTAssertEqual(legacy.address, MacAddress(host: "192.168.1.20", port: 52819))
        XCTAssertEqual(legacy.code, "123456")
        XCTAssertNil(legacy.tlsFingerprint)

        // 新版二维码含合法 fp，自动规范化为小写 64 位 hex
        let modern = try XCTUnwrap(QRScanView.parse("shijing://pair?h=192.168.1.20&p=52819&c=654321&fp=\(validUpper)"))
        XCTAssertEqual(modern.tlsFingerprint, validLower)

        // 非法 fp 被忽略（退回 nil），不阻断二维码解析
        let badFP = try XCTUnwrap(QRScanView.parse("shijing://pair?h=192.168.1.20&p=52819&c=654321&fp=not-hex"))
        XCTAssertNil(badFP.tlsFingerprint)

        // MacAddress 根据是否走 HTTPS 切换协议
        let addr = MacAddress(host: "192.168.1.20", port: 52819)
        XCTAssertEqual(addr.baseURL(https: false)?.absoluteString, "http://192.168.1.20:52819")
        XCTAssertEqual(addr.baseURL(https: true)?.absoluteString, "https://192.168.1.20:52819")

        // SavedMac / CurrentMac 兼容旧 JSON（缺少 tlsFingerprint 字段）
        let oldSavedJSON = Data(#"{"id":"00000000-0000-0000-0000-000000000001","name":"旧 Mac","host":"10.0.0.2","port":52819}"#.utf8)
        let decodedSaved = try JSONDecoder().decode(SavedMac.self, from: oldSavedJSON)
        XCTAssertNil(decodedSaved.tlsFingerprint)

        let oldCurrentJSON = Data(#"{"name":"旧 Mac","host":"10.0.0.2","port":52819,"token":"tok"}"#.utf8)
        let decodedCurrent = try JSONDecoder().decode(CurrentMac.self, from: oldCurrentJSON)
        XCTAssertNil(decodedCurrent.tlsFingerprint)
    }

    func testPreviewGestureLogic() {
        // 1. 拖动方向判定：缩放/捏合优先平移；未缩放时横向翻页、常态上滑切层级、常态下滑关闭、信息卡/全屏下滑切层级
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 50, height: 2), zoomed: true, pinching: false, chrome: true, showsInfo: false),
            .pan
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 2, height: 50), zoomed: false, pinching: true, chrome: true, showsInfo: false),
            .pan
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: -30, height: 10), zoomed: false, pinching: false, chrome: true, showsInfo: false),
            .page
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: -30), zoomed: false, pinching: false, chrome: true, showsInfo: false),
            .levels
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: -30), zoomed: false, pinching: false, chrome: true, showsInfo: true),
            .ignore
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: -30), zoomed: false, pinching: false, chrome: false, showsInfo: false),
            .ignore
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: 30), zoomed: false, pinching: false, chrome: true, showsInfo: false),
            .dismiss
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: 30), zoomed: false, pinching: false, chrome: true, showsInfo: true),
            .levels
        )
        XCTAssertEqual(
            PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: 30), zoomed: false, pinching: false, chrome: false, showsInfo: false),
            .levels
        )

        // 2. 上下滑层级状态转移
        let normal = PreviewGestureLogic.LevelState(chrome: true, showsInfo: false)
        let infoOpen = PreviewGestureLogic.LevelState(chrome: true, showsInfo: true)
        let fullscreen = PreviewGestureLogic.LevelState(chrome: false, showsInfo: false)

        // 常态上滑超阈值展开信息卡，未超阈值保持不变
        XCTAssertEqual(PreviewGestureLogic.nextLevelState(current: normal, translationY: -50, predictedEndY: -60), infoOpen)
        XCTAssertEqual(PreviewGestureLogic.nextLevelState(current: normal, translationY: -20, predictedEndY: -130), infoOpen)
        XCTAssertEqual(PreviewGestureLogic.nextLevelState(current: normal, translationY: -20, predictedEndY: -40), normal)

        // 信息卡开着下滑收起信息卡（保持 chrome）；全屏下滑恢复顶底栏
        XCTAssertEqual(PreviewGestureLogic.nextLevelState(current: infoOpen, translationY: 50, predictedEndY: 60), normal)
        XCTAssertEqual(PreviewGestureLogic.nextLevelState(current: fullscreen, translationY: 50, predictedEndY: 60), normal)
        XCTAssertEqual(PreviewGestureLogic.nextLevelState(current: infoOpen, translationY: -80, predictedEndY: -200), infoOpen)

        // 3. 下拉关闭判定（位移或惯性预测）
        XCTAssertFalse(PreviewGestureLogic.shouldDismiss(translationY: 119, predictedEndY: 300))
        XCTAssertTrue(PreviewGestureLogic.shouldDismiss(translationY: 121, predictedEndY: 121))
        XCTAssertTrue(PreviewGestureLogic.shouldDismiss(translationY: 60, predictedEndY: 361))

        // 4. 页面槽位与首尾环形索引
        XCTAssertEqual(PreviewGestureLogic.pageSlots(count: 0, dragX: 0), [])
        XCTAssertEqual(PreviewGestureLogic.pageSlots(count: 1, dragX: -10), [0])
        XCTAssertEqual(PreviewGestureLogic.pageSlots(count: 2, dragX: 0), [0, 1])
        XCTAssertEqual(PreviewGestureLogic.pageSlots(count: 2, dragX: 12), [0, -1])
        XCTAssertEqual(PreviewGestureLogic.pageSlots(count: 5, dragX: 0), [-1, 0, 1])

        XCTAssertEqual(PreviewGestureLogic.wrappedIndex(current: 0, delta: -1, count: 4), 3)
        XCTAssertEqual(PreviewGestureLogic.wrappedIndex(current: 3, delta: 1, count: 4), 0)
        XCTAssertEqual(PreviewGestureLogic.wrappedIndex(current: 1, delta: -5, count: 4), 0)

        // 5. 翻页阈值（单张不翻、窄屏按 20%、宽屏封顶 80pt、支持快速甩动）
        XCTAssertEqual(PreviewGestureLogic.pageStepDelta(wallCount: 1, canvasWidth: 400, translationX: -200, predictedEndX: -400), 0)
        XCTAssertEqual(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 300, translationX: -65, predictedEndX: -70), 1)
        XCTAssertEqual(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 300, translationX: 65, predictedEndX: 70), -1)
        XCTAssertEqual(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 900, translationX: -70, predictedEndX: -100), 0)
        XCTAssertEqual(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 900, translationX: -30, predictedEndX: -260), 1)

        // 6. 双指缩放中心锚点与弹性过冲限幅
        let canvas = CGSize(width: 400, height: 800)
        let centerPinch = PreviewGestureLogic.pinchUpdate(
            baseScale: 1,
            baseOffset: .zero,
            magnification: 2,
            startLocation: CGPoint(x: 200, y: 400),
            canvasSize: canvas
        )
        XCTAssertEqual(centerPinch.scale, 2, accuracy: 0.001)
        XCTAssertEqual(centerPinch.offset.width, 0, accuracy: 0.001)
        XCTAssertEqual(centerPinch.offset.height, 0, accuracy: 0.001)

        // 在右下方 (300, 600) 放大 2×，锚点相对中心为 (+100, +200)，偏移应向左上补 (-100, -200) 保持手指下像素不动
        let cornerPinch = PreviewGestureLogic.pinchUpdate(
            baseScale: 1,
            baseOffset: .zero,
            magnification: 2,
            startLocation: CGPoint(x: 300, y: 600),
            canvasSize: canvas
        )
        XCTAssertEqual(cornerPinch.scale, 2, accuracy: 0.001)
        XCTAssertEqual(cornerPinch.offset.width, -100, accuracy: 0.001)
        XCTAssertEqual(cornerPinch.offset.height, -200, accuracy: 0.001)

        // 下限 0.8×，上限 maxScale * 1.2 = 6.0×
        let minPinch = PreviewGestureLogic.pinchUpdate(baseScale: 1, baseOffset: .zero, magnification: 0.2, startLocation: CGPoint(x: 200, y: 400), canvasSize: canvas)
        XCTAssertEqual(minPinch.scale, 0.8, accuracy: 0.001)
        let maxPinch = PreviewGestureLogic.pinchUpdate(baseScale: 3, baseOffset: .zero, magnification: 4, startLocation: CGPoint(x: 200, y: 400), canvasSize: canvas)
        XCTAssertEqual(maxPinch.scale, PreviewGestureLogic.maxScale * 1.2, accuracy: 0.001)

        // 7. 边界夹紧与缩放归位
        let baseImg = CGSize(width: 400, height: 300)
        // 2× 时图片 800×600，画布 400×800 → 横向最多偏 ±200，纵向不超过画布故夹为 0
        let clamped = PreviewGestureLogic.clampedOffset(CGSize(width: 350, height: -90), baseImageSize: baseImg, scale: 2, canvasSize: canvas)
        XCTAssertEqual(clamped.width, 200, accuracy: 0.001)
        XCTAssertEqual(clamped.height, 0, accuracy: 0.001)

        // 小于 resetZoomThreshold (1.05) 归位 1×
        let reset = PreviewGestureLogic.settleZoom(scale: 1.03, offset: CGSize(width: 50, height: 20), baseImageSize: baseImg, canvasSize: canvas)
        XCTAssertTrue(reset.didReset)
        XCTAssertEqual(reset.scale, 1, accuracy: 0.001)
        XCTAssertEqual(reset.offset, .zero)

        // 超过 maxScale (5.0) 限幅至 5.0 并按 5.0 重新夹紧偏移
        let capped = PreviewGestureLogic.settleZoom(scale: 5.8, offset: CGSize(width: 9999, height: -9999), baseImageSize: baseImg, canvasSize: canvas)
        XCTAssertFalse(capped.didReset)
        XCTAssertEqual(capped.scale, 5, accuracy: 0.001)
        // 5× 时图片 2000×1500，画布 400×800 → mx = 800, my = 350
        XCTAssertEqual(capped.offset.width, 800, accuracy: 0.001)
        XCTAssertEqual(capped.offset.height, -350, accuracy: 0.001)
    }

    func testPrefetchPolicyDeferReason() {
        XCTAssertNil(PrefetchPolicy.autoDeferReason(force: false, lowPower: false, constrainedNetwork: false))
        XCTAssertEqual(PrefetchPolicy.autoDeferReason(force: false, lowPower: true, constrainedNetwork: false), .lowPower)
        XCTAssertEqual(PrefetchPolicy.autoDeferReason(force: false, lowPower: false, constrainedNetwork: true), .lowData)
        // 低电量优先级高于低数据模式
        XCTAssertEqual(PrefetchPolicy.autoDeferReason(force: false, lowPower: true, constrainedNetwork: true), .lowPower)
        // 用户手动点「补齐」（force: true）始终覆盖自动暂缓
        XCTAssertNil(PrefetchPolicy.autoDeferReason(force: true, lowPower: true, constrainedNetwork: true))
        XCTAssertEqual(PrefetchDeferReason.lowPower.statusText, "低电量模式下已暂停自动缓存")
        XCTAssertEqual(PrefetchDeferReason.lowData.statusText, "低数据模式下已暂停自动缓存")
    }
}

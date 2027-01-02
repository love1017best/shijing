import CoreGraphics
import Foundation

// iOS 端核心纯逻辑单元测试驱动（Models.swift / CoreLogic.swift）。
// 由 desktop/ios_logic_test.go 通过 swiftc 编译并执行，覆盖离线队列、图片缓存淘汰、小组件缓存池清理与重连退避。

private struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func expect(_ cond: @autoclosure () -> Bool, _ msg: String, file: StaticString = #file, line: UInt = #line) throws {
    if !cond() {
        throw TestFailure(message: "[\(file):\(line)] \(msg)")
    }
}

private func makeWall(_ name: String, source: String? = nil, sampleOnly: Bool? = nil) -> Wallpaper {
    Wallpaper(name: name, source: source ?? "/Volumes/Media0/\(name)", sampleOnly: sampleOnly)
}

private func testOfflineQueueSingleAndDedup() throws {
    var walls = [makeWall("a.jpg"), makeWall("b.jpg"), makeWall("c.jpg")]
    var queued: [OfflineQueueAction] = []

    let ok1 = OfflineQueueLogic.enqueue(.exclude, wall: walls[1], walls: &walls, queued: &queued, rev: "rev-1")
    try expect(ok1, "首次入队应返回 true")
    try expect(walls.map(\.name) == ["a.jpg", "c.jpg"], "入队后应从壁纸列表移除")
    try expect(queued.count == 1 && queued[0].index == 1 && queued[0].rev == "rev-1", "应记下原下标和批次号")

    // 同文件名同操作去重
    let dup = OfflineQueueLogic.enqueue(.exclude, wall: makeWall("b.jpg"), walls: &walls, queued: &queued, rev: "rev-1")
    try expect(!dup, "重复的 (name, kind) 应被去重")
    try expect(queued.count == 1, "去重后队列长度不变")

    // 同文件名不同操作允许入队
    let diffKind = OfflineQueueLogic.enqueue(.delete, wall: makeWall("b.jpg"), walls: &walls, queued: &queued, rev: "rev-1")
    try expect(diffKind, "同文件名不同操作允许入队")
    try expect(queued.count == 2, "队列应有 2 条")

    // 取消第一条，应放回下标 1
    let firstID = queued[0].id
    let cancelRes = OfflineQueueLogic.cancel(id: firstID, walls: &walls, queued: &queued)
    try expect(cancelRes.removed?.name == "b.jpg" && cancelRes.restored, "取消后应放回原位置")
    try expect(walls.map(\.name) == ["a.jpg", "b.jpg", "c.jpg"], "恢复后的列表顺序应与初始一致")

    // 再次取消同文件名的第二条：b.jpg 已在列表里，不应重复插入
    let secondID = queued[0].id
    let cancelRes2 = OfflineQueueLogic.cancel(id: secondID, walls: &walls, queued: &queued)
    try expect(cancelRes2.removed?.name == "b.jpg" && !cancelRes2.restored, "已在列表中时不应重复插入")
    try expect(walls.map(\.name) == ["a.jpg", "b.jpg", "c.jpg"], "列表不应出现重复项")
}

private func testOfflineQueueBatchAndCancelAll() throws {
    let w0 = makeWall("0.jpg")
    let w1 = makeWall("1.jpg")
    let w2 = makeWall("2.jpg")
    let w3 = makeWall("3.jpg")
    var walls = [w0, w1, w2, w3]
    var queued: [OfflineQueueAction] = []

    // 逆序批量入队，且带重复元素
    let added = OfflineQueueLogic.enqueueBatch(.remove, items: [w3, w1, w1], walls: &walls, queued: &queued, rev: "rev-2")
    try expect(added, "批量入队应返回 true")
    try expect(walls.map(\.name) == ["0.jpg", "2.jpg"], "应批量从列表中移除")
    try expect(queued.count == 2, "批内重复项应去重")
    try expect(queued[0].name == "3.jpg" && queued[0].index == 3, "w3 原下标应为 3")
    try expect(queued[1].name == "1.jpg" && queued[1].index == 1, "w1 原下标应为 1")

    // 全部取消：按原下标从小到大放回，最终顺序仍为 0, 1, 2, 3
    let cancelled = OfflineQueueLogic.cancelAll(walls: &walls, queued: &queued)
    try expect(cancelled == 2 && queued.isEmpty, "应取消 2 条并清空队列")
    try expect(walls.map(\.name) == ["0.jpg", "1.jpg", "2.jpg", "3.jpg"], "全部取消后应恢复完整原顺序")

    // 缺少 wall 快照或越界下标的容错
    var noSnap = OfflineQueueAction(kind: .remove, name: "ghost.jpg", source: nil, wall: nil, index: 99, rev: nil)
    try expect(!OfflineQueueLogic.restore(noSnap, into: &walls), "缺少 wall 快照时 restore 应返回 false")
    noSnap.wall = makeWall("ghost.jpg")
    try expect(OfflineQueueLogic.restore(noSnap, into: &walls), "越界下标应钳位到末尾插入")
    try expect(walls.last?.name == "ghost.jpg", "越界下标应插入到列表末尾")

    // JSON 编解码往返
    let encoded = try JSONEncoder().encode([noSnap])
    let decoded = try JSONDecoder().decode([OfflineQueueAction].self, from: encoded)
    try expect(decoded == [noSnap], "OfflineQueueAction JSON 编解码往返应完全一致")
}

private func testImageCachePruner() throws {
    let prefixes = ImageKind.allCases.map { $0.cachePrefix + "-" }
    let files = [
        "thumb-a.jpg",
        "hero-a.jpg",
        "image2732-a.jpg",
        "original-a.jpg",
        "thumb-old.jpg",
        "image1600-a.jpg", // 旧档位前缀
        "unrelated.tmp",
    ]
    let stale = Set(ImageCachePruner.staleFileNames(in: files, prefixes: prefixes, keepSafeNames: ["a.jpg"]))
    let expected: Set<String> = ["thumb-old.jpg", "image1600-a.jpg", "unrelated.tmp"]
    try expect(stale == expected, "缓存淘汰集合不符：actual=\(stale) expected=\(expected)")
}

private func testWidgetCachePruner() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let recent1 = now.addingTimeInterval(-60)
    let recent2 = now.addingTimeInterval(-120)
    let recent3 = now.addingTimeInterval(-180)
    let expired = now.addingTimeInterval(-(8 * 86400))

    let entries: [WidgetCachePruner.Entry] = [
        // 当前活跃状态文件：即使超过 7 天也不删
        .init(name: "state-active.json", mtime: expired),
        // 非活跃状态文件：超过 7 天在线时删
        .init(name: "state-old.json", mtime: expired),
        // 非活跃但未过期状态文件：保留
        .init(name: "state-recent.json", mtime: recent1),
        // 像素档 400：3 张，keep=2 时淘汰最旧的 c
        .init(name: "img-a-400.jpg", mtime: recent1),
        .init(name: "img-b-400.jpg", mtime: recent2),
        .init(name: "img-c-400.jpg", mtime: recent3),
        // 像素档 800：独立配额，不受 400 档影响
        .init(name: "img-d-800.jpg", mtime: recent1),
        .init(name: "img-e-800.jpg", mtime: recent2),
        // 过期图片：在线时删，离线时保留
        .init(name: "img-exp-800.jpg", mtime: expired),
        // 非法像素档（低于 minPx 或高于 maxPx）：在线离线都删
        .init(name: "img-tiny-100.jpg", mtime: recent1),
        .init(name: "img-legacy-1600.jpg", mtime: recent1),
    ]

    let onlineRemove = Set(WidgetCachePruner.namesToRemove(
        entries: entries,
        keep: 2,
        activeStateName: "state-active.json",
        online: true,
        now: now,
        minPx: 200,
        maxPx: 1200
    ))
    let expectedOnline: Set<String> = [
        "state-old.json",
        "img-c-400.jpg",
        "img-exp-800.jpg",
        "img-tiny-100.jpg",
        "img-legacy-1600.jpg",
    ]
    try expect(onlineRemove == expectedOnline, "在线清理结果不符：actual=\(onlineRemove) expected=\(expectedOnline)")

    let offlineRemove = Set(WidgetCachePruner.namesToRemove(
        entries: entries,
        keep: 2,
        activeStateName: "state-active.json",
        online: false,
        now: now,
        minPx: 200,
        maxPx: 1200
    ))
    // 离线时不删 state-old.json，但 img-exp-800.jpg 因 800 档超出 keep=2 且最旧仍会被配额淘汰
    let expectedOffline: Set<String> = [
        "img-c-400.jpg",
        "img-exp-800.jpg",
        "img-tiny-100.jpg",
        "img-legacy-1600.jpg",
    ]
    try expect(offlineRemove == expectedOffline, "离线清理结果不符：actual=\(offlineRemove) expected=\(expectedOffline)")
}

private func testReconnectBackoffAndModels() throws {
    var d: Double = 1
    var seq: [Double] = []
    for f in 1...6 {
        d = ReconnectBackoff.nextDelay(current: d, failures: f)
        seq.append(d)
    }
    try expect(seq == [2, 4, 8, 15, 15, 15], "低失败次数退避应封顶 15s：\(seq)")
    let d8 = ReconnectBackoff.nextDelay(current: 15, failures: 8)
    let d9 = ReconnectBackoff.nextDelay(current: d8, failures: 9)
    let d10 = ReconnectBackoff.nextDelay(current: d9, failures: 10)
    try expect([d8, d9, d10] == [30, 60, 60], "连续失败 8..13 次应放宽至 60s 封顶：\([d8, d9, d10])")
    let d14 = ReconnectBackoff.nextDelay(current: 60, failures: 14)
    let d15 = ReconnectBackoff.nextDelay(current: d14, failures: 15)
    let d16 = ReconnectBackoff.nextDelay(current: d15, failures: 16)
    try expect([d14, d15, d16] == [120, 240, 300], "连续失败 >= 14 次应放宽至 300s 封顶：\([d14, d15, d16])")
    try expect(ReconnectBackoff.relocateCooldown(failures: 0) == 12, "初始 Bonjour 冷却应为 12s")
    try expect(ReconnectBackoff.relocateCooldown(failures: 3) == 60, "连续失败 3 次起 Bonjour 冷却应为 60s")
    try expect(ReconnectBackoff.relocateCooldown(failures: 8) == 300, "连续失败 8 次起 Bonjour 冷却应为 300s")

    // 相对时间动态刷新调度边界
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    try expect(RelativeTimeScheduleLogic.nextUpdateDate(since: t0, after: t0.addingTimeInterval(10)) == t0.addingTimeInterval(90), "刚刚阶段应在 90s 时刷新")
    try expect(RelativeTimeScheduleLogic.nextUpdateDate(since: t0, after: t0.addingTimeInterval(95)) == t0.addingTimeInterval(120), "分钟阶段应在下一个整分钟刷新")
    try expect(RelativeTimeScheduleLogic.nextUpdateDate(since: t0, after: t0.addingTimeInterval(3700)) == t0.addingTimeInterval(7200), "小时阶段应在下一个整小时刷新")
    try expect(RelativeTimeScheduleLogic.nextUpdateDate(since: t0, after: t0.addingTimeInterval(90000)) == t0.addingTimeInterval(172800), "天阶段应在下一个整天刷新")

    // 小组件能耗策略：分级缓存池、补池刷新间隔与离线退避
    try expect(WidgetEnergyPolicy.poolTarget(intervalSeconds: 60, totalCount: 400) == 400, "1 分钟间隔应追平整批")
    try expect(WidgetEnergyPolicy.poolTarget(intervalSeconds: 60, totalCount: 20) == 20, "小批次不应超过总张数")
    try expect(WidgetEnergyPolicy.poolTarget(intervalSeconds: 900, totalCount: 400) == 96, "15 分钟间隔应封顶 96 张")
    try expect(WidgetEnergyPolicy.poolTarget(intervalSeconds: 3600, totalCount: 400) == 48, "1 小时间隔应封顶 48 张")
    try expect(WidgetEnergyPolicy.fillingRefreshInterval(intervalSeconds: 60) == 900, "短间隔补池应为 15 分钟")
    try expect(WidgetEnergyPolicy.fillingRefreshInterval(intervalSeconds: 900) == 1800, "中间隔补池应为 30 分钟")
    try expect(WidgetEnergyPolicy.fillingRefreshInterval(intervalSeconds: 3600) == nil, "长间隔不应额外压缩刷新间隔")
    try expect(WidgetEnergyPolicy.offlineRetryDelay(failures: 1) == 900, "离线第 1 次应 15 分钟后重试")
    try expect(WidgetEnergyPolicy.offlineRetryDelay(failures: 2) == 1800, "离线第 2 次应 30 分钟后重试")
    try expect(WidgetEnergyPolicy.offlineRetryDelay(failures: 3) == 3600, "离线第 3 次应 60 分钟后重试")
    try expect(WidgetEnergyPolicy.offlineRetryDelay(failures: 5) == 7200, "离线 4 次起应封顶 120 分钟")
    try expect(WidgetEnergyPolicy.shouldRunBonjourRelocate(offlineFailures: 0), "首次离线应尝试 Bonjour")
    try expect(!WidgetEnergyPolicy.shouldRunBonjourRelocate(offlineFailures: 1), "连续离线第 1 次后应跳过 Bonjour")
    try expect(WidgetEnergyPolicy.shouldRunBonjourRelocate(offlineFailures: 4), "每 4 次离线应重新扫描一次 Bonjour")

    // Wallpaper 删除权限与 MacAddress IPv6 拼接
    let normal = makeWall("n.jpg", source: "/Volumes/Media0/n.jpg", sampleOnly: false)
    let sampleOnly = makeWall("s.jpg", source: "/Volumes/Media0/s.jpg", sampleOnly: true)
    let noSrc = Wallpaper(name: "o.jpg", source: nil, sampleOnly: false)
    try expect(normal.canDeleteOriginal, "普通有原图的壁纸允许删原图")
    try expect(!sampleOnly.canDeleteOriginal, "仅采样目录壁纸禁止删原图")
    try expect(!noSrc.canDeleteOriginal, "无原图记录的壁纸禁止删原图")

    let v4 = MacAddress(host: "192.168.1.10", port: 51734)
    let v6 = MacAddress(host: "fe80::1", port: 51734)
    try expect(v4.baseURL?.absoluteString == "http://192.168.1.10:51734", "IPv4 URL 拼接错误")
    try expect(v6.baseURL?.absoluteString == "http://[fe80::1]:51734", "IPv6 URL 应加方括号")
}

private func testSlideshowLogic() throws {
    // 间隔规范化、轮换与标签
    try expect(SlideshowLogic.normalizedInterval(20) == 20, "预设间隔应保持原值")
    try expect(SlideshowLogic.normalizedInterval(999) == 10, "非法间隔应退回默认 10 秒")
    try expect(SlideshowLogic.nextInterval(after: 5) == 10, "5 -> 10")
    try expect(SlideshowLogic.nextInterval(after: 60) == 5, "60 应回到首档 5")
    try expect(SlideshowLogic.nextInterval(after: 7) == 5, "未知间隔应回到首档 5")
    try expect(SlideshowLogic.intervalLabel(5) == "5秒", "5秒标签错误")
    try expect(SlideshowLogic.intervalLabel(60) == "1分", "60秒应显示 1分")
    try expect(SlideshowLogic.intervalLabel(90) == "90秒", "非整分钟应显示秒")

    // 填充方式与翻转
    try expect(SlideshowLogic.shouldFill(fitMode: 0, isLandscape: true), "自动模式横屏应铺满")
    try expect(!SlideshowLogic.shouldFill(fitMode: 0, isLandscape: false), "自动模式竖屏应完整显示")
    try expect(SlideshowLogic.shouldFill(fitMode: 1, isLandscape: false), "fitMode=1 始终铺满")
    try expect(!SlideshowLogic.shouldFill(fitMode: 2, isLandscape: true), "fitMode=2 始终完整显示")
    try expect(SlideshowLogic.toggledFitMode(currentlyFilled: true) == 2, "铺满翻转应为 2")
    try expect(SlideshowLogic.toggledFitMode(currentlyFilled: false) == 1, "完整翻转应为 1")

    // 随机顺序：当前图固定在第 0 位
    let all = ["a.jpg", "b.jpg", "c.jpg", "d.jpg"]
    try expect(SlideshowLogic.buildOrder(all: all, shuffle: false, keeping: "c.jpg").isEmpty, "关闭随机应返回空顺序")
    let shuffled = SlideshowLogic.buildOrder(all: all, shuffle: true, keeping: "c.jpg", shuffler: { $0.reversed() })
    try expect(shuffled.first == "c.jpg", "开启随机应把当前图换到第 0 位：\(shuffled)")
    try expect(Set(shuffled) == Set(all) && shuffled.count == all.count, "随机顺序应保留全部元素")
    try expect(SlideshowLogic.activeList(all: all, shuffle: false, order: shuffled) == all, "顺序模式应返回原列表")
    try expect(SlideshowLogic.activeList(all: all, shuffle: true, order: shuffled) == shuffled, "随机模式应返回洗牌列表")
    try expect(SlideshowLogic.activeList(all: all, shuffle: true, order: []) == all, "随机顺序为空时应退回原列表")

    // 随机播放列表自动过滤已移出壁纸；起点失效与单张/空列表回退候选顺序
    let remaining = ["a.jpg", "c.jpg", "d.jpg"]
    try expect(
        SlideshowLogic.activeList(all: remaining, shuffle: true, order: ["b.jpg", "d.jpg", "a.jpg", "c.jpg"]) == ["d.jpg", "a.jpg", "c.jpg"],
        "随机列表应过滤掉已不在有效集合中的元素"
    )
    try expect(SlideshowLogic.fallbackCandidates(in: remaining, startingAt: "b.jpg") == ["a.jpg", "c.jpg", "d.jpg"], "失效起点回退错误")
    try expect(SlideshowLogic.fallbackCandidates(in: remaining, startingAt: "c.jpg") == ["c.jpg", "d.jpg", "a.jpg"], "有效起点回退错误")
    try expect(SlideshowLogic.fallbackCandidates(in: ["only.jpg"], startingAt: "deleted.jpg") == ["only.jpg"], "单张回退错误")
    try expect(SlideshowLogic.fallbackCandidates(in: [], startingAt: "a.jpg").isEmpty, "空列表回退应为空")

    // 正向与反向步进候选列表（含环形回绕与上限截断）
    let fwd = SlideshowLogic.stepCandidates(in: all, current: "c.jpg", delta: 1)
    try expect(fwd == ["d.jpg", "a.jpg", "b.jpg"], "正向候选不符：\(fwd)")
    let back = SlideshowLogic.stepCandidates(in: all, current: "a.jpg", delta: -1)
    try expect(back == ["d.jpg", "c.jpg", "b.jpg"], "反向候选不符：\(back)")
    let capped = SlideshowLogic.stepCandidates(in: all, current: "a.jpg", delta: 1, maxTries: 2)
    try expect(capped == ["b.jpg", "c.jpg"], "maxTries 截断不符：\(capped)")
    try expect(SlideshowLogic.stepCandidates(in: ["only.jpg"], current: "only.jpg", delta: 1).isEmpty, "单图不应产生步进候选")

    // 下一张预取与文案格式
    try expect(SlideshowLogic.nextName(in: all, after: "d.jpg") == "a.jpg", "末张之后应回绕到首张")
    try expect(SlideshowLogic.nextName(in: all, after: "missing.jpg") == nil, "当前图不在列表时应返回 nil")
    try expect(SlideshowLogic.displayTitle("sunset.4k.jpg") == "sunset.4k", "去扩展名错误")
    try expect(SlideshowLogic.displayTitle(".hidden") == ".hidden", "以点开头的隐藏文件名应保留原名")
    try expect(SlideshowLogic.displayTitle("noext") == "noext", "无扩展名应保留原名")

    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    let date = cal.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 12))!
    try expect(SlideshowLogic.dateText(date, calendar: cal) == "11月28日 周六", "日期格式错误")
}

private func testLocalJSONCodecAndZeroDates() throws {
    struct Box: Codable { var at: Date }
    let sample = Date(timeIntervalSince1970: 1_796_094_000)

    // 新编码必须产出 1970 Unix 秒（>= cutoff）
    let data = try LocalJSONCodec.makeEncoder().encode(Box(at: sample))
    let rawObj = try JSONSerialization.jsonObject(with: data) as? [String: Double]
    let encodedVal = rawObj?["at"] ?? 0
    try expect(abs(encodedVal - 1_796_094_000) < 0.001, "应编码为 1970 Unix 秒，实际 \(encodedVal)")

    // 解码新格式（Unix 秒）
    let decodedNew = try LocalJSONCodec.makeDecoder().decode(Box.self, from: data)
    try expect(abs(decodedNew.at.timeIntervalSince1970 - sample.timeIntervalSince1970) < 0.001, "新 Unix 秒解码偏差")

    // 兼容解码旧格式（Swift 默认 2001 Apple Reference Date）
    let legacyData = try JSONEncoder().encode(Box(at: sample))
    let decodedLegacy = try LocalJSONCodec.makeDecoder().decode(Box.self, from: legacyData)
    try expect(abs(decodedLegacy.at.timeIntervalSince1970 - sample.timeIntervalSince1970) < 0.001, "旧 2001 纪元缓存解码不兼容")

    // RemoteState.nextAuto == 0 应返回 nil（防止显示 1970-01-01）
    let zeroStateJSON = Data(#"{"version":"0.4.40","eyebrow":"","title":"","running":false,"stopping":false,"steps":[],"done":0,"total":0,"fraction":-1,"run_delete":false,"rejected":0,"deleted":0,"delete_failed":0,"unmounted":0,"will_delete":false,"next_auto":0,"wallpapers":0,"dest":"","sample_count":10,"library_dirs":1}"#.utf8)
    let apiDec = JSONDecoder()
    apiDec.keyDecodingStrategy = .convertFromSnakeCase
    let state = try apiDec.decode(RemoteState.self, from: zeroStateJSON)
    try expect(state.nextAutoDate == nil, "next_auto=0 时 nextAutoDate 应为 nil")
}

private func testPreviewGestureLogic() throws {
    // 1. 拖动方向判定：缩放/捏合优先平移；未缩放时横向翻页、常态上滑切层级、常态下滑关闭、信息卡/全屏下滑切层级
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 50, height: 2), zoomed: true, pinching: false, chrome: true, showsInfo: false) == .pan, "缩放态应优先平移")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 2, height: 50), zoomed: false, pinching: true, chrome: true, showsInfo: false) == .pan, "捏合态应优先平移")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: -30, height: 10), zoomed: false, pinching: false, chrome: true, showsInfo: false) == .page, "横向拖动应翻页")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: -30), zoomed: false, pinching: false, chrome: true, showsInfo: false) == .levels, "常态上滑应切换层级")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: -30), zoomed: false, pinching: false, chrome: true, showsInfo: true) == .ignore, "信息卡展开时继续上滑应忽略")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: -30), zoomed: false, pinching: false, chrome: false, showsInfo: false) == .ignore, "全屏时上滑应忽略")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: 30), zoomed: false, pinching: false, chrome: true, showsInfo: false) == .dismiss, "常态下滑应触发关闭")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: 30), zoomed: false, pinching: false, chrome: true, showsInfo: true) == .levels, "信息卡展开时下滑应切换层级")
    try expect(PreviewGestureLogic.decideAxis(translation: CGSize(width: 5, height: 30), zoomed: false, pinching: false, chrome: false, showsInfo: false) == .levels, "全屏下滑应切换层级")

    // 2. 上下滑层级状态转移
    let normal = PreviewGestureLogic.LevelState(chrome: true, showsInfo: false)
    let infoOpen = PreviewGestureLogic.LevelState(chrome: true, showsInfo: true)
    let fullscreen = PreviewGestureLogic.LevelState(chrome: false, showsInfo: false)
    try expect(PreviewGestureLogic.nextLevelState(current: normal, translationY: -50, predictedEndY: -60) == infoOpen, "上滑超阈值应展开信息卡")
    try expect(PreviewGestureLogic.nextLevelState(current: normal, translationY: -20, predictedEndY: -130) == infoOpen, "上滑惯性超阈值应展开信息卡")
    try expect(PreviewGestureLogic.nextLevelState(current: normal, translationY: -20, predictedEndY: -40) == normal, "上滑未超阈值应保持常态")
    try expect(PreviewGestureLogic.nextLevelState(current: infoOpen, translationY: 50, predictedEndY: 60) == normal, "信息卡展开时下滑应收起")
    try expect(PreviewGestureLogic.nextLevelState(current: fullscreen, translationY: 50, predictedEndY: 60) == normal, "全屏下滑应恢复顶底栏")
    try expect(PreviewGestureLogic.nextLevelState(current: infoOpen, translationY: -80, predictedEndY: -200) == infoOpen, "信息卡展开时上滑应保持不变")

    // 3. 下拉关闭判定
    try expect(!PreviewGestureLogic.shouldDismiss(translationY: 119, predictedEndY: 300), "未达关闭阈值不应关闭")
    try expect(PreviewGestureLogic.shouldDismiss(translationY: 121, predictedEndY: 121), "位移达阈值应关闭")
    try expect(PreviewGestureLogic.shouldDismiss(translationY: 60, predictedEndY: 361), "惯性预测达阈值应关闭")

    // 4. 页面槽位与首尾环形索引
    try expect(PreviewGestureLogic.pageSlots(count: 0, dragX: 0) == [], "空列表槽位应为空")
    try expect(PreviewGestureLogic.pageSlots(count: 1, dragX: -10) == [0], "单图槽位应为 [0]")
    try expect(PreviewGestureLogic.pageSlots(count: 2, dragX: 0) == [0, 1], "双图左拖/静止槽位应为 [0, 1]")
    try expect(PreviewGestureLogic.pageSlots(count: 2, dragX: 12) == [0, -1], "双图右拖槽位应为 [0, -1]")
    try expect(PreviewGestureLogic.pageSlots(count: 5, dragX: 0) == [-1, 0, 1], "多图槽位应为 [-1, 0, 1]")
    try expect(PreviewGestureLogic.wrappedIndex(current: 0, delta: -1, count: 4) == 3, "环形向前越界索引错误")
    try expect(PreviewGestureLogic.wrappedIndex(current: 3, delta: 1, count: 4) == 0, "环形向后越界索引错误")
    try expect(PreviewGestureLogic.wrappedIndex(current: 1, delta: -5, count: 4) == 0, "大负步长环形索引错误")

    // 5. 翻页阈值
    try expect(PreviewGestureLogic.pageStepDelta(wallCount: 1, canvasWidth: 400, translationX: -200, predictedEndX: -400) == 0, "单图不应翻页")
    try expect(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 300, translationX: -65, predictedEndX: -70) == 1, "窄屏左拖超 20% 应翻到下一页")
    try expect(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 300, translationX: 65, predictedEndX: 70) == -1, "窄屏右拖超 20% 应翻到上一页")
    try expect(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 900, translationX: -70, predictedEndX: -100) == 0, "宽屏未超 80pt 阈值不应翻页")
    try expect(PreviewGestureLogic.pageStepDelta(wallCount: 3, canvasWidth: 900, translationX: -30, predictedEndX: -260) == 1, "惯性甩动应翻到下一页")

    // 6. 双指缩放中心锚点与弹性过冲限幅
    let canvas = CGSize(width: 400, height: 800)
    let centerPinch = PreviewGestureLogic.pinchUpdate(baseScale: 1, baseOffset: .zero, magnification: 2, startLocation: CGPoint(x: 200, y: 400), canvasSize: canvas)
    try expect(abs(centerPinch.scale - 2) < 0.001 && abs(centerPinch.offset.width) < 0.001 && abs(centerPinch.offset.height) < 0.001, "中心缩放不应产生偏移")
    let cornerPinch = PreviewGestureLogic.pinchUpdate(baseScale: 1, baseOffset: .zero, magnification: 2, startLocation: CGPoint(x: 300, y: 600), canvasSize: canvas)
    try expect(abs(cornerPinch.scale - 2) < 0.001 && abs(cornerPinch.offset.width + 100) < 0.001 && abs(cornerPinch.offset.height + 200) < 0.001, "角落缩放锚点偏移错误")
    let minPinch = PreviewGestureLogic.pinchUpdate(baseScale: 1, baseOffset: .zero, magnification: 0.2, startLocation: CGPoint(x: 200, y: 400), canvasSize: canvas)
    try expect(abs(minPinch.scale - 0.8) < 0.001, "缩放下限应为 0.8")
    let maxPinch = PreviewGestureLogic.pinchUpdate(baseScale: 3, baseOffset: .zero, magnification: 4, startLocation: CGPoint(x: 200, y: 400), canvasSize: canvas)
    try expect(abs(maxPinch.scale - PreviewGestureLogic.maxScale * 1.2) < 0.001, "缩放过冲上限错误")

    // 7. 边界夹紧与缩放归位
    let baseImg = CGSize(width: 400, height: 300)
    let clamped = PreviewGestureLogic.clampedOffset(CGSize(width: 350, height: -90), baseImageSize: baseImg, scale: 2, canvasSize: canvas)
    try expect(abs(clamped.width - 200) < 0.001 && abs(clamped.height) < 0.001, "边界夹紧计算错误")
    let reset = PreviewGestureLogic.settleZoom(scale: 1.03, offset: CGSize(width: 50, height: 20), baseImageSize: baseImg, canvasSize: canvas)
    try expect(reset.didReset && abs(reset.scale - 1) < 0.001 && reset.offset == .zero, "小于归位阈值应重置到 1x")
    let capped = PreviewGestureLogic.settleZoom(scale: 5.8, offset: CGSize(width: 9999, height: -9999), baseImageSize: baseImg, canvasSize: canvas)
    try expect(!capped.didReset && abs(capped.scale - 5) < 0.001 && abs(capped.offset.width - 800) < 0.001 && abs(capped.offset.height + 350) < 0.001, "缩放归位限幅与边界夹紧错误：\(capped)")
}

private func testPrefetchPolicy() throws {
    try expect(PrefetchPolicy.autoDeferReason(force: false, lowPower: false, constrainedNetwork: false) == nil, "正常状态不应暂缓")
    try expect(PrefetchPolicy.autoDeferReason(force: false, lowPower: true, constrainedNetwork: false) == .lowPower, "低电量应暂缓为 .lowPower")
    try expect(PrefetchPolicy.autoDeferReason(force: false, lowPower: false, constrainedNetwork: false, highThermal: true) == .thermal, "高热应暂缓为 .thermal")
    try expect(PrefetchPolicy.autoDeferReason(force: false, lowPower: false, constrainedNetwork: true) == .lowData, "低数据应暂缓为 .lowData")
    try expect(PrefetchPolicy.autoDeferReason(force: false, lowPower: true, constrainedNetwork: true, highThermal: true) == .lowPower, "低电量应优先于高热与低数据")
    try expect(PrefetchPolicy.autoDeferReason(force: false, lowPower: false, constrainedNetwork: true, highThermal: true) == .thermal, "高热应优先于低数据")
    try expect(PrefetchPolicy.autoDeferReason(force: true, lowPower: true, constrainedNetwork: true, highThermal: true) == nil, "手动 force 应覆盖自动暂缓")
    try expect(PrefetchDeferReason.lowPower.statusText == "低电量模式下已暂停自动缓存", "低电量提示文案错误")
    try expect(PrefetchDeferReason.thermal.statusText == "设备温度较高，已暂停自动缓存", "高热提示文案错误")
    try expect(PrefetchDeferReason.lowData.statusText == "低数据模式下已暂停自动缓存", "低数据提示文案错误")
}

private func testLastRunMetricsLogic() throws {
    // 1. 重合率格式（与桌面端 overlapPercent 保持一致）
    try expect(LastRunMetricsLogic.overlapPercentText(fresh: 0, repeated: 0) == "0%", "零总数重合率应为 0%")
    try expect(LastRunMetricsLogic.overlapPercentText(fresh: 300, repeated: 0) == "0%", "无重复重合率应为 0%")
    try expect(LastRunMetricsLogic.overlapPercentText(fresh: 299, repeated: 1) == "<1%", "不足 1% 应显示 <1%")
    try expect(LastRunMetricsLogic.overlapPercentText(fresh: 288, repeated: 12) == "4%", "4% 重合率计算错误")
    try expect(LastRunMetricsLogic.overlapPercentText(fresh: 0, repeated: 50) == "100%", "全部重复应为 100%")

    // 2. 分段条宽度占比与极小段保底
    let allFresh = LastRunMetricsLogic.barFractions(fresh: 300, repeated: 0)
    try expect(allFresh.fresh == 1 && allFresh.repeated == 0, "全量新图占比应为 1/0")
    let allRep = LastRunMetricsLogic.barFractions(fresh: 0, repeated: 20)
    try expect(allRep.fresh == 0 && allRep.repeated == 1, "全量重复占比应为 0/1")
    let tinyRep = LastRunMetricsLogic.barFractions(fresh: 399, repeated: 1, minVisibleFraction: 0.05)
    try expect(abs(tinyRep.repeated - 0.05) < 0.0001 && abs(tinyRep.fresh - 0.95) < 0.0001, "极小重复段未保底最小宽度")
    let tinyFresh = LastRunMetricsLogic.barFractions(fresh: 1, repeated: 399, minVisibleFraction: 0.05)
    try expect(abs(tinyFresh.fresh - 0.05) < 0.0001 && abs(tinyFresh.repeated - 0.95) < 0.0001, "极小新换段未保底最小宽度")
    let normal = LastRunMetricsLogic.barFractions(fresh: 240, repeated: 60, minVisibleFraction: 0.05)
    try expect(abs(normal.fresh - 0.8) < 0.0001 && abs(normal.repeated - 0.2) < 0.0001, "常规占比计算错误")

    // 3. 目录覆盖率与越界夹紧
    try expect(LastRunMetricsLogic.folderCoverageRatio(covered: 0, total: 0) == 0, "零目录覆盖率应为 0")
    try expect(abs(LastRunMetricsLogic.folderCoverageRatio(covered: 300, total: 415) - 300.0 / 415.0) < 0.0001, "目录覆盖率偏差")
    try expect(LastRunMetricsLogic.folderCoverageRatio(covered: 500, total: 415) == 1, "目录覆盖率超过 1 应夹紧")
    try expect(LastRunMetricsLogic.folderCoveragePercentText(covered: 300, total: 415) == "72%", "目录覆盖百分比文字错误")

    // 4. 时长格式
    try expect(LastRunMetricsLogic.elapsedText(0) == "0 秒", "0 秒格式错误")
    try expect(LastRunMetricsLogic.elapsedText(45.4) == "45 秒", "秒级格式错误")
    try expect(LastRunMetricsLogic.elapsedText(73) == "1 分 13 秒", "分秒格式错误")
    try expect(LastRunMetricsLogic.elapsedText(120) == "2 分钟", "整分格式错误")
    try expect(LastRunMetricsLogic.elapsedText(3900) == "1 小时 5 分", "小时格式错误")
}

private func testImageDecodeCapLogic() throws {
    // 无效/零屏幕尺寸兜底为档位默认值
    try expect(ImageDecodeCapLogic.maxPixel(for: .thumb, screenPixelSize: .zero) == 360, "零尺寸 thumb 应保持 360")
    try expect(ImageDecodeCapLogic.maxPixel(for: .hero, screenPixelSize: .zero) == 1600, "零尺寸 hero 应退回 1600")
    try expect(ImageDecodeCapLogic.maxPixel(for: .image, screenPixelSize: .zero) == 2732, "零尺寸 image 应退回 2732")
    try expect(ImageDecodeCapLogic.maxPixel(for: .original, screenPixelSize: CGSize(width: 1371, height: 2034)) == nil, "original 不应裁顶")

    // iPhone SE (750x1334)：image 裁到 1334，hero 保底 1000
    let se = CGSize(width: 750, height: 1334)
    try expect(ImageDecodeCapLogic.maxPixel(for: .image, screenPixelSize: se) == 1334, "iPhone SE 大图裁顶错误")
    try expect(ImageDecodeCapLogic.maxPixel(for: .hero, screenPixelSize: se) == 1000, "iPhone SE 横幅应保底 1000")

    // iPhone Duo 外屏 (1371x2034)：image 裁到 2034，hero 封顶 1600
    let duoOuter = CGSize(width: 1371, height: 2034)
    try expect(ImageDecodeCapLogic.maxPixel(for: .image, screenPixelSize: duoOuter) == 2034, "Duo 外屏大图应裁到 2034")
    try expect(ImageDecodeCapLogic.maxPixel(for: .hero, screenPixelSize: duoOuter) == 1600, "Duo 外屏横幅应封顶 1600")

    // iPhone Duo 内屏展开 (2853x2007)：image 封顶 2732
    let duoInner = CGSize(width: 2853, height: 2007)
    try expect(ImageDecodeCapLogic.maxPixel(for: .image, screenPixelSize: duoInner) == 2732, "Duo 内屏大图应封顶 2732")

    // 极小分屏窗口保底 minImagePixelCap (1280)
    let tiny = CGSize(width: 600, height: 800)
    try expect(ImageDecodeCapLogic.maxPixel(for: .image, screenPixelSize: tiny) == 1280, "小窗口大图应保底 1280")
    try expect(ImageDecodeCapLogic.maxPixel(for: .thumb, screenPixelSize: tiny) == 360, "thumb 始终保持 360")

    // 预览目标清晰度与升级判定（折叠屏展开 + 双指放大升级；合回外屏或缩放归位保留高清图不重复解码）
    try expect(ImageDecodeCapLogic.previewMaxPixel(screenPixelSize: duoOuter, wantsFullDetail: false) == 2034, "外屏常态预览应为 2034")
    try expect(ImageDecodeCapLogic.previewMaxPixel(screenPixelSize: duoOuter, wantsFullDetail: true) == 2732, "外屏双指放大应升级到 2732")
    try expect(ImageDecodeCapLogic.previewMaxPixel(screenPixelSize: duoInner, wantsFullDetail: false) == 2732, "内屏展开预览应为 2732")
    try expect(ImageDecodeCapLogic.needsUpgrade(loadedCap: 0, targetCap: 2034), "未加载时应触发加载")
    try expect(ImageDecodeCapLogic.needsUpgrade(loadedCap: 2034, targetCap: 2732), "外屏展开到内屏或双指放大应触发清晰度升级")
    try expect(!ImageDecodeCapLogic.needsUpgrade(loadedCap: 2732, targetCap: 2732), "相同清晰度不应重复解码")
    try expect(!ImageDecodeCapLogic.needsUpgrade(loadedCap: 2732, targetCap: 2034), "内屏合回外屏或缩放归位不应降级重解")
    try expect(!ImageDecodeCapLogic.needsUpgrade(loadedCap: 0, targetCap: 0), "无效目标上限不应触发升级")
}

private func testWallGridLayoutLogic() throws {
    // 零宽度 / 极窄窗口保底 2 列
    try expect(WallGridLayoutLogic.columns(width: 0) == 2, "零宽度应保底 2 列")
    try expect(WallGridLayoutLogic.columns(width: 280) == 2, "280pt 窄屏应为 2 列")

    // iPhone Duo 外屏竖屏（真机 313pt / 模拟器 322pt）与普通 iPhone 竖屏（315-370pt）稳定 3 列
    try expect(WallGridLayoutLogic.columns(width: 313) == 3, "Duo 外屏竖屏真机 313pt 应显示 3 列")
    try expect(WallGridLayoutLogic.columns(width: 322) == 3, "Duo 外屏竖屏模拟器 322pt 应显示 3 列")
    try expect(WallGridLayoutLogic.columns(width: 333) == 3, "普通 iPhone 竖屏 333pt 应显示 3 列")
    try expect(WallGridLayoutLogic.columns(width: 370) == 3, "大屏 iPhone 竖屏 370pt 应保持 3 列")

    // 宽屏 / 横屏按可用宽度扩展列数
    try expect(WallGridLayoutLogic.columns(width: 450) == 4, "450pt 应显示 4 列")
    try expect(WallGridLayoutLogic.columns(width: 534) == 5, "Duo 外屏横屏 534pt 应显示 5 列")

    // 「全部壁纸」页自定义 minThumb = 120
    try expect(WallGridLayoutLogic.columns(width: 350, minThumb: 120) == 2, "全部壁纸页 350pt 应为 2 列")
    try expect(WallGridLayoutLogic.columns(width: 400, minThumb: 120) == 3, "全部壁纸页 400pt 应为 3 列")
}

private func testHighResCacheMode() throws {
    try expect(HighResCacheMode(originalsEnabled: true) == .original, "originalsEnabled=true 应映射为 .original")
    try expect(HighResCacheMode(originalsEnabled: false) == .preview, "originalsEnabled=false 应映射为 .preview")
    try expect(HighResCacheMode.original.imageKind == .original, "原图模式对应 .original")
    try expect(HighResCacheMode.original.exclusiveOtherKind == .image, "原图模式互斥档位应为 .image")
    try expect(HighResCacheMode.preview.imageKind == .image, "预览模式对应 .image")
    try expect(HighResCacheMode.preview.exclusiveOtherKind == .original, "预览模式互斥档位应为 .original")

    // 原图模式下前台按需加载 .image 仅进内存、不写盘，避免与后台原图重复
    try expect(!HighResCacheMode.original.shouldPersistOnDemand(.image), "原图模式不应将前台 .image 写盘")
    try expect(HighResCacheMode.original.shouldPersistOnDemand(.thumb), "原图模式应照常持久化缩略图")
    try expect(HighResCacheMode.original.shouldPersistOnDemand(.hero), "原图模式应照常持久化横幅")
    try expect(HighResCacheMode.preview.shouldPersistOnDemand(.image), "预览模式应将前台 .image 写盘")

    // 读盘优先级：.image 始终优先原图；缩略图/横幅离线回退原图
    try expect(HighResCacheMode.diskLookupOrder(for: .image, offline: false) == [.original, .image], "在线看大图应优先读原图")
    try expect(HighResCacheMode.diskLookupOrder(for: .image, offline: true) == [.original, .image], "离线看大图应优先读原图")
    try expect(HighResCacheMode.diskLookupOrder(for: .thumb, offline: false) == [.thumb], "在线缩略图只读本档")
    try expect(HighResCacheMode.diskLookupOrder(for: .thumb, offline: true) == [.thumb, .original], "离线缩略图应回退原图")
    try expect(HighResCacheMode.diskLookupOrder(for: .hero, offline: true) == [.hero, .original], "离线横幅应回退原图")
}

private func testForegroundRecoveryLogic() throws {
    // 1. 只要进过后台，即使 paused == false 且 connection 仍停留在 .live，回前台也必须重建连接
    try expect(
        ForegroundRecoveryLogic.shouldReconnect(
            didEnterBackground: true,
            inactiveDuration: 0.5,
            sessionPaused: false,
            isLive: true
        ),
        "进过后台后回前台必须重建连接"
    )
    // 2. 短暂下拉控制中心/通知中心（未进后台、停留 < 5 秒、未暂停且仍在线）保持原流不断开
    try expect(
        !ForegroundRecoveryLogic.shouldReconnect(
            didEnterBackground: false,
            inactiveDuration: 2.0,
            sessionPaused: false,
            isLive: true
        ),
        "短时 .inactive 返回且流健康时不应打断 SSE"
    )
    try expect(
        !ForegroundRecoveryLogic.shouldReconnect(
            didEnterBackground: false,
            inactiveDuration: nil,
            sessionPaused: false,
            isLive: true
        ),
        "无后台/无超时且流健康时不应打断 SSE"
    )
    // 3. 在 .inactive 停留达到或超过阈值（锁屏 / 切换器停留较久），回前台应重建连接
    try expect(
        ForegroundRecoveryLogic.shouldReconnect(
            didEnterBackground: false,
            inactiveDuration: ForegroundRecoveryLogic.inactiveReconnectThreshold,
            sessionPaused: false,
            isLive: true
        ),
        ".inactive 停留达到阈值应重建连接"
    )
    // 4. 已暂停或当前非在线态必须重连
    try expect(
        ForegroundRecoveryLogic.shouldReconnect(
            didEnterBackground: false,
            inactiveDuration: 0.1,
            sessionPaused: true,
            isLive: true
        ),
        "已暂停的会话回前台必须重连"
    )
    try expect(
        ForegroundRecoveryLogic.shouldReconnect(
            didEnterBackground: false,
            inactiveDuration: 0.1,
            sessionPaused: false,
            isLive: false
        ),
        "非在线态回前台必须重连"
    )
}

private func testDeletionDaySummaryLogic() throws {
    try expect(
        DeletionDaySummaryLogic.countText(filter: 2, manual: 1) == "3 张（筛选 2、手动 1）",
        "两类都有时应显示总数与分类明细"
    )
    try expect(
        DeletionDaySummaryLogic.countText(filter: 5, manual: 0) == "筛选 5 张",
        "仅有筛选删除时应显示筛选张数"
    )
    try expect(
        DeletionDaySummaryLogic.countText(filter: 0, manual: 3) == "手动 3 张",
        "仅有手动删除时应显示手动张数"
    )
    try expect(
        DeletionDaySummaryLogic.countText(filter: 0, manual: 0) == "0 张",
        "两类均为 0 时应显示 0 张"
    )
    try expect(
        DeletionDaySummaryLogic.countText(filter: -1, manual: 2) == "手动 2 张",
        "负数输入应按 0 处理"
    )

    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12))!
    let sameYear = cal.date(from: DateComponents(year: 2026, month: 5, day: 3, hour: 9))!
    let lastYear = cal.date(from: DateComponents(year: 2025, month: 12, day: 1, hour: 9))!
    try expect(
        DeletionDaySummaryLogic.dayHeading(for: sameYear, now: now, calendar: cal) == "5月3日 周日",
        "当年日期标题应与桌面端一致为「5月3日 周日」"
    )
    try expect(
        DeletionDaySummaryLogic.dayHeading(for: lastYear, now: now, calendar: cal) == "2025年12月1日 周一",
        "跨年日期标题应与桌面端一致为「2025年12月1日 周一」"
    )
}

private func testLogFilterAndResolutionInputLogic() throws {
    let sample = [
        "========================================",
        "▶ 2026-11-09 18:58:24 开始运行",
        "📂 处理文件夹: set0",
        "复制: a.jpg ➡️ b.jpg",
        "⚠️ 跳过无权限目录",
        "[set0] 🗑️ 待删除: x.jpg  (竖屏 1080×1920)",
        "[set0] 🔥 已删除: y.jpg  (分辨率不足)",
        "❌ 失败: 写入失败",
        "⏹️ 已停止",
        "✅ 全部完成",
    ]

    let allBuilt = LogFilterLogic.buildRows(from: sample, problemsOnly: false)
    try expect(allBuilt.rows.count == sample.count, "全部模式应保留所有日志行")
    try expect(allBuilt.problemCount == 5, "警告、待删除、已删除、失败、停止共 5 条问题行")

    let probBuilt = LogFilterLogic.buildRows(from: sample, problemsOnly: true)
    try expect(probBuilt.problemCount == 5, "只看问题模式下问题计数应保持一致")
    try expect(probBuilt.rows.count == 6, "只看问题模式应保留 1 条运行头 + 5 条问题行")
    try expect(probBuilt.rows[0].kind == .runHeader, "只看问题模式应保留开始运行头")
    try expect(!LogFilterLogic.isDeletedLine("[set0] 🗑️ 待删除: x.jpg"), "待删除行不是已删除")
    try expect(LogFilterLogic.isDeletedLine("[set0] 🔥 已删除: y.jpg"), "已删除行应判定为已删除")
    try expect(LogFilterLogic.classify("归档失败: 目录只读") == .error, "归档失败应归为错误行")

    try expect(ResolutionInputLogic.parse("2560") == 2560, "非整百精确像素应正常解析")
    try expect(ResolutionInputLogic.parse("1") == 1, "下限 1 像素应允许")
    try expect(ResolutionInputLogic.parse("120000") == 99_999, "超过上限应钳位到 99999")
    try expect(ResolutionInputLogic.parse("0") == nil, "0 像素应视为非法")
    try expect(ResolutionInputLogic.parse("-100") == nil, "负数像素应视为非法")
    try expect(ResolutionInputLogic.parse("") == nil, "空字符串应视为非法")
    try expect(ResolutionInputLogic.parse("abc") == nil, "非数字应视为非法")
    try expect(ResolutionInputLogic.step(50, delta: -100) == 1, "向下步进应钳位到 1")
    try expect(ResolutionInputLogic.step(99_950, delta: 100) == 99_999, "向上步进应钳位到 99999")
}

@main
struct IOSLogicTestMain {
    static func main() {
        do {
            try testOfflineQueueSingleAndDedup()
            try testOfflineQueueBatchAndCancelAll()
            try testImageCachePruner()
            try testWidgetCachePruner()
            try testReconnectBackoffAndModels()
            try testSlideshowLogic()
            try testLocalJSONCodecAndZeroDates()
            try testPreviewGestureLogic()
            try testPrefetchPolicy()
            try testLastRunMetricsLogic()
            try testImageDecodeCapLogic()
            try testWallGridLayoutLogic()
            try testHighResCacheMode()
            try testForegroundRecoveryLogic()
            try testDeletionDaySummaryLogic()
            try testLogFilterAndResolutionInputLogic()
            print("PASS: all iOS core logic tests passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}

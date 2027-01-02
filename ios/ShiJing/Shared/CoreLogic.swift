import CoreGraphics
import Foundation

/// 移动端本地持久化的 JSON 编解码器：统一将 `Date` 编码为 1970 Unix 秒（与服务端接口字段保持一致），
/// 解码时兼容旧版 `JSONEncoder` 默认写入的 2001 Apple Reference Date（小于 cutoff 的视为 2001 纪元秒）。
enum LocalJSONCodec {
    /// 2017-07-14 的 Unix 秒；大于 2001 纪元在 2048 年前的数值，可无歧义区分新旧本地缓存文件。
    static let unixEpochCutoff: Double = 1_500_000_000

    static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(Double.self)
            if raw >= unixEpochCutoff {
                return Date(timeIntervalSince1970: raw)
            }
            return Date(timeIntervalSinceReferenceDate: raw)
        }
        return d
    }
}

/// 离线时记下的一条壁纸整理操作：「移出」「不再选」连上后自动补上；
/// 「删除原图」不可撤销，连上后仍需用户在界面上确认。
struct OfflineQueueAction: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case remove, exclude, delete }
    var id = UUID()
    var kind: Kind
    var name: String
    var source: String?
    var at = Date()
    var wall: Wallpaper?
    var index: Int?
    /// 记下时属于哪一批（缩略图 / 大图预览按这个 rev 找缓存；旧队列没有，退回当前批次）
    var rev: String?
}

/// 离线操作队列的纯状态演进逻辑（去重、批量合并、撤销放回原位）。
enum OfflineQueueLogic {
    /// 单条入队：同文件名同操作去重；未重复时记下原下标并从 `walls` 中移除。返回是否实际入队。
    @discardableResult
    static func enqueue(
        _ kind: OfflineQueueAction.Kind,
        wall: Wallpaper,
        walls: inout [Wallpaper],
        queued: inout [OfflineQueueAction],
        rev: String?
    ) -> Bool {
        guard !queued.contains(where: { $0.name == wall.name && $0.kind == kind }) else { return false }
        let index = walls.firstIndex { $0.name == wall.name }
        queued.append(OfflineQueueAction(
            kind: kind,
            name: wall.name,
            source: wall.source,
            wall: wall,
            index: index,
            rev: rev
        ))
        walls.removeAll { $0.name == wall.name }
        return true
    }

    /// 批量入队：一次性计算原下标、按 `(name, kind)` 去重并从 `walls` 移除。返回是否有新条目加入。
    @discardableResult
    static func enqueueBatch(
        _ kind: OfflineQueueAction.Kind,
        items: [Wallpaper],
        walls: inout [Wallpaper],
        queued: inout [OfflineQueueAction],
        rev: String?
    ) -> Bool {
        guard !items.isEmpty else { return false }
        var existing = Set(queued.filter { $0.kind == kind }.map(\.name))
        let indexByName = Dictionary(
            walls.enumerated().map { ($0.element.name, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        var removed = Set<String>()
        var added = false
        for w in items {
            removed.insert(w.name)
            guard existing.insert(w.name).inserted else { continue }
            queued.append(OfflineQueueAction(
                kind: kind,
                name: w.name,
                source: w.source,
                wall: w,
                index: indexByName[w.name],
                rev: rev
            ))
            added = true
        }
        walls.removeAll { removed.contains($0.name) }
        return added
    }

    /// 把单条离线操作对应的壁纸放回原下标位置（若已在列表中或缺少快照则返回 false）。
    @discardableResult
    static func restore(_ action: OfflineQueueAction, into walls: inout [Wallpaper]) -> Bool {
        guard let w = action.wall, !walls.contains(where: { $0.name == w.name }) else { return false }
        walls.insert(w, at: min(max(action.index ?? walls.count, 0), walls.count))
        return true
    }

    /// 取消单条离线操作并尝试放回列表。返回 `(removed, restored)`。
    static func cancel(
        id: OfflineQueueAction.ID,
        walls: inout [Wallpaper],
        queued: inout [OfflineQueueAction]
    ) -> (removed: OfflineQueueAction?, restored: Bool) {
        guard let idx = queued.firstIndex(where: { $0.id == id }) else { return (nil, false) }
        let act = queued.remove(at: idx)
        let restored = restore(act, into: &walls)
        return (act, restored)
    }

    /// 全部取消：按原下标从小到大放回列表，保证后续元素下标对齐。返回取消条数。
    @discardableResult
    static func cancelAll(
        walls: inout [Wallpaper],
        queued: inout [OfflineQueueAction]
    ) -> Int {
        guard !queued.isEmpty else { return 0 }
        let list = queued
        queued = []
        for a in list.sorted(by: { ($0.index ?? 0) < ($1.index ?? 0) }) {
            restore(a, into: &walls)
        }
        return list.count
    }
}

/// 离线图片缓存淘汰判断：找出不属于当前批次的旧缓存文件名。
enum ImageCachePruner {
    /// 从目录现有文件名列表 `fileNames` 中筛出需要删除的文件名。
    /// `prefixes` 为各档缓存前缀（如 `["thumb-", "image-", "orig-"]`），`keepSafeNames` 为本批已安全转义的文件名集合。
    static func staleFileNames(
        in fileNames: [String],
        prefixes: [String],
        keepSafeNames: Set<String>
    ) -> [String] {
        fileNames.filter { file in
            if let prefix = prefixes.first(where: { file.hasPrefix($0) }),
               keepSafeNames.contains(String(file.dropFirst(prefix.count))) {
                return false
            }
            return true
        }
    }
}

/// 小组件缓存池清理规则：按像素档位独立配额、过期时间与非法档位计算待删除文件。
enum WidgetCachePruner {
    struct Entry: Equatable {
        let name: String
        let mtime: Date
    }

    /// 返回应当删除的文件名集合（不含目录路径）。
    static func namesToRemove(
        entries: [Entry],
        keep: Int,
        activeStateName: String?,
        online: Bool,
        now: Date,
        minPx: Int,
        maxPx: Int,
        maxAge: TimeInterval = 7 * 86400
    ) -> [String] {
        var remove: [String] = []
        var byPx: [Int: [Entry]] = [:]
        for e in entries {
            let name = e.name
            if name.hasPrefix("state-"), name.hasSuffix(".json") {
                if online, name != activeStateName, now.timeIntervalSince(e.mtime) > maxAge {
                    remove.append(name)
                }
                continue
            }
            guard name.hasPrefix("img-") else { continue }
            let stem = (name as NSString).deletingPathExtension
            let px = Int(stem.split(separator: "-").last ?? "") ?? 0
            if px < minPx || px > maxPx {
                remove.append(name)
                continue
            }
            if online, now.timeIntervalSince(e.mtime) > maxAge {
                remove.append(name)
                continue
            }
            byPx[px, default: []].append(e)
        }
        let quota = max(0, keep)
        for group in byPx.values {
            for e in group.sorted(by: { $0.mtime > $1.mtime }).dropFirst(quota) {
                remove.append(e.name)
            }
        }
        return remove
    }
}

/// SSE 断线重连与 Bonjour 重定位退避算法。
enum ReconnectBackoff {
    /// 前几次 15 秒内快速重试；连续失败 8 次起放宽到 60 秒；14 次起放宽到 300 秒（5 分钟）以降低离线驻留耗电。
    static func nextDelay(current: Double, failures: Int) -> Double {
        let cap: Double
        if failures >= 14 {
            cap = 300
        } else if failures >= 8 {
            cap = 60
        } else {
            cap = 15
        }
        return min(current * 2, cap)
    }

    /// Bonjour 局域网重定位冷却时间：刚断线时 12 秒快速探测，持续离线后逐步拉长到 60 秒与 300 秒。
    static func relocateCooldown(failures: Int) -> TimeInterval {
        if failures >= 8 { return 300 }
        if failures >= 3 { return 60 }
        return 12
    }
}

/// App 回到前台时判断是否需要重建连接（重置 URLSession 连接池与刷新网络状态）：
/// iOS 后台恢复的 scenePhase 轨迹恒为 `.background -> .inactive -> .active`，进入 `.active` 时 `oldPhase` 总是 `.inactive`，
/// 不能靠 `oldPhase == .background` 判断，而应显式记录是否进过后台及 `.inactive` 停留时长。
enum ForegroundRecoveryLogic {
    /// 停留在 `.inactive`（如锁屏或多任务切换器停留较久）达到该秒数后，回前台也视为需要重建连接。
    static let inactiveReconnectThreshold: TimeInterval = 5

    static func shouldReconnect(
        didEnterBackground: Bool,
        inactiveDuration: TimeInterval?,
        sessionPaused: Bool,
        isLive: Bool
    ) -> Bool {
        if didEnterBackground || sessionPaused || !isLive {
            return true
        }
        if let inactiveDuration, inactiveDuration >= inactiveReconnectThreshold {
            return true
        }
        return false
    }
}

/// 离线同步相对时间（「刚刚 / N 分钟前 / N 小时前 / N 天前」）的动态刷新调度计算，
/// 与 `DashboardView.ago(_:now:)` 分段阈值严格对齐，只在文案真正变化的时刻触发一次视图刷新。
enum RelativeTimeScheduleLogic {
    static func nextUpdateDate(since at: Date, after current: Date) -> Date {
        let elapsed = max(0, current.timeIntervalSince(at))
        if elapsed < 90 {
            return at.addingTimeInterval(90)
        }
        if elapsed < 3600 {
            let nextMinute = floor(elapsed / 60) + 1
            return at.addingTimeInterval(nextMinute * 60)
        }
        if elapsed < 86400 {
            let nextHour = floor(elapsed / 3600) + 1
            return at.addingTimeInterval(nextHour * 3600)
        }
        let nextDay = floor(elapsed / 86400) + 1
        return at.addingTimeInterval(nextDay * 86400)
    }
}

/// 小组件能耗与缓存池策略：按换图间隔分级控制缓存池深度与补池唤醒频次，并在离线时指数退避。
enum WidgetEnergyPolicy {
    /// 目标缓存池张数：
    /// - 1 分钟 / 5 分钟短间隔：追平整批（离线可完整轮播）；
    /// - 15 分钟 / 30 分钟中间隔：最多 96 张（覆盖 24 小时以上不重样）；
    /// - 1 小时及以上长间隔：最多 48 张（避免后台为低频轮播连续几十次唤醒补满整批）。
    static func poolTarget(intervalSeconds: Int, totalCount: Int, minTarget: Int = 48) -> Int {
        guard totalCount > 0 else { return 0 }
        let cap: Int
        if intervalSeconds <= 300 {
            cap = max(minTarget, totalCount)
        } else if intervalSeconds <= 1800 {
            cap = max(minTarget, 96)
        } else {
            cap = minTarget
        }
        return min(totalCount, cap)
    }

    /// 缓存池未满时是否缩短刷新周期进行后台补池；长间隔返回 nil（随正常时间线节奏自然补图）。
    static func fillingRefreshInterval(intervalSeconds: Int) -> TimeInterval? {
        if intervalSeconds <= 300 { return 15 * 60 }
        if intervalSeconds <= 1800 { return 30 * 60 }
        return nil
    }

    /// 连续离线失败时的下一次重试退避：15 分 → 30 分 → 60 分 → 120 分封顶。
    static func offlineRetryDelay(failures: Int) -> TimeInterval {
        switch max(1, failures) {
        case 1: return 15 * 60
        case 2: return 30 * 60
        case 3: return 60 * 60
        default: return 120 * 60
        }
    }

    /// 连续离线时降低 Bonjour 重定位扫描频次：首次离线立即扫，之后每 4 次重试扫一次。
    static func shouldRunBonjourRelocate(offlineFailures: Int) -> Bool {
        offlineFailures <= 0 || offlineFailures % 4 == 0
    }
}

/// 幻灯片模式的纯业务规则（切图顺序、循环步进候选、间隔轮换、填充方式与文案格式），
/// 独立于 SwiftUI 视图层，供 `SlideshowView` 与单元测试复用。
enum SlideshowLogic {
    static let intervals = [5, 10, 20, 30, 60]
    static let defaultInterval = 10

    /// 规范化切图间隔：不在预设列表时退回默认值 10 秒。
    static func normalizedInterval(_ sec: Int) -> Int {
        intervals.contains(sec) ? sec : defaultInterval
    }

    /// 按预设挡位循环切到下一个间隔；当前值不在列表里时回到第一档。
    static func nextInterval(after sec: Int) -> Int {
        guard let idx = intervals.firstIndex(of: sec) else { return intervals[0] }
        return intervals[(idx + 1) % intervals.count]
    }

    /// 间隔按钮的简短文案（如「10秒」「1分」）。
    static func intervalLabel(_ sec: Int) -> String {
        if sec >= 60 && sec % 60 == 0 { return "\(sec / 60)分" }
        return "\(sec)秒"
    }

    /// 填充方式判定：0 = 自动（横屏铺满、竖屏完整），1 = 始终铺满，2 = 始终完整。
    static func shouldFill(fitMode: Int, isLandscape: Bool) -> Bool {
        switch fitMode {
        case 1: return true
        case 2: return false
        default: return isLandscape
        }
    }

    /// 双击或点切换按钮时在「铺满(1)」与「完整(2)」之间翻转。
    static func toggledFitMode(currentlyFilled: Bool) -> Int {
        currentlyFilled ? 2 : 1
    }

    /// 生成随机播放顺序：关闭随机时返回空；开启时洗牌并把 `keeping` 换到第 0 位，保证切随机不跳图。
    static func buildOrder(
        all: [String],
        shuffle: Bool,
        keeping current: String,
        shuffler: ([String]) -> [String] = { $0.shuffled() }
    ) -> [String] {
        guard shuffle, !all.isEmpty else { return [] }
        var next = shuffler(all)
        if let i = next.firstIndex(of: current), i > 0 {
            next.swapAt(0, i)
        }
        return next
    }

    /// 当前生效的播放列表：顺序模式用 `all`，随机模式优先用已生成的 `order`（并滤除已不在 `all` 中的项，避免已标记删除的壁纸残留）。
    static func activeList(all: [String], shuffle: Bool, order: [String]) -> [String] {
        if !shuffle { return all }
        guard !order.isEmpty else { return all }
        let valid = Set(all)
        let filtered = order.filter { valid.contains($0) }
        return filtered.isEmpty ? all : filtered
    }

    /// 首张加载或当前项被移除后的候选列表：优先从 `current`（若仍在列表中）开始，依次尝试最多 `maxTries` 张有效壁纸。
    static func fallbackCandidates(
        in list: [String],
        startingAt current: String?,
        maxTries: Int = 12
    ) -> [String] {
        guard !list.isEmpty, maxTries > 0 else { return [] }
        let start = current.flatMap { list.firstIndex(of: $0) } ?? 0
        let limit = min(maxTries, list.count)
        var out: [String] = []
        out.reserveCapacity(limit)
        for offset in 0..<limit {
            out.append(list[(start + offset) % list.count])
        }
        return out
    }

    /// 计算沿 `delta`（+1 下一张 / -1 上一张）步进时依次尝试加载的候选文件名列表。
    /// 最多返回 `min(maxTries, list.count - 1)` 个，离线遇到未缓存图片时按序跳过。
    static func stepCandidates(
        in list: [String],
        current: String,
        delta: Int,
        maxTries: Int = 12
    ) -> [String] {
        let count = list.count
        guard count > 1, delta != 0, maxTries > 0 else { return [] }
        let start = list.firstIndex(of: current) ?? 0
        let limit = min(maxTries, count - 1)
        var out: [String] = []
        out.reserveCapacity(limit)
        for offset in 1...limit {
            let raw = (start + delta * offset) % count
            let idx = raw >= 0 ? raw : raw + count
            out.append(list[idx])
        }
        return out
    }

    /// 返回下一张待预取的文件名（列表不足 2 张或找不到当前项时返回 nil）。
    static func nextName(in list: [String], after current: String) -> String? {
        guard list.count > 1, let idx = list.firstIndex(of: current) else { return nil }
        return list[(idx + 1) % list.count]
    }

    /// 去掉文件扩展名用于信息卡展示；无扩展名或去完为空时保留原名。
    static func displayTitle(_ name: String) -> String {
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }

    /// 中文月日与星期格式（如「11月28日 周六」）。
    static func dateText(_ date: Date, calendar: Calendar = .current) -> String {
        let m = calendar.component(.month, from: date)
        let d = calendar.component(.day, from: date)
        let wd = calendar.component(.weekday, from: date)
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let w = (1...7).contains(wd) ? names[wd - 1] : ""
        return "\(m)月\(d)日 \(w)"
    }
}

/// 大图预览画布的纯手势与几何状态机：把方向判定、上下滑层级切换、翻页阈值、
/// 双指缩放中心锚点与边界夹紧逻辑与 SwiftUI 视图解耦，便于单元测试覆盖。
enum PreviewGestureLogic {
    static let pageGap: CGFloat = 16
    static let dismissDistance: CGFloat = 120
    static let pageDistance: CGFloat = 80
    static let maxScale: CGFloat = 5
    static let panelDistance: CGFloat = 40
    static let minZoomThreshold: CGFloat = 1.01
    static let resetZoomThreshold: CGFloat = 1.05

    enum Axis: Equatable, Sendable {
        case page, dismiss, levels, pan, ignore
    }

    struct LevelState: Equatable, Sendable {
        var chrome: Bool
        var showsInfo: Bool
    }

    struct PinchUpdate: Equatable, Sendable {
        var scale: CGFloat
        var offset: CGSize
    }

    struct ZoomSettle: Equatable, Sendable {
        var scale: CGFloat
        var offset: CGSize
        var didReset: Bool
    }

    /// 拖动起点判定：缩放/双指中走平移，横向翻页，纵向在「信息卡 ↔ 常态 ↔ 下拉关闭」之间切换。
    static func decideAxis(
        translation: CGSize,
        zoomed: Bool,
        pinching: Bool,
        chrome: Bool,
        showsInfo: Bool
    ) -> Axis {
        if zoomed || pinching {
            return .pan
        }
        if abs(translation.width) > abs(translation.height) {
            return .page
        }
        if translation.height < 0 {
            return (chrome && !showsInfo) ? .levels : .ignore
        }
        if chrome && !showsInfo {
            return .dismiss
        }
        return .levels
    }

    /// 计算需要同时挂载的页面相对槽位：1 张仅当前，2 张只挂当前和拖拽方向那一侧，3 张及以上挂 [-1, 0, 1]。
    static func pageSlots(count: Int, dragX: CGFloat) -> [Int] {
        guard count > 0 else { return [] }
        if count == 1 { return [0] }
        if count == 2 { return [0, dragX <= 0 ? 1 : -1] }
        return [-1, 0, 1]
    }

    /// 首尾循环索引计算，保证负向步进也能回到合法区间 `0..<count`。
    static func wrappedIndex(current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let raw = (current + delta) % count
        return raw >= 0 ? raw : raw + count
    }

    /// 下拉关闭判定：位移超阈值或惯性预测位移超 3 倍阈值即触发关闭。
    static func shouldDismiss(translationY: CGFloat, predictedEndY: CGFloat) -> Bool {
        translationY > dismissDistance || predictedEndY > dismissDistance * 3
    }

    /// 上下滑切换界面层级：常态上滑展开信息卡；信息卡开着下滑收起；全屏（chrome=false）下滑恢复顶底栏。
    static func nextLevelState(
        current: LevelState,
        translationY: CGFloat,
        predictedEndY: CGFloat
    ) -> LevelState {
        let up = translationY < -panelDistance || predictedEndY < -panelDistance * 3
        let down = translationY > panelDistance || predictedEndY > panelDistance * 3
        if up, current.chrome, !current.showsInfo {
            return LevelState(chrome: true, showsInfo: true)
        }
        if down {
            if current.showsInfo {
                return LevelState(chrome: current.chrome, showsInfo: false)
            }
            return LevelState(chrome: true, showsInfo: false)
        }
        return current
    }

    /// 横向拖动松手时的翻页方向：+1 下一张，-1 上一张，0 回弹停留在当前页。
    static func pageStepDelta(
        wallCount: Int,
        canvasWidth: CGFloat,
        translationX: CGFloat,
        predictedEndX: CGFloat
    ) -> Int {
        guard wallCount > 1, canvasWidth > 0 else { return 0 }
        let need = min(canvasWidth * 0.2, pageDistance)
        let fling = min(canvasWidth * 0.6, pageDistance * 3)
        var d = 0
        if translationX < -need || predictedEndX < -fling { d = 1 }
        if translationX > need || predictedEndX > fling { d = -1 }
        return d
    }

    /// 双指缩放实时计算：围绕手势起点 `startLocation` 保持缩放锚点不动，允许轻微弹性过冲（0.8× ~ 1.2×maxScale）。
    static func pinchUpdate(
        baseScale: CGFloat,
        baseOffset: CGSize,
        magnification: CGFloat,
        startLocation: CGPoint,
        canvasSize: CGSize
    ) -> PinchUpdate {
        guard baseScale > 0 else { return PinchUpdate(scale: 1, offset: .zero) }
        let s = min(max(baseScale * magnification, 0.8), maxScale * 1.2)
        let k = s / baseScale
        let p = CGPoint(x: startLocation.x - canvasSize.width / 2, y: startLocation.y - canvasSize.height / 2)
        let nextOffset = CGSize(
            width: baseOffset.width * k + p.x * (1 - k),
            height: baseOffset.height * k + p.y * (1 - k)
        )
        return PinchUpdate(scale: s, offset: nextOffset)
    }

    /// 将缩放后的图片偏移量夹紧在画布边界内，避免拖出黑边。
    static func clampedOffset(
        _ offset: CGSize,
        baseImageSize: CGSize,
        scale: CGFloat,
        canvasSize: CGSize
    ) -> CGSize {
        let mx = max(0, (baseImageSize.width * scale - canvasSize.width) / 2)
        let my = max(0, (baseImageSize.height * scale - canvasSize.height) / 2)
        return CGSize(
            width: min(max(offset.width, -mx), mx),
            height: min(max(offset.height, -my), my)
        )
    }

    /// 缩放结束或被系统中断后的归位状态：小于 `resetZoomThreshold` 直接复位 1×，否则限幅到 `maxScale` 并夹紧偏移。
    static func settleZoom(
        scale: CGFloat,
        offset: CGSize,
        baseImageSize: CGSize,
        canvasSize: CGSize
    ) -> ZoomSettle {
        if scale < resetZoomThreshold {
            return ZoomSettle(scale: 1, offset: .zero, didReset: true)
        }
        let s = min(scale, maxScale)
        let o = canvasSize == .zero
            ? .zero
            : clampedOffset(offset, baseImageSize: baseImageSize, scale: s, canvasSize: canvasSize)
        return ZoomSettle(scale: s, offset: o, didReset: false)
    }
}

/// 自动后台缓存被暂缓的原因（用户手动点「补齐」可覆盖）。
enum PrefetchDeferReason: Equatable, Sendable {
    /// 设备处于低电量模式
    case lowPower
    /// 设备处于较高热状态（`.serious` / `.critical`）
    case thermal
    /// 当前网络开启了系统低数据模式（`NWPath.isConstrained`）
    case lowData

    var statusText: String {
        switch self {
        case .lowPower: "低电量模式下已暂停自动缓存"
        case .thermal: "设备温度较高，已暂停自动缓存"
        case .lowData: "低数据模式下已暂停自动缓存"
        }
    }
}

/// 后台离线预取的省电、控温与省流判定。
enum PrefetchPolicy {
    /// 判断本次后台缓存是否应自动暂缓：
    /// `force == true`（用户手动点「补齐」或调整缓存设置）始终放行；否则依次感知低电量、高热状态与低数据模式。
    static func autoDeferReason(
        force: Bool,
        lowPower: Bool,
        constrainedNetwork: Bool,
        highThermal: Bool = false
    ) -> PrefetchDeferReason? {
        guard !force else { return nil }
        if lowPower { return .lowPower }
        if highThermal { return .thermal }
        if constrainedNetwork { return .lowData }
        return nil
    }
}

/// 概览页「上一轮对比」卡片的纯数值比例与格式化计算（与桌面端口径一致，便于纯逻辑单元测试）。
enum LastRunMetricsLogic {
    /// 与上一轮重合率文字：有重复但不足 1% 显示 `<1%`，其余四舍五入取整。
    static func overlapPercentText(fresh: Int, repeated: Int) -> String {
        let f = max(0, fresh)
        let r = max(0, repeated)
        let total = f + r
        guard total > 0, r > 0 else { return "0%" }
        let pct = Double(r) / Double(total) * 100
        if pct < 1 { return "<1%" }
        return "\(Int(pct.rounded()))%"
    }

    /// 新更换占比（0...1）；总数为 0 时返回 0。
    static func freshRatio(fresh: Int, repeated: Int) -> Double {
        let f = max(0, fresh)
        let r = max(0, repeated)
        let total = f + r
        guard total > 0 else { return 0 }
        return Double(f) / Double(total)
    }

    /// 分段比例条两段宽度占比：两段均 > 0 时，对极小一段保底 `minVisibleFraction` 以保证视觉可见。
    static func barFractions(
        fresh: Int,
        repeated: Int,
        minVisibleFraction: Double = 0.045
    ) -> (fresh: Double, repeated: Double) {
        let f = max(0, fresh)
        let r = max(0, repeated)
        let total = f + r
        guard total > 0 else { return (0, 0) }
        if r == 0 { return (1, 0) }
        if f == 0 { return (0, 1) }
        let floorVal = min(max(minVisibleFraction, 0), 0.25)
        let rawFresh = Double(f) / Double(total)
        let clampedFresh = min(max(rawFresh, floorVal), 1 - floorVal)
        return (clampedFresh, 1 - clampedFresh)
    }

    /// 目录覆盖率（0...1），自动夹紧在合法区间。
    static func folderCoverageRatio(covered: Int, total: Int) -> Double {
        guard total > 0, covered > 0 else { return 0 }
        return min(max(Double(covered) / Double(total), 0), 1)
    }

    /// 目录覆盖率整数百分比文字。
    static func folderCoveragePercentText(covered: Int, total: Int) -> String {
        let pct = folderCoverageRatio(covered: covered, total: total) * 100
        return "\(Int(pct.rounded()))%"
    }

    /// 固定中文时长格式（「1 分 13 秒」「2 分钟」「45 秒」），不受系统区域语言设置波动影响。
    static func elapsedText(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        switch s {
        case ..<60: return "\(s) 秒"
        case ..<3600: return s % 60 == 0 ? "\(s / 60) 分钟" : "\(s / 60) 分 \(s % 60) 秒"
        default: return "\(s / 3600) 小时 \(s % 3600 / 60) 分"
        }
    }
}

/// 大图磁盘解码与网络下采样时的像素上限计算：
/// 按当前屏幕物理像素尺寸对 `.hero` 与 `.image` 裁顶，在保持点对点清晰度的同时减少解码后的内存占用，
/// 磁盘缓存仍保留完整原样文件（折叠屏展开或切换窗口尺寸时按新上限从磁盘重新解码）。
enum ImageDecodeCapLogic {
    static let minImagePixelCap = 1280
    static let minHeroPixelCap = 1000

    /// 返回在给定屏幕物理像素尺寸下 `kind` 对应的最长边解码上限；`.original` 返回 nil（不裁顶）。
    static func maxPixel(for kind: ImageKind, screenPixelSize: CGSize) -> Int? {
        guard let base = kind.targetWidth else { return nil }
        let w = screenPixelSize.width
        let h = screenPixelSize.height
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return base }
        let longSide = Int(max(w, h).rounded(.up))
        let shortSide = Int(min(w, h).rounded(.up))
        switch kind {
        case .thumb:
            return base
        case .hero:
            let desired = Int((Double(shortSide) * 1.25).rounded(.up))
            return min(base, max(minHeroPixelCap, desired))
        case .image:
            return min(base, max(minImagePixelCap, longSide))
        case .original:
            return nil
        }
    }

    /// 大图预览目标解码上限：`wantsFullDetail`（例如双指放大）时取完整档位上限，
    /// 否则按当前画布/屏幕物理像素裁顶。
    static func previewMaxPixel(
        screenPixelSize: CGSize,
        wantsFullDetail: Bool
    ) -> Int {
        let full = ImageKind.image.targetWidth ?? 2732
        if wantsFullDetail { return full }
        return maxPixel(for: .image, screenPixelSize: screenPixelSize) ?? full
    }

    /// 判断已加载的清晰度上限是否需要按新目标升级：
    /// 仅当尚未加载（`loadedCap <= 0`）或目标清晰度更高时升级；
    /// 已持有同等或更高清晰度（如内屏合回外屏、缩放归位）时直接复用，避免多余解码。
    static func needsUpgrade(loadedCap: Int, targetCap: Int) -> Bool {
        guard targetCap > 0 else { return false }
        return loadedCap <= 0 || targetCap > loadedCap
    }
}

/// 缩略图网格列数计算：根据可用宽度、最小缩略图宽和间距计算整行显示的列数（至少 2 列）。
enum WallGridLayoutLogic {
    static let defaultGap: CGFloat = 6
    /// 概览网格单格最小宽：保证 iPhone Duo 外屏竖屏（真机 313pt / 模拟器 322pt）与普通 iPhone 竖屏稳定显示 3 列。
    static let overviewMinThumb: CGFloat = 96

    static func columns(
        width: CGFloat,
        minThumb: CGFloat = overviewMinThumb,
        gap: CGFloat = defaultGap
    ) -> Int {
        guard width.isFinite, width > 0, minThumb > 0, gap >= 0 else { return 2 }
        return max(2, Int((width + gap) / (minThumb + gap)))
    }
}

/// 离线高清缓存模式：原图与 2732 宽预览图互斥二选一，避免磁盘重复缓存两份。
enum HighResCacheMode: String, CaseIterable, Sendable {
    /// 省空间预览图（2732 宽 JPEG），占用空间更少；离线时不支持存相册和分享原图。
    case preview
    /// 图库原始文件，画质最高；查看大图时按屏幕清晰度直接下采样，离线可存相册和分享。
    case original

    init(originalsEnabled: Bool) {
        self = originalsEnabled ? .original : .preview
    }

    var originalsEnabled: Bool { self == .original }

    /// 当前模式应当缓存的高清图片档位。
    var imageKind: ImageKind {
        switch self {
        case .preview: .image
        case .original: .original
        }
    }

    /// 与当前模式互斥、需要清理的另一档高清图片类型。
    var exclusiveOtherKind: ImageKind {
        switch self {
        case .preview: .original
        case .original: .image
        }
    }

    /// 前台在线按需加载 `kind` 后是否应当写入磁盘：
    /// 原图模式下前台拉取 `.image` 仅用于内存快速预览，不写盘以免与后台原图重复占用磁盘。
    func shouldPersistOnDemand(_ kind: ImageKind) -> Bool {
        if kind == .image && self == .original { return false }
        return true
    }

    /// 磁盘查找顺序：`.image` 始终优先命中原图；其他档位优先本档，离线时允许回退原图。
    static func diskLookupOrder(for kind: ImageKind, offline: Bool) -> [ImageKind] {
        switch kind {
        case .image:
            return [.original, .image]
        case .original:
            return [.original]
        case .thumb, .hero:
            return offline ? [kind, .original] : [kind]
        }
    }
}

/// 「删除记录」按天分组标题的日期格式与分类统计文案（与桌面端 `formatDayHeading` / `formatDayDeleteCount` 口径一致）。
enum DeletionDaySummaryLogic {
    private static let zhWeekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    /// 按天分组的日期标题：当年显示「1月2日 周六」，跨年补全年份「2006年1月2日 周五」。
    static func dayHeading(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let y = calendar.component(.year, from: date)
        let nowY = calendar.component(.year, from: now)
        let m = calendar.component(.month, from: date)
        let d = calendar.component(.day, from: date)
        let wd = calendar.component(.weekday, from: date)
        let w = (1...7).contains(wd) ? zhWeekdays[wd - 1] : ""
        if y != nowY {
            return "\(y)年\(m)月\(d)日 \(w)"
        }
        return "\(m)月\(d)日 \(w)"
    }

    /// 返回单日删除记录的数量摘要：
    /// 既有筛选删除又有手动删除时显示「N 张（筛选 F、手动 M）」，只有一类时显示「筛选 F 张」或「手动 M 张」。
    static func countText(filter: Int, manual: Int) -> String {
        let f = max(0, filter)
        let m = max(0, manual)
        switch (f > 0, m > 0) {
        case (true, true): return "\(f + m) 张（筛选 \(f)、手动 \(m)）"
        case (true, false): return "筛选 \(f) 张"
        case (false, true): return "手动 \(m) 张"
        case (false, false): return "0 张"
        }
    }
}

/// 运行日志分类与「只看问题」筛选逻辑（与桌面端 `parseLogLine` / `isProblem` / `showsLog` 口径一致）。
enum LogFilterLogic {
    enum LineKind: Equatable, Sendable {
        case skip
        case runHeader
        case normal
        case warn
        case error
        case delete
        case stop
    }

    struct IndexedLine: Identifiable, Equatable, Sendable {
        let id: Int
        let text: String
        let kind: LineKind
    }

    /// 去掉行首空白与前导 emoji/符号，用于匹配「失败:」「归档失败」等错误前缀。
    private static func stripLeadingSymbols(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        var idx = trimmed.unicodeScalars.startIndex
        while idx < trimmed.unicodeScalars.endIndex {
            let u = trimmed.unicodeScalars[idx]
            if u.properties.generalCategory == .otherSymbol || u.value == 0xFE0F || u.value == 0x200D {
                idx = trimmed.unicodeScalars.index(after: idx)
            } else {
                break
            }
        }
        return String(trimmed.unicodeScalars[idx...]).trimmingCharacters(in: .whitespaces)
    }

    /// 对单行原始日志进行类型判定（按 Unicode 标量匹配 emoji，避免 Swift 字素簇比较忽略带 U+FE0F 的变体）。
    static func classify(_ line: String) -> LineKind {
        let raw = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || raw.hasPrefix("===") || raw.hasPrefix("───") {
            return .skip
        }
        let scalars = raw.unicodeScalars
        if scalars.first == "\u{25B6}" { // ▶
            return .runHeader
        }
        if raw.hasPrefix("[") && (scalars.contains("\u{1F525}") || scalars.contains("\u{1F5D1}")) { // 🔥 / 🗑
            return .delete
        }
        let cleaned = stripLeadingSymbols(raw)
        if scalars.contains("\u{274C}") || cleaned.hasPrefix("失败:") || cleaned.hasPrefix("归档失败") { // ❌
            return .error
        }
        if scalars.contains("\u{26A0}") { // ⚠
            return .warn
        }
        if scalars.contains("\u{23F9}") { // ⏹
            return .stop
        }
        return .normal
    }

    /// 是否计入「只看问题」的问题行（警告、错误、删除、停止）。
    static func isProblem(_ kind: LineKind) -> Bool {
        switch kind {
        case .warn, .error, .delete, .stop: true
        case .skip, .runHeader, .normal: false
        }
    }

    static func isProblem(_ line: String) -> Bool {
        isProblem(classify(line))
    }

    /// 区分「已删除」（真实删除原图，红色）与「待删除」（模拟筛选提示，橙色）。
    static func isDeletedLine(_ line: String) -> Bool {
        line.contains("已删除") || line.unicodeScalars.contains("\u{1F525}")
    }

    /// 一次遍历统计问题条数并生成当前筛选下要显示的行列表；
    /// 「只看问题」开启时保留问题行与每次运行的 `▶` 开始头（与桌面端一致）。
    static func buildRows(from lines: [String], problemsOnly: Bool) -> (rows: [IndexedLine], problemCount: Int) {
        var rows: [IndexedLine] = []
        rows.reserveCapacity(problemsOnly ? min(lines.count, 64) : lines.count)
        var problems = 0
        for (i, line) in lines.enumerated() {
            let kind = classify(line)
            let prob = isProblem(kind)
            if prob { problems += 1 }
            if !problemsOnly || prob || kind == .runHeader {
                rows.append(IndexedLine(id: i, text: line, kind: kind))
            }
        }
        return (rows, problems)
    }
}

/// 自定义最低分辨率输入校验与步进范围（与桌面端 `1–99999` 像素范围一致）。
enum ResolutionInputLogic {
    static let minPixels = 1
    static let maxPixels = 99_999

    static func clamp(_ value: Int) -> Int {
        min(max(value, minPixels), maxPixels)
    }

    /// 解析用户输入的像素值：仅接受正整数（`>= 1`），超过上限自动钳位到 `maxPixels`；
    /// 空字符串、非数字或 `<= 0` 返回 nil。
    static func parse(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let v = Int(trimmed), v >= minPixels else { return nil }
        return min(v, maxPixels)
    }

    static func step(_ current: Int, delta: Int) -> Int {
        clamp(current + delta)
    }
}

import SwiftUI
import UIKit

/// 壁纸图片的内存缓存和加载：同一张同时只请求一次，缩略图和大图分开存。
///
/// 下载下来的图还会写到磁盘，连不上 Mac 时图片也还看得见。缓存**不分批次**：一个目录，
/// 每张壁纸按文件名存几份（`thumb-` 360 宽、`hero-` 1600，以及互斥二选一的 `image2732-` 预览图或 `original-` 原文件），
/// 壁纸列表变了就删掉不在这批里的——同一张图换了批还在，不用重下。
///
/// 后台缓存是一个队列：缩略图 → 横幅 → 高清图（原图或预览图二选一），一个「缓存上限」卡着。
@MainActor
@Observable
final class ImageStore {
    static let shared = ImageStore()

    private final class InflightLoad {
        let id = UUID()
        let task: Task<UIImage?, Never>
        var waiters: Set<UUID> = []
        init(task: Task<UIImage?, Never>) {
            self.task = task
        }
    }

    /// 缩略图和大图分池缓存：避免 8–9 张 2732px 大图挤出整屏缩略图；退后台或内存警告时可单独释放大图池。
    @ObservationIgnored let thumbCache = NSCache<NSString, UIImage>()
    @ObservationIgnored let largeCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private var inflight: [String: InflightLoad] = [:]
    /// 前台图片加载并发上限：快速滑动网格时避免数十张图同时下载解码挤占连接与内存
    @ObservationIgnored private let maxConcurrentLoads = 6
    @ObservationIgnored private var activeLoads = 0
    @ObservationIgnored private var loadWaiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []
    @ObservationIgnored var task: Task<Void, Never>?
    /// 每一轮一个编号：旧的那轮被取消后收尾时，别把新一轮的「正在缓存」标志清掉
    @ObservationIgnored var gen = 0
    /// 已完整缓存结束的批次签名（macID|wallsRev|wantOriginals|limitGB），切回前台时避免重复全盘扫描
    @ObservationIgnored var completedPrefetchKey: String?
    /// 正在删缓存的磁盘操作：补齐之前要等它做完，否则 `diskUsage()` 会把还没删掉的文件算进「已用」
    @ObservationIgnored var clearTask: Task<Void, Never>?
    /// 每次启动或触发磁盘清理递增，避免旧的 `waitForClear` 清掉并发新创建的 `clearTask`
    @ObservationIgnored var clearGen: UInt64 = 0
    /// 演示模式（Debug）：不请求网络，按文件名画一张渐变图
    @ObservationIgnored var demo = false
    /// 本轮预取是否由用户手动点「补齐」或调整缓存设置触发：进行中不因系统切低电量/低数据而被自动打断
    @ObservationIgnored var prefetchForced = false
    /// 最近一次触发预取的会话，供系统关闭低电量模式时自动恢复预取
    @ObservationIgnored weak var lastPrefetchSession: RemoteSession?

    // 后台缓存的状态（设置页显示）
    var prefetching = false
    /// 这一批已经存下来的高清图张数（按当前模式计：原图或大图）
    var prefetchDone = 0
    /// 这一批的总张数（按壁纸张数计）
    var prefetchTotal = 0
    /// 本轮后台缓存的高清档位（`.original` 或 `.image`）
    var prefetchKind: ImageKind = .image
    /// 这一轮因为到了上限提前停了
    var prefetchHitLimit = false
    /// 用户手动暂停了
    var prefetchPaused = false
    /// 因系统低电量模式或低数据模式自动暂缓的原因（用户手动点「补齐」可覆盖）
    var prefetchDeferReason: PrefetchDeferReason?

    /// 缓存上限（GB），存在手机上，和电脑上的设置无关
    nonisolated static let cacheLimitKey = "offlineCacheLimitGB"
    nonisolated static let defaultCacheLimitGB = 10
    /// 高清缓存模式持久化的 UserDefaults 键（沿用旧键名 `cacheOriginals`，true 表示原图、false 表示预览图，避免升级丢设置）
    nonisolated static let cacheOriginalsKey = "cacheOriginals"

    /// 是否选择缓存原图。
    nonisolated static var originalsEnabled: Bool {
        UserDefaults.standard.bool(forKey: cacheOriginalsKey)
    }

    /// 当前高清缓存模式（原图与预览图互斥二选一）。
    nonisolated static var highResCacheMode: HighResCacheMode {
        HighResCacheMode(originalsEnabled: originalsEnabled)
    }

    /// 上限换成字节；没设过就是默认的 10 GB。
    nonisolated static var cacheLimitBytes: Int64 {
        let gb = UserDefaults.standard.integer(forKey: cacheLimitKey)
        return Int64(gb > 0 ? gb : defaultCacheLimitGB) * 1_000_000_000
    }

    private init() {
        thumbCache.countLimit = 400
        thumbCache.totalCostLimit = 60 << 20
        largeCache.countLimit = 24
        largeCache.totalCostLimit = 120 << 20
        AppSupport.prepare(Self.rootDiskDir)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.purgeLargeMemoryCache() }
        }
        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handlePowerStateChange() }
        }
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleThermalStateChange() }
        }
        // 清理旧版本（v0.4.20 及以前）平铺在 images/ 根目录的缓存文件、
        // 此前异常退出可能留在 tmp/originals/ 的过期临时原图，
        // 以及升级前同时缓存了原图和 2732 宽大图时的冗余大图副本；
        // 挂到 clearTask 上让首次统计磁盘占用和后台缓存都等它删完再量。
        clearGen &+= 1
        clearTask = Task.detached(priority: .utility) {
            Self.purgeLegacyRootFiles()
            Self.purgeStaleTempOriginals()
            Self.deduplicateOverlappingHighRes()
        }
    }

    private func memoryPool(for kind: ImageKind) -> NSCache<NSString, UIImage> {
        kind.isLarge ? largeCache : thumbCache
    }

    /// 退入后台或收到内存警告时清空大图内存池（磁盘缓存仍在，返回后几毫秒重读），保留缩略图池避免网格闪白。
    func purgeLargeMemoryCache() {
        largeCache.removeAllObjects()
    }

    /// 当前活跃窗口所在屏幕的物理像素尺寸（用于按设备屏幕裁顶大图解码；无活跃窗口时返回 `.zero` 退回默认上限）。
    func currentScreenPixelSize() -> CGSize {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let screen = scene?.screen else { return .zero }
        let b = screen.bounds.size
        let s = screen.scale
        return CGSize(width: b.width * s, height: b.height * s)
    }

    /// 当前屏幕下 `kind` 的解码像素上限：`.hero` / `.image` 按屏幕尺寸裁顶，折叠屏展开后自动切到更高档位。
    func decodePixelCap(for kind: ImageKind, screenPixelSize: CGSize? = nil) -> Int? {
        let size: CGSize
        if let screenPixelSize, screenPixelSize.width > 0, screenPixelSize.height > 0 {
            size = screenPixelSize
        } else {
            size = currentScreenPixelSize()
        }
        return ImageDecodeCapLogic.maxPixel(for: kind, screenPixelSize: size)
    }

    private func resolvedDecodeCap(for kind: ImageKind, maxPixel: Int?) -> Int? {
        if kind.isLarge, let maxPixel, maxPixel > 0 {
            if let base = kind.targetWidth {
                return min(base, maxPixel)
            }
            return maxPixel
        }
        return decodePixelCap(for: kind)
    }

    /// 内存缓存的 key。用 Mac 的 id 而不是地址或客户端：`session.client()` 要读钥匙串，
    /// 而 `cached` 在缩略图网格和预览的 body 里每帧都会被调用；大图纳入裁顶像素档位，屏幕展开后自动重解高清晰度。
    private func key(_ session: RemoteSession, _ name: String, _ kind: ImageKind, cap: Int?) -> String {
        if kind.isLarge, let cap {
            return "\(session.macID.uuidString)|\(name)|\(kind.rawValue)|\(cap)"
        }
        return "\(session.macID.uuidString)|\(name)|\(kind.rawValue)"
    }

    /// 已经在内存里的图（不发请求）。`maxPixel` 非空时按指定清晰度档位查找。
    func cached(_ session: RemoteSession, _ name: String, _ kind: ImageKind, maxPixel: Int? = nil) -> UIImage? {
        let cap = kind.isLarge ? resolvedDecodeCap(for: kind, maxPixel: maxPixel) : nil
        return memoryPool(for: kind).object(forKey: key(session, name, kind, cap: cap) as NSString)
    }

    /// 申请前台加载槽位；排队期间若调用方取消，立刻退出等待并返回 false。
    private func acquireLoadSlot() async -> Bool {
        if Task.isCancelled { return false }
        if activeLoads < maxConcurrentLoads {
            activeLoads += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled {
                    cont.resume(returning: false)
                    return
                }
                if activeLoads < maxConcurrentLoads {
                    activeLoads += 1
                    cont.resume(returning: true)
                    return
                }
                loadWaiters.append((id, cont))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelLoadWaiter(id)
            }
        }
    }

    private func cancelLoadWaiter(_ id: UUID) {
        guard let idx = loadWaiters.firstIndex(where: { $0.id == id }) else { return }
        let (_, cont) = loadWaiters.remove(at: idx)
        cont.resume(returning: false)
    }

    private func releaseLoadSlot() {
        if !loadWaiters.isEmpty {
            let (_, cont) = loadWaiters.removeFirst()
            cont.resume(returning: true)
            return
        }
        activeLoads = max(0, activeLoads - 1)
    }

    private func removeWaiter(key: String, entryID: UUID, waiterID: UUID) {
        guard let entry = inflight[key], entry.id == entryID else { return }
        if entry.waiters.remove(waiterID) != nil, entry.waiters.isEmpty {
            entry.task.cancel()
            inflight[key] = nil
        }
    }

    /// 读一张图：内存 → 磁盘（直接按屏幕像素上限下采样解码）→（有原图就本地缩）→ 在线时下载并写盘。
    /// 连不上电脑时只认磁盘上有的，不干等网络超时；所有等待视图都取消时中止底层任务。
    /// `maxPixel` 非空时覆盖当前屏幕像素上限（供预览在折叠屏展开或双指放大时精确升级清晰度）。
    func load(_ session: RemoteSession, _ name: String, _ kind: ImageKind, maxPixel: Int? = nil) async -> UIImage? {
        let decodeCap = resolvedDecodeCap(for: kind, maxPixel: maxPixel)
        let k = key(session, name, kind, cap: decodeCap)
        let pool = memoryPool(for: kind)
        if let img = pool.object(forKey: k as NSString) { return img }
        if Task.isCancelled { return nil }

        let entry: InflightLoad
        if let existing = inflight[k] {
            entry = existing
        } else {
            let demo = demo
            let macID = session.macID.uuidString
            let t = Task<UIImage?, Never> {
                guard await self.acquireLoadSlot() else { return nil }
                defer { self.releaseLoadSlot() }
                if Task.isCancelled { return nil }

                var data: Data?
                var localFile: URL?
                let offline = session.offline
                if !demo {
                    // 优先读磁盘：查看 .image 时原图永远优先（有原图直接按屏幕清晰度流式下采样解码），
                    // 离线时缩略图与横幅在缺少本档时也可回退原图。
                    let found = await Task.detached(priority: .userInitiated) { () -> URL? in
                        Self.preferredDiskFile(macID: macID, name: name, kind: kind, offline: offline)
                    }.value
                    if let found {
                        localFile = found
                    } else if offline || session.offline {
                        data = nil // 连不上电脑或排队期间已断开：只认磁盘上缓存过的
                    } else if let client = try? session.client() {
                        do {
                            let d = try await client.imageData(name, kind: kind)
                            data = d
                            if !Task.isCancelled, Self.highResCacheMode.shouldPersistOnDemand(kind) {
                                // 后台异步写盘（保留服务端下发的完整尺寸 JPEG），与 .userInitiated 解码并行不阻塞上屏；
                                // 原图模式下前台拉取 .image 仅进内存缓存，避免与后台下载的原图在磁盘重复存两份。
                                Task.detached(priority: .utility) { Self.writeDisk(macID, name, kind, d) }
                            }
                        } catch {
                            // 连不上电脑或令牌已失效：同步连接状态（离线 / 未配对），避免后续图片静默失败或逐张超时
                            session.handleRequestError(error, showMessage: false)
                        }
                    }
                }
                if Task.isCancelled { return nil }
                let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                    if Task.isCancelled { return nil }
                    if demo { return Self.demoImage(name, large: kind.isLarge) }
                    if let localFile { return Self.decodeDiskFile(localFile, maxPixel: decodeCap) }
                    guard let data else { return nil }
                    return Self.decode(data, maxPixel: kind.isLarge ? decodeCap : nil)
                }.value
                if let img {
                    pool.setObject(img, forKey: k as NSString, cost: Self.memoryCost(img))
                }
                return img
            }
            entry = InflightLoad(task: t)
            inflight[k] = entry
        }

        let waiterID = UUID()
        let entryID = entry.id
        let loadTask = entry.task
        entry.waiters.insert(waiterID)
        let img = await withTaskCancellationHandler {
            await loadTask.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.removeWaiter(key: k, entryID: entryID, waiterID: waiterID)
            }
        }
        removeWaiter(key: k, entryID: entryID, waiterID: waiterID)
        return Task.isCancelled ? nil : img
    }

    /// 一张图在内存里占多少，按解码后的像素算：2732 宽的大图一张十七八 MB，
    /// 以前一律按 8 MB 计，NSCache 以为还装得下，实际能把 App 撑出内存警告。
    private nonisolated static func memoryCost(_ img: UIImage) -> Int {
        let px = img.size.width * img.scale * img.size.height * img.scale
        return max(1, Int(px) * 4)
    }

}

/// 一张壁纸图：先用内存里已有的（大图没好时先显示缩略图），没有就去加载。
struct WallImage: View {
    let session: RemoteSession
    let wall: Wallpaper
    var kind: ImageKind = .thumb
    var contentMode: ContentMode = .fill
    @State private var image: UIImage?
    /// `image` 对应的那张图（Mac + 文件名 + 档位）：网格列数变化（比如首次布局从 2 列变 3 列）
    /// 或列表变更复用视图时，旧的 `load` 任务结束后不会把新位置的图覆写成旧图。
    @State private var loadedKey: String?
    /// `image` 当前已加载的清晰度像素上限：大档位图片（`.hero` / `.image`）在折叠屏展开时自动升级清晰度，
    /// 升级过程中保留现有图像避免闪灰，合回外屏时不重复降级解码。
    @State private var loadedCap = 0
    /// 布局尺寸变化时同步的当前屏幕清晰度上限（仅 `kind.isLarge` 使用）。
    @State private var observedCap: Int?
    /// 切回前台时重试一次（后台时正在下载的那张会被系统掐断，回来不然一直是灰的）
    @State private var retry = 0
    @Environment(\.scenePhase) private var scenePhase

    private var targetKey: String { "\(session.macID.uuidString)|\(wall.name)|\(kind.rawValue)" }

    private var desiredCap: Int {
        guard kind.isLarge else { return 0 }
        return observedCap ?? ImageStore.shared.decodePixelCap(for: kind) ?? 0
    }

    private var displayed: UIImage? {
        if loadedKey == targetKey, let image { return image }
        let cap = desiredCap > 0 ? desiredCap : nil
        return ImageStore.shared.cached(session, wall.name, kind, maxPixel: cap)
            ?? ImageStore.shared.cached(session, wall.name, kind)
            ?? fallback
    }

    var body: some View {
        let cap = desiredCap
        ZStack {
            if let img = displayed {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(.quaternary)
                if !session.offline { ProgressView() } // 离线时没有就是没有，别一直转圈
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
            guard kind.isLarge else { return }
            let next = ImageStore.shared.decodePixelCap(for: kind)
            if next != observedCap { observedCap = next }
        }
        .task(id: "\(targetKey)|\(cap)|\(session.offline ? "offline" : "online")|\(retry)") {
            let key = targetKey
            let requestedCap = cap > 0 ? cap : nil
            if loadedKey == key, image != nil,
               (!kind.isLarge || !ImageDecodeCapLogic.needsUpgrade(loadedCap: loadedCap, targetCap: cap)) {
                return
            }
            if let hit = ImageStore.shared.cached(session, wall.name, kind, maxPixel: requestedCap) {
                loadedKey = key
                loadedCap = cap
                image = hit
                return
            }
            let upgrading = (loadedKey == key && image != nil)
            if !upgrading {
                image = nil
                loadedKey = nil
                loadedCap = 0
            }
            let loaded = await ImageStore.shared.load(session, wall.name, kind, maxPixel: requestedCap)
            guard !Task.isCancelled, targetKey == key else { return }
            if let loaded {
                loadedKey = key
                loadedCap = cap
                image = loaded
            } else if !upgrading {
                loadedKey = key
                loadedCap = 0
                image = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, (loadedKey != targetKey || image == nil) { retry += 1 }
        }
    }

    /// 大图还没到时先用缩略图垫着。
    private var fallback: UIImage? {
        guard kind.isLarge else { return nil }
        return ImageStore.shared.cached(session, wall.name, kind == .image ? .hero : .image)
            ?? ImageStore.shared.cached(session, wall.name, .thumb)
    }
}

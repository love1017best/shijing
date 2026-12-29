import Foundation
import ImageIO
import UIKit

// MARK: - 磁盘缓存、占用统计与图片解码

extension ImageStore {
    /// 手机上存着的那张原图（离线时存相册 / 分享、预览兜底用）。
    nonisolated static func cachedOriginal(macID: String, name: String) -> URL? {
        guard let f = diskFile(macID, name, .original), FileManager.default.fileExists(atPath: f.path) else { return nil }
        return f
    }

    /// 按优先级定位本地磁盘缓存文件：`.image` 永远优先原图，其次才读 2732 宽大图；
    /// `.thumb` / `.hero` 优先读本档，离线缺少本档时回退原图。
    nonisolated static func preferredDiskFile(macID: String, name: String, kind: ImageKind, offline: Bool) -> URL? {
        let fm = FileManager.default
        for candidate in HighResCacheMode.diskLookupOrder(for: kind, offline: offline) {
            if let f = diskFile(macID, name, candidate), fm.fileExists(atPath: f.path) {
                return f
            }
        }
        return nil
    }

    /// 清理所有 Mac 子目录中同一张壁纸同时存在原图和大图时的冗余大图文件（保留原图，不动只有单份的文件）。
    nonisolated static func deduplicateOverlappingHighRes() {
        guard let root = rootDiskDir else { return }
        let fm = FileManager.default
        let subs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let origPrefix = ImageKind.original.cachePrefix + "-"
        let imagePrefix = ImageKind.image.cachePrefix + "-"
        for dir in subs {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let items = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            var origNames = Set<String>()
            for n in items where n.hasPrefix(origPrefix) {
                origNames.insert(String(n.dropFirst(origPrefix.count)))
            }
            guard !origNames.isEmpty else { continue }
            for n in items where n.hasPrefix(imagePrefix) {
                let stem = String(n.dropFirst(imagePrefix.count))
                if origNames.contains(stem) {
                    try? fm.removeItem(at: dir.appending(path: n))
                }
            }
        }
    }

    /// 壁纸列表变了：删掉这台 Mac 目录里不在这批里的缓存，并顺手清掉旧版本留在根目录的平铺文件。
    /// 按 Mac 分目录、按文件名认：切换 Mac 不互相清，同一张图换了批还在。
    nonisolated static func keepOnly(macID: String, names: [String]) {
        let fm = FileManager.default
        if let dir = diskDir(for: macID) {
            let prefixes = ImageKind.allCases.map { $0.cachePrefix + "-" }
            let wanted = Set(names.map { safeName($0) })
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            let stale = Set(ImageCachePruner.staleFileNames(
                in: items.map(\.lastPathComponent),
                prefixes: prefixes,
                keepSafeNames: wanted
            ))
            for u in items where stale.contains(u.lastPathComponent) {
                try? fm.removeItem(at: u)
            }
        }
        // 升级前缓存平铺在 images/ 根目录，清理普通文件但不动其他 Mac 的子目录
        purgeLegacyRootFiles()
    }

    /// 清理旧版本留在 images/ 根目录的平铺缓存文件，不动各台 Mac 的子目录。
    nonisolated static func purgeLegacyRootFiles() {
        guard let root = rootDiskDir else { return }
        let fm = FileManager.default
        let rootItems = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for u in rootItems {
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDir { try? fm.removeItem(at: u) }
        }
    }

    /// 清理此前异常退出可能残留在 tmp/originals/ 里的过期临时原图（超过 1 分钟未修改）。
    nonisolated static func purgeStaleTempOriginals() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: "originals", directoryHint: .isDirectory)
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let cutoff = Date().addingTimeInterval(-60)
        for u in items {
            let mtime = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff { try? fm.removeItem(at: u) }
        }
    }

    /// 列出某台 Mac 缓存目录里已有的文件名集合（单次列目录，供后台缓存跳过已存文件）。
    nonisolated static func existingFileNames(for macID: String) -> Set<String> {
        guard let dir = diskDir(for: macID) else { return [] }
        return Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
    }

    /// 某一档缓存的统计。
    struct KindUsage {
        var bytes: Int64 = 0 // 这一档占了多少
        var count = 0        // 目录里有几个文件
        var inBatch = 0      // 这一批里有多少张有这一档
    }

    /// 设置页、补齐要的磁盘统计：列一次目录、每张图 stat 一次，各档一起算出来。
    /// （以前分别调 diskUsage / cachedSize / viewableCount / cachedCount，一次刷新要列四遍目录）
    struct Usage {
        var used: Int64 = 0      // 这台 Mac 的缓存目录占了多少
        var totalUsed: Int64 = 0 // 全部 Mac 缓存目录合计占了多少（与缓存上限同口径）
        var viewable = 0         // 这一批里离线能看到大图的张数（有大图或原图都算）
        var kinds: [ImageKind: KindUsage] = [:]

        func data(_ kind: ImageKind) -> KindUsage { kinds[kind] ?? KindUsage() }
    }

    nonisolated static func usage(macID: String, names: [String], cachedOtherBytes: Int64? = nil) -> Usage {
        let fm = FileManager.default
        var u = Usage()
        var present: [ImageKind: Set<String>] = [:]
        if let dir = diskDir(for: macID) {
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            for f in items {
                let n = f.lastPathComponent
                let size = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                u.used += size
                guard let kind = ImageKind.allCases.first(where: { n.hasPrefix($0.cachePrefix + "-") }) else { continue }
                var d = u.kinds[kind] ?? KindUsage()
                d.bytes += size
                d.count += 1
                u.kinds[kind] = d
                present[kind, default: []].insert(n)
            }
        }
        // 加上其他 Mac 子目录的占用，确保设置页「已用 / 上限」与后台缓存上限口径一致；
        // 缓存进度刷新时可复用已量过的其他 Mac 占用，避免每 20 张重扫所有 Mac 目录。
        var total = u.used
        if let cachedOtherBytes {
            total += cachedOtherBytes
        } else if let root = rootDiskDir {
            let currentName = safeName(macID)
            let topItems = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for sub in topItems where sub.lastPathComponent != currentName {
                let isDir = (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir { total += directorySize(sub) }
            }
        }
        u.totalUsed = total
        // 这一批里每档存了多少张（文件名对得上才算）
        let imageName = ImageKind.image.cachePrefix + "-"
        let originalName = ImageKind.original.cachePrefix + "-"
        for name in names {
            let s = safeName(name)
            for kind in ImageKind.allCases where present[kind]?.contains(kind.cachePrefix + "-" + s) == true {
                var d = u.kinds[kind] ?? KindUsage()
                d.inBatch += 1
                u.kinds[kind] = d
            }
            // 离线能看到大图的：有 2732 宽的预览图或者原图都算（原图能本地缩出来）
            if present[.image]?.contains(imageName + s) == true || present[.original]?.contains(originalName + s) == true {
                u.viewable += 1
            }
        }
        return u
    }

    /// 整个图片缓存目录（所有 Mac 子目录合计）占了多少磁盘空间，补齐前用来对比全局缓存上限。
    /// 仅统计各 Mac 子目录，不把旧版可能残留的根目录散落文件算进去。
    nonisolated static func totalDiskUsage() -> Int64 {
        guard let root = rootDiskDir else { return 0 }
        let fm = FileManager.default
        let topItems = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var total: Int64 = 0
        for sub in topItems {
            let isDir = (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { total += directorySize(sub) }
        }
        return total
    }

    private nonisolated static func directorySize(_ dir: URL) -> Int64 {
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        for f in items {
            guard let vals = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    /// 清掉某台 Mac 的缓存（内存里的一起）。默认清除该 Mac 全部四档并移除目录。
    /// 下次连上电脑会从队列第一项开始慢慢补回来。
    func clear(macID: String, _ kinds: [ImageKind] = ImageKind.allCases) {
        stopPrefetchTask()
        prefetchPaused = false
        prefetchHitLimit = false
        prefetchDeferReason = nil
        prefetchDone = 0
        prefetchTotal = 0
        prefetchKind = Self.highResCacheMode.imageKind
        completedPrefetchKey = nil
        let clearAll = kinds.count == ImageKind.allCases.count
        if clearAll || kinds.contains(.thumb) {
            thumbCache.removeAllObjects()
        }
        if clearAll || kinds.contains(where: \.isLarge) {
            largeCache.removeAllObjects()
        }
        let prev = clearTask
        clearGen &+= 1
        clearTask = Task.detached(priority: .utility) {
            _ = await prev?.value
            if clearAll {
                if let dir = Self.diskDir(for: macID) {
                    try? FileManager.default.removeItem(at: dir)
                }
                Self.purgeLegacyRootFiles()
            } else {
                for kind in kinds { Self.removeFiles(macID, kind) }
            }
        }
    }

    nonisolated static func removeFiles(_ macID: String, _ kind: ImageKind) {
        guard let dir = diskDir(for: macID) else { return }
        let prefix = kind.cachePrefix + "-"
        let items = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for f in items where f.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: dir.appending(path: f))
        }
    }

    /// 删除指定壁纸某一档的磁盘缓存文件，返回释放的字节数。
    @discardableResult
    nonisolated static func removeDiskFile(_ macID: String, _ name: String, _ kind: ImageKind) -> Int64 {
        guard let f = diskFile(macID, name, kind) else { return 0 }
        let fm = FileManager.default
        guard fm.fileExists(atPath: f.path) else { return 0 }
        let size = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        try? fm.removeItem(at: f)
        return size
    }

    /// 将下载到临时位置的原图落盘，并顺手移除同名 `.image` 大图缓存，避免同一张图在磁盘存两份。
    nonisolated static func installOriginal(from tmp: URL, macID: String, name: String) -> (bytes: Int64, freedBytes: Int64)? {
        guard let f = diskFile(macID, name, .original) else { return nil }
        let fm = FileManager.default
        try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: f.path) { try? fm.removeItem(at: f) }
        guard (try? fm.moveItem(at: tmp, to: f)) != nil else { return nil }
        let bytes = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let freed = removeDiskFile(macID, name, .image)
        return (bytes, freed)
    }

    #if DEBUG
    /// 截图用（-demo -demoOffline）：把演示图写进磁盘缓存，
    /// 验证「离线时从磁盘读图」链路能够正常工作。
    func seedDiskCache(macID: String, names: [String], hero: String?) {
        demo = false
        // 只种网格里看得见的那几张：这一步是同步的，种太多启动会卡好几秒
        for n in names {
            guard let img = Self.demoImage(n, large: false),
                  let data = img.jpegData(compressionQuality: 0.7) else { continue }
            Self.writeDisk(macID, n, .thumb, data)
        }
        if let hero, let img = Self.demoImage(hero, large: true),
           let data = img.jpegData(compressionQuality: 0.7) {
            Self.writeDisk(macID, hero, .hero, data)
        }
        // 设置 › 离线 › 高清缓存那一行：按当前模式只种对应一档（绝不同时种大图和原图）
        let highKind = Self.highResCacheMode.imageKind
        for n in names.prefix(names.count / 2) {
            guard let img = Self.demoImage(n, large: true),
                  let data = img.jpegData(compressionQuality: 0.8) else { continue }
            Self.writeDisk(macID, n, highKind, data)
        }
    }
    #endif

    /// 缓存根目录：Application Support/拾景/images/<macID>/<种类>-<文件名>。
    nonisolated static var rootDiskDir: URL? { AppSupport.path("images") }

    nonisolated static func diskDir(for macID: String) -> URL? {
        guard !macID.isEmpty, let root = rootDiskDir else { return nil }
        return root.appending(path: safeName(macID), directoryHint: .isDirectory)
    }

    /// 文件名里可能带中文，直接用没问题，但 "/" 和 ":" 要换掉（不能做文件名）。
    nonisolated static func safeName(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    }

    nonisolated static func diskFile(_ macID: String, _ name: String, _ kind: ImageKind) -> URL? {
        guard !name.isEmpty, let dir = diskDir(for: macID) else { return nil }
        return dir.appending(path: "\(kind.cachePrefix)-\(safeName(name))", directoryHint: .notDirectory)
    }

    nonisolated static func readDisk(_ macID: String, _ name: String, _ kind: ImageKind) -> Data? {
        guard let f = diskFile(macID, name, kind) else { return nil }
        return try? Data(contentsOf: f)
    }

    /// 磁盘上有没有这一档（只看文件在不不在，不读内容）。
    nonisolated static func onDisk(_ macID: String, _ name: String, _ kind: ImageKind) -> Bool {
        guard let f = diskFile(macID, name, kind) else { return false }
        return FileManager.default.fileExists(atPath: f.path)
    }

    @discardableResult
    nonisolated static func writeDisk(_ macID: String, _ name: String, _ kind: ImageKind, _ data: Data) -> Bool {
        // 已有原图时不重复写入 2732 宽大图，避免单张壁纸在磁盘同时占两份空间
        if kind == .image, cachedOriginal(macID: macID, name: name) != nil {
            return false
        }
        guard let f = diskFile(macID, name, kind) else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: f, options: .atomic)
            if kind == .original {
                _ = removeDiskFile(macID, name, .image)
            }
            return true
        } catch {
            return false
        }
    }

    /// 在后台线程解码好，显示时不卡主线程。`maxPixel` 非空时先经 ImageIO 按上限下采样解码，减少大图内存占用。
    nonisolated static func decode(_ data: Data, maxPixel: Int? = nil) -> UIImage? {
        if let maxPixel, maxPixel > 0, let down = downsampleData(data, maxPixel: maxPixel) {
            return down
        }
        return UIImage(data: data)?.preparingForDisplay()
    }

    /// 直接从磁盘文件 URL 经 ImageIO 流式按 `maxPixel` 下采样解码，省去整文件读入 `Data` 的内存拷贝；
    /// 遇到无法直接下采样的格式时回退为整文件读取解码。
    nonisolated static func decodeDiskFile(_ url: URL, maxPixel: Int?) -> UIImage? {
        if let maxPixel, maxPixel > 0, let down = downsampleFile(url, maxPixel: maxPixel) {
            return down
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data, maxPixel: maxPixel)
    }

    /// 从内存图片字节直接用 ImageIO 按最长边下采样解码（不放大比上限小的图），顺带按 EXIF 转正。
    nonisolated static func downsampleData(_ data: Data, maxPixel: Int) -> UIImage? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts) else { return nil }
        return downsampleSource(src, maxPixel: maxPixel)
    }

    /// 按最长边缩小解码：直接从文件 URL 经 ImageIO 读取并下采样（JPEG 使用 DCT 缩放解码），
    /// 避免整张大图或原图全尺寸解进内存；顺带按 EXIF 转正，且不放大比上限小的图。
    nonisolated static func downsampleFile(_ url: URL, maxPixel: Int) -> UIImage? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts) else { return nil }
        return downsampleSource(src, maxPixel: maxPixel)
    }

    private nonisolated static func downsampleSource(_ src: CGImageSource, maxPixel: Int) -> UIImage? {
        guard maxPixel > 0 else { return nil }
        var limit = maxPixel
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let pw = props[kCGImagePropertyPixelWidth] as? Int,
           let ph = props[kCGImagePropertyPixelHeight] as? Int,
           pw > 0, ph > 0 {
            limit = min(maxPixel, max(pw, ph))
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg, scale: 1, orientation: .up)
    }

    /// 后台一次性生成大图预览的静态模糊氛围背景（缩到 64px 宽 + 3 趟可分离盒式模糊），
    /// 避免在 60–120Hz 手势帧上对全屏 3x 视图执行实时 `.blur(radius: 40)`。
    nonisolated static func blurredBackdrop(from image: UIImage) -> UIImage? {
        guard let cg = image.cgImage else { return image }
        let sw = cg.width, sh = cg.height
        guard sw > 0, sh > 0 else { return image }
        let w = min(64, sw)
        let h = max(1, sh * w / sw)
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 0, count: h * bytesPerRow)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok: Bool = buf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return image }
        var tmp = [UInt8](repeating: 0, count: buf.count)
        let r = 4
        let div = 2 * r + 1
        for _ in 0..<3 {
            // Horizontal pass
            for y in 0..<h {
                let row = y * bytesPerRow
                var sr = 0, sg = 0, sb = 0, sa = 0
                for dx in -r...r {
                    let x = min(max(dx, 0), w - 1)
                    let o = row + x * 4
                    sr += Int(buf[o]); sg += Int(buf[o + 1]); sb += Int(buf[o + 2]); sa += Int(buf[o + 3])
                }
                for x in 0..<w {
                    let o = row + x * 4
                    tmp[o] = UInt8(sr / div); tmp[o + 1] = UInt8(sg / div)
                    tmp[o + 2] = UInt8(sb / div); tmp[o + 3] = UInt8(sa / div)
                    let ro = row + min(max(x - r, 0), w - 1) * 4
                    let ao = row + min(max(x + r + 1, 0), w - 1) * 4
                    sr += Int(buf[ao]) - Int(buf[ro]); sg += Int(buf[ao + 1]) - Int(buf[ro + 1])
                    sb += Int(buf[ao + 2]) - Int(buf[ro + 2]); sa += Int(buf[ao + 3]) - Int(buf[ro + 3])
                }
            }
            // Vertical pass
            for x in 0..<w {
                let col = x * 4
                var sr = 0, sg = 0, sb = 0, sa = 0
                for dy in -r...r {
                    let y = min(max(dy, 0), h - 1)
                    let o = y * bytesPerRow + col
                    sr += Int(tmp[o]); sg += Int(tmp[o + 1]); sb += Int(tmp[o + 2]); sa += Int(tmp[o + 3])
                }
                for y in 0..<h {
                    let o = y * bytesPerRow + col
                    buf[o] = UInt8(sr / div); buf[o + 1] = UInt8(sg / div)
                    buf[o + 2] = UInt8(sb / div); buf[o + 3] = UInt8(sa / div)
                    let ro = min(max(y - r, 0), h - 1) * bytesPerRow + col
                    let ao = min(max(y + r + 1, 0), h - 1) * bytesPerRow + col
                    sr += Int(tmp[ao]) - Int(tmp[ro]); sg += Int(tmp[ao + 1]) - Int(tmp[ro + 1])
                    sb += Int(tmp[ao + 2]) - Int(tmp[ro + 2]); sa += Int(tmp[ao + 3]) - Int(tmp[ro + 3])
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(buf) as CFData),
              let outCG = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bytesPerRow, space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return image }
        return UIImage(cgImage: outCG, scale: 1, orientation: .up)
    }

    /// 演示用的风景色块：按文件名挑颜色，上深下浅，画一道山的轮廓。
    nonisolated static func demoImage(_ name: String, large: Bool) -> UIImage? {
        var h: UInt32 = 2166136261
        for b in name.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        let hue = CGFloat(h % 360) / 360
        let size = large ? CGSize(width: 1600, height: 900) : CGSize(width: 360, height: 203)
        let r = UIGraphicsImageRenderer(size: size)
        return r.image { ctx in
            let cg = ctx.cgContext
            let top = UIColor(hue: hue, saturation: 0.55, brightness: 0.45, alpha: 1)
            let bottom = UIColor(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.35, brightness: 0.95, alpha: 1)
            let grad = CGGradient(colorsSpace: nil, colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1])!
            cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 0, y: size.height))
            let peaks = 3 + Int(h % 3)
            for i in 0...peaks * 2 {
                let x = size.width * CGFloat(i) / CGFloat(peaks * 2)
                let y = size.height * (i % 2 == 0 ? 0.78 : 0.45 + CGFloat((h >> UInt32(i)) % 20) / 100)
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            UIColor(hue: hue, saturation: 0.5, brightness: 0.25, alpha: 0.85).setFill()
            path.fill()
        }
    }
}

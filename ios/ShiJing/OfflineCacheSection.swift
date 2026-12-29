import SwiftUI

/// 离线缓存：将这一批壁纸的缩略图、横幅以及当前选定的高清档（原图或预览图二选一）存到手机上。
/// 一个队列、一个上限：超过「缓存上限」就不再往后存。这些都是手机本地的设置，不用连电脑也能改。
struct OfflineCacheSection: View {
    let session: RemoteSession
    @State private var usage: ImageStore.Usage?
    @State private var refreshTask: Task<Void, Never>?
    @State private var otherMacsBytes: Int64?
    @State private var otherMacsForID: UUID?
    @State private var isVisible = false
    @Environment(\.isTabActive) private var tabActive
    @AppStorage(ImageStore.cacheLimitKey) private var limitGB = ImageStore.defaultCacheLimitGB
    @AppStorage(ImageStore.cacheOriginalsKey) private var keepOriginals = false

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private var store: ImageStore { .shared }
    private var total: Int { session.walls.count }
    private var highResMode: HighResCacheMode { HighResCacheMode(originalsEnabled: keepOriginals) }

    private var highResModeBinding: Binding<HighResCacheMode> {
        Binding(
            get: { highResMode },
            set: { keepOriginals = $0.originalsEnabled }
        )
    }

    /// 这一批是否还有未存齐的档位：缩略图、横幅（桌面支持时）、以及当前选中的高清档位（原图或预览图）。
    private var missing: Bool {
        guard total > 0 else { return false }
        if (usage?.data(.thumb).inBatch ?? 0) < total { return true }
        if session.heroName != nil, (usage?.data(.hero).inBatch ?? 0) < total { return true }
        return (usage?.data(highResMode.imageKind).inBatch ?? 0) < total
    }

    var body: some View {
        Section {
            Group {
                Picker(selection: highResModeBinding) {
                    Text("原图").tag(HighResCacheMode.original)
                    Text("预览图").tag(HighResCacheMode.preview)
                } label: {
                    HelpLabel(
                        "高清缓存",
                        "原图：缓存图库原始文件，大图预览按屏幕清晰度直接解码，离线可存相册和分享。\n预览图：缓存高清预览图，占用空间更少；离线不支持存相册和分享原图。\n两种模式互斥，在线切换会清理上一档缓存并重新缓存。"
                    )
                }
                .onChange(of: keepOriginals) { _, on in
                    store.switchHighResMode(to: HighResCacheMode(originalsEnabled: on), for: session)
                    refresh()
                }

                // 三档缓存各一行：缩略图、横幅、当前模式对应的高清档（原图与预览图互斥，不再并列两行）
                cacheRow(.thumb, "缩略图缓存", "壁纸网格中显示的缩略图。")
                cacheRow(.hero, "横幅缓存", "概览顶部轮播用的横幅图，这一批每张都会缓存。")
                if highResMode == .original {
                    cacheRow(.original, "原图缓存", "图库里的原始文件，查看大图时直接按屏幕清晰度解码，离线可存相册和分享。")
                } else {
                    cacheRow(.image, "大图缓存", "查看大图时用的高清预览图，占用空间比原图更少。")
                }

                if tabActive && isVisible {
                    OfflinePrefetchStatusRow(
                        session: session,
                        missing: missing,
                        onPause: {
                            store.pausePrefetch()
                            refresh()
                        },
                        onFill: {
                            store.prefetch(session, force: true)
                            refresh()
                        },
                        onProgressTick: { refresh(fullScan: false) }
                    )
                } else {
                    HStack {
                        Text(missing ? "尚未缓存完" : "全部存好了").foregroundStyle(.secondary)
                        Spacer()
                    }
                }

                Stepper(value: $limitGB, in: 1...50) {
                    Text("缓存上限 \(limitGB) GB")
                }
                .onChange(of: limitGB) { _, _ in
                    guard !session.offline, !session.walls.isEmpty else { refresh(); return }
                    if !store.prefetching { store.prefetch(session, force: true) } // 上限调大了，接着往下存
                    refresh()
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("已用 \(bytes(usage?.totalUsed)) / \(limitGB) GB")
                        Spacer()
                        Button("清除") {
                            store.clear(macID: session.macID.uuidString)
                            refresh()
                        }
                        .disabled((usage?.used ?? 0) == 0)
                    }
                    ProgressView(value: fraction)
                    if let u = usage, u.totalUsed > u.used {
                        Text("其中这台 Mac 占 \(bytes(u.used))，其余为其他 Mac 缓存")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let u = usage {
                        let legacyBytes = u.data(highResMode.exclusiveOtherKind).bytes
                        if legacyBytes > 0 {
                            Text("含上一模式暂留缓存 \(bytes(legacyBytes))，连接电脑后自动替换")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .task(id: "\(session.macID)|\(tabActive)") {
                guard tabActive else { return }
                refresh(fullScan: true)
            }
            .onAppear {
                isVisible = true
            }
            .onChange(of: session.wallsRev) { _, _ in
                if isVisible && tabActive { refresh(fullScan: false) }
            }
            .onChange(of: store.prefetching) { _, running in
                if !running, isVisible && tabActive { refresh(fullScan: false) }
            }
            .onDisappear {
                isVisible = false
                refreshTask?.cancel()
                refreshTask = nil
            }
        } header: {
            HelpHeader("离线", "离线时可浏览上次同步的壁纸与状态；更换批次后自动清理旧批次缓存。\n高清缓存仅保留原图或预览图其中一档，达到缓存上限后自动停止。")
        }
    }

    /// 一档缓存一行：标签旁的问号说明这一档做什么用。
    private func cacheRow(_ kind: ImageKind, _ title: String, _ help: String) -> some View {
        LabeledContent {
            Text(cacheDetail(kind)).foregroundStyle(.secondary)
        } label: {
            HelpLabel(title, help)
        }
    }

    private func cacheDetail(_ kind: ImageKind) -> String {
        guard let usage else { return "正在统计…" }
        let d = usage.data(kind)
        let size = bytes(d.bytes)
        guard total > 0 else { return "—" }
        return "\(d.inBatch) / \(total) 张 · \(size)"
    }

    private var fraction: Double {
        guard limitGB > 0, let used = usage?.totalUsed, used > 0 else { return 0 }
        return min(1, Double(used) / Double(limitGB * 1_000_000_000))
    }

    private func bytes(_ n: Int64?) -> String {
        guard let n else { return "…" }
        return n == 0 ? "没有" : Self.byteFormatter.string(fromByteCount: n)
    }

    private func refresh(fullScan: Bool = true) {
        refreshTask?.cancel()
        let macUUID = session.macID
        let macID = macUUID.uuidString
        let names = session.walls.map(\.name)
        let cachedOther: Int64? = (!fullScan && otherMacsForID == macUUID) ? otherMacsBytes : nil
        refreshTask = Task {
            // 刚点过「清除」或切换模式清理旧档时等文件删完再数，不然显示的还是清之前的大小
            await store.waitForClear()
            guard !Task.isCancelled else { return }
            // 一次量完：列一遍目录就有各档的张数和大小，不用一档列一遍
            let result = await Task.detached(priority: .utility) {
                ImageStore.usage(macID: macID, names: names, cachedOtherBytes: cachedOther)
            }.value
            guard !Task.isCancelled else { return }
            usage = result
            if cachedOther == nil {
                otherMacsBytes = max(0, result.totalUsed - result.used)
                otherMacsForID = macUUID
            }
        }
    }
}

/// 仅在「设置 › 这台手机」可见且处于活动标签页时挂载的预取状态行：
/// 将高频变化的 `prefetchDone` 订阅隔离在此，避免设置页离屏时每缓存一张图都重算整组 Section。
private struct OfflinePrefetchStatusRow: View {
    let session: RemoteSession
    let missing: Bool
    let onPause: () -> Void
    let onFill: () -> Void
    let onProgressTick: () -> Void

    private var store: ImageStore { .shared }

    var body: some View {
        HStack {
            if store.prefetching { ProgressView().controlSize(.small) }
            Text(statusText).foregroundStyle(.secondary)
            Spacer()
            if store.prefetching {
                Button("暂停", action: onPause)
            } else {
                Button("补齐", action: onFill)
                    .disabled(session.offline || session.walls.isEmpty || (!missing && !store.prefetchHitLimit))
            }
        }
        .onChange(of: store.prefetchDone) { _, new in
            // 存的过程中不用每张都数一遍文件，隔一阵更新一次；清零或重置为 0 时不触发额外扫描
            if new > 0 && new % 20 == 0 { onProgressTick() }
        }
    }

    private var statusText: String {
        if store.prefetching {
            let label = store.prefetchKind == .original ? "原图" : "大图"
            return "正在缓存\(label) \(store.prefetchDone) / \(store.prefetchTotal) 张"
        }
        if store.prefetchHitLimit { return "已达缓存上限，其余图片未缓存" }
        if store.prefetchPaused { return "已暂停" }
        if missing, let reason = store.prefetchDeferReason { return reason.statusText }
        if missing { return "尚未缓存完" }
        return "全部存好了"
    }
}

import SwiftUI

/// 「记录」页的三栏（电脑上分别在日志区、「删除记录」页、图库页）。
enum RecordsGroup: String, CaseIterable {
    case log, deletions, excluded

    var title: String {
        switch self {
        case .log: "运行日志"
        case .deletions: "删除记录"
        case .excluded: "不再选"
        }
    }
}

/// 「记录」页：运行日志、删除记录、不再选名单。和设置页一样用一条分段控件切三栏（左右滑也能切），
/// 选过哪一栏会记住——原来是指向三个二级页的菜单，用户觉得没必要多这一层（v0.3.171）。
struct RecordsPage: View {
    let session: RemoteSession
    @AppStorage("recordsGroup") private var groupRaw = RecordsGroup.log.rawValue

    var body: some View {
        Group {
            if session.hasState {
                if session.hasSettings { // 第 3 期的接口，旧版桌面端没有
                    SegmentedPagerView(
                        groups: RecordsGroup.allCases,
                        pickerLabel: "记录分类",
                        selection: $groupRaw,
                        title: \.title
                    ) { g in
                        Group {
                            switch g {
                            case .log: LogView(session: session)
                            case .deletions: DeletionsView(session: session)
                            case .excluded: ExcludedView(session: session)
                            }
                        }
                        .contentWidthCap(max: 680)
                    }
                } else {
                    List {
                        Section {
                            Text("电脑上的拾景版本较旧，升级后才能看到记录。")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentWidthCap(max: 680)
                }
            } else {
                ConnectionFallback(session: session)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("记录")
        .navigationBarTitleDisplayMode(.inline)
        .connectionToolbar(session)
        .onAppear {
            #if DEBUG
            // 截图用：-demoLog / -demoDeletions / -demoExcluded 直接打开那一栏
            let args = ProcessInfo.processInfo.arguments
            for g in RecordsGroup.allCases where args.contains("-demo" + g.rawValue.capitalized) {
                groupRaw = g.rawValue
            }
            #endif
        }
    }
}

// MARK: - 三个记录页共用的取数

/// 一次取数的结果：拿到的是电脑上的新数据，还是手机上存的那份（`syncedAt` 非空）。
struct RecordLoad<T> {
    var value: T?
    var syncedAt: Date?
    var error: String?
}

/// 三个记录页的取数逻辑是一样的：连得上就取电脑上的；取不到（或者离线）读手机上存的那份；
/// 都没有时给一句说明。日志、删除记录、不再选只是接口和文案不同。
@MainActor
func loadRecord<T: Codable & Sendable>(
    _ session: RemoteSession,
    _ kind: RecordsKind,
    offlineNote: String,
    online: (APIClient) async throws -> T
) async -> RecordLoad<T> {
    if !session.offline {
        do {
            return RecordLoad(value: try await session.request(online), syncedAt: nil, error: nil)
        } catch {
            // 刚连不上：`request` 已经把连接状态改成离线，接着看有没有存下来的副本。
            // 错误写进 RecordLoad.error 显示在页面上，不再额外弹全局提示
            if let c: OfflineStore.Cached<T> = await OfflineStore.shared.loadRecord(session.macID.uuidString, kind) {
                return RecordLoad(value: c.value, syncedAt: c.at, error: nil)
            }
            return RecordLoad(value: nil, syncedAt: nil, error: RemoteSession.describe(error))
        }
    }
    if let c: OfflineStore.Cached<T> = await OfflineStore.shared.loadRecord(session.macID.uuidString, kind) {
        return RecordLoad(value: c.value, syncedAt: c.at, error: nil)
    }
    return RecordLoad(value: nil, syncedAt: nil, error: offlineNote)
}

/// 记录页顶部的一行：显示的是手机上存的副本时，说明那份是什么时候同步的（定时刷新相对时间）。
struct RecordsCacheNote: View {
    let session: RemoteSession
    let at: Date

    var body: some View {
        TimelineView(RelativeTimeTimelineSchedule(since: at)) { ctx in
            Label {
                Text(session.offline
                     ? "离线 · 上次同步于 \(DashboardView.ago(at, now: ctx.date))"
                     : "无法连接电脑 · 显示的是 \(DashboardView.ago(at, now: ctx.date))同步的副本")
            } icon: {
                Image(systemName: "wifi.slash").foregroundStyle(.orange)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }
}

/// 不在 List 里的页面（日志、空状态）用的顶部说明：一行提示 + 分隔线（宽屏时与下方 680pt 日志内容左对齐）。
struct RecordsCacheHeader: View {
    let session: RemoteSession
    let at: Date?

    var body: some View {
        if let at {
            VStack(spacing: 0) {
                RecordsCacheNote(session: session, at: at)
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                Divider()
            }
        }
    }
}

extension View {
    /// List 里的版本：把「显示的是副本」作为一个分组放在最上面。
    @ViewBuilder
    func recordsCacheSection(_ session: RemoteSession, _ at: Date?) -> some View {
        if let at {
            Section {
                RecordsCacheNote(session: session, at: at)
            }
        }
    }
}

// MARK: - 运行日志

/// 电脑上的完整运行日志，运行中每 2 秒刷新、自动滚到底；支持「只看问题」筛选与一键复制原文。
/// 连不上电脑时显示手机上存的那份（连上时、换完一批后自动更新）。
struct LogView: View {
    let session: RemoteSession
    @State private var lines: [String]?
    @State private var error: String?
    /// 显示的是存下来的副本时，那份是什么时候同步的
    @State private var syncedAt: Date?
    @State private var problemsOnly = false
    @State private var rows: [LogFilterLogic.IndexedLine] = []
    @State private var problemCount = 0
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @Environment(\.isTabActive) private var tabActive
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let lines {
                if lines.isEmpty {
                    VStack(spacing: 0) {
                        RecordsCacheHeader(session: session, at: syncedAt)
                        ContentUnavailableView("暂无日志", systemImage: "text.alignleft",
                                               description: Text("电脑上的拾景本次启动后尚未运行。"))
                    }
                } else {
                    VStack(spacing: 0) {
                        RecordsCacheHeader(session: session, at: syncedAt)
                        toolbar(lines: lines)
                        if problemsOnly && problemCount == 0 {
                            ContentUnavailableView("没有警告、错误或删除", systemImage: "checkmark.circle")
                        } else {
                            ScrollViewReader { proxy in
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 3) {
                                        ForEach(rows) { row in
                                            Text(row.text)
                                                .font(.footnote.monospaced())
                                                .foregroundStyle(Self.color(row))
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .id(row.id)
                                        }
                                    }
                                    .textSelection(.enabled)
                                    .padding()
                                }
                                .onAppear { scrollToBottom(proxy) }
                                .onChange(of: rows.last?.id) { _, _ in
                                    withAnimation { scrollToBottom(proxy) }
                                }
                            }
                        }
                    }
                }
            } else if let error {
                ContentUnavailableView("读不到日志", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView()
            }
        }
        .task(id: "\(session.isRunning)|\(session.offline)|\(tabActive)|\(scenePhase == .active)") {
            guard tabActive, scenePhase == .active else { return }
            repeat {
                await load()
                guard session.isRunning, !session.offline, !Task.isCancelled else { break }
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
        .onChange(of: problemsOnly) { _, _ in rebuildRows() }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .refreshable { await load() }
    }

    private func toolbar(lines: [String]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                filterChip(title: "全部", active: !problemsOnly) {
                    problemsOnly = false
                }
                filterChip(title: "只看问题 \(problemCount)", active: problemsOnly) {
                    problemsOnly = true
                }
                Spacer(minLength: 8)
                Button {
                    UIPasteboard.general.string = lines.joined(separator: "\n")
                    copied = true
                    copyResetTask?.cancel()
                    copyResetTask = Task {
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("复制全部日志原文")
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            Divider()
        }
    }

    private func filterChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .foregroundStyle(active ? Color.white : Color.primary)
                .background(active ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? [.isSelected] : [])
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if let lastID = rows.last?.id {
            proxy.scrollTo(lastID, anchor: .bottom)
        }
    }

    private func rebuildRows() {
        guard let lines else {
            rows = []
            problemCount = 0
            return
        }
        let built = LogFilterLogic.buildRows(from: lines, problemsOnly: problemsOnly)
        rows = built.rows
        problemCount = built.problemCount
    }

    private func load() async {
        let r = await loadRecord(session, .log,
                                 offlineNote: "暂无本地缓存，连接电脑后自动同步。") {
            try await session.fetchLog($0)
        }
        lines = r.value
        syncedAt = r.syncedAt
        error = r.error
        rebuildRows()
    }

    static func color(_ row: LogFilterLogic.IndexedLine) -> Color {
        switch row.kind {
        case .error: .red
        case .delete: LogFilterLogic.isDeletedLine(row.text) ? .red : .orange
        case .warn: .orange
        case .runHeader: .accentColor
        case .stop: .secondary
        case .skip, .normal: .primary
        }
    }
}

// MARK: - 删除记录

/// 删除记录：从图库里删掉的原图，按天分组（可以折叠），新的在前；
/// 顶上的标签可以只看筛选删的、只看手动删的，也可以两个都选（等于全看）。
/// 连不上电脑时显示手机上存的那份（连上时、换完一批后自动更新）。
struct DeletionsView: View {
    let session: RemoteSession
    @State private var list: DeletionList?
    @State private var error: String?
    /// 显示的是存下来的副本时，那份是什么时候同步的
    @State private var syncedAt: Date?
    @Environment(\.isTabActive) private var tabActive
    /// 选中的标签：空着就是全部
    @State private var kinds: Set<Kind> = []
    /// 折叠起来的日期（默认都展开）
    @State private var collapsedDays: Set<Date> = []
    /// 缓存按天分组与格式化标题，避免每次展开折叠或无关刷新对全量记录重跑 Calendar.startOfDay
    @State private var dayGroups: [DayGroup] = []

    struct DayGroup: Identifiable {
        let day: Date
        let dayText: String
        let countText: String
        let items: [Deletion]
        var id: Date { day }
    }

    /// 记录的类型标签（两个可以同时选）
    enum Kind: Hashable { case filter, manual }
    /// 桌面端 core.ReasonManual 写的就是这个词，其余（包括没有原因的旧日志）都算筛选删的
    private static let manualReason = "手动删除"

    private var pendingCount: Int { session.pendingCount }

    @ViewBuilder
    private var pendingEntrySection: some View {
        if pendingCount > 0 {
            Section {
                NavigationLink {
                    PendingQueueView(session: session)
                } label: {
                    NoticeRow(icon: "clock", title: "电脑上排队删除 \(pendingCount) 张",
                              detail: session.offline
                                  ? "图库连接后电脑会自动删除。离线时可查看清单，连接电脑后再取消。"
                                  : "图库未连接时记录的待删原图，图库连接后自动删除；点开可逐条或全部取消。")
                }
            } header: {
                Text("待删除原图")
            }
        }
    }

    var body: some View {
        Group {
            if let list {
                if list.items.isEmpty && pendingCount == 0 {
                    VStack(spacing: 0) {
                        RecordsCacheHeader(session: session, at: syncedAt)
                        ContentUnavailableView("没有删除过原图", systemImage: "trash.slash")
                    }
                } else {
                    List {
                        recordsCacheSection(session, syncedAt)
                        pendingEntrySection
                        if list.items.isEmpty {
                            Section {
                                Text("尚无已完成的删除记录。").foregroundStyle(.secondary)
                            }
                        } else {
                            Section {
                                HStack(spacing: 8) {
                                    chip(.filter, "筛选删除", count: list.filter ?? counted(list.items, .filter))
                                    chip(.manual, "手动删除", count: list.manual ?? counted(list.items, .manual))
                                    Spacer()
                                }
                            } footer: {
                                Text(note(list))
                            }
                            if dayGroups.isEmpty {
                                Text("没有符合筛选的记录。").foregroundStyle(.secondary)
                            }
                            ForEach(dayGroups) { g in
                                let open = !collapsedDays.contains(g.day)
                                Section {
                                    if open {
                                        ForEach(g.items) { d in
                                            row(d)
                                        }
                                    }
                                } header: {
                                    // 标题自己画箭头、自己收合：Section(isExpanded:) 在这个样式下不显示箭头，看不出来能折
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            if open { collapsedDays.insert(g.day) } else { collapsedDays.remove(g.day) }
                                        }
                                    } label: {
                                        HStack(spacing: 8) {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(g.dayText)
                                                    .font(.footnote.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                Text(g.countText)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .monospacedDigit()
                                            }
                                            Spacer()
                                            Image(systemName: open ? "chevron.down" : "chevron.right")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .textCase(nil)
                                    .accessibilityLabel("\(g.dayText)，\(g.countText)，\(open ? "点击收起" : "点击展开")")
                                }
                            }
                            if list.total > list.items.count {
                                Text("只显示最近 \(list.items.count) 条，共 \(list.total) 条；完整记录在电脑上的「删除记录」页。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if let error {
                ContentUnavailableView("无法读取删除记录", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView()
            }
        }
        // 仅在记录页激活时响应状态变化，避免离屏时重复请求并在主线程按天分组全量删除记录
        .task(id: "\(tabActive)|\(session.offline)|\(session.lastRunAt)") {
            guard tabActive else { return }
            await load()
        }
        .onChange(of: kinds) { _, _ in rebuildGroups() }
        .refreshable { await load() }
    }

    private func row(_ d: Deletion) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(d.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(d.date, format: .dateTime.hour().minute())
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if let r = d.reason, !r.isEmpty {
                Text(r).font(.caption).foregroundStyle(.orange)
            }
            Text(d.dir).font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.head)
        }
    }

    /// 一个类型标签：点一下选中，再点取消；两个都选等于全看。
    private func chip(_ k: Kind, _ title: String, count: Int) -> some View {
        let on = kinds.contains(k)
        return Button {
            if on { kinds.remove(k) } else { kinds.insert(k) }
        } label: {
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.medium))
                Text("\(count)").font(.caption).monospacedDigit()
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .foregroundStyle(on ? Color.white : Color.primary)
            .background(on ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) \(count) 张")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// 旧版桌面端没推两类张数时，按已经拿到的记录数
    private func counted(_ items: [Deletion], _ k: Kind) -> Int {
        items.reduce(0) { $0 + (kindsOf($1) == k ? 1 : 0) }
    }

    private func kindsOf(_ d: Deletion) -> Kind {
        d.reason == Self.manualReason ? .manual : .filter
    }

    /// 顶上的说明：两类的数量（旧版桌面端没推就没有）和各自的含义
    private func note(_ list: DeletionList) -> String {
        var head = ""
        if let f = list.filter, let m = list.manual {
            head = "记录里筛选删除 \(f) 张、手动删除 \(m) 张。"
        }
        return head + "筛选删除为竖屏、接近正方形或分辨率不足的图片；手动删除是在预览或手机上点击「删除图库里的原图」删除的。"
    }

    /// 把标签的选择套到记录上：没选标签就全看，选了的类型都留下。
    /// 没有原因的旧日志算筛选删的，和电脑上的计数一致。
    private func shown(_ items: [Deletion]) -> [Deletion] {
        guard !kinds.isEmpty else { return items }
        return items.filter { kinds.contains(kindsOf($0)) }
    }

    private func rebuildGroups() {
        guard let list else {
            dayGroups = []
            return
        }
        let items = shown(list.items)
        let cal = Calendar.current
        var raw: [(day: Date, items: [Deletion])] = []
        for d in items {
            let day = cal.startOfDay(for: d.date)
            if raw.last?.day == day { raw[raw.count - 1].items.append(d) } else { raw.append((day, [d])) }
        }
        let now = Date()
        dayGroups = raw.map { g in
            var filterCount = 0
            var manualCount = 0
            for item in g.items {
                if kindsOf(item) == .manual { manualCount += 1 } else { filterCount += 1 }
            }
            return DayGroup(
                day: g.day,
                dayText: DeletionDaySummaryLogic.dayHeading(for: g.day, now: now, calendar: cal),
                countText: DeletionDaySummaryLogic.countText(filter: filterCount, manual: manualCount),
                items: g.items
            )
        }
    }

    private func load() async {
        let r = await loadRecord(session, .deletions,
                                 offlineNote: "暂无本地缓存，连接电脑后自动同步。") {
            try await session.fetchDeletions($0)
        }
        list = r.value
        syncedAt = r.syncedAt
        error = r.error
        rebuildGroups()
    }
}

// MARK: - 不再选

/// 「不再选」名单：以后采样会跳过的原图。左滑恢复一张，或者全部恢复。
struct ExcludedView: View {
    let session: RemoteSession
    @State private var items: [ExcludedItem]?
    @State private var error: String?
    @State private var confirmAll = false
    @State private var restoring: Set<String> = []
    /// 显示的是存下来的副本时，那份是什么时候同步的
    @State private var syncedAt: Date?
    @Environment(\.isTabActive) private var tabActive

    var body: some View {
        Group {
            if let items {
                if items.isEmpty {
                    VStack(spacing: 0) {
                        RecordsCacheHeader(session: session, at: syncedAt)
                        ContentUnavailableView("没有不再选的图片", systemImage: "checkmark.circle",
                                               description: Text("在大图预览里点「不再选它」的原图会出现在这里。"))
                    }
                } else {
                    List {
                        recordsCacheSection(session, syncedAt)
                        Section {
                            ForEach(items) { it in
                                let busy = restoring.contains(it.path)
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(it.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                                        Text(it.folder).font(.caption2).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.head)
                                    }
                                    Spacer()
                                    if busy {
                                        ProgressView()
                                    } else {
                                        Button("恢复") { Task { await restore([it.path]) } }
                                            .buttonStyle(.borderless)
                                            .disabled(session.offline)
                                    }
                                }
                                .swipeActions {
                                    Button("恢复") { Task { await restore([it.path]) } }
                                        .tint(.accentColor)
                                        .disabled(session.offline || busy)
                                }
                                .contextMenu {
                                    Button("恢复，以后可以再选到", systemImage: "arrow.uturn.backward") {
                                        Task { await restore([it.path]) }
                                    }
                                    .disabled(session.offline || busy)
                                }
                            }
                        } header: {
                            Text("共 \(items.count) 张")
                        } footer: {
                            Text(session.offline
                                 ? "离线时只能查看，连接电脑后再恢复。"
                                 : "恢复后，这些原图下次换壁纸会重新参与采样。\n点右侧「恢复」或左滑可以单张恢复。")
                        }
                        // 「全部恢复」放在列表末尾：原来在导航栏右下角，三栏并排后 tab 页的 toolbar
                        // 会叠到别的栏上，放在这里也更容易看见
                        Section {
                            Button {
                                confirmAll = true
                            } label: {
                                Label("全部恢复（\(items.count) 张）", systemImage: "arrow.uturn.backward")
                            }
                            .disabled(session.offline || !restoring.isEmpty)
                            .confirmationDialog("恢复全部 \(items.count) 张？", isPresented: $confirmAll, titleVisibility: .visible) {
                                Button("全部恢复") { Task { await restore(nil) } }
                                Button("取消", role: .cancel) {}
                            }
                        }
                    }
                }
            } else if let error {
                ContentUnavailableView("读不到名单", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView()
            }
        }
        // 仅在记录页激活时响应状态变化，避免切在概览/设置页时离屏重复拉取不再选名单
        .task(id: "\(tabActive)|\(session.offline)|\(session.lastRunAt)|\(session.excludedCount)") {
            guard tabActive else { return }
            await load()
        }
        .refreshable { await load() }
    }

    private func load() async {
        let r = await loadRecord(session, .excluded,
                                 offlineNote: "暂无本地缓存，连接电脑后自动同步。") {
            try await session.fetchExcluded($0)
        }
        items = r.value
        syncedAt = r.syncedAt
        error = r.error
    }

    private func restore(_ paths: [String]?) async {
        guard !session.offline else {
            session.actionError = "未连接电脑时无法恢复，连接后再试。"
            return
        }
        let keys = paths ?? (items?.map(\.path) ?? [])
        for k in keys { restoring.insert(k) }
        defer { for k in keys { restoring.remove(k) } }
        do {
            withAnimation { items = nil == paths ? [] : items?.filter { !paths!.contains($0.path) } }
            items = try await session.request { try await $0.restoreExcluded(paths) }
            Task { await session.refreshRecordsCache() } // 名单变了，离线时看的那份也跟着更新
        } catch {
            session.actionError = RemoteSession.describe(error)
            await load()
        }
    }
}

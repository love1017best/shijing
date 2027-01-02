import SwiftUI

/// 「设置」页：分两类——「电脑上的拾景」（改的是电脑，改完电脑上的设置页同步变、自动保存）
/// 和「这台手机」（离线缓存、待处理操作这些手机自己的东西）。顶部用分段控件切换，选过哪一类会记住。
/// 旧版桌面端不推 settings，电脑那一类就只读显示。
struct SettingsPage: View {
    let session: RemoteSession
    /// 每次张数的草稿：步进器连点时先改这里，停手 0.8 秒再发给电脑
    @State private var draftCount: Int?
    @State private var countTask: Task<Void, Never>?
    /// 自定义分辨率的草稿：同上，攒一会儿再发；customResolution 记住用户从预设切到「自定义」但还没改数值的状态
    @State private var draftW: Int?
    @State private var draftH: Int?
    @State private var widthText = ""
    @State private var heightText = ""
    @FocusState private var focusedResField: ResolutionField?
    @State private var resTask: Task<Void, Never>?
    @State private var customResolution = false

    private enum ResolutionField: Hashable { case width, height }
    /// 设置分三类：mac = 电脑上的拾景（遥控改的），phone = 这台手机（离线缓存等），about = 版本和签名
    @AppStorage("settingsGroup") private var groupRaw = "mac"
    @AppStorage(WallPreview.swipeHapticsKey) private var previewSwipeHaptics = true
    @State private var confirmCancelAllPending = false

    var body: some View {
        Group {
            if let slice = session.settingsSlice {
                #if DEBUG
                // 截图用：-demoOfflineCache 只摆离线这一组（设置页太长，模拟器里不好滚到最下面）；
                // -demoQueue 只摆「待处理操作」这一组（点进去是专门的页面）；
                // -demoLibrary 只摆「图库 / 待删除」两组（配 -demoPending 看电脑上排队的删除）
                if let demo = demoPage(slice) {
                    demo
                } else {
                    pager(slice)
                }
                #else
                pager(slice)
                #endif
            } else {
                ConnectionFallback(session: session)
            }
        }
        .frame(width: demoWidth, height: demoHeight)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            #if DEBUG
            // 截图用：-demoAbout 直接切到「关于」这一栏，-demoMacGroup 切回「电脑上的拾景」
            if ProcessInfo.processInfo.arguments.contains("-demoAbout") { groupRaw = SettingsGroup.about.rawValue }
            if ProcessInfo.processInfo.arguments.contains("-demoMacGroup") { groupRaw = SettingsGroup.mac.rawValue }
            if ProcessInfo.processInfo.arguments.contains("-demoPhoneGroup") { groupRaw = SettingsGroup.phone.rawValue }
            #endif
        }
        .onDisappear {
            flushPendingEdits()
            customResolution = false
        }
        .toolbar {
            if session.savingSettings {
                ToolbarItem(placement: .automatic) { ProgressView() } // 正在把改动发给电脑
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedResField = nil }
            }
        }
        .connectionToolbar(session)
    }

    /// 截图用：-demoWidth 951 -demoHeight 560 按指定尺寸排版（模拟器里没法把 Duo 展开，
    /// 借大屏模拟器按内屏的尺寸看排版；内屏是 951×669，扣掉状态栏、导航栏和切换栏约 560 高）。
    private var demoWidth: CGFloat? { demoSize("-demoWidth") }
    private var demoHeight: CGFloat? { demoSize("-demoHeight") }

    private func demoSize(_ name: String) -> CGFloat? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: name), i + 1 < args.count { return CGFloat(Double(args[i + 1]) ?? 0) }
        #endif
        return nil
    }

    /// 三栏并排，左右滑也能切换（分段控件和翻页用同一个 selection）。
    private func pager(_ state: RemoteSession.SettingsSlice) -> some View {
        SegmentedPagerView(
            groups: SettingsGroup.allCases,
            pickerLabel: "设置分类",
            selection: $groupRaw,
            title: { g in
                switch g {
                case .mac: "电脑上的拾景"
                case .phone: ThisDevice.label
                case .about: "关于"
                }
            }
        ) { g in
            List {
                switch g {
                case .mac: macContent(state)
                case .phone: phoneContent(state)
                case .about: aboutContent(state)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .contentWidthCap(max: 680)
        }
    }

    #if DEBUG
    /// 截图用的单页（不是三栏）。
    private func demoPage(_ state: RemoteSession.SettingsSlice) -> AnyView? {
        let args = ProcessInfo.processInfo.arguments
        let content: AnyView?
        if args.contains("-demoQueue") {
            content = session.queued.isEmpty ? nil : AnyView(offlineQueueLink)
        } else if args.contains("-demoLibrary") {
            content = AnyView(Group {
                if state.dirs != nil { libraryLink(state) }
                pendingQueueSection(state.pendingItems)
            })
        } else if args.contains("-demoOfflineCache") {
            content = AnyView(Group {
                offlineSection
                if !session.queued.isEmpty { offlineQueueLink }
            })
        } else {
            content = nil
        }
        guard let content else { return nil }
        return AnyView(List { content }
            .contentWidthCap(max: 680))
    }
    #endif

    /// 关于：两边各是什么版本、这台设备上的签名什么时候到期。
    /// 不和「这台手机」的设置混在一起（v0.3.132 一度独立成页、入口在概览，用户觉得首页放它奇怪，改回设置里的第三栏）。
    @ViewBuilder
    private func aboutContent(_ state: RemoteSession.SettingsSlice) -> some View {
        Section {
            LabeledContent("电脑上的拾景", value: macVersion(state))
            LabeledContent(ThisDevice.label, value: AppVersion.text)
        } header: {
            Text("版本")
        } footer: {
            if !state.version.isEmpty, state.version != AppVersion.short {
                Text("两端版本不一致，部分功能可能无法使用，请升级到最新版本。")
            }
        }
        if let expiry = SigningExpiry.text {
            Section {
                LabeledContent("签名", value: expiry)
            } header: {
                HelpHeader(ThisDevice.label, "免费签名 7 天到期，到期后拾景无法启动。在电脑上重新安装一次就能续上，设置和配对都会保留。")
            }
        }
    }

    private func macVersion(_ state: RemoteSession.SettingsSlice) -> String {
        state.version.isEmpty ? "尚未连接" : "v" + state.version
    }

    /// 这台手机：离线模式、大图预览偏好、离线缓存和离线时记下的待处理操作。
    @ViewBuilder
    private func phoneContent(_ state: RemoteSession.SettingsSlice) -> some View {
        if !session.queued.isEmpty { offlineQueueLink }
        offlineModeSection
        previewSection
        offlineSection
    }

    /// 大图预览本机偏好：滑动切图震动反馈（隐藏 UI 时同样生效）。
    private var previewSection: some View {
        Section {
            Toggle("滑动震动反馈", isOn: $previewSwipeHaptics)
        } header: {
            HelpHeader("大图预览", "开启后，在大图预览中左右滑动切换图片或拖动底部缩略图条时会触发震动反馈，隐藏界面时同样生效。")
        }
    }

    /// 离线模式：打开后停止连接电脑（事件流、后台缓存、小组件刷新都不发请求），只看手机上的缓存。
    private var offlineModeSection: some View {
        @Bindable var mode = OfflineMode.shared
        return Section {
            Toggle("离线模式", isOn: $mode.manual)
            Toggle("使用蜂窝网络时离线", isOn: $mode.onCellular)
            if let hold = session.hold {
                Text(hold.message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            HelpHeader("离线模式", "开启后停止连接电脑，仅浏览本地缓存。\n离线期间的整理操作会暂存，恢复连接后再处理。\n开启「使用蜂窝网络时离线」后，仅在使用移动数据时自动离线，连接 Wi‑Fi 后自动恢复。")
        }
    }

    /// 电脑上的拾景：一个列表（和系统设置一样），内容最宽 680、居中。
    /// 不做左右两栏：并排两个 List 各有各的滚动条，左栏那条落在屏幕中间、贴着右栏内容，
    /// 而原生列表没法让滚动条跑到整页最右边——宽屏统一成单栏，滚动条才和系统设置一样在右边。
    /// 顺序：离线提示 → 输出 / 采样 / 画质 / 归档 → 筛选 / 自动换 / 系统 → 图库入口 → 待删除。
    @ViewBuilder
    private func macContent(_ state: RemoteSession.SettingsSlice) -> some View {
        let disabled = state.running || session.offline
        macNoticeSection
        ProfilesSection(
            session: session,
            profiles: state.profiles,
            activeProfile: state.activeProfile,
            activeProfileModified: state.activeProfileModified,
            presets: state.settings?.minPresets,
            running: state.running,
            showHelpHeader: true
        )
        if let set = state.settings {
            outputSection(set, state, disabled)
            samplingSection(set, state, disabled)
            if set.minPresets != nil, set.minWidth != nil, set.minHeight != nil {
                resolutionSection(set, disabled: disabled)
            }
            if set.archiveEnabled != nil {
                archiveSection(set, disabled: disabled)
            }
            filterSection(set, disabled)
            autoSection(set, state, disabled)
            systemSection(set, disabled)
        } else {
            Section {
                LabeledContent("每次换", value: "\(state.sampleCount) 张")
            } footer: {
                Text("电脑上的拾景版本较旧，要改设置请在电脑上改。")
            }
        }
        if state.dirs != nil {
            libraryLink(state)
        }
        pendingQueueSection(state.pendingItems)
    }

    /// 连不上电脑时最上面那条提醒。
    @ViewBuilder
    private var macNoticeSection: some View {
        if session.offline {
            Section {
                NoticeRow(icon: "wifi.slash", title: "现在无法连接电脑，设置只能查看",
                          detail: "连接电脑后才能修改设置和换壁纸。\n离线记下的「移出」「不再选」连上电脑后自动处理，「删除原图」要确认一次才会删除。")
            }
        }
    }

    @ViewBuilder
    private func outputSection(_ set: RemoteSettings, _ state: RemoteSession.SettingsSlice, _ disabled: Bool) -> some View {
        Section {
            LabeledContent("壁纸文件夹", value: state.dest)
            if set.mode != nil {
                Picker("存放方式", selection: Binding(
                    get: { set.mode ?? "copy" },
                    set: { v in Task { await session.updateSettings(["mode": v]) } }
                )) {
                    Text("复制").tag("copy")
                    Text("软链接").tag("symlink")
                }
                .disabled(disabled)
            }
        } header: {
            HelpHeader("输出", "复制：每张图在壁纸文件夹保存副本，占用空间；图库未连接时仍可查看。\n软链接：仅保存指向原图的链接，节省空间；图库未连接时无法显示。")
        }
    }

    @ViewBuilder
    private func samplingSection(_ set: RemoteSettings, _ state: RemoteSession.SettingsSlice, _ disabled: Bool) -> some View {
        Section {
            Stepper(value: Binding(
                get: { draftCount ?? set.sampleCount },
                set: { setCount($0) }
            ), in: 1...9999, step: (draftCount ?? set.sampleCount) < 50 ? 5 : 10) {
                LabeledContent("每次张数", value: "\(draftCount ?? set.sampleCount) 张")
            }
            .disabled(disabled)
            if let balance = set.balanceFirst {
                toggle("平衡采样", balance, key: "balance_first", disabled: disabled)
            }
            toggle("优先选未更换过的", set.preferUnseen, key: "prefer_unseen", disabled: disabled)
        } header: {
            HelpHeader("采样", "平衡采样：优先让每个子文件夹至少入选一张，避免少数几个大文件夹占满名额。同时开启「优先选未更换过的」时，本轮已经换完的文件夹会跳过，整库轮完一遍后再重新参与。\n优先选未更换过的：本轮尚未更换过的图片优先入选，整个图库都更换过一遍后再从头开始。")
        } footer: {
            if set.preferUnseen, let rot = state.rotationText {
                Text("本轮整库轮换进度：\(rot)")
            }
        }
    }

    @ViewBuilder
    private func filterSection(_ set: RemoteSettings, _ disabled: Bool) -> some View {
        Section {
            toggle("删除不合格原图", set.deleteDuringFilter, key: "delete_during_filter", tint: .red, disabled: disabled)
            if let incremental = set.incremental {
                toggle("增量筛选", incremental, key: "incremental", disabled: disabled)
            }
        } header: {
            HelpHeader("筛选", "开启后，更换壁纸时会删除竖屏、接近正方形或分辨率不足的原图，且不可撤销（移动端触发前会先确认）。\n增量筛选将跳过上次检查后未变动的文件夹。")
        }
    }

    @ViewBuilder
    private func autoSection(_ set: RemoteSettings, _ state: RemoteSession.SettingsSlice, _ disabled: Bool) -> some View {
        Section {
            Picker("间隔", selection: Binding(
                get: { set.autoRunHours },
                set: { h in Task { await session.updateSettings(["auto_run_hours": h]) } }
            )) {
                // 配置里是不在选项里的值（手动改过配置文件）时也显示出来，免得选中项为空
                ForEach(set.autoOptions.contains(set.autoRunHours) ? set.autoOptions : set.autoOptions + [set.autoRunHours], id: \.self) {
                    Text(RemoteSettings.autoLabel($0)).tag($0)
                }
            }
            .disabled(disabled)
            if let next = state.nextAutoDate {
                LabeledContent("下一次") {
                    if next > Date() {
                        Text(next, format: .dateTime.month().day().hour().minute())
                    } else {
                        Text("即将运行")
                    }
                }
            }
        } header: {
            HelpHeader("自动换壁纸", "电脑上的拾景运行期间按此间隔自动更换一批。自动运行不删除原图。")
        }
    }

    @ViewBuilder
    private func systemSection(_ set: RemoteSettings, _ disabled: Bool) -> some View {
        Section {
            toggle("刷新系统壁纸", set.refreshWallpaper, key: "refresh_wallpaper", disabled: disabled)
        } header: {
            HelpHeader("系统", "更换一批后重启 macOS 的壁纸服务，否则系统会继续轮换已删除的旧图。图库目录的添加、移除以及归档位置等在电脑上修改。")
        }
    }

    /// 画质要求：预设菜单 + 自定义时支持精确输入任意整数（1–99999 像素）和步进微调（改动攒 0.6 秒再发给电脑）。
    @ViewBuilder
    private func resolutionSection(_ set: RemoteSettings, disabled: Bool) -> some View {
        let presets = set.minPresets ?? []
        let isCustom = customResolution || set.presetIndex == presets.count
        let curW = draftW ?? set.minWidth ?? 3840
        let curH = draftH ?? set.minHeight ?? 2160
        Section {
            Picker("最低分辨率", selection: Binding(
                get: { isCustom ? presets.count : set.presetIndex },
                set: { i in
                    focusedResField = nil
                    if i == presets.count {
                        customResolution = true
                        widthText = "\(curW)"
                        heightText = "\(curH)"
                        return
                    }
                    guard i < presets.count else { return }
                    customResolution = false
                    resTask?.cancel()
                    resTask = nil
                    draftW = nil
                    draftH = nil
                    let p = presets[i]
                    widthText = "\(p.w)"
                    heightText = "\(p.h)"
                    Task { await session.updateSettings(["min_width": p.w, "min_height": p.h]) }
                }
            )) {
                ForEach(Array(presets.enumerated()), id: \.offset) { i, p in
                    // verbatim：普通插值会把数字按本地化格式加上千分位（3,840）
                    Text(verbatim: "\(p.label) · \(p.w)×\(p.h)").tag(i)
                }
                Text("自定义").tag(presets.count)
            }
            .disabled(disabled)
            if isCustom {
                resolutionInputRow(
                    label: "宽",
                    field: .width,
                    value: curW,
                    text: $widthText,
                    disabled: disabled,
                    onValueChange: { w in
                        setResolution(w: w, h: draftH ?? set.minHeight ?? 2160)
                    }
                )
                resolutionInputRow(
                    label: "高",
                    field: .height,
                    value: curH,
                    text: $heightText,
                    disabled: disabled,
                    onValueChange: { h in
                        setResolution(w: draftW ?? set.minWidth ?? 3840, h: h)
                    }
                )
                .onAppear {
                    widthText = "\(curW)"
                    heightText = "\(curH)"
                }
                .onChange(of: set.minWidth) { _, newW in
                    if focusedResField != .width, draftW == nil, let newW {
                        widthText = "\(newW)"
                    }
                }
                .onChange(of: set.minHeight) { _, newH in
                    if focusedResField != .height, draftH == nil, let newH {
                        heightText = "\(newH)"
                    }
                }
                .onChange(of: focusedResField) { oldField, _ in
                    if oldField == .width {
                        if let parsed = ResolutionInputLogic.parse(widthText) {
                            widthText = "\(parsed)"
                            if parsed != curW {
                                setResolution(w: parsed, h: curH)
                            }
                        } else {
                            widthText = "\(curW)"
                        }
                    } else if oldField == .height {
                        if let parsed = ResolutionInputLogic.parse(heightText) {
                            heightText = "\(parsed)"
                            if parsed != curH {
                                setResolution(w: curW, h: parsed)
                            }
                        } else {
                            heightText = "\(curH)"
                        }
                    }
                }
            }
        } header: {
            HelpHeader("画质要求", "只选横图（宽高比大于 1.1），分辨率不低于这里设定的值。")
        }
    }

    private func resolutionInputRow(
        label: String,
        field: ResolutionField,
        value: Int,
        text: Binding<String>,
        disabled: Bool,
        onValueChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
            Spacer(minLength: 8)
            TextField("", text: text)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .focused($focusedResField, equals: field)
                .frame(width: 78)
                .textFieldStyle(.roundedBorder)
                .disabled(disabled)
                .accessibilityLabel("最低\(label)度像素")
                .onChange(of: text.wrappedValue) { _, newVal in
                    guard focusedResField == field else { return }
                    let digits = newVal.filter(\.isNumber)
                    if digits != newVal {
                        text.wrappedValue = digits
                    }
                    if let parsed = ResolutionInputLogic.parse(digits), parsed != value {
                        onValueChange(parsed)
                    }
                }
            Text("像素")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Stepper("", value: Binding(
                get: { value },
                set: { next in
                    focusedResField = nil
                    let clamped = ResolutionInputLogic.clamp(next)
                    text.wrappedValue = "\(clamped)"
                    onValueChange(clamped)
                }
            ), in: ResolutionInputLogic.minPixels...ResolutionInputLogic.maxPixels, step: 100)
                .labelsHidden()
                .disabled(disabled)
                .accessibilityLabel("调整最低\(label)度")
        }
    }

    /// 归档：手机上只给开关，位置和跨挂载点换算在电脑上设。
    @ViewBuilder
    private func archiveSection(_ set: RemoteSettings, disabled: Bool) -> some View {
        Section {
            toggle("启用归档", set.archiveEnabled ?? false, key: "archive_enabled", disabled: disabled)
            if set.archiveEnabled == true {
                LabeledContent("位置") {
                    Text(archivePath(set))
                        .font(.footnote)
                        .multilineTextAlignment(.trailing)
                }
            }
        } header: {
            HelpHeader("归档", "每次选中的图片会在图库旁保留一份链接，每次运行前清空上一批。位置和文件夹名称在电脑上修改。")
        }
    }

    private func archivePath(_ set: RemoteSettings) -> String {
        if let dir = set.archiveDir, !dir.isEmpty { return dir }
        return "各图库目录的上级 / \(set.archiveSubdir ?? "_WallpaperArchive")"
    }

    /// 图库目录：设置页里只占一行，点开是二级页面（目录多的时候不再把设置页撑长）。
    private func libraryLink(_ state: RemoteSession.SettingsSlice) -> some View {
        Section {
            NavigationLink {
                LibraryDirsView(session: session)
            } label: {
                LabeledContent("图库目录", value: "\(state.libraryDirs) 个")
            }
        } header: {
            HelpHeader("图库", "筛选 + 采样会先删除不合格的原图；仅采样不修改原文件。目录只能在电脑的「图库」页增删，手机上只能查看。")
        }
    }

    /// 电脑上排队的删除原图（图库没连上时排的队），可以逐条或全部取消。
    @ViewBuilder
    private func pendingQueueSection(_ items: [PendingItem]?) -> some View {
        if let items, !items.isEmpty {
            Section {
                ForEach(items) { it in
                    PendingItemRow(item: it, offline: session.offline) {
                        Task { await session.cancelPending(it) }
                    }
                }
                if items.count > 1 {
                    Button("全部取消", role: .destructive) { confirmCancelAllPending = true }
                        .disabled(session.offline)
                        .cancelAllPendingDialog(count: items.count, isPresented: $confirmCancelAllPending, session: session)
                }
            } header: {
                HelpHeader("待删除（\(items.count)）", "图库未连接时点的「删除原图」会先排在电脑上，图库连上后自动删除。\n取消后原图保留，壁纸文件夹里的那份仍处于移出状态。")
            }
        }
    }

    /// 离线时记下的整理：这里只放入口，点开是专门的页面（缩略图预览、逐张确认删除）。
    private var offlineQueueLink: some View {
        let n = session.queued.count
        let deletes = session.queuedDeletes.count
        return Section {
            NavigationLink {
                QueuedActionsView(session: session)
            } label: {
                LabeledContent {
                    Text(deletes > 0 ? "\(n) 项 · 其中 \(deletes) 张等确认删除" : "\(n) 项")
                } label: {
                    HStack(spacing: 8) {
                        if deletes > 0 {
                            Image(systemName: "trash").foregroundStyle(.red)
                        }
                        Text("查看")
                    }
                }
            }
        } header: {
            HelpHeader("待处理操作", "离线记下的「移出」「不再选」连上电脑后自动处理。\n「删除原图」不可撤销，连上后要确认一次才会删除。")
        }
    }

    /// 离线：四档缓存各存了多少、共用哪个上限，可以暂停 / 继续 / 清除。和电脑上的设置无关，旧版桌面端也有。
    private var offlineSection: some View {
        OfflineCacheSection(session: session)
    }

    private func toggle(_ title: String, _ value: Bool, key: String, tint: Color? = nil, disabled: Bool) -> some View {
        Toggle(title, isOn: Binding(
            get: { value },
            set: { v in Task { await session.updateSettings([key: v]) } }
        ))
        .tint(tint)
        .disabled(disabled)
    }

    private func setCount(_ n: Int) {
        draftCount = n
        countTask?.cancel()
        countTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            countTask = nil
            await session.updateSettings(["sample_count": n])
            if draftCount == n { draftCount = nil }
        }
    }

    /// 自定义分辨率：输入或步进时先改草稿，停手 0.6 秒再一起发给电脑。
    private func setResolution(w: Int, h: Int) {
        let cw = ResolutionInputLogic.clamp(w)
        let ch = ResolutionInputLogic.clamp(h)
        draftW = cw
        draftH = ch
        resTask?.cancel()
        resTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            resTask = nil
            await session.updateSettings(["min_width": cw, "min_height": ch])
            if draftW == cw, draftH == ch {
                draftW = nil
                draftH = nil
            }
        }
    }

    /// 离开设置页时把仍在防抖等待中的张数或分辨率草稿立即发出，避免切页静默丢弃修改。
    private func flushPendingEdits() {
        focusedResField = nil
        var patch: [String: any Sendable] = [:]
        if countTask != nil, let n = draftCount {
            patch["sample_count"] = n
        }
        countTask?.cancel()
        countTask = nil
        draftCount = nil

        if resTask != nil, let w = draftW, let h = draftH {
            patch["min_width"] = w
            patch["min_height"] = h
        }
        resTask?.cancel()
        resTask = nil
        draftW = nil
        draftH = nil

        guard !patch.isEmpty else { return }
        let s = session
        Task { await s.updateSettings(patch) }
    }
}

/// 设置页的三栏：电脑上的拾景（遥控改的）/ 这台手机（离线缓存等）/ 关于（版本、签名）。
enum SettingsGroup: String, CaseIterable {
    case mac, phone, about
}


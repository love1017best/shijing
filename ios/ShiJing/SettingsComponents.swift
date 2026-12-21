import SwiftUI
import UIKit

/// 这台设备（iPhone / iPad）：设置页的分类名和「关于」里用它，平板上别写成「手机」。
enum ThisDevice {
    @MainActor static var label: String { "这台 " + UIDevice.current.localizedModel }
}

/// 标题旁的问号：标题连问号整行都能点，点一下弹出说明。功能说明都收在这里，列表里只留标题和设置项
/// （和电脑端设置页的小问号一致，v0.4.6 起）。动态的状态（监听端口、下次运行、版本不一致提醒）仍然直接显示。
/// 分组标题和单个设置项共用这一个组件，字号跟随所在位置。
struct HelpLabel: View {
    let title: String
    let help: String
    @State private var open: Bool

    /// 截图用：启动参数 `-demoHelp <标题>` 让那一项说明直接展开（模拟器里点按钮不可靠）
    init(_ title: String, _ help: String) {
        self.title = title
        self.help = help
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-demoHelp"), i + 1 < args.count, args[i + 1] == title {
            _open = State(initialValue: true)
        } else {
            _open = State(initialValue: false)
        }
        #else
        _open = State(initialValue: false)
        #endif
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            HelpIcon()
        }
        // 整行都能点：问号只有十几 pt，单点图标不好按中
        .contentShape(Rectangle())
        .onTapGesture { open = true }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，点按查看说明")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open = true }
        .helpPopover(isPresented: $open, text: help)
    }
}

/// 分组标题旁的问号：和设置项用的是同一个组件。
typealias HelpHeader = HelpLabel

/// 小问号图标：跟随分组标题的次要颜色，别用按钮的橙色。
struct HelpIcon: View {
    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

extension View {
    /// 说明气泡：宽固定 280，文字按行数撑高（只给 maxWidth 会被截成两行）。
    /// 不指定 arrowEdge，让系统自己找放得下的方向：长说明从屏幕下方的行打开时往上展开。
    func helpPopover(isPresented: Binding<Bool>, text: String) -> some View {
        popover(isPresented: isPresented) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                    Text(line)
                }
            }
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: 280, alignment: .leading)
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// 概览里的「状态」：只读，和电脑概览顶部的摘要条对应（壁纸文件夹、张数、图库、下次自动换）。改设置去「设置」页。
struct StatusSection: View {
    let slice: RemoteSession.DashboardSlice

    var body: some View {
        Section {
            LabeledContent("壁纸文件夹", value: slice.dest)
            LabeledContent("现在有", value: "\(slice.wallpapers) 张")
            LabeledContent("每次换", value: "\(slice.sampleCount) 张")
            LabeledContent("图库目录", value: "\(slice.libraryDirs) 个")
            if let rot = slice.rotationText {
                LabeledContent("整库轮换", value: rot)
            }
            if let next = slice.nextAutoDate {
                LabeledContent("下次自动换") {
                    Text(next, format: .dateTime.month().day().hour().minute())
                }
            }
        } header: {
            Text("状态")
        }
    }
}

/// 「图库目录」二级页面：只读列表（类型、路径、挂载状态、上次扫描到的张数），可以重新检查挂载。
/// 信息来自电脑推的状态快照；离线时显示的是上次同步的那一份，挂载状态可能已经变了。
struct LibraryDirsView: View {
    let session: RemoteSession

    var body: some View {
        Group {
            if let dirs = session.settingsSlice?.dirs {
                List {
                    if session.offline {
                        Section {
                            NoticeRow(icon: "wifi.slash", title: "现在无法连接电脑，下面是上次同步的信息",
                                      detail: "挂载状态和张数可能已经变化，连接电脑后可以重新检查。")
                        }
                    }
                    Section {
                        ForEach(dirs) { d in
                            row(d)
                        }
                        Button {
                            Task { await session.checkMounts() }
                        } label: {
                            Label("重新检查挂载", systemImage: "arrow.clockwise")
                        }
                        .disabled(session.offline)
                    } header: {
                        HelpHeader("目录", "点「重新检查挂载」会刷新电脑上的图库连接状态。\n增删目录要在电脑的「图库」页操作。")
                    }
                }
                .contentWidthCap(max: 680)
            } else {
                ContentUnavailableView("没有目录信息", systemImage: "externaldrive",
                                       description: Text("电脑上的拾景版本较旧，升级后会显示图库目录。"))
            }
        }
        .navigationTitle("图库目录")
        .connectionToolbar(session)
    }

    private func row(_ d: LibraryDir) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: d.filter ? "scissors" : "heart")
                .foregroundStyle(d.filter ? Color.orange : Color.accentColor)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(d.name).font(.subheadline.bold()).lineLimit(1).truncationMode(.middle)
                Text(d.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Text(detail(d)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            mountBadge(d)
        }
    }

    private func detail(_ d: LibraryDir) -> String {
        var s = d.filter ? "筛选 + 采样" : "仅采样"
        if d.images > 0 || d.folders > 0 {
            s += " · \(d.images) 张 · \(d.folders) 个文件夹"
        }
        if let n = d.deleted, n > 0 { s += " · 删过 \(n) 张" }
        return s
    }

    private func mountBadge(_ d: LibraryDir) -> some View {
        Text(d.mountText)
            .font(.caption2.bold())
            .foregroundStyle(mountColor(d.mount))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(mountColor(d.mount).opacity(0.12), in: Capsule())
            .fixedSize()
    }

    private func mountColor(_ mount: String) -> Color {
        switch mount {
        case "ok": .green
        case "missing": .red
        case "slow": .orange
        default: .secondary
        }
    }
}

/// 这台手机上拾景的版本号（和电脑端同一套，见 project.yml 的 MARKETING_VERSION）。
enum AppVersion {
    static let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    static var text: String { short.isEmpty ? "开发版" : "v" + short }
}

/// 系统分组列表自带的内容留白（窄屏时不额外加，保持原样）。
private let baseInset: CGFloat = 20

enum ContentWidthCapLayout {
    /// 计算带最大内容宽度上限的水平 `contentMargins`：
    /// 显式给 `List` 设置 `.contentMargins(.leading/.trailing, ..., for: .scrollContent)` 时，
    /// SwiftUI 不会自动叠加列表自身的横向安全区（例如 iPhone Duo 外屏竖屏右侧 84pt 的浮动标签栏与状态栏），
    /// 直接挂在 `NavigationStack` 下的列表（概览、图库目录、待删除原图、待处理操作、配对首页）会因此把卡片延伸进安全区；
    /// 把 `GeometryReader` 读到的左右安全区加回边距后，无论列表位于 `TabView(.page)` 内（安全区为 0）还是直接位于 `NavigationStack` 下都能严丝合缝。
    static func horizontalMargins(
        width: CGFloat,
        cap: CGFloat,
        safeLeading: CGFloat = 0,
        safeTrailing: CGFloat = 0
    ) -> (leading: CGFloat, trailing: CGFloat) {
        let pad = max(baseInset, (width - cap) / 2)
        return (pad + max(0, safeLeading), pad + max(0, safeTrailing))
    }
}

extension View {
    /// 内容最宽 `cap`、居中；比 `cap` 窄时铺满，系统列表自带的留白照旧。
    /// **收窄的是内容，不是列表本身**：列表保持全宽，滚动条才落在列表右边（和系统设置一样）。
    /// 用 `contentMargins` 而不是给列表加 padding / frame——那两样会把滚动条一起挪到内容边上。
    /// 窄屏也得给足系统默认的留白（`baseInset`），设成 0 会把列表自带的留白顶掉、卡片贴着屏幕边（v0.3.156 踩过）。
    /// 宽度用 `GeometryReader` 现量，不依赖页面级的 `@State`：分页 TabView 里没显示过的页
    /// 不会因为外层宽度变化就重建，状态量到的是 0（v0.3.157 踩过）。
    func contentWidthCap(max cap: CGFloat) -> some View {
        GeometryReader { g in
            let margins = ContentWidthCapLayout.horizontalMargins(
                width: g.size.width,
                cap: cap,
                safeLeading: g.safeAreaInsets.leading,
                safeTrailing: g.safeAreaInsets.trailing
            )
            self
                .contentMargins(.leading, margins.leading, for: .scrollContent)
                .contentMargins(.trailing, margins.trailing, for: .scrollContent)
        }
    }
}

/// 三栏分段翻页容器（设置页与记录页共用）：
/// 常规高度下在导航栏下方铺整宽分段条（内容最宽 680 居中），普通 iPhone 矮横屏收进导航栏中间释放列表空间；
/// 左右滑动可切换页面，且只构建当前栏、相邻栏与访问过的栏，避免离屏页随高频状态重建。
struct SegmentedPagerView<GroupID: RawRepresentable & Hashable, PageContent: View>: View where GroupID.RawValue == String {
    let groups: [GroupID]
    let pickerLabel: String
    @Binding var selection: String
    let title: (GroupID) -> String
    @ViewBuilder let content: (GroupID) -> PageContent

    @State private var seenGroups: Set<String> = []
    @Environment(\.isTabActive) private var tabActive
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var compactHeight: Bool { vSizeClass == .compact }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(groups, id: \.rawValue) { g in
                Group {
                    if builtGroups.contains(g.rawValue) { content(g) }
                }
                .environment(\.isTabActive, tabActive && selection == g.rawValue)
                .tag(g.rawValue)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onChange(of: selection) { _, new in seenGroups.insert(new) }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !compactHeight {
                segmentedPicker
                    .frame(maxWidth: 680)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
        .toolbar {
            if compactHeight {
                ToolbarItem(placement: .principal) {
                    segmentedPicker
                        .frame(maxWidth: 420)
                }
            }
        }
    }

    private var segmentedPicker: some View {
        Picker(pickerLabel, selection: $selection) {
            ForEach(groups, id: \.rawValue) { g in
                Text(title(g)).tag(g.rawValue)
            }
        }
        .pickerStyle(.segmented)
    }

    /// 当前栏和左右邻居先构建好（滑过去不会空一帧），更远且从未显示过的先留空。
    private var builtGroups: Set<String> {
        var s = seenGroups
        if let i = groups.firstIndex(where: { $0.rawValue == selection }) {
            s.insert(selection)
            if i > 0 { s.insert(groups[i - 1].rawValue) }
            if i + 1 < groups.count { s.insert(groups[i + 1].rawValue) }
        }
        return s
    }
}


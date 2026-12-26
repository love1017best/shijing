import SwiftUI
import UIKit

/// 相对时间动态刷新调度器：按「刚刚 → 分钟 → 小时 → 天」边界精准触发一次重绘，替代固定 30 秒周期刷新。
struct RelativeTimeTimelineSchedule: TimelineSchedule {
    let since: Date

    struct Entries: Sequence, IteratorProtocol, Sendable {
        let since: Date
        var nextDate: Date

        mutating func next() -> Date? {
            let current = nextDate
            nextDate = RelativeTimeScheduleLogic.nextUpdateDate(since: since, after: current)
            return current
        }
    }

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(since: since, nextDate: startDate)
    }
}

/// 独立的概览横幅容器：隔离 10 秒自动轮播的 `slideName` 状态，避免每次轮播重建整个概览页与壁纸网格。
struct HeroCardContainer<WideContent: View, StackedContent: View>: View {
    let session: RemoteSession
    let running: Bool
    let wide: Bool
    let compact: Bool
    let allowRotate: Bool
    let onOpenSlideshow: (Wallpaper) -> Void
    @ViewBuilder let wideIdleContent: (Wallpaper?) -> WideContent
    @ViewBuilder let stackedPanel: (Wallpaper?) -> StackedContent

    @State private var slideName: String?

    private var shownHero: Wallpaper? {
        if let slideName, let w = session.wall(named: slideName) { return w }
        return session.hero
    }

    private func heroKind(_ w: Wallpaper) -> ImageKind {
        session.heroName != nil ? .hero : .image
    }

    var body: some View {
        let hero = shownHero
        let canSlide = hero != nil && !running
        let shape = RoundedRectangle(cornerRadius: compact ? 16 : 20, style: .continuous)
        Group {
            if wide && !running {
                wideIdleContent(hero)
                    .padding(14)
                    .frame(maxWidth: .infinity, minHeight: 230, alignment: .bottom)
                    .background { heroBackground(hero, canSlide: canSlide) }
                    .overlay(alignment: .topTrailing) {
                        if canSlide { heroSlideshowBadge.padding(14) }
                    }
                    .clipShape(shape)
            } else {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: wide ? 60 : (compact ? (running ? 36 : 60) : (running ? 90 : 110)))
                        .contentShape(Rectangle())
                        .onTapGesture { if canSlide, let hero { onOpenSlideshow(hero) } }
                        .accessibilityAddTraits(canSlide ? .isButton : [])
                        .accessibilityLabel(canSlide ? "进入幻灯片：\(hero?.name ?? "")" : "")
                    stackedPanel(hero)
                }
                .background { heroBackground(hero, canSlide: canSlide) }
                .overlay(alignment: .topTrailing) {
                    if canSlide { heroSlideshowBadge.padding(compact ? 10 : 12) }
                }
                .clipShape(shape)
            }
        }
        .task(id: allowRotate) {
            guard allowRotate else { return }
            await rotateHero()
        }
        .onChange(of: session.wallsRev) { slideName = nil }
        .onChange(of: session.walls) {
            if let name = slideName, session.wall(named: name) == nil {
                slideName = nil
            }
        }
    }

    private var heroSlideshowBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: "play.fill")
                .font(.system(size: 9, weight: .semibold))
            Text("幻灯片")
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(.white.opacity(0.94))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassBackground(in: Capsule(), tint: .black.opacity(0.24))
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func heroBackground(_ hero: Wallpaper?, canSlide: Bool) -> some View {
        if let hero {
            WallImage(session: session, wall: hero, kind: heroKind(hero))
                .id(hero.name)
                .transition(.opacity)
                .contentShape(Rectangle())
                .onTapGesture { if canSlide { onOpenSlideshow(hero) } }
        } else {
            Color.groupedCell
        }
    }

    private func rotateHero() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            if Task.isCancelled { return }
            guard UIApplication.shared.applicationState == .active else { continue }
            let walls = session.walls
            guard allowRotate, !ProcessInfo.processInfo.isLowPowerModeEnabled, walls.count > 1 else { continue }
            let start = shownHero.flatMap { session.wallIndex(named: $0.name) } ?? 0
            for step in 1...min(5, walls.count - 1) {
                let next = walls[(start + step) % walls.count]
                guard await ImageStore.shared.load(session, next.name, heroKind(next)) != nil else { continue }
                if Task.isCancelled { return }
                guard session.wall(named: next.name) != nil else { continue }
                withAnimation(.easeInOut(duration: 0.8)) {
                    slideName = next.name == session.hero?.name ? nil : next.name
                }
                break
            }
        }
    }
}

/// 运行中高频进度观察视图：把 SSE 推送的阶段、进度条、日志与删除计数隔离在这里，
/// 避免运行期间重建整个概览页（缩略图网格、方案列表、上一轮对比、状态区）。
struct HeroRunProgressView: View {
    let session: RemoteSession
    let wide: Bool

    var body: some View {
        if let p = session.runProgress {
            StepsView(steps: p.steps, stage: p.stage)
            VStack(alignment: .leading, spacing: 8) {
                if p.fraction >= 0 {
                    ProgressView(value: p.fraction) {
                        progressLabel(p)
                    }
                } else {
                    ProgressView { progressLabel(p) }
                }
                if let line = p.lastLine, !line.isEmpty {
                    Text(line).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if p.steps.contains(Step.filter.rawValue) {
                deleteRow(p).font(.subheadline)
            }
            if !wide {
                StopRunButton(session: session).buttonStyle(.bordered).frame(maxWidth: .infinity)
            }
        }
    }

    private func progressLabel(_ p: RemoteSession.RunProgress) -> some View {
        HStack {
            Text(p.label ?? "").font(.subheadline.bold())
            Spacer()
            if p.fraction >= 0 {
                Text(p.fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private func deleteRow(_ p: RemoteSession.RunProgress) -> some View {
        let n = p.runDelete ? p.deleted : p.rejected
        let title = p.runDelete ? "已删除 \(n) 张不合格原图" : "发现 \(n) 张不合格（模拟运行，未删除）"
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if p.deleteFailed > 0 {
                    Text("\(p.deleteFailed) 张删除失败，详情看电脑上的日志").font(.footnote).foregroundStyle(.red)
                }
            }
        } icon: {
            Image(systemName: p.runDelete ? "trash" : "eye")
                .foregroundStyle(n == 0 ? Color.secondary : (p.runDelete ? Color.red : Color.orange))
        }
    }
}

/// 运行中停止按钮：独立观察 `runProgress.stopping`，宽屏布局下也不会让外层概览页订阅高频进度。
struct StopRunButton: View {
    let session: RemoteSession

    var body: some View {
        let stopping = session.runProgress?.stopping == true
        Button(role: .destructive) {
            Task { await session.stop() }
        } label: {
            Label(stopping ? "正在停止…" : "停止", systemImage: "stop.circle")
        }
        .disabled(stopping || session.busy || session.offline)
    }
}

/// 运行步骤：筛选 → 采样 → 复制 → 刷新，做完的打勾、正在做的高亮。
struct StepsView: View {
    let steps: [String]
    let stage: String?

    var body: some View {
        let steps = self.steps.compactMap(Step.init(rawValue:))
        let current = steps.firstIndex { $0.rawValue == stage } ?? 0
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { items(steps, current, showLines: true) }
            HStack(spacing: 10) { items(steps, current, showLines: false) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(current + 1) 步，共 \(steps.count) 步：\(steps.indices.contains(current) ? steps[current].title : "")")
    }

    @ViewBuilder
    private func items(_ steps: [Step], _ current: Int, showLines: Bool) -> some View {
        ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
            if i > 0 && showLines {
                Capsule().fill(i <= current ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(minWidth: 12, maxWidth: .infinity).frame(height: 2)
            }
            HStack(spacing: 4) {
                Image(systemName: i < current ? "checkmark.circle.fill" : (i == current ? "\(i + 1).circle.fill" : "\(i + 1).circle"))
                    .foregroundStyle(i <= current ? Color.accentColor : Color.secondary)
                Text(step.title)
                    .font(.subheadline.weight(i == current ? .semibold : .regular))
                    .foregroundStyle(i <= current ? .primary : .secondary)
                    .fixedSize()
            }
        }
    }
}

/// 工具栏上的连接状态标识：已连接时只显示紧凑小绿点；断开 / 重连 / 离线模式 / 配对失效时附带状态文字。
struct ConnectionBadge: View {
    let connection: RemoteSession.Connection
    /// 离线模式（手动或蜂窝网络）：没有在重连
    var held = false

    var body: some View {
        let look = ConnectionStatusLook(connection: connection, held: held)
        if look.isLive {
            Circle()
                .fill(look.color)
                .frame(width: 9, height: 9)
                .frame(width: 18, height: 18) // 正方形容器让 iOS 26/27 玻璃工具栏气泡保持正圆，旧版也有适度留白
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("连接状态：\(look.text)")
        } else {
            Label {
                Text(look.text)
            } icon: {
                Circle().fill(look.color).frame(width: 8, height: 8)
            }
            .labelStyle(.titleAndIcon)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8) // 工具栏会给它包一层玻璃气泡，不留边距的话字贴着边
            .fixedSize()
            .accessibilityLabel("连接状态：\(look.text)")
        }
    }
}

extension Color {
    /// 分组列表的页面底色和卡片底色（宽屏顶部卡片要和下面的列表一致）。
    static let groupedBackground = Color(uiColor: .systemGroupedBackground)
    static let groupedCell = Color(uiColor: .secondarySystemGroupedBackground)
}

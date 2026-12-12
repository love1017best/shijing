import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 幻灯片模式纯几何排版决策（区分普通 iPhone 横屏灵动岛、iPhone Duo 内/外屏与 iPad）。
struct SlideshowLayout: Equatable {
    let size: CGSize
    let safeInsets: UIEdgeInsets
    let orientation: UIInterfaceOrientation
    let occlusion: SlideshowView.OcclusionInsets

    var isLandscape: Bool { size.width > size.height }

    /// 普通直板 iPhone 横屏：细长屏（高 < 500 且宽高比 ≥ 1.65）或存在侧边纵贯灵动岛/刘海遮挡。
    var isStandardPhoneLandscape: Bool {
        guard isLandscape, size.height > 0 else { return false }
        let elongatedPhone = size.height < 500 && (size.width / size.height) >= 1.65
        let fullSideOcclusion = occlusion.fullLeftWidth > 0 || occlusion.fullRightWidth > 0
        return elongatedPhone || fullSideOcclusion
    }

    var bottomLeading: CGFloat {
        if isStandardPhoneLandscape {
            if occlusion.fullLeftWidth > 0 {
                return max(20, occlusion.fullLeftWidth + 12, safeInsets.left + 8)
            }
            if occlusion.fullRightWidth > 0 {
                return max(20, occlusion.bottomLeftWidth + 12)
            }
            switch orientation {
            case .landscapeRight:
                return max(20, safeInsets.left + 8)
            case .landscapeLeft:
                return 20
            default:
                return max(20, safeInsets.left + 12)
            }
        }
        let safeSide: CGFloat = isLandscape ? 0 : safeInsets.left
        return max(20, safeSide + 20, occlusion.bottomLeftWidth + 12)
    }

    var bottomTrailing: CGFloat {
        if isStandardPhoneLandscape {
            if occlusion.fullRightWidth > 0 {
                return max(20, occlusion.fullRightWidth + 12, safeInsets.right + 8)
            }
            if occlusion.fullLeftWidth > 0 {
                return max(20, occlusion.bottomRightWidth + 12)
            }
            switch orientation {
            case .landscapeLeft:
                return max(20, safeInsets.right + 8)
            case .landscapeRight:
                return 20
            default:
                return max(20, safeInsets.right + 12)
            }
        }
        let safeSide: CGFloat = isLandscape ? 0 : safeInsets.right
        return max(20, safeSide + 20, occlusion.bottomRightWidth + 12)
    }

    var bottomPadding: CGFloat {
        max(16, safeInsets.bottom + (isLandscape ? 8 : 12))
    }

    var bottomAvailableWidth: CGFloat {
        max(0, size.width - bottomLeading - bottomTrailing)
    }

    /// 宽屏与矮横屏（普通 iPhone 横屏、Duo 外屏横屏、iPad、Duo 内屏横屏）尽量将信息卡和控制条同排，
    /// 避免底部双层堆叠挡住近半个矮屏画面。
    var sideBySide: Bool { bottomAvailableWidth >= 600 }
    var compactSideBySide: Bool {
        sideBySide && (bottomAvailableWidth < 800 || (isLandscape && size.height > 0 && size.height < 500))
    }
    var isWide: Bool {
        bottomAvailableWidth >= 640 && !(isLandscape && size.height > 0 && size.height < 500)
    }
    var useWideControlBar: Bool { bottomAvailableWidth >= 480 }

    /// 小屏横放（Duo 外屏横屏、普通 iPhone 横屏）时系统本身不显示状态栏，保持隐藏避免闪动或压到顶部胶囊。
    /// Duo 内屏横屏（高 669 ≥ 640）除外，显示控制条时保留右上角竖排状态栏。
    var hideStatusBarInLandscape: Bool {
        isLandscape && size.height > 0 && size.height < 640
    }

    var topPillLeading: CGFloat {
        if isStandardPhoneLandscape {
            let leftOcc = max(occlusion.fullLeftWidth, occlusion.topLeftWidth)
            if leftOcc > 0 { return max(20, leftOcc + 12, safeInsets.left + 8) }
            if occlusion.fullRightWidth > 0 { return 20 }
            return orientation == .landscapeRight ? max(20, safeInsets.left + 8) : 20
        }
        let safeSide: CGFloat = isLandscape ? 0 : safeInsets.left
        return max(20, safeSide + 20, occlusion.topLeftWidth + 12)
    }

    /// 右上角状态胶囊的上、右外边距：避开窗口顶/右安全区与遮挡区。
    var topPillInsets: (top: CGFloat, trailing: CGFloat) {
        let baseTop = max(safeInsets.top + 8, occlusion.topCenterBottom + 8, 20)
        if isStandardPhoneLandscape {
            let rightOcc = max(occlusion.fullRightWidth, occlusion.topRightWidth)
            let trailing: CGFloat
            if rightOcc > 0 {
                trailing = max(20, rightOcc + 12, safeInsets.right + 8)
            } else if occlusion.fullLeftWidth > 0 {
                trailing = 20
            } else {
                trailing = orientation == .landscapeLeft ? max(20, safeInsets.right + 8) : 20
            }
            return (baseTop, trailing)
        }
        let safeRight: CGFloat = isLandscape ? 0 : safeInsets.right
        let baseTrailing = max(20, safeRight + 20)
        if occlusion.topRightWidth > 0, baseTop < occlusion.topRightBottom + 4 {
            let besideTrailing = max(baseTrailing, occlusion.topRightWidth + 12)
            if size.width - topPillLeading - besideTrailing >= 180 {
                return (baseTop, besideTrailing)
            }
            return (max(baseTop, occlusion.topRightBottom + 8), baseTrailing)
        }
        return (baseTop, baseTrailing)
    }
}

/// 幻灯片模式的液态玻璃浮层组件（右上角状态胶囊、左下角时钟与文件名卡片、底部宽/紧凑控制条）。
extension SlideshowView {
    // MARK: - 右上角状态与页码胶囊

    var statusPill: some View {
        let topInsets = topPillInsets
        return VStack {
            HStack {
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: playing ? "play.fill" : "pause.fill")
                        .font(.caption2)
                    Text("\(playing ? "播放中" : "已暂停") · \(currentIndex + 1) / \(max(activeList.count, 1))")
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassBackground(in: Capsule(), tint: .black.opacity(0.28))
            }
            .padding(.leading, topPillLeading)
            .padding(.trailing, topInsets.trailing)
            .padding(.top, topInsets.top)
            Spacer()
        }
    }

    // MARK: - 液态玻璃时钟与文件名卡片

    var infoCard: some View {
        let compact = compactSideBySide
        return Button {
            openCurrentForOrganize()
        } label: {
            TimelineView(MinuteTimelineSchedule()) { ctx in
                VStack(alignment: .leading, spacing: compact ? 2 : 3) {
                    HStack(alignment: .firstTextBaseline, spacing: compact ? 6 : 8) {
                        Text(ctx.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                            .font(.system(size: compact ? 24 : (isWide ? 36 : 30), weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.35), radius: 6, y: 1)
                            .lineLimit(1)
                        Text(SlideshowLogic.dateText(ctx.date))
                            .font((compact ? Font.caption : Font.subheadline).weight(.medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    HStack(spacing: 5) {
                        Text(SlideshowLogic.displayTitle(currentWall?.name ?? current))
                            .font(compact ? .caption : .footnote)
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .frame(maxWidth: compact ? 160 : (isWide ? 280 : 260), alignment: .leading)
                }
            }
            .padding(.horizontal, compact ? 12 : 16)
            .padding(.vertical, compact ? 8 : 11)
            .glassBackground(in: RoundedRectangle(cornerRadius: compact ? 16 : 20, style: .continuous),
                             tint: .black.opacity(0.28), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看并整理当前壁纸：\(currentWall?.name ?? current)")
    }

    // MARK: - 液态玻璃控制条

    func wideControlBar(compact: Bool) -> some View {
        HStack(spacing: compact ? 2 : 4) {
            playbackButtons(compact: compact)
            barDivider
            optionButtons(compact: compact)
            barDivider
            organizeButton(compact: compact)
            closeButton(compact: compact)
        }
        .padding(.horizontal, compact ? 9 : 12)
        .padding(.vertical, compact ? 5 : 7)
        .glassBackground(in: Capsule(), tint: .black.opacity(0.32))
        .fixedSize(horizontal: true, vertical: false)
    }

    var compactControlBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                optionButtons(compact: false)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassBackground(in: Capsule(), tint: .black.opacity(0.3))
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 6) {
                playbackButtons(compact: false)
                barDivider
                organizeButton(compact: false)
                closeButton(compact: false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .glassBackground(in: Capsule(), tint: .black.opacity(0.34))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private func playbackButtons(compact: Bool) -> some View {
        barIconButton("backward.fill", label: "上一张", compact: compact) {
            triggerStep(-1)
            pokeHUD()
        }
        barIconButton(playing ? "pause.fill" : "play.fill", label: playing ? "暂停" : "播放", active: playing, compact: compact) {
            playing.toggle()
            pokeHUD()
        }
        barIconButton("forward.fill", label: "下一张", compact: compact) {
            triggerStep(1)
            pokeHUD()
        }
    }

    @ViewBuilder
    private func optionButtons(compact: Bool) -> some View {
        let btnH: CGFloat = compact ? 30 : 34
        Button {
            cycleInterval()
            pokeHUD()
        } label: {
            Text(SlideshowLogic.intervalLabel(intervalSec))
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white.opacity(0.94))
                .padding(.horizontal, compact ? 8 : 10)
                .frame(height: btnH)
                .background(.white.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("切图间隔：\(SlideshowLogic.intervalLabel(intervalSec))")

        barIconButton("shuffle", label: "随机播放", active: shuffle, compact: compact) {
            shuffle.toggle()
            rebuildOrderIfNeeded(keeping: current)
            pokeHUD()
        }
        barIconButton(shouldFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      label: shouldFill ? "改为完整显示" : "改为铺满屏幕", active: shouldFill, compact: compact) {
            toggleFit()
            pokeHUD()
        }
        barIconButton("clock", label: showInfo ? "隐藏时钟与文件名" : "显示时钟与文件名", active: showInfo, compact: compact) {
            withAnimation(.easeInOut(duration: 0.2)) { showInfo.toggle() }
            pokeHUD()
        }
        barIconButton(keepAwake ? "sun.max.fill" : "sun.max",
                      label: keepAwake ? "关闭防息屏" : "开启防息屏", active: keepAwake, compact: compact) {
            keepAwake.toggle()
            pokeHUD()
        }
    }

    private func organizeButton(compact: Bool) -> some View {
        Button {
            openCurrentForOrganize()
        } label: {
            Text("整理")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, compact ? 9 : 11)
                .frame(height: compact ? 30 : 34)
                .background(.white.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("退出幻灯片并打开当前图片的大图预览")
    }

    private func closeButton(compact: Bool) -> some View {
        barIconButton("xmark", label: "退出幻灯片", compact: compact) {
            dismiss()
        }
    }

    private func barIconButton(_ systemName: String, label: String, active: Bool = false, compact: Bool = false, action: @escaping () -> Void) -> some View {
        let side: CGFloat = compact ? 30 : 34
        return Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: compact ? 14 : 15, weight: .medium))
                .foregroundStyle(.white.opacity(active ? 1 : 0.85))
                .frame(width: side, height: side)
                .background(active ? .white.opacity(0.22) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var barDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.2))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 2)
    }
}

/// 仅在整分钟 `:00` 触发刷新的 TimelineSchedule：时钟只显示 HH:mm，避免每秒重绘液态玻璃卡片。
private struct MinuteTimelineSchedule: TimelineSchedule {
    struct Entries: Sequence, IteratorProtocol {
        var current: Date
        var first = true

        mutating func next() -> Date? {
            if first {
                first = false
                return current
            }
            let nextSec = (floor(current.timeIntervalSinceReferenceDate / 60) + 1) * 60
            current = Date(timeIntervalSinceReferenceDate: nextSec)
            return current
        }
    }

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(current: startDate)
    }
}

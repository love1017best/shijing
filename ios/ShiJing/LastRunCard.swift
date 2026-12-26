import SwiftUI
import UIKit

/// 概览页「上一轮对比」卡片：以可视化比例条与紧凑指标块替代旧版纯文字堆叠。
/// - 正常完成且桌面端下发结构化 `stats` 时：展示顶部状态/用时、新旧壁纸分段比例条与目录/筛选/归档微卡片。
/// - 首次运行无上一轮可比时：展示简洁的基准提示，不画空图表。
/// - 中途停止或失败时：突出状态与原因说明，不画空图表。
/// - 连接旧版桌面端（无 `stats` 字段）时：退回显示 `detail` 文本，保持向后兼容。
struct LastRunCard: View {
    let last: LastRun
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var cardWidth: CGFloat = 0

    private var statusLook: StatusLook { StatusLook(last: last) }
    private var stackTilesVertically: Bool {
        dynamicTypeSize.isAccessibilitySize || (cardWidth > 0 && cardWidth < 236)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            statusDetailBlock
            if last.failed > 0 {
                copyFailedBanner(count: last.failed)
            }
            if last.status == "ok" {
                if let stats = last.stats {
                    okMetricsContent(stats)
                } else if let detail = last.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cardWidth = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    // MARK: 顶行：状态、时间与用时

    @ViewBuilder
    private var headerRow: some View {
        let elapsed = LastRunMetricsLogic.elapsedText(last.elapsed)
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                headerLeading
                elapsedPill(elapsed)
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                headerLeading
                Spacer(minLength: 6)
                elapsedPill(elapsed)
            }
        }
    }

    private var headerLeading: some View {
        HStack(spacing: 7) {
            Image(systemName: statusLook.icon)
                .font(.subheadline)
                .foregroundStyle(statusLook.color)
            if last.at > 0 {
                Text(last.date, format: .dateTime.month().day().hour().minute())
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                    .lineLimit(1)
            } else {
                Text(statusLook.badge ?? "已完成")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(statusLook.color)
            }
            if let badge = statusLook.badge, last.at > 0 {
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(statusLook.color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(statusLook.color.opacity(0.12), in: Capsule())
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private func elapsedPill(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "clock")
                .font(.caption2)
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Color.primary.opacity(0.055), in: Capsule())
        .fixedSize()
    }

    // MARK: 停止 / 失败 / 复制失败提示

    @ViewBuilder
    private var statusDetailBlock: some View {
        if last.status == "failed" {
            let msg = (last.error?.isEmpty == false) ? last.error! : "更换未能完成，详情请查看运行日志。"
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(.top, 2)
                Text(msg)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(11)
            .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        } else if last.status == "stopped" {
            let text = last.copied > 0
                ? "本次运行中途停止，已更换 \(last.copied) 张壁纸。"
                : "本次运行在复制壁纸前已停止。"
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "stop.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(11)
            .background(Color.tileBackground, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    private func copyFailedBanner(count: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
            Text("有 \(count) 张图片复制失败")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.red)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: 正常完成时的图形化指标

    @ViewBuilder
    private func okMetricsContent(_ stats: LastRunStats) -> some View {
        if let compare = stats.compare {
            compareBlock(compare)
        } else {
            firstBaselineNote
        }

        let tiles = buildSecondaryTiles(stats)
        if !tiles.isEmpty {
            secondaryMetricsLayout(tiles)
        }
    }

    private func compareBlock(_ compare: LastRunStats.Compare) -> some View {
        let overlapText = LastRunMetricsLogic.overlapPercentText(fresh: compare.fresh, repeated: compare.repeated)
        let fractions = LastRunMetricsLogic.barFractions(fresh: compare.fresh, repeated: compare.repeated)

        return VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    freshHeadline(compare.fresh)
                    overlapHeadline(overlapText, repeated: compare.repeated, alignTrailing: false)
                }
            } else {
                HStack(alignment: .lastTextBaseline, spacing: 10) {
                    freshHeadline(compare.fresh)
                    Spacer(minLength: 8)
                    overlapHeadline(overlapText, repeated: compare.repeated, alignTrailing: true)
                }
            }

            SegmentedComparisonBar(freshFraction: fractions.fresh, repeatedFraction: fractions.repeated)

            HStack(alignment: .center, spacing: 12) {
                legendDot(color: .accentColor, label: "新更换")
                legendDot(color: .repeatedBarColor, label: "重复")
                Spacer(minLength: 4)
                if compare.approx {
                    Text("按文件名近似对比")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func freshHeadline(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("新更换")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(count)")
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                Text("张")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func overlapHeadline(_ percent: String, repeated: Int, alignTrailing: Bool) -> some View {
        VStack(alignment: alignTrailing ? .trailing : .leading, spacing: 2) {
            Text("重合率")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(percent)
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(repeated > 0 ? .primary : .secondary)
                if repeated > 0 {
                    Text("· \(repeated) 张")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var firstBaselineNote: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "sparkles")
                .font(.subheadline)
                .foregroundStyle(Color.accentColor)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("已建立新的对比基准")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text("下次更换壁纸后，这里会展示与本轮的新旧对比。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(Color.tileBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: 次级指标微卡片（目录覆盖 / 筛选 / 归档）

    private struct MetricTile: Identifiable {
        let id: String
        let icon: String
        let iconColor: Color
        let title: String
        let primaryValue: String
        let primarySuffix: String?
        let subtitle: String
        let progress: Double?
    }

    private func buildSecondaryTiles(_ stats: LastRunStats) -> [MetricTile] {
        var tiles: [MetricTile] = []

        if let f = stats.folders, f.total > 0 {
            let ratio = LastRunMetricsLogic.folderCoverageRatio(covered: f.covered, total: f.total)
            let pct = LastRunMetricsLogic.folderCoveragePercentText(covered: f.covered, total: f.total)
            let sub = f.exhausted > 0
                ? "\(pct) · 另 \(f.exhausted) 个已轮完"
                : "覆盖率 \(pct)"
            tiles.append(MetricTile(
                id: "folders",
                icon: "folder.fill",
                iconColor: .secondary,
                title: "覆盖文件夹",
                primaryValue: "\(f.covered)",
                primarySuffix: "/ \(f.total)",
                subtitle: sub,
                progress: ratio
            ))
        }

        if let flt = stats.filter {
            if flt.simulated {
                let sub = flt.skipped > 0
                    ? "未删除，跳过 \(flt.skipped) 个目录"
                    : "仅模拟筛选，未删除原图"
                tiles.append(MetricTile(
                    id: "filter",
                    icon: "eye",
                    iconColor: flt.count > 0 ? .orange : .secondary,
                    title: "模拟筛选",
                    primaryValue: "\(flt.count)",
                    primarySuffix: "张不合格",
                    subtitle: sub,
                    progress: nil
                ))
            } else {
                let sub = flt.skipped > 0
                    ? "跳过 \(flt.skipped) 个未变目录"
                    : (flt.count > 0 ? "已清理不合格原图" : "全部符合画质要求")
                tiles.append(MetricTile(
                    id: "filter",
                    icon: flt.count > 0 ? "trash.fill" : "checkmark.shield",
                    iconColor: flt.count > 0 ? .red : .secondary,
                    title: "筛选删除",
                    primaryValue: "\(flt.count)",
                    primarySuffix: "张",
                    subtitle: sub,
                    progress: nil
                ))
            }
        }

        if let archived = stats.archived {
            tiles.append(MetricTile(
                id: "archived",
                icon: "archivebox",
                iconColor: .secondary,
                title: "归档副本",
                primaryValue: "\(archived)",
                primarySuffix: "张",
                subtitle: "已同步至归档目录",
                progress: nil
            ))
        }

        return tiles
    }

    @ViewBuilder
    private func secondaryMetricsLayout(_ tiles: [MetricTile]) -> some View {
        if tiles.count == 1 {
            metricTileView(tiles[0])
        } else if stackTilesVertically {
            VStack(spacing: 10) {
                ForEach(tiles) { tile in
                    metricTileView(tile)
                }
            }
        } else {
            VStack(spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    metricTileView(tiles[0])
                    metricTileView(tiles[1])
                }
                .fixedSize(horizontal: false, vertical: true)

                if tiles.count > 2 {
                    ForEach(tiles.dropFirst(2)) { extra in
                        compactStripTileView(extra)
                    }
                }
            }
        }
    }

    private func metricTileView(_ tile: MetricTile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: tile.icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tile.iconColor)
                Text(tile.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(tile.primaryValue)
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                if let suffix = tile.primarySuffix {
                    Text(suffix)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)

            if let progress = tile.progress {
                ThinProgressBar(progress: progress)
            }

            Spacer(minLength: 0)

            Text(tile.subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(11)
        .background(Color.tileBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func compactStripTileView(_ tile: MetricTile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: tile.icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tile.iconColor)
            Text(tile.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(tile.primaryValue)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                if let suffix = tile.primarySuffix {
                    Text(suffix)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.tileBackground, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    // MARK: 辅助类型与 VoiceOver 摘要

    private struct StatusLook {
        let icon: String
        let color: Color
        let badge: String?

        init(last: LastRun) {
            switch last.status {
            case "ok":
                icon = "checkmark.circle.fill"
                color = .green
                badge = nil
            case "stopped":
                icon = "stop.circle.fill"
                color = .secondary
                badge = "中途停止"
            default:
                icon = "exclamationmark.triangle.fill"
                color = .red
                badge = "未完成"
            }
        }
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if last.at > 0 {
            let dateStr = last.date.formatted(.dateTime.month().day().hour().minute())
            parts.append("上一轮对比，\(dateStr)")
        } else {
            parts.append("上一轮对比")
        }
        if let badge = statusLook.badge {
            parts.append(badge)
        }
        parts.append("用时 \(LastRunMetricsLogic.elapsedText(last.elapsed))")
        if last.status == "failed", let err = last.error, !err.isEmpty {
            parts.append(err)
        } else if last.status == "stopped", last.copied > 0 {
            parts.append("已更换 \(last.copied) 张壁纸")
        }
        if last.failed > 0 {
            parts.append("复制失败 \(last.failed) 张")
        }
        if last.status == "ok", let stats = last.stats {
            if let c = stats.compare {
                let pct = LastRunMetricsLogic.overlapPercentText(fresh: c.fresh, repeated: c.repeated)
                var text = "新更换 \(c.fresh) 张，重复 \(c.repeated) 张，重合率 \(pct)"
                if c.approx { text += "，按文件名近似对比" }
                parts.append(text)
            } else {
                parts.append("已建立新的对比基准")
            }
            if let f = stats.folders, f.total > 0 {
                let pct = LastRunMetricsLogic.folderCoveragePercentText(covered: f.covered, total: f.total)
                var text = "覆盖 \(f.covered) 个文件夹，共 \(f.total) 个，覆盖率 \(pct)"
                if f.exhausted > 0 { text += "，另有 \(f.exhausted) 个已轮完" }
                parts.append(text)
            }
            if let flt = stats.filter {
                var text = flt.simulated
                    ? "模拟筛选 \(flt.count) 张不合格，未删除"
                    : "筛选删除 \(flt.count) 张"
                if flt.skipped > 0 { text += "，跳过 \(flt.skipped) 个未变目录" }
                parts.append(text)
            }
            if let archived = stats.archived {
                parts.append("归档副本 \(archived) 张")
            }
        } else if last.status == "ok", let d = last.detail, !d.isEmpty {
            parts.append(d.replacingOccurrences(of: "\n", with: "，"))
        }
        return parts.joined(separator: "；")
    }
}

/// 新旧壁纸占比分段胶囊条：两段均有值时保留柔和间距与「外圆内微圆」造型，固定高度 10pt 不撑高列表行。
private struct SegmentedComparisonBar: View {
    let freshFraction: Double
    let repeatedFraction: Double

    private let barHeight: CGFloat = 10
    private let gap: CGFloat = 2.5

    var body: some View {
        GeometryReader { geo in
            let w = max(0, geo.size.width)
            if freshFraction > 0 && repeatedFraction > 0 {
                let usable = max(0, w - gap)
                let freshW = usable * freshFraction
                let repW = usable * repeatedFraction
                HStack(spacing: gap) {
                    UnevenRoundedRectangle(
                        topLeadingRadius: barHeight / 2,
                        bottomLeadingRadius: barHeight / 2,
                        bottomTrailingRadius: 2.5,
                        topTrailingRadius: 2.5,
                        style: .continuous
                    )
                    .fill(Color.accentColor)
                    .frame(width: freshW, height: barHeight)

                    UnevenRoundedRectangle(
                        topLeadingRadius: 2.5,
                        bottomLeadingRadius: 2.5,
                        bottomTrailingRadius: barHeight / 2,
                        topTrailingRadius: barHeight / 2,
                        style: .continuous
                    )
                    .fill(Color.repeatedBarColor)
                    .frame(width: repW, height: barHeight)
                }
            } else if freshFraction > 0 {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: w, height: barHeight)
            } else if repeatedFraction > 0 {
                Capsule()
                    .fill(Color.repeatedBarColor)
                    .frame(width: w, height: barHeight)
            } else {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: w, height: barHeight)
            }
        }
        .frame(height: barHeight)
    }
}

/// 目录覆盖用的 4pt 克制细进度条：中性深/浅灰，不抢主指标的强调色。
private struct ThinProgressBar: View {
    let progress: Double

    private let barHeight: CGFloat = 4

    var body: some View {
        GeometryReader { geo in
            let w = max(0, geo.size.width)
            let clamped = min(max(progress, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.09))
                if clamped > 0 {
                    Capsule()
                        .fill(Color.primary.opacity(0.45))
                        .frame(width: max(barHeight, w * clamped))
                }
            }
        }
        .frame(height: barHeight)
    }
}

private extension Color {
    /// 列表卡片内部次级微卡片底色：在浅色下为柔和浅灰、深色下为略抬升的深灰，保持原生系统层级。
    static let tileBackground = Color(uiColor: .tertiarySystemGroupedBackground)
    /// 比例条重复段与图例共用的中性灰，兼顾浅色与深色模式可见度。
    static let repeatedBarColor = Color.secondary.opacity(0.36)
}

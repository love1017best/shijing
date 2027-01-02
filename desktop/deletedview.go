package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"

	"desktop/core"

	"github.com/egoist/mygo/ui"
)

// deletedPageState 集中管理「删除记录」页筛选/折叠/列表缓存与图库页「不再选」虚拟列表状态。
type deletedPageState struct {
	delFilter                 bool
	delManual                 bool
	delClosed                 map[string]bool
	delClosedSeq              uint64
	delList                   ui.ListState
	delHeadH                  float32
	delView                   deletedViewCache
	delCache                  deleteCache
	excludedList              ui.ListState
	confirmRestoreAllExcluded bool
}

type deletedRowKind int

const (
	delRowHeader deletedRowKind = iota
	delRowEntry
)

type deletedListRow struct {
	kind       deletedRowKind
	day        string
	dayLabel   string
	countText  string
	closed     bool
	rec        core.DeleteRecord
	base       string
	dir        string
	dirDisplay string
	hhmm       string
	firstInGrp bool
	lastInGrp  bool
}

// formatDayDeleteCount 格式化「删除记录」单日标题中的分类数量明细：
// 既有筛选删除又有手动删除时显示「N 张（筛选 F、手动 M）」，只有一类时显示「筛选 F 张」或「手动 M 张」。
func formatDayDeleteCount(byFilter, byManual int) string {
	switch {
	case byFilter > 0 && byManual > 0:
		return fmt.Sprintf("%d 张（筛选 %d、手动 %d）", byFilter+byManual, byFilter, byManual)
	case byFilter > 0:
		return fmt.Sprintf("筛选 %d 张", byFilter)
	case byManual > 0:
		return fmt.Sprintf("手动 %d 张", byManual)
	default:
		return "0 张"
	}
}

// deletedViewCache 缓存删除记录页的分类统计与扁平化行视图，避免每帧重复统计、按天分组和格式化路径。
type deletedViewCache struct {
	valid      bool
	exists     bool
	size       int64
	mod        int64
	recLen     int
	filter     bool
	manual     bool
	closedSeq  uint64
	home       string
	year       int
	byFilter   int
	byManual   int
	latestText string
	rows       []deletedListRow
}

func (a *app) deletedViewRows(recs []core.DeleteRecord) *deletedViewCache {
	now := time.Now()
	home, _ := os.UserHomeDir()
	c := &a.delView
	modNano := a.delCache.mod.UnixNano()
	if c.valid && c.exists == a.delCache.exists && c.size == a.delCache.size && c.mod == modNano &&
		c.recLen == len(recs) && c.filter == a.delFilter && c.manual == a.delManual &&
		c.closedSeq == a.delClosedSeq && c.home == home && c.year == now.Year() {
		return c
	}
	byFilter, manual := core.CountDeletions(recs)
	latest := ""
	if len(recs) > 0 {
		latest = fmt.Sprintf("共 %s 张 · 最近一次 %s", humanCount(len(recs)), recs[0].At.Format("2006年1月2日 15:04"))
	}
	shownRecs := recs
	if a.delFilter || a.delManual {
		shownRecs = make([]core.DeleteRecord, 0, len(recs))
		for _, r := range recs {
			if (r.Manual() && a.delManual) || (!r.Manual() && a.delFilter) {
				shownRecs = append(shownRecs, r)
			}
		}
	}
	rows := make([]deletedListRow, 0, len(shownRecs)+16)
	for start := 0; start < len(shownRecs); {
		y, m, d := shownRecs[start].At.Date()
		end := start + 1
		for end < len(shownRecs) {
			ey, em, ed := shownRecs[end].At.Date()
			if ey != y || em != m || ed != d {
				break
			}
			end++
		}
		day := fmt.Sprintf("%04d-%02d-%02d", y, m, d)
		grp := shownRecs[start:end]
		grpFilter, grpManual := core.CountDeletions(grp)
		closed := a.delClosed[day]
		rows = append(rows, deletedListRow{
			kind:      delRowHeader,
			day:       day,
			dayLabel:  formatDayHeading(grp[0].At, now),
			countText: formatDayDeleteCount(grpFilter, grpManual),
			closed:    closed,
		})
		if !closed {
			for i, r := range grp {
				dir := filepath.Dir(r.Path)
				rows = append(rows, deletedListRow{
					kind:       delRowEntry,
					rec:        r,
					base:       filepath.Base(r.Path),
					dir:        dir,
					dirDisplay: tildifyWithHome(dir, home),
					hhmm:       r.At.Format("15:04"),
					firstInGrp: i == 0,
					lastInGrp:  i == len(grp)-1,
				})
			}
		}
		start = end
	}
	*c = deletedViewCache{
		valid:      true,
		exists:     a.delCache.exists,
		size:       a.delCache.size,
		mod:        modNano,
		recLen:     len(recs),
		filter:     a.delFilter,
		manual:     a.delManual,
		closedSeq:  a.delClosedSeq,
		home:       home,
		year:       now.Year(),
		byFilter:   byFilter,
		byManual:   manual,
		latestText: latest,
		rows:       rows,
	}
	return c
}

// deletedPage 列出删除日志里的记录：删掉的是 NAS 上的原图、不可撤销，需要能回头查删了什么、在哪、为什么。
// 顶上两个标签可以只看筛选删的、只看手动删的（也能都选，等于全看），每天的记录点标题能收起来。
func (a *app) deletedPage(c *ui.Context) {
	t := c.Theme()
	recs := a.deleteRecords()
	head := ui.Column(c).Gap(22).Children(func() {
		pageHeader(c, "删除记录", "筛选和手动删除的原图都记在这里。删除不可撤销，需要恢复时按路径到备份里找。", func() {
			iconButton(c, iconExternal, "显示日志文件").OnClick(func() { a.openPath(filepath.Dir(a.paths.DeleteLog)) })
		})
		if len(recs) == 0 {
			return
		}
		vm := a.deletedViewRows(recs)
		// 两个类型标签（点一下只看这类，再点取消）+ 数量和最近一次
		ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
			a.delTypeChip(c, "筛选删除", vm.byFilter, &a.delFilter, "筛选时按规则删除的（竖屏、接近正方形、分辨率不足）")
			a.delTypeChip(c, "手动删除", vm.byManual, &a.delManual, "在预览、右键菜单或手机上点击「删除图库里的原图」删除的")
			ui.Spacer(c)
			muted(c, vm.latestText)
		})
	})
	a.delHeadH = head.LayoutBounds().H

	if len(recs) == 0 {
		panel(c).Children(func() {
			ui.Column(c).Height(120).Center().Gap(6).Children(func() {
				ui.Icon(c, iconTrash).FontSize(22).TextColor(t.TextMuted)
				ui.Text(c, "暂无删除记录").FontSize(13).TextColor(t.TextMuted)
			})
		})
		return
	}

	vm := a.deletedViewRows(recs)
	if len(vm.rows) == 0 {
		panel(c).Children(func() {
			ui.Column(c).Height(96).Center().Children(func() { muted(c, "没有符合筛选的记录。") })
		})
		return
	}

	listH := max(240, a.viewH-a.delHeadH-22-32)
	ui.List(c, &a.delList, len(vm.rows), func(i int) {
		it := vm.rows[i]
		switch it.kind {
		case delRowHeader:
			topPad := float32(14)
			if i == 0 {
				topPad = 0
			}
			closed := it.closed
			state := "点击收起"
			if closed {
				state = "点击展开"
			}
			c.Key("day:" + it.day)
			head := ui.ToggleBase(c, &closed).Row().Gap(8).AlignItems(ui.Center).
				Padding(topPad, 4, 8, 4).Cursor(ui.CursorPointer).
				Label(fmt.Sprintf("%s，%s，%s", it.dayLabel, it.countText, state))
			head.Children(func() {
				ui.Text(c, it.dayLabel).FontSize(13).Bold()
				ui.Text(c, it.countText).FontSize(12).TextColor(t.TextMuted)
				ui.Spacer(c)
				icon := iconChevronDown
				if closed {
					icon = iconChevronRight
				}
				ui.Icon(c, icon).FontSize(13).TextColor(t.TextMuted)
			})
			if closed != it.closed {
				if a.delClosed == nil {
					a.delClosed = map[string]bool{}
				}
				a.delClosed[it.day] = closed
				a.delClosedSeq++
			}
		case delRowEntry:
			c.Key(i)
			a.deletedListItem(c, it)
		}
	}).Height(listH)
}

// delTypeChip 是删除记录页的一个类型标签：点一下（或聚焦后按空格）只看这类，再点取消；两个都关着等于全部。
func (a *app) delTypeChip(c *ui.Context, title string, n int, on *bool, tip string) {
	t := c.Theme()
	bg, fg := t.TextMuted.Alpha(0.12), t.Text
	if *on {
		bg, fg = t.Accent, ui.RGB(255, 255, 255)
	}
	chip := ui.ToggleBase(c, on).Row().AlignItems(ui.Center).Gap(6).Padding(5, 10).Radius(14).
		Background(bg).Cursor(ui.CursorPointer).Tooltip(tip).Label(fmt.Sprintf("%s %d 张", title, n))
	chip.Children(func() {
		ui.Text(c, title).FontSize(12).Bold().TextColor(fg)
		ui.Text(c, fmt.Sprint(n)).FontSize(11).TextColor(fg.Alpha(0.82))
	})
}

func (a *app) deletedListItem(c *ui.Context, it deletedListRow) {
	t := c.Theme()
	topPad, botPad := float32(7), float32(7)
	if it.firstInGrp {
		topPad = 11
	}
	if it.lastInGrp {
		botPad = 11
	}
	wrap := ui.Column(c).Background(panelBg(t))
	if it.firstInGrp && it.lastInGrp {
		wrap.Radius(12)
	} else if it.firstInGrp {
		wrap.Radius(12, 12, 0, 0)
	} else if it.lastInGrp {
		wrap.Radius(0, 0, 12, 12)
	}
	wrap.Children(func() {
		if !it.firstInGrp {
			ui.Box(c).Height(1).Background(hairline(t)).Margin(0, 14)
		}
		row := ui.Row(c).Gap(10).AlignItems(ui.Center).Padding(topPad, 14, botPad, 14)
		row.ContextMenu(func(m *ui.Menu) {
			if m.Item("在 Finder 中打开所在文件夹").Chosen() {
				a.openSourceDir(it.dir)
			}
			if m.Item("拷贝完整路径").Chosen() {
				c.WriteClipboard(it.rec.Path)
				a.toast = "已拷贝路径"
			}
		}).Children(func() {
			ui.Icon(c, iconTrash).FontSize(12).TextColor(t.Danger.Alpha(0.8))
			ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
				ui.Row(c).Gap(8).AlignItems(ui.Baseline).MinWidth(0).Children(func() {
					ui.Text(c, it.base).Font("Menlo").FontSize(12).SingleLine().Shrink(1)
					if it.rec.Reason != "" {
						ui.Text(c, it.rec.Reason).FontSize(11.5).TextColor(t.Warning).SingleLine().Shrink(0)
					}
				})
				ui.Text(c, it.dirDisplay).FontSize(11).TextColor(t.TextMuted).SingleLine().Tooltip(it.dir)
			})
			ui.Text(c, it.hhmm).FontSize(11.5).TextColor(t.TextMuted).Shrink(0)
		})
	})
}

const excludedInlineMax = 12

// excludedSection 是图库页底部的排除名单：在概览页缩略图上「不再选它」的原图，可以恢复。
// 条目较少时自然展开，较多时走 ui.List 虚拟化，避免几百条名单每帧全量重建节点。
func (a *app) excludedSection(c *ui.Context) {
	t := c.Theme()
	if len(a.cfg.Excluded) == 0 {
		return
	}
	c.Key("excluded")
	renderRow := func(p string) {
		c.Key(p)
		ui.Row(c).Gap(10).AlignItems(ui.Center).Padding(7, 14).Children(func() {
			ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
				ui.Text(c, filepath.Base(p)).Font("Menlo").FontSize(12).SingleLine()
				ui.Text(c, tildify(filepath.Dir(p))).FontSize(11).TextColor(t.TextMuted).SingleLine().Tooltip(p)
			})
			ui.Button(c, "恢复").Label("恢复 " + filepath.Base(p)).OnClick(func() {
				a.cfg.Excluded = slices.DeleteFunc(a.cfg.Excluded, func(item string) bool { return item == p })
			})
		})
	}
	ui.Column(c).Gap(10).Children(func() {
		ui.Row(c).Gap(10).AlignItems(ui.Center).Children(func() {
			ui.Box(c).Size(28, 28).Radius(8).Center().Background(t.TextMuted.Alpha(0.12)).Children(func() {
				ui.Icon(c, iconXCircle).FontSize(15).TextColor(t.TextMuted)
			})
			ui.Text(c, "不再选的图片").FontSize(16).Bold()
			helpDot(c, "不再选的图片", "在概览页或壁纸页选了「移出并不再选它」的原图，采样时会跳过。原图没有删除。")
			ui.Text(c, fmt.Sprint(len(a.cfg.Excluded))).FontSize(12).TextColor(t.TextMuted)
			ui.Spacer(c)
			ui.Button(c, "全部恢复").OnClick(func() { a.confirmRestoreAllExcluded = true })
		})
		panel(c).Padding(4, 0).Children(func() {
			if len(a.cfg.Excluded) <= excludedInlineMax {
				for _, p := range a.cfg.Excluded {
					renderRow(p)
				}
				return
			}
			ui.List(c, &a.excludedList, len(a.cfg.Excluded), func(i int) {
				if i >= 0 && i < len(a.cfg.Excluded) {
					renderRow(a.cfg.Excluded[i])
				}
			}).Height(360)
		})
	})
}

// restoreAllExcludedModal 为「不再选」名单的「全部恢复」提供二次确认，与移动端保持一致。
func (a *app) restoreAllExcludedModal(c *ui.Context) {
	if len(a.cfg.Excluded) == 0 {
		a.confirmRestoreAllExcluded = false
		return
	}
	modalDialog(c, &a.confirmRestoreAllExcluded, "恢复全部不再选的图片", func() {
		t := c.Theme()
		ui.Column(c).Width(400).Gap(14).Padding(20).Children(func() {
			ui.Text(c, fmt.Sprintf("恢复全部 %d 张？", len(a.cfg.Excluded))).FontSize(15).Bold()
			muted(c, "恢复后，这些原图下次换壁纸会重新参与采样。")
			ui.Row(c).Gap(8).Justify(ui.End).Children(func() {
				ui.Button(c, "取消").OnClick(func() { a.confirmRestoreAllExcluded = false })
				ui.Button(c, "确认恢复").Background(t.Accent).TextColor(ui.RGB(255, 255, 255)).OnClick(func() {
					a.cfg.Excluded = []string{}
					a.confirmRestoreAllExcluded = false
				})
			})
		})
	})
}

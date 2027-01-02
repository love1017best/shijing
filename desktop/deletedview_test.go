package main

import (
	"fmt"
	"testing"
	"time"

	"desktop/core"
)

func TestDeletedPageFilterChipsAndCollapse(t *testing.T) {
	f, tt := newFakeApp(t)
	core.LogDeletion(f.paths.DeleteLog, "/Volumes/Media0/Lib/a.jpg", 3840, 2160, "竖屏")
	core.LogDeletion(f.paths.DeleteLog, "/Volumes/Media0/Lib/b.jpg", 3840, 2160, "分辨率不足")
	core.LogDeletion(f.paths.DeleteLog, "/Volumes/Media0/Lib/c.jpg", 3840, 2160, core.ReasonManual)
	tt.Frame()
	click(t, tt, "删除记录")
	tt.Frame()
	for _, s := range []string{"a.jpg", "b.jpg", "c.jpg", "共 3 张", "3 张（筛选 2、手动 1）"} {
		if !tt.HasText(s) {
			t.Fatalf("删除记录页应显示 %q: %q", s, tt.Texts())
		}
	}

	// 只看手动删除：当日标题只显示手动删除数量
	click(t, tt, "手动删除 1 张")
	tt.Frame()
	if !f.delManual || f.delFilter || tt.HasText("a.jpg") || !tt.HasText("c.jpg") || !tt.HasText("手动 1 张") {
		t.Errorf("只看手动删除时应只剩 c.jpg 并显示「手动 1 张」: filter=%v manual=%v %q", f.delFilter, f.delManual, tt.Texts())
	}

	// 再选上筛选删除：两个都选就是全看，当日标题恢复分类汇总
	click(t, tt, "筛选删除 2 张")
	tt.Frame()
	if !tt.HasText("a.jpg") || !tt.HasText("c.jpg") || !tt.HasText("3 张（筛选 2、手动 1）") {
		t.Errorf("两个标签都选时应看全部并显示分类统计: %q", tt.Texts())
	}

	// 取消手动删除，只看筛选删除：当日标题只显示筛选删除数量
	click(t, tt, "手动删除 1 张")
	tt.Frame()
	if !f.delFilter || f.delManual || tt.HasText("c.jpg") || !tt.HasText("a.jpg") || !tt.HasText("筛选 2 张") {
		t.Errorf("只看筛选删除时应只剩筛选记录并显示「筛选 2 张」: filter=%v manual=%v %q", f.delFilter, f.delManual, tt.Texts())
	}

	// 两个都取消也回到全部
	click(t, tt, "筛选删除 2 张")
	tt.Frame()
	if f.delFilter || f.delManual || !tt.HasText("a.jpg") || !tt.HasText("3 张（筛选 2、手动 1）") {
		t.Errorf("取消标签后应显示全部: filter=%v manual=%v %q", f.delFilter, f.delManual, tt.Texts())
	}

	// 点日期标题收起、再点展开
	day := formatDayHeading(time.Now(), time.Now())
	click(t, tt, day+"，3 张（筛选 2、手动 1），点击收起")
	tt.Frame()
	if tt.HasText("a.jpg") || !tt.HasText("点击展开") {
		t.Errorf("点日期标题应收起当天的记录: %q", tt.Texts())
	}
	click(t, tt, day+"，3 张（筛选 2、手动 1），点击展开")
	tt.Frame()
	if !tt.HasText("a.jpg") || !tt.HasText("点击收起") {
		t.Errorf("再点一次应该展开: %q", tt.Texts())
	}
}

func TestFormatDayDeleteCount(t *testing.T) {
	t.Parallel()
	cases := []struct {
		filter, manual int
		want           string
	}{
		{2, 1, "3 张（筛选 2、手动 1）"},
		{5, 0, "筛选 5 张"},
		{0, 3, "手动 3 张"},
		{0, 0, "0 张"},
	}
	for _, tc := range cases {
		if got := formatDayDeleteCount(tc.filter, tc.manual); got != tc.want {
			t.Errorf("formatDayDeleteCount(%d, %d) = %q, want %q", tc.filter, tc.manual, got, tc.want)
		}
	}
}

func TestDeletedViewShowsAllRecordsWithout500Cap(t *testing.T) {
	t.Parallel()
	a := newHeadlessApp(t)
	now := time.Now()
	yesterday := now.AddDate(0, 0, -1)

	const total = 620
	recs := make([]core.DeleteRecord, 0, total)
	for i := range total {
		at := now
		if i >= 400 {
			at = yesterday
		}
		reason := "竖屏"
		if i%10 == 0 {
			reason = core.ReasonManual
		}
		recs = append(recs, core.DeleteRecord{
			At:     at,
			Path:   fmt.Sprintf("/Volumes/Media0/Lib/img_%04d.jpg", i),
			Reason: reason,
		})
	}

	vm := a.deletedViewRows(recs)
	var headers, entries int
	var dayCounts []string
	for _, row := range vm.rows {
		switch row.kind {
		case delRowHeader:
			headers++
			dayCounts = append(dayCounts, row.countText)
		case delRowEntry:
			entries++
		}
	}
	if headers != 2 {
		t.Fatalf("应有 2 个日期分组头，实际 %d", headers)
	}
	if entries != total {
		t.Fatalf("应完整显示全部 %d 条删除记录，实际 %d 条", total, entries)
	}
	if dayCounts[0] != "400 张（筛选 360、手动 40）" || dayCounts[1] != "220 张（筛选 198、手动 22）" {
		t.Errorf("每日分类统计不符合预期: %v", dayCounts)
	}
}

func TestExcludedRestoreAllConfirmation(t *testing.T) {
	f, tt := newFakeApp(t)
	f.cfg.Excluded = []string{"/Volumes/Media0/a.jpg", "/Volumes/Media0/b.jpg"}
	tt.Frame()
	click(t, tt, "图库")
	tt.Frame()

	// 点击「全部恢复」只弹出确认框，不直接清空
	click(t, tt, "全部恢复")
	tt.Frame()
	if len(f.cfg.Excluded) != 2 || !tt.HasText("恢复全部 2 张？") {
		t.Fatalf("点击全部恢复应弹出二次确认且暂不清空: excluded=%v texts=%q", f.cfg.Excluded, tt.Texts())
	}

	// 点「取消」关闭弹层并保留名单
	click(t, tt, "取消")
	tt.Frame()
	if len(f.cfg.Excluded) != 2 || tt.HasText("恢复全部 2 张？") {
		t.Fatalf("取消后应关闭确认框并保留名单: excluded=%v texts=%q", f.cfg.Excluded, tt.Texts())
	}

	// 再次点「全部恢复」并确认，清空名单
	click(t, tt, "全部恢复")
	tt.Frame()
	click(t, tt, "确认恢复")
	tt.Frame()
	if len(f.cfg.Excluded) != 0 {
		t.Fatalf("确认恢复后应清空不再选名单: %v", f.cfg.Excluded)
	}
}

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"desktop/core"
)

// ── 定时自动换壁纸 ──────────────────────────────────────────────────────────

// autoRunLabel 是间隔的说法：「每 6 小时」「每天」「每周」。
func autoRunLabel(hours int) string {
	switch {
	case hours <= 0:
		return "关闭"
	case hours == 24:
		return "每天"
	case hours == 168:
		return "每周"
	case hours%24 == 0:
		return fmt.Sprintf("每 %d 天", hours/24)
	default:
		return fmt.Sprintf("每 %d 小时", hours)
	}
}

// nextAutoRun 是下一次自动运行的时间；没开启时返回零值。从上次运行（不论成败，含重启前从 ui_state.json
// 恢复的记录）开始计时，从没运行过时才从应用启动开始计时。
func (a *app) nextAutoRun() time.Time {
	h := a.currentAutoRunHours()
	if h <= 0 {
		return time.Time{}
	}
	base := a.started
	if a.last != nil && !a.last.at.IsZero() {
		base = a.last.at
	}
	return base.Add(time.Duration(h) * time.Hour)
}

// unixSec 将 time.Time 转为 Unix 秒；零值返回 0，避免 time.Time{}.Unix() 产出负数公元元年时间戳。
func unixSec(t time.Time) int64 {
	if t.IsZero() {
		return 0
	}
	return t.Unix()
}

var zhWeekdays = [7]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}

// formatDayHeading 格式化「删除记录」等按天分组标题：当年显示「1月2日 周六」，跨年补全年份「2006年1月2日 周五」。
func formatDayHeading(at, now time.Time) string {
	wd := zhWeekdays[at.Weekday()]
	if at.Year() != now.Year() {
		return at.Format("2006年1月2日") + " " + wd
	}
	return at.Format("1月2日") + " " + wd
}

// formatShortTime 格式化简短时间：当年显示「1月2日 15:04」，跨年补全年份「2006年1月2日 15:04」。
func formatShortTime(at, now time.Time) string {
	if at.Year() != now.Year() {
		return at.Format("2006年1月2日 15:04")
	}
	return at.Format("1月2日 15:04")
}

// formatNextAuto 格式化下一次自动换壁纸的时间：已到点（重启时已超过间隔）显示「即将运行」。
func formatNextAuto(next, now time.Time) string {
	if !next.After(now) {
		return "即将运行"
	}
	return formatShortTime(next, now)
}

// maybeAutoRun 由后台的定时器每分钟在主线程上调一次（关窗后应用仍在后台运行）。
func (a *app) maybeAutoRun(now time.Time) {
	next := a.nextAutoRun()
	if next.IsZero() || now.Before(next) || a.running || !a.canRun() {
		return
	}
	a.startRunWith(runOpts{auto: true})
}

// ── 删除记录 ──────────────────────────────────────────────────────────────

// deleteCacheTTL 是 deleteRecords() 的 stat 冷却时间，避免鼠标悬停、滚动等高频重绘每帧调 os.Stat。
const deleteCacheTTL = time.Second

// deleteCache 缓存读出来的删除日志，文件没变（大小和修改时间）就不重读。
type deleteCache struct {
	checkedAt time.Time
	exists    bool
	size      int64
	mod       time.Time
	recs      []core.DeleteRecord
	byDir     map[string]int // 图库目录 → 累计删除张数
	dirs      string         // byDir 是按哪组目录算的
}

// invalidateDeleteCache 在本进程写入删除日志或切换至删除记录页时调用，下次读取立即 stat。
func (a *app) invalidateDeleteCache() {
	a.delCache.checkedAt = time.Time{}
}

func (a *app) deleteRecords() []core.DeleteRecord {
	now := time.Now()
	if !a.delCache.checkedAt.IsZero() && now.Sub(a.delCache.checkedAt) < deleteCacheTTL {
		return a.delCache.recs
	}
	st, err := os.Stat(a.paths.DeleteLog)
	if err != nil {
		a.delCache = deleteCache{checkedAt: now}
		return nil
	}
	if !a.delCache.exists || st.Size() != a.delCache.size || !st.ModTime().Equal(a.delCache.mod) {
		a.delCache = deleteCache{
			checkedAt: now,
			exists:    true,
			size:      st.Size(),
			mod:       st.ModTime(),
			recs:      core.ReadDeleteLog(a.paths.DeleteLog),
		}
	} else {
		a.delCache.checkedAt = now
	}
	return a.delCache.recs
}

// deletedIn 是某个图库目录累计删除了几张（按路径前缀从删除日志里数）。
func (a *app) deletedIn(dir string) int {
	recs := a.deleteRecords()
	dirs := a.allDirs()
	key := strings.Join(dirs, "\x00")
	if a.delCache.byDir == nil || a.delCache.dirs != key {
		a.delCache.byDir, a.delCache.dirs = map[string]int{}, key
		prefixes := make([]string, len(dirs))
		for i, d := range dirs {
			prefixes[i] = filepath.Clean(core.ExpandUser(d)) + string(filepath.Separator)
		}
		for _, r := range recs {
			for i, prefix := range prefixes {
				if strings.HasPrefix(r.Path, prefix) {
					a.delCache.byDir[dirs[i]]++
				}
			}
		}
	}
	return a.delCache.byDir[dir]
}

// ── 统计和预估 ────────────────────────────────────────────────────────────

func (a *app) sourceStat(dir string) (core.SourceStat, bool) {
	if a.lastGood == nil {
		return core.SourceStat{}, false
	}
	for _, s := range a.lastGood.Copy.Sources {
		if s.Dir == core.ExpandUser(dir) || s.Dir == dir {
			return s, true
		}
	}
	return core.SourceStat{}, false
}

// estimateBytes 按上一轮复制的平均大小估算 n 张要占多少空间；没有数据（软链接、没运行过）返回 0。
func (a *app) estimateBytes(n int) (perImage, total int64) {
	if a.lastGood == nil || a.lastGood.Copy.Copied == 0 || a.lastGood.Copy.Bytes == 0 {
		return 0, 0
	}
	per := a.lastGood.Copy.Bytes / int64(a.lastGood.Copy.Copied)
	return per, per * int64(n)
}

func humanBytes(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MB", float64(n)/(1<<20))
	default:
		return fmt.Sprintf("%d KB", max(1, n>>10))
	}
}

// humanCount 把大数字写成「2.8 万」。
func humanCount(n int) string {
	if n >= 10000 {
		return strings.TrimSuffix(fmt.Sprintf("%.1f", float64(n)/10000), ".0") + " 万"
	}
	return fmt.Sprint(n)
}

// copyETA 是复制阶段的剩余时间，按已用时间和已复制张数线性估算；刚开始数据太少时返回 ""。
func (a *app) copyETA(now time.Time) string {
	p := a.prog
	if p.stage != core.StageCopy || p.done < 3 || p.total <= p.done || a.copyT0.IsZero() {
		return ""
	}
	elapsed := now.Sub(a.copyT0)
	if elapsed < 2*time.Second {
		return ""
	}
	left := time.Duration(float64(elapsed) / float64(p.done) * float64(p.total-p.done))
	switch {
	case left < time.Minute:
		return fmt.Sprintf("约剩 %d 秒", max(1, int(left.Seconds()+0.5)))
	default:
		return fmt.Sprintf("约剩 %d 分钟", int(left.Minutes()+0.5))
	}
}

package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"desktop/core"
)

// 图库没连上时点「删除原图」：不报错，记进队列，壁纸文件夹里那份照样移出（可以 ⌘Z 撤销）。
func TestDeleteOriginalQueuesWhenLibraryOffline(t *testing.T) {
	f, tt := newFakeApp(t)
	dir := t.TempDir()
	wall := filepath.Join(dir, "壁纸.jpg")
	if err := os.WriteFile(wall, []byte("wall"), 0o644); err != nil {
		t.Fatal(err)
	}
	f.cfg.FilterAndSampleDirs = []string{"/Volumes/Offline/Fav"}
	f.checkMounts()
	f.settle(t, tt, func() bool { return f.unmountedCount() == 1 })

	src := "/Volumes/Offline/Fav/原图.jpg"
	f.walls.all = []string{wall}
	f.walls.sources = map[string]string{"壁纸.jpg": src}
	f.deleteOriginal(wall)

	if len(f.pending) != 1 || f.pending[0].Path != src {
		t.Fatalf("应当排一条队: %+v", f.pending)
	}
	if got := core.LoadPending(f.paths.Pending); len(got) != 1 || got[0].Path != src {
		t.Errorf("队列应当写到磁盘: %+v", got)
	}
	if _, err := os.Stat(wall); !os.IsNotExist(err) {
		t.Errorf("壁纸文件夹里那份应当已经移出: %v", err)
	}
	if len(f.undo) != 1 {
		t.Errorf("移出应当可以 ⌘Z 撤销，撤销栈里有 %d 条", len(f.undo))
	}
	if !slices.ContainsFunc(f.log, func(s string) bool { return strings.Contains(s, "原图删除已排队") }) {
		t.Errorf("运行日志里应当记一条排队: %v", f.log)
	}
}

// 图库连上以后（挂载检查通过）自动执行队列，并记进删除记录。
func TestPendingRunsWhenLibraryBack(t *testing.T) {
	f, tt := newFakeApp(t)
	dir := t.TempDir()
	src := filepath.Join(dir, "原图.jpg")
	if err := os.WriteFile(src, []byte("img"), 0o644); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(src)
	if err != nil {
		t.Fatal(err)
	}
	f.cfg.SampleOnlyDirs = []string{dir}
	f.mounts[dir] = mountOK
	f.pending = []core.PendingDelete{{Path: src, AddedAt: time.Now(), Size: fi.Size(), ModTime: fi.ModTime()}}

	f.maybeProcessPending()
	f.settle(t, tt, func() bool { return len(f.pending) == 0 })

	if _, err := os.Stat(src); !os.IsNotExist(err) {
		t.Errorf("连上后应当把排队的原图删掉: %v", err)
	}
	recs := core.ReadDeleteLog(f.paths.DeleteLog)
	if len(recs) != 1 || recs[0].Path != src || !recs[0].Manual() {
		t.Errorf("应当记进删除记录: %+v", recs)
	}
}

// 图库还没连上时不执行，队列原样留着。
func TestPendingWaitsWhileLibraryOffline(t *testing.T) {
	f, tt := newFakeApp(t)
	f.cfg.SampleOnlyDirs = []string{"/Volumes/Offline/Fav"}
	f.checkMounts()
	f.settle(t, tt, func() bool { return f.unmountedCount() == 1 })
	f.pending = []core.PendingDelete{{Path: "/Volumes/Offline/Fav/原图.jpg"}}

	f.maybeProcessPending()
	tt.Frame()
	if len(f.pending) != 1 {
		t.Errorf("图库没连上时不该动队列: %+v", f.pending)
	}
}

// 排队期间文件被改过：不删，提示一句，队列里也不再留（不再自动重试）。
func TestPendingSkipsFileChangedAfterQueuing(t *testing.T) {
	f, tt := newFakeApp(t)
	dir := t.TempDir()
	src := filepath.Join(dir, "原图.jpg")
	if err := os.WriteFile(src, []byte("img"), 0o644); err != nil {
		t.Fatal(err)
	}
	f.cfg.SampleOnlyDirs = []string{dir}
	f.mounts[dir] = mountOK
	f.pending = []core.PendingDelete{{Path: src, Size: 999, ModTime: time.Now().Add(-time.Hour)}}

	f.maybeProcessPending()
	f.settle(t, tt, func() bool { return len(f.pending) == 0 })

	if _, err := os.Stat(src); err != nil {
		t.Errorf("改过的文件不该删: %v", err)
	}
	if !tt.HasText("在排队期间被修改，未删除") {
		t.Errorf("应当提示没删: %v", tt.Texts())
	}
}

// 概览上的队列提示，点开能逐条取消。
func TestPendingBarCancel(t *testing.T) {
	f, tt := newFakeApp(t)
	f.pending = []core.PendingDelete{
		{Path: "/Volumes/Media0/a/1.jpg", Wall: "1.jpg"},
		{Path: "/Volumes/Media0/a/2.jpg", Wall: "2.jpg"},
	}
	tt.Frame()
	if !tt.HasText("2 张原图等待删除") {
		t.Fatalf("概览应当有队列提示: %v", tt.Texts())
	}
	click(t, tt, "查看")
	if !tt.HasText("待删除的原图") {
		t.Fatalf("应当打开弹层: %v", tt.Texts())
	}
	click(t, tt, "取消")
	tt.Frame()
	if len(f.pending) != 1 {
		t.Errorf("应当只剩一条: %+v", f.pending)
	}
	click(t, tt, "全部取消")
	tt.Frame()
	if len(f.pending) != 1 || !tt.HasText("确认全部取消") {
		t.Fatalf("点击全部取消应弹出二次确认且暂不清空: pending=%+v texts=%v", f.pending, tt.Texts())
	}
	click(t, tt, "返回")
	tt.Frame()
	if len(f.pending) != 1 || tt.HasText("确认全部取消") {
		t.Fatalf("点击返回应收起确认条并保留队列: pending=%+v texts=%v", f.pending, tt.Texts())
	}
	click(t, tt, "全部取消")
	tt.Frame()
	click(t, tt, "确认全部取消")
	tt.Frame()
	if len(f.pending) != 0 {
		t.Errorf("确认全部取消后应清空队列: %+v", f.pending)
	}
	if got := core.LoadPending(f.paths.Pending); len(got) != 0 {
		t.Errorf("磁盘上的队列也要清掉: %+v", got)
	}
}

// 超过 8 条待删原图时，弹层可滚动展示全部条目，不再截断前 8 条。
func TestPendingModalShowsAllItemsWithout8Cap(t *testing.T) {
	f, tt := newFakeApp(t)
	f.pending = make([]core.PendingDelete, 0, 12)
	for i := range 12 {
		f.pending = append(f.pending, core.PendingDelete{
			Path: filepath.Join("/Volumes/Media0/a", string(rune('a'+i))+".jpg"),
			Wall: string(rune('a'+i)) + ".jpg",
		})
	}
	tt.Frame()
	click(t, tt, "查看")
	tt.Frame()
	if !tt.HasText("待删除的原图（12 项）") {
		t.Fatalf("弹层标题应显示完整数量 12 项: %v", tt.Texts())
	}
	if tt.HasText("取消上方条目后会继续显示") {
		t.Fatalf("不应再出现 8 条截断提示: %v", tt.Texts())
	}
}

// 后台 RunPending 执行期间取消旧项、新入队新项：applyPending 既不复活已取消项，也不覆盖新入队项。
func TestPendingApplyMergesConcurrentChanges(t *testing.T) {
	t.Parallel()
	f := newHeadlessApp(t)
	a := core.PendingDelete{Path: "/Volumes/Media0/a.jpg", Wall: "a.jpg"}
	b := core.PendingDelete{Path: "/Volumes/Media0/b.jpg", Wall: "b.jpg"}
	c := core.PendingDelete{Path: "/Volumes/Media0/c.jpg", Wall: "c.jpg"}
	f.pending = []core.PendingDelete{a, b}
	f.pendingBusy = true
	f.pendingCanceled = map[string]bool{}

	// 执行期间用户取消了 b，又新排队了 c
	f.cancelPending(1)
	f.pending = append(f.pending, c)
	if !f.pendingCanceled[b.Path] {
		t.Fatalf("pendingBusy 期间取消应记录 pendingCanceled")
	}
	// 后台结果报告 a 已删除、b 仍在 Kept（例如取消前 stat 失败）
	f.applyPending(core.PendingResult{
		Deleted: []core.PendingDelete{a},
		Kept:    []core.PendingDelete{b},
	})
	if len(f.pending) != 1 || f.pending[0].Path != c.Path {
		t.Fatalf("应只保留新入队的 c，不能复活 b 或丢掉 c: %+v", f.pending)
	}
}

// 带末尾斜杠的配置目录也能正确命中挂载表，且在途探测未结束时不会重复拉起 statDir。
func TestMountKeyNormalizationAndProbeDedup(t *testing.T) {
	f, tt := newFakeApp(t)
	release := make(chan struct{})
	calls := make(chan string, 4)
	f.statDir = func(dir string) bool {
		calls <- dir
		<-release
		return false
	}
	f.cfg.SampleOnlyDirs = []string{"/Volumes/Offline/Fav/"}
	f.checkMounts()
	f.checkMounts() // 第一次还在阻塞，第二次应去重
	select {
	case <-calls:
	case <-time.After(time.Second):
		t.Fatal("应当发起一次 statDir")
	}
	select {
	case dup := <-calls:
		t.Fatalf("在途探测未完成时不应重复探测: %s", dup)
	case <-time.After(80 * time.Millisecond):
	}
	close(release)
	f.settle(t, tt, func() bool { return f.unmountedCount() == 1 })
	if !f.sourceUnmounted("/Volumes/Offline/Fav/a.jpg") {
		t.Fatal("带末尾斜杠的目录应正确命中 sourceUnmounted")
	}
}

// 图库目录仍处于探测中（mountUnknown）时，maybeProcessPending 不得提前启动后台待删。
func TestPendingWaitsWhileCheckingMounts(t *testing.T) {
	t.Parallel()
	f := newHeadlessApp(t)
	f.cfg.FilterAndSampleDirs = []string{"/Volumes/Local/A", "/Volumes/NAS/B"}
	f.mounts[mountKey("/Volumes/Local/A")] = mountOK
	f.mounts[mountKey("/Volumes/NAS/B")] = mountUnknown
	f.pending = []core.PendingDelete{{Path: "/Volumes/NAS/B/a.jpg", Wall: "a.jpg"}}

	f.maybeProcessPending()
	if f.pendingBusy {
		t.Fatal("仍有目录处于 mountUnknown 时不应启动待删执行")
	}
}

// applyPending 仅含 Gone 时不提示「删除了 0 张」，含 Gone+Stale 时保留 Stale 警告。
func TestApplyPendingGoneAndStaleToast(t *testing.T) {
	t.Parallel()
	f := newHeadlessApp(t)
	gone := core.PendingDelete{Path: "/Volumes/Media0/gone.jpg", Wall: "gone.jpg"}
	stale := core.PendingDelete{Path: "/Volumes/Media0/stale.jpg", Wall: "stale.jpg"}

	f.pending = []core.PendingDelete{gone}
	f.applyPending(core.PendingResult{Gone: []core.PendingDelete{gone}})
	if strings.Contains(f.toast, "删除了 0 张") || !strings.Contains(f.toast, "已不存在") {
		t.Fatalf("仅 Gone 时提示有误: %q", f.toast)
	}

	f.toast = ""
	f.pending = []core.PendingDelete{gone, stale}
	f.applyPending(core.PendingResult{
		Gone:  []core.PendingDelete{gone},
		Stale: []core.PendingDelete{stale},
	})
	if !strings.Contains(f.toast, "被修改") {
		t.Fatalf("Gone 与 Stale 并存时不应吞掉 Stale 提示: %q", f.toast)
	}
}

// 另一个进程（如命令行）持有 run.lock 时，待删队列跳过本轮、保留文件与队列，释放锁后正常执行。
func TestPendingSkipsWhenRunLocked(t *testing.T) {
	f, tt := newFakeApp(t)
	srcDir := t.TempDir()
	src := filepath.Join(srcDir, "a.jpg")
	if err := os.WriteFile(src, []byte("img"), 0o644); err != nil {
		t.Fatal(err)
	}
	f.cfg.FilterAndSampleDirs = []string{srcDir}
	f.mounts[mountKey(srcDir)] = mountOK
	f.pending = []core.PendingDelete{{Path: src, Wall: "a.jpg", AddedAt: time.Now()}}
	f.paths.Lock = filepath.Join(t.TempDir(), "run.lock")

	unlock, err := core.TryLockRun(f.paths.Lock)
	if err != nil {
		t.Fatalf("预占锁失败: %v", err)
	}

	f.maybeProcessPending()
	f.settle(t, tt, func() bool { return !f.pendingBusy })
	if _, err := os.Stat(src); err != nil {
		t.Fatalf("持有运行锁期间不应删除原图: %v", err)
	}
	if len(f.pending) != 1 {
		t.Fatalf("跳过本轮后待删队列应保留，实际 %d 条", len(f.pending))
	}

	unlock()
	f.maybeProcessPending()
	f.settle(t, tt, func() bool { return !f.pendingBusy && len(f.pending) == 0 })
	if _, err := os.Stat(src); !os.IsNotExist(err) {
		t.Fatalf("释放锁后应完成删除，stat=%v", err)
	}
}

// 图库目录未连接、无响应、文件缺失、以及重新连上后点击「显示原图」的提示与恢复行为。
func TestRevealSourceAndOpenDirFeedback(t *testing.T) {
	t.Run("图库未连接提示", func(t *testing.T) {
		f, tt := newFakeApp(t)
		libDir := filepath.Join(t.TempDir(), "missing-lib")
		src := filepath.Join(libDir, "a.jpg")
		f.cfg.FilterAndSampleDirs = []string{libDir}
		f.setMountState(libDir, mountMissing)

		f.revealSource(src)
		f.settle(t, tt, func() bool { return tt.HasText("当前图库目录未连接，无法显示原图") })
		if len(f.opened) != 0 {
			t.Fatalf("图库未连接时不应调用 Finder 打开: %v", f.opened)
		}
	})

	t.Run("图库无响应同步提示", func(t *testing.T) {
		f, _ := newFakeApp(t)
		libDir := "/Volumes/Slow/Fav"
		f.cfg.FilterAndSampleDirs = []string{libDir}
		f.setMountState(libDir, mountSlow)

		f.revealSource(filepath.Join(libDir, "a.jpg"))
		if !strings.Contains(f.toast, "当前图库目录无响应") {
			t.Fatalf("图库无响应时应立即提示: %q", f.toast)
		}
		if len(f.opened) != 0 {
			t.Fatalf("图库无响应时不应调用 Finder 打开: %v", f.opened)
		}
	})

	t.Run("图库已连接但原图缺失", func(t *testing.T) {
		f, tt := newFakeApp(t)
		libDir := t.TempDir()
		src := filepath.Join(libDir, "gone.jpg")
		f.cfg.FilterAndSampleDirs = []string{libDir}
		f.setMountState(libDir, mountOK)

		f.revealSource(src)
		f.settle(t, tt, func() bool { return tt.HasText("找不到原图文件，可能已被移动或删除") })
		if len(f.opened) != 0 {
			t.Fatalf("文件不存在时不应调用 Finder 打开: %v", f.opened)
		}
	})

	t.Run("缓存未挂载但已重新连上时恢复状态并打开", func(t *testing.T) {
		f, tt := newFakeApp(t)
		libDir := t.TempDir()
		src := filepath.Join(libDir, "ok.jpg")
		if err := os.WriteFile(src, []byte("img"), 0o644); err != nil {
			t.Fatal(err)
		}
		f.cfg.FilterAndSampleDirs = []string{libDir}
		f.setMountState(libDir, mountMissing)

		f.revealSource(src)
		f.settle(t, tt, func() bool { return len(f.opened) == 1 })
		if f.opened[0] != "reveal:"+src {
			t.Fatalf("应打开原图: %v", f.opened)
		}
		if f.mountStateOf(libDir) != mountOK {
			t.Fatalf("重连后应顺手把挂载状态恢复为 mountOK，实际=%v", f.mountStateOf(libDir))
		}
	})

	t.Run("大图预览点显示原图按钮在图库未连接时提示", func(t *testing.T) {
		f, tt := newFakeApp(t)
		dest := t.TempDir()
		wall := filepath.Join(dest, "w.jpg")
		if err := os.WriteFile(wall, []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		libDir := filepath.Join(t.TempDir(), "offline-lib")
		src := filepath.Join(libDir, "origin.jpg")
		f.cfg.DestDir = dest
		f.cfg.FilterAndSampleDirs = []string{libDir}
		f.setMountState(libDir, mountMissing)
		f.walls = wallpapers{dir: dest, all: []string{wall}, sources: map[string]string{"w.jpg": src}}
		f.wallsLoadedGen = f.wallsGen
		f.preview, f.previewIdx = true, 0
		tt.Frame()

		click(t, tt, "显示原图")
		f.settle(t, tt, func() bool { return tt.HasText("当前图库目录未连接，无法显示原图") })
		if len(f.opened) != 0 {
			t.Fatalf("图库未连接时不应调用 Finder 打开: %v", f.opened)
		}
	})

	t.Run("图库目录未连接时打开目录给出提示", func(t *testing.T) {
		f, tt := newFakeApp(t)
		libDir := filepath.Join(t.TempDir(), "missing-dir")
		f.cfg.SampleOnlyDirs = []string{libDir}
		f.setMountState(libDir, mountMissing)

		f.openSourceDir(libDir)
		f.settle(t, tt, func() bool { return tt.HasText("当前图库目录未连接，无法在 Finder 中打开") })
		if len(f.opened) != 0 {
			t.Fatalf("目录未连接时不应调用 openPath: %v", f.opened)
		}
	})
}



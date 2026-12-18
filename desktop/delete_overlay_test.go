package main

import (
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

// TestDeletingOverlayBlocksInteraction 验证远程挂载（如 Tailscale）慢删原图期间：
//  1. 顶层弹出「正在删除原图…」半透明进度遮罩；
//  2. 预览内翻页、Esc 关闭、移出/再删、换一批与撤销均被拦截；
//  3. 远端遥控接口同样返回 409，防止两端并发修改状态；
//  4. 删除完成后遮罩自动消失、原图记录落地，界面恢复正常交互。
func TestDeletingOverlayBlocksInteraction(t *testing.T) {
	dir := t.TempDir()
	lib := filepath.Join(dir, "lib")
	dest := filepath.Join(dir, "dest")
	if err := os.MkdirAll(lib, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dest, 0o755); err != nil {
		t.Fatal(err)
	}
	src1 := filepath.Join(lib, "slow-1.jpg")
	src2 := filepath.Join(lib, "slow-2.jpg")
	wall1 := filepath.Join(dest, "slow-1.jpg")
	wall2 := filepath.Join(dest, "slow-2.jpg")
	for _, p := range []string{src1, src2, wall1, wall2} {
		if err := os.WriteFile(p, []byte("img"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	f, tt := newFakeApp(t)
	f.cfg.FilterAndSampleDirs = []string{lib}
	f.cfg.DestDir = dest
	f.mounts = map[string]mountState{mountKey(lib): mountOK}
	f.walls.dir = dest
	f.walls.all = []string{wall1, wall2}
	f.walls.sources = map[string]string{"slow-1.jpg": src1, "slow-2.jpg": src2}

	// 捕获后台回到主线程的回调，由测试精确推进异步时序
	var mu sync.Mutex
	var pendingUpdates []func()
	updateCh := make(chan struct{}, 4)
	f.update = func(fn func()) {
		mu.Lock()
		pendingUpdates = append(pendingUpdates, fn)
		mu.Unlock()
		select {
		case updateCh <- struct{}{}:
		default:
		}
	}

	started := make(chan struct{})
	release := make(chan struct{})
	prevHook := removeSourceFn
	removeSourceFn = func(src string, timeout time.Duration, onLateDone func()) (removeSrcOutcome, error) {
		close(started)
		<-release
		_ = os.Remove(src)
		return removeSrcDone, nil
	}
	defer func() { removeSourceFn = prevHook }()

	// 打开大图预览并触发异步删除第一张
	f.openPreviewOf(wall1)
	tt.Frame()
	if !f.canRun() {
		t.Fatal("删除前应允许换一批")
	}

	f.deleteOriginalAsync(wall1)
	<-started
	tt.Frame()

	// 1. 删除进行中：应显示进度遮罩、禁止换一批与重复发起删除
	if !f.isDeletingOriginal() {
		t.Fatal("删除进行中 isDeletingOriginal 应为 true")
	}
	if !tt.HasText("正在删除原图…") || !tt.HasText("slow-1.jpg") {
		t.Fatalf("删除进行中应渲染进度提示浮层与文件名，实际文本: %q", tt.Texts())
	}
	if f.canRun() {
		t.Fatal("删除原图进行期间 canRun 必须为 false")
	}

	// 2. 遮罩应拦住预览内翻页（空格/右箭头）、移出（A）、再删（D）、Esc 关闭
	tt.Key(0, ui.KeySpace)
	tt.Key(0, ui.KeyRight)
	tt.Key(0, ui.KeyA)
	tt.Key(0, ui.KeyD)
	tt.Key(0, ui.KeyEscape)
	tt.Frame()

	if !f.preview {
		t.Fatal("删除进行中按 Esc 不应关闭预览")
	}
	if f.previewIdx != 0 {
		t.Fatalf("删除进行中按翻页键不应切图，previewIdx=%d", f.previewIdx)
	}
	if len(f.walls.all) != 2 {
		t.Fatalf("删除进行中按移出键不应改变列表，len=%d", len(f.walls.all))
	}
	if f.confirmDelSrc {
		t.Fatal("删除进行中按删除键不应再次弹出确认框")
	}
	if err := f.removeWallpaper(wall1, false); err == nil {
		t.Fatal("对正在删除中的壁纸调用 removeWallpaper 应返回错误")
	}
	if err := f.applyProfile("any"); err == nil {
		t.Fatal("删除进行中切换配置方案应被拒绝")
	}
	f.undo = []removedWall{{wall: filepath.Join(dest, "removed.jpg"), stash: filepath.Join(dir, "stash.jpg")}}
	if err := f.undoRemove(); err != nil {
		t.Fatalf("删除进行中撤销移出应静默跳过，实际报错: %v", err)
	}
	if len(f.undo) != 1 {
		t.Fatalf("删除进行中撤销栈不应被消费，len=%d", len(f.undo))
	}
	f.undo = nil

	// 3. 放行慢删除并回到主线程落地结果（跳过期间 pumpPreview 产生的无关 update 回调）
	close(release)
	deadline := time.After(2 * time.Second)
	for f.isDeletingOriginal() {
		select {
		case <-updateCh:
			mu.Lock()
			cbs := append([]func(){}, pendingUpdates...)
			pendingUpdates = nil
			mu.Unlock()
			for _, fn := range cbs {
				fn()
			}
		case <-deadline:
			t.Fatal("等待删除完成回调超时")
		}
	}
	tt.Frame()

	// 4. 完成后遮罩消失，文件已删，列表只剩第二张，交互恢复
	if f.isDeletingOriginal() {
		t.Fatal("删除完成后 isDeletingOriginal 应恢复 false")
	}
	if tt.HasText("正在删除原图…") {
		t.Fatalf("删除完成后进度遮罩应消失，实际文本: %q", tt.Texts())
	}
	if len(f.walls.all) != 1 || f.walls.all[0] != wall2 {
		t.Fatalf("删除完成后列表应仅剩 wall2，实际 %v", f.walls.all)
	}
	if _, err := os.Stat(src1); !os.IsNotExist(err) {
		t.Fatalf("原图 src1 应已删除: %v", err)
	}
	if !f.canRun() {
		t.Fatal("删除完成后应恢复允许换一批")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if f.preview {
		t.Fatal("删除完成后按 Esc 应恢复正常关闭预览")
	}
}

func TestRemoteRemoveBlockedWhileDeletingOriginal(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")
	dir := t.TempDir()
	wall1 := filepath.Join(dir, "a.jpg")
	wall2 := filepath.Join(dir, "b.jpg")
	for _, p := range []string{wall1, wall2} {
		if err := os.WriteFile(p, []byte("w"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	h.walls.dir = dir
	h.walls.all = []string{wall1, wall2}
	h.beginDeletingWall(wall1)

	if code, _ := h.do(t, "POST", "/api/wallpapers/b.jpg/remove", tok, map[string]any{"exclude": false}); code != 409 {
		t.Fatalf("正在删除原图期间，对另一张壁纸发 /remove 应返回 409，实际 %d", code)
	}
	if code, _ := h.do(t, "POST", "/api/wallpapers/b.jpg/delete", tok, nil); code != 409 {
		t.Fatalf("正在删除原图期间，对另一张壁纸发 /delete 应返回 409，实际 %d", code)
	}
	h.endDeletingWall(wall1)
}

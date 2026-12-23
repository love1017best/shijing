package main

import (
	"bytes"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"desktop/core"

	"github.com/egoist/mygo/ui"
)

func writeTestJPEG(t *testing.T, path string, w, h int, c color.RGBA) {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, c)
		}
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := jpeg.Encode(f, img, &jpeg.Options{Quality: 92}); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
}

func writeTestPNG(t *testing.T, path string, w, h int, c color.RGBA) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, c)
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, buf.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestPreviewContextMenuCopy(t *testing.T) {
	f, tt := newFakeApp(t)
	dir := t.TempDir()
	wallDir := filepath.Join(dir, "wall")
	filterDir := filepath.Join(dir, "lib-filter")
	sampleDir := filepath.Join(dir, "lib-sample")

	wall1 := filepath.Join(wallDir, "01-sunset.jpg")
	src1 := filepath.Join(filterDir, "01-sunset.jpg")
	writeTestJPEG(t, wall1, 160, 90, color.RGBA{220, 100, 40, 255})
	writeTestJPEG(t, src1, 160, 90, color.RGBA{220, 100, 40, 255})

	wall2 := filepath.Join(wallDir, "02-legacy.png")
	wantPNG2 := writeTestPNG(t, wall2, 80, 50, color.RGBA{40, 180, 120, 255})

	src3 := filepath.Join(sampleDir, "03-linked.jpg")
	writeTestJPEG(t, src3, 120, 80, color.RGBA{60, 110, 210, 255})
	wall3 := filepath.Join(wallDir, "03-linked.jpg")
	if err := os.Symlink(src3, wall3); err != nil {
		t.Fatal(err)
	}

	f.cfg.FilterAndSampleDirs = []string{filterDir}
	f.cfg.SampleOnlyDirs = []string{sampleDir}
	f.walls = wallpapers{
		dir: core.ExpandUser(f.cfg.DestDir),
		all: []string{wall1, wall2, wall3},
		sources: map[string]string{
			filepath.Base(wall1): src1,
			filepath.Base(wall3): src3,
		},
		thumbs: map[string]*ui.Bitmap{
			wall1: ui.NewBitmap(image.NewRGBA(image.Rect(0, 0, 16, 9))),
			wall2: ui.NewBitmap(image.NewRGBA(image.Rect(0, 0, 16, 10))),
			wall3: ui.NewBitmap(image.NewRGBA(image.Rect(0, 0, 12, 8))),
		},
	}
	f.wallsLoadedGen = f.wallsGen
	f.openPreviewOf(wall1)
	tt.Frame()

	// 1. 有原图记录且可删除：右键菜单包含全部复制项与常用操作
	if err := tt.RightClick("预览图片"); err != nil {
		t.Fatalf("右键点击预览图片失败: %v", err)
	}
	menu := tt.Menu()
	for _, want := range []string{"复制图片", "复制文件", "复制壁纸路径", "复制原图路径", "用默认应用打开", "在 Finder 中显示壁纸", "在 Finder 中显示原图", actDelete} {
		if !slices.Contains(menu, want) {
			t.Fatalf("预览右键菜单缺少 %q: %q", want, menu)
		}
	}

	// 复制图片（JPEG 转 PNG）
	if err := tt.ChooseMenuItem("复制图片"); err != nil {
		t.Fatalf("选择「复制图片」失败: %v", err)
	}
	f.settle(t, tt, func() bool { return len(f.copiedImages) == 1 })
	decoded, err := png.Decode(bytes.NewReader(f.copiedImages[0]))
	if err != nil {
		t.Fatalf("写入剪贴板的不是合法 PNG: %v", err)
	}
	if b := decoded.Bounds(); b.Dx() != 160 || b.Dy() != 90 {
		t.Errorf("复制图片应保持原分辨率 160x90，实际 %v", b)
	}
	if !tt.HasText("已复制图片") {
		t.Errorf("复制图片后应弹出 toast: %q", tt.Texts())
	}

	// 复制文件（本地普通文件）
	if err := tt.RightClick("预览图片"); err != nil {
		t.Fatal(err)
	}
	if err := tt.ChooseMenuItem("复制文件"); err != nil {
		t.Fatalf("选择「复制文件」失败: %v", err)
	}
	tt.Frame()
	if !slices.Equal(f.copiedFiles, []string{wall1}) {
		t.Errorf("复制文件应写入绝对路径 %q，实际 %q", wall1, f.copiedFiles)
	}

	// 复制壁纸路径
	if err := tt.RightClick("预览图片"); err != nil {
		t.Fatal(err)
	}
	if err := tt.ChooseMenuItem("复制壁纸路径"); err != nil {
		t.Fatalf("选择「复制壁纸路径」失败: %v", err)
	}
	tt.Frame()
	if got := tt.Clipboard(); got != wall1 {
		t.Errorf("剪贴板壁纸路径 = %q，期望 %q", got, wall1)
	}

	// 复制原图路径
	if err := tt.RightClick("预览图片"); err != nil {
		t.Fatal(err)
	}
	if err := tt.ChooseMenuItem("复制原图路径"); err != nil {
		t.Fatalf("选择「复制原图路径」失败: %v", err)
	}
	tt.Frame()
	if got := tt.Clipboard(); got != src1 {
		t.Errorf("剪贴板原图路径 = %q，期望 %q", got, src1)
	}

	// ⌘C 快捷键复制图片并清空正在输入的跳转编号
	f.jumpBuf = "2"
	tt.Key(ui.Cmd, ui.KeyC)
	f.settle(t, tt, func() bool { return len(f.copiedImages) == 2 })
	if f.jumpBuf != "" {
		t.Errorf("按 ⌘C 后应清空 jumpBuf，实际 %q", f.jumpBuf)
	}

	// 2. 无原图记录的 PNG 壁纸：不显示原图相关项，复制图片直接保留原始 PNG 字节
	f.previewIdx = 1
	tt.Frame()
	if err := tt.RightClick("预览图片"); err != nil {
		t.Fatal(err)
	}
	menu2 := tt.Menu()
	if slices.Contains(menu2, "复制原图路径") || slices.Contains(menu2, "在 Finder 中显示原图") || slices.Contains(menu2, actDelete) {
		t.Errorf("无原图记录时菜单不应出现原图操作: %q", menu2)
	}
	if err := tt.ChooseMenuItem("复制图片"); err != nil {
		t.Fatal(err)
	}
	f.settle(t, tt, func() bool { return len(f.copiedImages) == 3 })
	if !bytes.Equal(f.copiedImages[2], wantPNG2) {
		t.Errorf("源文件已是 PNG 时应直接保留原字节")
	}

	// 3. 仅采样目录 + 软链接壁纸：不显示删除原图，复制文件自动解析到真实目标文件
	f.previewIdx = 2
	tt.Frame()
	if err := tt.RightClick("预览图片"); err != nil {
		t.Fatal(err)
	}
	menu3 := tt.Menu()
	if slices.Contains(menu3, actDelete) {
		t.Errorf("仅采样目录右键菜单不应包含删除原图: %q", menu3)
	}
	if !slices.Contains(menu3, "复制原图路径") {
		t.Errorf("仅采样目录右键菜单应包含复制原图路径: %q", menu3)
	}
	if err := tt.ChooseMenuItem("复制文件"); err != nil {
		t.Fatal(err)
	}
	f.settle(t, tt, func() bool { return len(f.copiedFiles) == 2 })
	wantTarget, err := filepath.EvalSymlinks(src3)
	if err != nil {
		t.Fatal(err)
	}
	if f.copiedFiles[1] != wantTarget {
		t.Errorf("软链接复制文件应解析为真实路径 %q，实际 %q", wantTarget, f.copiedFiles[1])
	}
}

func TestCopyWallpaperErrorsAndStaleSeq(t *testing.T) {
	t.Parallel()
	f := newHeadlessApp(t)
	f.update = nil // 同步模式，直接验证错误分支

	dir := t.TempDir()
	missing := filepath.Join(dir, "nope.jpg")
	f.copyWallpaperImage(missing)
	if !strings.HasPrefix(f.toast, "复制图片失败：") || len(f.copiedImages) != 0 {
		t.Errorf("缺失文件复制图片应报错且不写剪贴板: toast=%q count=%d", f.toast, len(f.copiedImages))
	}

	f.toast = ""
	f.copyWallpaperFile(missing)
	if !strings.HasPrefix(f.toast, "复制文件失败：") || len(f.copiedFiles) != 0 {
		t.Errorf("缺失文件复制文件应报错且不写剪贴板: toast=%q count=%d", f.toast, len(f.copiedFiles))
	}

	// 失效软链接
	brokenLink := filepath.Join(dir, "broken.jpg")
	if err := os.Symlink(filepath.Join(dir, "gone.jpg"), brokenLink); err != nil {
		t.Fatal(err)
	}
	f.toast = ""
	f.copyWallpaperFile(brokenLink)
	if !strings.Contains(f.toast, "原图文件不可访问") || len(f.copiedFiles) != 0 {
		t.Errorf("失效软链接应提示原图不可访问: toast=%q count=%d", f.toast, len(f.copiedFiles))
	}

	// 剪贴板写入错误
	valid := filepath.Join(dir, "ok.png")
	writeTestPNG(t, valid, 20, 20, color.RGBA{10, 20, 30, 255})
	f.copyImage = func([]byte) error { return errors.New("pasteboard busy") }
	f.toast = ""
	f.copyWallpaperImage(valid)
	if !strings.Contains(f.toast, "pasteboard busy") {
		t.Errorf("写入剪贴板出错应提示原因: toast=%q", f.toast)
	}

	// 异步并发下旧请求晚返回不覆盖新请求
	f2 := newHeadlessApp(t)
	queued := make(chan func(), 2)
	f2.update = func(fn func()) { queued <- fn }
	p1 := filepath.Join(dir, "p1.png")
	p2 := filepath.Join(dir, "p2.png")
	b1 := writeTestPNG(t, p1, 10, 10, color.RGBA{1, 2, 3, 255})
	b2 := writeTestPNG(t, p2, 12, 12, color.RGBA{4, 5, 6, 255})
	f2.copyWallpaperImage(p1)
	firstFn := <-queued
	f2.copyWallpaperImage(p2)
	secondFn := <-queued
	// 先执行第二个再执行第一个：第一个应因 seq 过期被忽略
	secondFn()
	firstFn()
	if len(f2.copiedImages) != 1 || !bytes.Equal(f2.copiedImages[0], b2) || bytes.Equal(f2.copiedImages[0], b1) {
		t.Errorf("旧复制任务不应覆盖新剪贴板内容: count=%d", len(f2.copiedImages))
	}
}

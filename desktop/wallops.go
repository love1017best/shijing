package main

import (
	"bytes"
	"errors"
	"fmt"
	"image"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"desktop/core"
	"desktop/internal/imagedec"
)

// ── 复制到系统剪贴板 ──────────────────────────────────────────────────────

var pngMagic = []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}

// encodeWallpaperPNG 将壁纸文件编码为 PNG 字节供剪贴板写入。
// 源文件已是 PNG 时直接读取原字节；其他格式优先使用 macOS ImageIO 保留原分辨率并按 EXIF 方向转正，失败回退纯 Go 解码编码。
func encodeWallpaperPNG(path string) ([]byte, error) {
	p := core.ExpandUser(path)
	f, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	var head [8]byte
	n, rerr := io.ReadFull(f, head[:])
	_ = f.Close()
	if rerr != nil && !errors.Is(rerr, io.EOF) && !errors.Is(rerr, io.ErrUnexpectedEOF) {
		return nil, rerr
	}
	if n == len(pngMagic) && bytes.Equal(head[:], pngMagic) {
		return os.ReadFile(p)
	}
	if raw, ok := imagedec.SystemEncodePNG(p); ok {
		return raw, nil
	}
	src, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	defer src.Close()
	img, _, err := image.Decode(src)
	if err != nil {
		return nil, err
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// copyWallpaperImage 在后台把当前壁纸编码为 PNG 并写入系统剪贴板，不阻塞界面主线程。
func (a *app) copyWallpaperImage(wall string) {
	if wall == "" || a.copyImage == nil {
		return
	}
	a.copySeq++
	seq := a.copySeq
	finish := func(data []byte, err error) {
		if a.copySeq != seq {
			return
		}
		if err != nil {
			a.toast = "复制图片失败：" + err.Error()
			return
		}
		if err := a.copyImage(data); err != nil {
			a.toast = "复制图片失败：" + err.Error()
			return
		}
		a.toast = "已复制图片"
	}
	if a.update == nil {
		data, err := encodeWallpaperPNG(wall)
		finish(data, err)
		return
	}
	go func() {
		data, err := encodeWallpaperPNG(wall)
		a.update(func() { finish(data, err) })
	}()
}

// copyWallpaperFile 把壁纸文件写入系统剪贴板（可在 Finder 中粘贴文件）。
// 软链接模式下解析真实目标文件（在后台完成，避免未连接网络卷阻塞主线程）。
func (a *app) copyWallpaperFile(wall string) {
	if wall == "" || a.copyFile == nil {
		return
	}
	p := core.ExpandUser(wall)
	abs, err := filepath.Abs(p)
	if err != nil {
		a.toast = "复制文件失败：" + err.Error()
		return
	}
	fi, err := os.Lstat(abs)
	if err != nil {
		a.toast = "复制文件失败：" + err.Error()
		return
	}
	a.copySeq++
	seq := a.copySeq
	finish := func(target string, err error) {
		if a.copySeq != seq {
			return
		}
		if err != nil {
			a.toast = "复制文件失败：" + err.Error()
			return
		}
		if err := a.copyFile(target); err != nil {
			a.toast = "复制文件失败：" + err.Error()
			return
		}
		a.toast = "已复制文件"
	}
	if fi.Mode()&os.ModeSymlink == 0 {
		finish(abs, nil)
		return
	}
	resolve := func() (string, error) {
		target, err := filepath.EvalSymlinks(abs)
		if err != nil {
			return "", errors.New("原图文件不可访问，请检查图库连接")
		}
		return filepath.Abs(target)
	}
	if a.update == nil {
		target, err := resolve()
		finish(target, err)
		return
	}
	go func() {
		target, err := resolve()
		a.update(func() { finish(target, err) })
	}()
}

// ── 缩略图上的操作 ────────────────────────────────────────────────────────

// 整理操作（移出、删除原图、撤销）出错时返回下面两种错误，不自己弹框：
// 桌面的按钮、菜单、快捷键用 a.report 提示，手机遥控把 err.Error() 写进 409 响应。

// opErr 是要弹错误框的失败，Error() 是「标题：原因」（手机上显示的就是这一句）。
type opErr struct {
	title string
	err   error
}

func (e *opErr) Error() string { return e.title + "：" + e.err.Error() }
func (e *opErr) Unwrap() error { return e.err }

func actionErr(title string, err error) error { return &opErr{title, err} }

// softErr 是不值得弹框的失败（比如同名文件挡着放不回去）：桌面显示成 toast。
type softErr string

func (e softErr) Error() string { return string(e) }

// report 在桌面上提示整理操作的错误；err 为 nil 时什么都不做。只在主线程调用。
func (a *app) report(err error) {
	var op *opErr
	var soft softErr
	switch {
	case err == nil:
	case errors.As(err, &soft):
		a.toast = soft.Error()
	case errors.As(err, &op):
		a.showErr(op.title, op.err.Error())
	default:
		a.showErr("操作失败", err.Error())
	}
}

// wallSource 是壁纸文件夹里这张图对应的原图；没有记录（旧版本换上的）时返回 ""。
func (a *app) wallSource(wall string) string {
	return a.walls.sources[filepath.Base(wall)]
}

// pathInDir 判断规范化后的路径 p 是否位于目录 dir 内（含 dir 本身）。
func pathInDir(p, dir string) bool {
	if dir == "" {
		return false
	}
	if dir == "/" {
		return strings.HasPrefix(p, "/")
	}
	return p == dir || strings.HasPrefix(p, dir+"/")
}

// longestMatchingDirLen 返回 dirs 中包含规范路径 p 的最深目录长度（dirs 已规范化时 norm=false）。
func longestMatchingDirLen(p string, dirs []string, normalize bool) int {
	best := 0
	for _, d := range dirs {
		if normalize {
			d = mountKey(d)
		}
		if pathInDir(p, d) && len(d) > best {
			best = len(d)
		}
	}
	return best
}

// isSampleOnlyMatcher 预规范化当前配置里的图库目录，供批量检查整批壁纸时复用，避免 O(N×D) 重复 ExpandUser/Clean。
func (a *app) isSampleOnlyMatcher() func(string) bool {
	if len(a.cfg.SampleOnlyDirs) == 0 {
		return func(string) bool { return false }
	}
	sampleDirs := make([]string, len(a.cfg.SampleOnlyDirs))
	for i, raw := range a.cfg.SampleOnlyDirs {
		sampleDirs[i] = mountKey(raw)
	}
	filterDirs := make([]string, len(a.cfg.FilterAndSampleDirs))
	for i, raw := range a.cfg.FilterAndSampleDirs {
		filterDirs[i] = mountKey(raw)
	}
	return func(src string) bool {
		if src == "" {
			return false
		}
		p := mountKey(src)
		sampleLen := longestMatchingDirLen(p, sampleDirs, false)
		return sampleLen > 0 && sampleLen >= longestMatchingDirLen(p, filterDirs, false)
	}
}

// isSampleOnlySource 判断原图是否处于「仅采样」目录。
// 存在嵌套目录时按最深匹配目录归属；同一目录同时出现在两边时按「仅采样」处理以防误删。
func (a *app) isSampleOnlySource(src string) bool {
	if src == "" || len(a.cfg.SampleOnlyDirs) == 0 {
		return false
	}
	p := mountKey(src)
	sampleLen := longestMatchingDirLen(p, a.cfg.SampleOnlyDirs, true)
	return sampleLen > 0 && sampleLen >= longestMatchingDirLen(p, a.cfg.FilterAndSampleDirs, true)
}

// wallDeletable 判断这张壁纸是否允许删除原图：需要有原图记录，且原图不在「仅采样」目录中。
func (a *app) wallDeletable(wall string) bool {
	src := a.wallSource(wall)
	return src != "" && !a.isSampleOnlySource(src)
}

// removeWallpaper 从壁纸文件夹里移除一张（不动原图），exclude 时还把原图加进排除名单。
// 失败返回错误，由调用方决定怎么提示：桌面 a.report 弹框，手机遥控写进响应。
func (a *app) removeWallpaper(wall string, exclude bool) error {
	if a.deletingWalls[wall] {
		return softErr("正在删除这张原图，请稍候")
	}
	r := removedWall{wall: wall, dest: mountKey(a.cfg.DestDir), idx: slices.Index(a.walls.all, wall), thumb: a.walls.thumbs[wall]}
	stash, err := a.stashWall(wall)
	if os.IsNotExist(err) {
		stash = "" // 文件已经不在了：照样从列表里去掉，只是没法撤销
	} else if err != nil {
		return actionErr("移除失败", err)
	}
	if exclude {
		if src := a.wallSource(wall); src != "" && !slices.Contains(a.cfg.Excluded, src) {
			a.cfg.Excluded = append(a.cfg.Excluded, src)
			r.excluded = src
		}
	}
	a.dropWall(wall)
	if exclude {
		a.toast = "已移出壁纸文件夹，图库中的原图未删除；后续采样将跳过它（⌘Z 撤销）"
	} else {
		a.toast = "已移出壁纸文件夹，图库中的原图未删除（⌘Z 撤销）"
	}
	if stash != "" {
		r.stash = stash
		a.pushUndo(r)
	}
	return nil
}

const deleteSrcTimeout = 5 * time.Second

// removeSourceFn 指向带超时的原图删除实现，测试中可替换为可控阻塞桩以验证异步窗口期交互锁定。
var removeSourceFn = removeSourceWithTimeout

type removeSrcOutcome int

const (
	removeSrcDone removeSrcOutcome = iota
	removeSrcQueue
	removeSrcPerm
)

// removeSourceWithTimeout 在独立 goroutine 里执行原图删除与父目录校验，避免挂起网络卷卡死调用方。
// 若超时后原删除最终成功，会触发 onLateDone（用于在主线程补记删除记录并移出待删队列）。
func removeSourceWithTimeout(src string, timeout time.Duration, onLateDone func()) (removeSrcOutcome, error) {
	type result struct {
		out removeSrcOutcome
		err error
	}
	ch := make(chan result, 1)
	var claimed atomic.Bool
	go func() {
		var res result
		if err := os.Remove(src); err != nil && !os.IsNotExist(err) {
			if !os.IsPermission(err) { // 删不掉多半是网络卷临时断开：排队等下次
				res = result{removeSrcQueue, nil}
			} else {
				res = result{removeSrcPerm, err}
			}
		} else if _, err := os.Lstat(filepath.Dir(src)); os.IsNotExist(err) {
			// 路径不存在要分清「文件真的没了」和「整个卷没挂上」：后者报的也是 ENOENT
			res = result{removeSrcQueue, nil}
		} else {
			res = result{removeSrcDone, nil}
		}
		if claimed.CompareAndSwap(false, true) {
			ch <- res
		} else if res.out == removeSrcDone && onLateDone != nil {
			onLateDone()
		}
	}()
	select {
	case r := <-ch:
		return r.out, r.err
	case <-time.After(timeout):
		if claimed.CompareAndSwap(false, true) {
			return removeSrcQueue, nil
		}
		r := <-ch
		return r.out, r.err
	}
}

func (a *app) lateDeleteCallback(src string) func() {
	if a.update == nil {
		return nil
	}
	return func() {
		a.update(func() { a.finishLateDelete(src) })
	}
}

// finishDeleteOriginal 在主线程把后台删原图的结果落地（记日志、删本地壁纸，或转入待删队列）。
// gen 是发起删除时的 a.wallsGen：期间若开始换一批或已换成新批次，只完成原图记账/排队，不动当前壁纸文件夹和撤销栈。
func (a *app) finishDeleteOriginal(wall, src string, gen int, outcome removeSrcOutcome, permErr error) error {
	stale := a.running || a.wallsGen != gen
	switch outcome {
	case removeSrcQueue:
		if stale || !slices.Contains(a.walls.all, wall) {
			a.queueDeleteOnly(wall, src)
			return nil
		}
		return a.queueDelete(wall, src)
	case removeSrcPerm:
		return actionErr("删除原图失败", permErr)
	default:
		core.LogDeletion(a.paths.DeleteLog, src, int(a.minW), int(a.minH), core.ReasonManual)
		a.invalidateDeleteCache()
		a.appendLog(fmt.Sprintf("🔥 手动删除原图: %s", src))
		if !stale {
			if slices.Contains(a.walls.all, wall) {
				_ = os.Remove(wall)
				a.dropWall(wall)
			}
			// 后台删原图期间桌面可能已按 J 移出同一张：移除其撤销项，避免 ⌘Z 把原图已删的壁纸放回
			a.dropUndoForWall(wall)
		}
		a.toast = "已删除图库中的原图，并记进删除记录"
		return nil
	}
}

// deleteOriginal 删除原图（记进删除日志）并从壁纸文件夹移除。调用前已经确认过。
// 图库（NAS）现在连不上时不报错，而是把这一条排进待办队列，连上后自动执行（pending.go）。
func (a *app) deleteOriginal(wall string) error {
	src := a.wallSource(wall)
	if src == "" {
		return nil
	}
	if a.isSampleOnlySource(src) {
		return softErr("这张来自仅采样目录，不可删除原图")
	}
	if a.sourceUnmounted(src) {
		return a.queueDelete(wall, src)
	}
	gen := a.wallsGen
	outcome, permErr := removeSourceFn(src, deleteSrcTimeout, a.lateDeleteCallback(src))
	return a.finishDeleteOriginal(wall, src, gen, outcome, permErr)
}

// deleteOriginalAsync 是桌面 UI 入口：网络卷已确认离线时直接排队，否则把 NAS 删除放到后台带超时执行，
// 避免挂起的 SMB/NFS 卷阻塞主线程界面和遥控服务；执行期间由 deletingOverlay 锁定界面交互。
func (a *app) deleteOriginalAsync(wall string) {
	if a.isDeletingOriginal() {
		return
	}
	src := a.wallSource(wall)
	if src == "" || a.isSampleOnlySource(src) {
		return
	}
	if a.sourceUnmounted(src) {
		a.report(a.queueDelete(wall, src))
		return
	}
	if a.update == nil {
		a.report(a.deleteOriginal(wall))
		return
	}
	a.beginDeletingWall(wall)
	gen := a.wallsGen
	onLate := a.lateDeleteCallback(src)
	go func() {
		outcome, permErr := removeSourceFn(src, deleteSrcTimeout, onLate)
		a.update(func() {
			a.endDeletingWall(wall)
			a.report(a.finishDeleteOriginal(wall, src, gen, outcome, permErr))
		})
	}()
}

// dropWall 把一张从列表里去掉（不重新扫描，其余缩略图不变）。
func (a *app) dropWall(wall string) {
	w := &a.walls
	w.all = slices.DeleteFunc(w.all, func(p string) bool { return p == wall })
	w.invalidateRev()
	delete(w.thumbs, wall)
	delete(w.browse, wall)
	delete(a.big, wall)
	for i := range a.slideSlots {
		if a.slideSlots[i] == wall {
			a.slideSlots[i] = ""
		}
	}
	if wall == w.slidePath {
		w.slide, w.slideBlur, w.slidePath = nil, nil, "" // 轮播显示的是这张：退回 hero，下一轮接着往后换
	}
	if wall == w.heroPath {
		// 横幅图被移出 / 删掉了：横幅不能继续显示这张已经不在文件夹里的图。
		// 先清掉，再在后台挑一张够宽的重新当横幅（只解这一张，不整库重扫）。
		w.hero = nil
		w.heroBlur = nil
		w.heroPath = ""
		a.reloadHero()
	}
	if a.slideOpen && len(w.all) == 0 {
		a.closeSlideshow(true)
	}
	if a.preview {
		// 停在原位置，看到的就是下一张
		if len(w.all) == 0 {
			a.preview = false
		} else {
			a.previewIdx = min(a.previewIdx, len(w.all)-1)
		}
	}
}

type probeOutcome int

const (
	probeOK probeOutcome = iota
	probeUnmounted
	probeMissing
	probeTimeout
)

// probePathWithTimeout 在后台带超时检查图库中的文件或目录是否可访问，避免挂起的网络卷阻塞主线程。
func probePathWithTimeout(target, libDir string, needDir bool, timeout time.Duration) probeOutcome {
	ch := make(chan probeOutcome, 1)
	go func() {
		p := core.ExpandUser(target)
		var (
			fi  os.FileInfo
			err error
		)
		if needDir {
			fi, err = os.Stat(p)
		} else {
			fi, err = os.Lstat(p)
		}
		if err == nil {
			if !needDir || fi.IsDir() {
				ch <- probeOK
				return
			}
			ch <- probeMissing
			return
		}
		if !os.IsNotExist(err) {
			ch <- probeUnmounted
			return
		}
		// 目标不存在：区分「图库未连接」与「图库已连接但单个文件/子目录已不存在」
		if libDir != "" {
			if needDir && mountKey(target) == mountKey(libDir) {
				ch <- probeUnmounted
				return
			}
			if _, lerr := os.Stat(core.ExpandUser(libDir)); lerr != nil {
				ch <- probeUnmounted
				return
			}
			ch <- probeMissing
			return
		}
		if needDir {
			if strings.HasPrefix(p, "/Volumes/") {
				ch <- probeUnmounted
				return
			}
			ch <- probeMissing
			return
		}
		if _, derr := os.Stat(filepath.Dir(p)); derr != nil {
			ch <- probeUnmounted
			return
		}
		ch <- probeMissing
	}()
	select {
	case out := <-ch:
		return out
	case <-time.After(timeout):
		return probeTimeout
	}
}

// revealSource 在 Finder 中显示图库原图；图库未连接、无响应或文件不存在时弹出提示，
// 避免 NSWorkspace 静默无反应。
func (a *app) revealSource(src string) {
	if src == "" {
		return
	}
	a.openOrRevealSource(src, false)
}

// openSourceDir 在 Finder 中打开图库目录或其子目录；目录未连接或不存在时弹出提示。
func (a *app) openSourceDir(dir string) {
	if dir == "" {
		return
	}
	a.openOrRevealSource(dir, true)
}

func (a *app) openOrRevealSource(target string, isDir bool) {
	st, libDir, matched := a.sourceMountState(target)
	// 已知卷挂起无响应时直接提示，避免对卡死卷反复起 stat 泄漏线程
	if matched && st == mountSlow {
		if isDir {
			a.toast = "当前图库目录无响应，暂时无法打开"
		} else {
			a.toast = "当前图库目录无响应，暂时无法显示原图"
		}
		return
	}
	finish := func(out probeOutcome) {
		switch out {
		case probeOK:
			if matched && a.mountStateOf(libDir) != mountOK {
				a.setMountState(libDir, mountOK)
				a.maybeProcessPending()
			}
			if isDir {
				a.openPath(target)
			} else {
				a.revealPath(target)
			}
		case probeUnmounted:
			if matched {
				a.setMountState(libDir, mountMissing)
			}
			if isDir {
				a.toast = "当前图库目录未连接，无法在 Finder 中打开"
			} else {
				a.toast = "当前图库目录未连接，无法显示原图"
			}
		case probeTimeout:
			if matched {
				a.setMountState(libDir, mountSlow)
			}
			if isDir {
				a.toast = "当前图库目录无响应，暂时无法打开"
			} else {
				a.toast = "当前图库目录无响应，暂时无法显示原图"
			}
		case probeMissing:
			if matched && a.mountStateOf(libDir) != mountOK {
				a.setMountState(libDir, mountOK)
			}
			if isDir {
				a.toast = "找不到该文件夹，可能已被移动或删除"
			} else {
				a.toast = "找不到原图文件，可能已被移动或删除"
			}
		}
	}
	if a.update == nil {
		finish(probePathWithTimeout(target, libDir, isDir, mountProbeTimeout))
		return
	}
	key := "file:" + mountKey(target)
	if isDir {
		key = "dir:" + mountKey(target)
	}
	if a.probingPaths[key] {
		return
	}
	if a.probingPaths == nil {
		a.probingPaths = map[string]bool{}
	}
	a.probingPaths[key] = true
	go func() {
		out := probePathWithTimeout(target, libDir, isDir, mountProbeTimeout)
		a.update(func() {
			delete(a.probingPaths, key)
			finish(out)
		})
	}()
}

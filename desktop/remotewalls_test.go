package main

import (
	"image"
	"image/color"
	"image/jpeg"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// writeJPEG 写一张 w×h 的纯色 JPEG。
func writeJPEG(t *testing.T, path string, w, h int) {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for i := range img.Pix {
		img.Pix[i] = 200
	}
	img.Set(0, 0, color.Black)
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := jpeg.Encode(f, img, nil); err != nil {
		t.Fatal(err)
	}
}

// withWalls 在假应用里放 3 张壁纸：a、b 有原图记录，c 是旧版本换上的（没有原图）。
func withWalls(t *testing.T, h *remoteHarness) (dest, lib string) {
	t.Helper()
	dest, lib = t.TempDir(), t.TempDir()
	var all []string
	sources := map[string]string{}
	for _, n := range []string{"风景-a.jpg", "风景-b.jpg", "c.jpg"} {
		p := filepath.Join(dest, n)
		writeJPEG(t, p, 800, 450)
		all = append(all, p)
		if n != "c.jpg" {
			src := filepath.Join(lib, strings.TrimPrefix(n, "风景-"))
			writeJPEG(t, src, 800, 450)
			sources[n] = src
		}
	}
	h.walls.dir, h.walls.all, h.walls.sources = dest, all, sources
	h.cfg.DestDir = dest
	h.tt.Frame()
	return dest, lib
}

func TestRemoteWallpaperList(t *testing.T) {
	h := newRemoteHarness(t)
	withWalls(t, h)
	tok := h.pair(t, "iPhone")

	_, st := h.do(t, "GET", "/api/state", tok, nil)
	if st["wallpapers"] != float64(3) || st["walls_rev"] == "" {
		t.Fatalf("state = %v", st)
	}
	code, data := h.do(t, "GET", "/api/wallpapers", tok, nil)
	items, _ := data["items"].([]any)
	if code != 200 || len(items) != 3 || data["rev"] != st["walls_rev"] {
		t.Fatalf("wallpapers = %d %v", code, data)
	}
	first := items[0].(map[string]any)
	if first["name"] != "风景-a.jpg" || !strings.HasSuffix(first["source"].(string), "a.jpg") {
		t.Fatalf("第一张 = %v", first)
	}
	if third := items[2].(map[string]any); third["source"] != nil {
		t.Fatalf("没有原图记录的不该有 source: %v", third)
	}
	if code, _ := h.do(t, "GET", "/api/wallpapers", "", nil); code != 401 {
		t.Fatalf("没配对能拿列表: %d", code)
	}
	// ETag / If-None-Match 命中时返回 304 Not Modified
	req, _ := http.NewRequest("GET", h.base+"/api/wallpapers", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	etag := resp.Header.Get("ETag")
	resp.Body.Close()
	if etag == "" {
		t.Fatal("/api/wallpapers 应返回 ETag")
	}
	req304, _ := http.NewRequest("GET", h.base+"/api/wallpapers", nil)
	req304.Header.Set("Authorization", "Bearer "+tok)
	req304.Header.Set("If-None-Match", etag)
	resp304, err := http.DefaultClient.Do(req304)
	if err != nil {
		t.Fatal(err)
	}
	resp304.Body.Close()
	if resp304.StatusCode != http.StatusNotModified {
		t.Fatalf("携带相同 ETag 应返回 304，实际 %d", resp304.StatusCode)
	}
}

func TestRemoteWallpaperImages(t *testing.T) {
	h := newRemoteHarness(t)
	withWalls(t, h)
	tok := h.pair(t, "iPhone")
	get := func(path string) (*http.Response, []byte) {
		t.Helper()
		req, _ := http.NewRequest("GET", h.base+path, nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp, b
	}
	resp, body := get("/api/wallpapers/" + "%E9%A3%8E%E6%99%AF-a.jpg" + "/thumb")
	if resp.StatusCode != 200 || resp.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("thumb = %d %s", resp.StatusCode, body)
	}
	img, err := jpeg.Decode(strings.NewReader(string(body)))
	if err != nil || img.Bounds().Dx() != thumbWidth {
		t.Fatalf("缩略图宽度 = %v %v，应该是 %d", img.Bounds(), err, thumbWidth)
	}
	resp, body = get("/api/wallpapers/c.jpg/image")
	if img, err := jpeg.Decode(strings.NewReader(string(body))); resp.StatusCode != 200 || err != nil || img.Bounds().Dx() != 800 {
		t.Fatalf("大图 = %d（小于 %d 的不放大，应该是原尺寸 800）", resp.StatusCode, remoteImageWidth)
	}
	if resp, _ := get("/api/wallpapers/nope.jpg/thumb"); resp.StatusCode != 404 {
		t.Fatalf("不存在的 = %d", resp.StatusCode)
	}
	if resp, _ := get("/api/wallpapers/..%2Fconfig.json/image"); resp.StatusCode != 404 {
		t.Fatalf("路径穿越 = %d", resp.StatusCode)
	}
}

func TestRemoteWallpaperActions(t *testing.T) {
	h := newRemoteHarness(t)
	dest, lib := withWalls(t, h)
	tok := h.pair(t, "iPhone")
	_, st := h.do(t, "GET", "/api/state", tok, nil)
	rev := st["walls_rev"]

	// 移出并不再选：壁纸文件夹里没了，原图还在，进了排除名单；日志里写是谁遥控的
	code, data := h.do(t, "POST", "/api/wallpapers/风景-a.jpg/remove", tok, map[string]bool{"exclude": true})
	if code != 200 || data["wallpapers"] != float64(2) || data["walls_rev"] == rev {
		t.Fatalf("remove = %d %v", code, data)
	}
	if _, err := os.Stat(filepath.Join(dest, "风景-a.jpg")); !os.IsNotExist(err) {
		t.Fatal("壁纸文件夹里还在")
	}
	if _, err := os.Stat(filepath.Join(lib, "a.jpg")); err != nil {
		t.Fatal("移出不该动原图")
	}
	if !slices.Contains(h.cfg.Excluded, filepath.Join(lib, "a.jpg")) {
		t.Fatalf("没进排除名单: %v", h.cfg.Excluded)
	}
	if !strings.Contains(strings.Join(h.log, "\n"), "「iPhone」移出并不再选 风景-a.jpg") {
		t.Fatal("日志里没写是谁移出的")
	}
	if _, data := h.do(t, "GET", "/api/wallpapers", tok, nil); len(data["items"].([]any)) != 2 {
		t.Fatalf("列表没更新: %v", data)
	}
	// 同一张再移一次
	if code, _ := h.do(t, "POST", "/api/wallpapers/风景-a.jpg/remove", tok, map[string]bool{}); code != 409 {
		t.Fatalf("移出不存在的 = %d", code)
	}

	// 正在换壁纸时不让整理（壁纸文件夹正在被清空、重新复制）
	h.running = true
	if code, data := h.do(t, "POST", "/api/wallpapers/风景-b.jpg/remove", tok, map[string]bool{}); code != 409 || !strings.Contains(data["error"].(string), "正在换壁纸") {
		t.Fatalf("运行中移出 = %d %v", code, data)
	}
	h.running = false

	// 没有原图记录的只能移出
	if code, data := h.do(t, "POST", "/api/wallpapers/c.jpg/delete", tok, nil); code != 409 || !strings.Contains(data["error"].(string), "找不到原图") {
		t.Fatalf("删没有原图的 = %d %v", code, data)
	}
	if code, _ := h.do(t, "POST", "/api/wallpapers/c.jpg/remove", tok, map[string]bool{"exclude": true}); code != 409 {
		t.Fatalf("不再选没有原图的 = %d", code)
	}

	// 删除原图：原图和壁纸文件夹里的都没了，记进删除日志
	if code, data := h.do(t, "POST", "/api/wallpapers/风景-b.jpg/delete", tok, nil); code != 200 || data["wallpapers"] != float64(1) {
		t.Fatalf("delete = %d %v", code, data)
	}
	if _, err := os.Stat(filepath.Join(lib, "b.jpg")); !os.IsNotExist(err) {
		t.Fatal("原图没删掉")
	}
	logData, _ := os.ReadFile(h.paths.DeleteLog)
	if !strings.Contains(string(logData), filepath.Join(lib, "b.jpg")) {
		t.Fatalf("删除日志里没有: %s", logData)
	}
}

func TestRemoteWallpaperSampleOnlyCannotDelete(t *testing.T) {
	h := newRemoteHarness(t)
	dest, lib := withWalls(t, h)
	h.cfg.SampleOnlyDirs = []string{lib}
	h.tt.Frame()
	tok := h.pair(t, "iPhone")

	_, st1 := h.do(t, "GET", "/api/state", tok, nil)
	rev1 := st1["walls_rev"].(string)
	code, data := h.do(t, "GET", "/api/wallpapers", tok, nil)
	if code != 200 || data["rev"] != rev1 {
		t.Fatalf("wallpapers = %d %v", code, data)
	}
	items := data["items"].([]any)
	first := items[0].(map[string]any)
	if first["sample_only"] != true {
		t.Fatalf("仅采样目录图片应带 sample_only=true: %v", first)
	}
	if third := items[2].(map[string]any); third["sample_only"] != nil {
		t.Fatalf("无原图记录不应带 sample_only: %v", third)
	}

	// 尝试删除原图：服务端必须拦截，原图和壁纸文件夹中的副本均保留
	code, errBody := h.do(t, "POST", "/api/wallpapers/风景-a.jpg/delete", tok, nil)
	if code != 409 || !strings.Contains(errBody["error"].(string), "仅采样目录") {
		t.Fatalf("删除仅采样目录原图应返回 409: %d %v", code, errBody)
	}
	if _, err := os.Stat(filepath.Join(lib, "a.jpg")); err != nil {
		t.Fatalf("原图不应被删: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dest, "风景-a.jpg")); err != nil {
		t.Fatalf("壁纸副本不应被删: %v", err)
	}

	// 移出并不再选照常可用，原图保留
	if code, _ := h.do(t, "POST", "/api/wallpapers/风景-a.jpg/remove", tok, map[string]bool{"exclude": true}); code != 200 {
		t.Fatalf("仅采样目录图片应允许移出并不再选: %d", code)
	}
	if _, err := os.Stat(filepath.Join(lib, "a.jpg")); err != nil {
		t.Fatalf("移出并不再选不应删原图: %v", err)
	}

	// 把目录从「仅采样」切回「筛选并采样」：walls_rev 应变化、sample_only 应清除
	_, stBefore := h.do(t, "GET", "/api/state", tok, nil)
	h.cfg.SampleOnlyDirs = nil
	h.cfg.FilterAndSampleDirs = []string{lib}
	h.tt.Frame()
	_, stAfter := h.do(t, "GET", "/api/state", tok, nil)
	if stAfter["walls_rev"] == stBefore["walls_rev"] {
		t.Fatalf("目录类型变更后 walls_rev 应变化: %v", stAfter["walls_rev"])
	}
	_, data2 := h.do(t, "GET", "/api/wallpapers", tok, nil)
	second := data2["items"].([]any)[0].(map[string]any)
	if second["sample_only"] != nil {
		t.Fatalf("切回筛选并采样后不应再有 sample_only: %v", second)
	}
}

func TestRemoteImageLRU(t *testing.T) {
	t.Parallel()
	c := newRemoteImageLRU(2, 10)

	c.put("k1", "/p/1.jpg", []byte("1234"))
	c.put("k2", "/p/2.jpg", []byte("5678"))
	if n, b := c.stats(); n != 2 || b != 8 {
		t.Fatalf("初始统计应为 (2, 8)，实际 (%d, %d)", n, b)
	}
	// 访问 k1 使其成为最近使用，放入 k3 后应淘汰 k2
	if got, ok := c.get("k1"); !ok || string(got) != "1234" {
		t.Fatalf("应命中 k1: ok=%v got=%q", ok, got)
	}
	c.put("k3", "/p/3.jpg", []byte("9012"))
	if _, ok := c.get("k2"); ok {
		t.Fatal("k2 应已被 LRU 逐出")
	}
	if _, ok := c.get("k1"); !ok {
		t.Fatal("k1 应仍保留")
	}
	// 字节上限逐出：放入 7 字节，1+3 原有 8 字节，放进后需逐出最旧条目保证总字节 <= 10
	c.put("k4", "/p/4.jpg", []byte("abcdefg"))
	if n, b := c.stats(); n > 2 || b > 10 {
		t.Fatalf("超限未正确逐出: entries=%d bytes=%d", n, b)
	}
	// 单条超过 maxBytes 不缓存
	c.put("huge", "/p/huge.jpg", make([]byte, 11))
	if _, ok := c.get("huge"); ok {
		t.Fatal("超过上限的单条数据不应进入缓存")
	}
	// retainPaths 清理已不在当前批次里的路径
	c.retainPaths(map[string]string{"4.jpg": "/p/4.jpg"})
	if n, _ := c.stats(); n != 1 {
		t.Fatalf("retainPaths 后应仅留 1 条，实际 %d", n)
	}
	if _, ok := c.get("k4"); !ok {
		t.Fatal("当前批次中的 k4 应保留")
	}
	c.retainPaths(nil)
	if n, b := c.stats(); n != 0 || b != 0 {
		t.Fatalf("空批次应清空缓存: (%d, %d)", n, b)
	}
}

func TestRemoteWallpaperImageMemoryCache(t *testing.T) {
	h := newRemoteHarness(t)
	withWalls(t, h)
	tok := h.pair(t, "iPhone")

	getImage := func(name string) (*http.Response, []byte) {
		t.Helper()
		req, _ := http.NewRequest("GET", h.base+"/api/wallpapers/"+name+"/image", nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp, b
	}

	resp1, body1 := getImage("c.jpg")
	if resp1.StatusCode != 200 || len(body1) == 0 {
		t.Fatalf("首次请求大图失败: %d len=%d", resp1.StatusCode, len(body1))
	}
	if n, b := h.remote.imageCache.stats(); n != 1 || b != len(body1) {
		t.Fatalf("首次请求后大图应进入内存 LRU: entries=%d bytes=%d want=%d", n, b, len(body1))
	}

	// 占满全部 decodeSem 槽位，第二次请求若走编码路径必定阻塞超时；命中内存缓存则应立即返回相同内容
	for range cap(h.remote.decodeSem) {
		h.remote.decodeSem <- struct{}{}
	}
	defer func() {
		for range cap(h.remote.decodeSem) {
			<-h.remote.decodeSem
		}
	}()

	resp2, body2 := getImage("c.jpg")
	if resp2.StatusCode != 200 || string(body2) != string(body1) {
		t.Fatalf("第二次请求应直接命中内存 LRU 且内容一致: code=%d len=%d", resp2.StatusCode, len(body2))
	}

	// 移出 c.jpg 后，publishWalls 应自动清理其在内存 LRU 中的缓存
	code, _ := h.do(t, "POST", "/api/wallpapers/c.jpg/remove", tok, map[string]bool{})
	if code != 200 {
		t.Fatalf("移出 c.jpg 失败: %d", code)
	}
	if n, _ := h.remote.imageCache.stats(); n != 0 {
		t.Fatalf("移出壁纸后其大图内存缓存应自动清理，实际残留 %d 条", n)
	}
}

func TestRemoteWallpaperCachedJPEGContentLength(t *testing.T) {
	thumbCacheDir = t.TempDir()
	defer func() { thumbCacheDir = "" }()

	h := newRemoteHarness(t)
	dest, _ := withWalls(t, h)
	tok := h.pair(t, "iPhone")

	get := func(path string) (*http.Response, []byte) {
		t.Helper()
		req, _ := http.NewRequest("GET", h.base+path, nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp, b
	}

	// 首次请求缩略图：生成并落盘（测试模式 thumbCacheAsync=false 同步落盘）
	resp1, body1 := get("/api/wallpapers/c.jpg/thumb")
	if resp1.StatusCode != 200 || len(body1) == 0 {
		t.Fatalf("首次请求缩略图失败: code=%d len=%d", resp1.StatusCode, len(body1))
	}
	cacheFile := thumbCacheFile(filepath.Join(dest, "c.jpg"), remoteThumbWidth)
	if cacheFile == "" {
		t.Fatal("应生成缩略图缓存路径")
	}

	// 占满 decodeSem 槽位，第二次请求必须直接命中磁盘缓存流式返回且携带精确 Content-Length
	for range cap(h.remote.decodeSem) {
		h.remote.decodeSem <- struct{}{}
	}
	resp2, body2 := get("/api/wallpapers/c.jpg/thumb")
	for range cap(h.remote.decodeSem) {
		<-h.remote.decodeSem
	}
	if resp2.StatusCode != 200 || resp2.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("缓存命中响应异常: code=%d ct=%q", resp2.StatusCode, resp2.Header.Get("Content-Type"))
	}
	if gotCL := resp2.Header.Get("Content-Length"); gotCL == "" || resp2.ContentLength != int64(len(body2)) || len(body2) != len(body1) {
		t.Fatalf("缓存命中响应应带精确 Content-Length: header=%q contentLength=%d body=%d want=%d", gotCL, resp2.ContentLength, len(body2), len(body1))
	}

	// 损坏为空文件的缓存应跳过 serveCachedJPEG 并自动重建有效 JPEG
	if err := os.WriteFile(cacheFile, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	resp3, body3 := get("/api/wallpapers/c.jpg/thumb")
	if resp3.StatusCode != 200 || len(body3) < 2 || body3[0] != 0xff || body3[1] != 0xd8 {
		t.Fatalf("空缓存文件应回退重建合法 JPEG: code=%d len=%d", resp3.StatusCode, len(body3))
	}
}

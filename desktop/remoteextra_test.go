package main

import (
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"desktop/core"
)

func TestRemoteSettings(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")
	_, st := h.do(t, "GET", "/api/state", tok, nil)
	set, _ := st["settings"].(map[string]any)
	if set == nil || set["auto_options"] == nil {
		t.Fatalf("状态里没有设置: %v", st)
	}

	// 只改传了的字段
	code, data := h.do(t, "POST", "/api/settings", tok, map[string]any{
		"sample_count": 120, "auto_run_hours": 24, "prefer_unseen": true, "min_width": 2560, "min_height": 1440,
	})
	if code != 200 {
		t.Fatalf("settings = %d %v", code, data)
	}
	got := data["settings"].(map[string]any)
	if got["sample_count"] != float64(120) || got["auto_run_hours"] != float64(24) || got["prefer_unseen"] != true ||
		got["min_width"] != float64(2560) || got["min_height"] != float64(1440) {
		t.Fatalf("响应里的设置没变: %v", got)
	}
	// applySettings 同步更新 a.cfg、影子字段与分辨率预设下标
	if h.preset != 2 || h.cfg.MinWidth != 2560 || h.cfg.MinHeight != 1440 || h.cfg.SampleCount != 120 || h.cfg.AutoRunHours != 24 {
		t.Fatalf("单一入口未同步: preset=%d cfg=%+v", h.preset, h.cfg)
	}
	h.tt.Frame() // 下一帧自动保存
	cfg := h.buildConfig()
	if cfg.SampleCount != 120 || cfg.AutoRunHours != 24 || !cfg.PreferUnseen || cfg.MinWidth != 2560 || cfg.MinHeight != 1440 {
		t.Fatalf("配置 = %+v", cfg)
	}
	saved, err := core.LoadConfig(h.cfgPath)
	if err != nil || saved.SampleCount != 120 || saved.MinWidth != 2560 || saved.MinHeight != 1440 {
		t.Fatalf("没写盘: %v %+v", err, saved)
	}
	if !strings.Contains(strings.Join(h.log, "\n"), "「iPhone」改了设置：每次张数 120，自动换 每天，最低分辨率 2560×1440") {
		t.Fatalf("日志: %v", h.log)
	}

	for _, bad := range []map[string]any{{"sample_count": 0}, {"auto_run_hours": 5}} {
		if code, _ := h.do(t, "POST", "/api/settings", tok, bad); code != 400 {
			t.Fatalf("%v = %d，应该拒绝", bad, code)
		}
	}
}

func TestRemoteUndoAndExcluded(t *testing.T) {
	h := newRemoteHarness(t)
	dest, lib := withWalls(t, h)
	tok := h.pair(t, "iPhone")

	if code, data := h.do(t, "POST", "/api/undo", tok, nil); code != 409 || !strings.Contains(data["error"].(string), "没有可以撤销") {
		t.Fatalf("没东西时撤销 = %d %v", code, data)
	}
	_, data := h.do(t, "POST", "/api/wallpapers/风景-a.jpg/remove", tok, map[string]bool{"exclude": true})
	if data["undo_name"] != "风景-a.jpg" || data["excluded"] != float64(1) {
		t.Fatalf("移出后的状态 = %v", data)
	}
	// 撤销：放回壁纸文件夹，也从排除名单里去掉
	code, data := h.do(t, "POST", "/api/undo", tok, nil)
	if code != 200 || data["wallpapers"] != float64(3) || data["excluded"] != float64(0) || data["undo_name"] != nil {
		t.Fatalf("undo = %d %v", code, data)
	}
	if _, err := os.Stat(filepath.Join(dest, "风景-a.jpg")); err != nil {
		t.Fatal("没放回壁纸文件夹")
	}

	// 放不回去（同名文件挡着）：错误带回手机，不在桌面上弹框
	h.do(t, "POST", "/api/wallpapers/c.jpg/remove", tok, map[string]bool{"exclude": false})
	if err := os.WriteFile(filepath.Join(dest, "c.jpg"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	popped := false
	h.showErr = func(string, string) { popped = true }
	if code, data := h.do(t, "POST", "/api/undo", tok, nil); code != 409 || !strings.Contains(data["error"].(string), "同名文件") {
		t.Fatalf("同名文件时撤销 = %d %v", code, data)
	}
	if popped {
		t.Fatal("遥控撤销失败不应在桌面弹错误框")
	}
	_ = os.Remove(filepath.Join(dest, "c.jpg"))

	// 排除名单：列出、恢复一张、全部恢复
	h.do(t, "POST", "/api/wallpapers/风景-a.jpg/remove", tok, map[string]bool{"exclude": true})
	h.do(t, "POST", "/api/wallpapers/风景-b.jpg/remove", tok, map[string]bool{"exclude": true})
	_, data = h.do(t, "GET", "/api/excluded", tok, nil)
	items := data["items"].([]any)
	if len(items) != 2 {
		t.Fatalf("excluded = %v", data)
	}
	a := filepath.Join(lib, "a.jpg")
	_, data = h.do(t, "POST", "/api/excluded/restore", tok, map[string]any{"paths": []string{a}})
	if len(data["items"].([]any)) != 1 || slices.Contains(h.cfg.Excluded, a) {
		t.Fatalf("恢复一张 = %v / %v", data, h.cfg.Excluded)
	}
	_, data = h.do(t, "POST", "/api/excluded/restore", tok, map[string]any{"all": true})
	if len(data["items"].([]any)) != 0 || len(h.cfg.Excluded) != 0 {
		t.Fatalf("全部恢复 = %v", data)
	}
	if code, _ := h.do(t, "POST", "/api/excluded/restore", tok, map[string]any{}); code != 400 {
		t.Fatalf("空请求 = %d", code)
	}

	// 手机离线时记下的「不再选」：连上以后补上，不需要那张壁纸还在这一批里
	off := filepath.Join(lib, "离线时点的.jpg")
	code2, data2 := h.do(t, "POST", "/api/excluded/add", tok, map[string]any{"paths": []string{off, off}})
	if code2 != 200 || !slices.Contains(h.cfg.Excluded, off) || len(data2["items"].([]any)) != 1 {
		t.Fatalf("补不再选 = %d %v / %v", code2, data2, h.cfg.Excluded)
	}
	if code3, _ := h.do(t, "POST", "/api/excluded/add", tok, map[string]any{}); code3 != 400 {
		t.Fatalf("补不再选的空请求 = %d", code3)
	}
}

func TestRemoteLogDeletionsOriginal(t *testing.T) {
	h := newRemoteHarness(t)
	withWalls(t, h)
	tok := h.pair(t, "iPhone")

	for i := range 520 {
		h.appendLog(fmt.Sprintf("日志行-%03d", i))
	}
	_, data := h.do(t, "GET", "/api/log", tok, nil)
	lines := data["lines"].([]any)
	if len(lines) < 520 || lines[len(lines)-1] != "日志行-519" {
		t.Fatalf("/api/log 应返回完整日志不截断 400 行，实际 %d 行", len(lines))
	}

	core.LogDeletion(h.paths.DeleteLog, "/Volumes/Media0/Lib/set1/p.jpg", 3840, 2160, "竖屏 1080×1920")
	reqDel, _ := http.NewRequest("GET", h.base+"/api/deletions", nil)
	reqDel.Header.Set("Authorization", "Bearer "+tok)
	respDel, err := http.DefaultClient.Do(reqDel)
	if err != nil {
		t.Fatal(err)
	}
	etag := respDel.Header.Get("ETag")
	data = nil
	_ = json.NewDecoder(respDel.Body).Decode(&data)
	respDel.Body.Close()
	if respDel.StatusCode != 200 || etag == "" {
		t.Fatalf("deletions status=%d etag=%q", respDel.StatusCode, etag)
	}
	items := data["items"].([]any)
	if data["total"] != float64(1) || len(items) != 1 || data["filter"] != float64(1) || data["manual"] != float64(0) {
		t.Fatalf("deletions = %v", data)
	}
	if d := items[0].(map[string]any); d["name"] != "p.jpg" || d["reason"] != "竖屏 1080×1920" || d["at"].(float64) <= 0 {
		t.Fatalf("记录 = %v", d)
	}
	// 带相同 If-None-Match 应返回 304 Not Modified
	req304, _ := http.NewRequest("GET", h.base+"/api/deletions", nil)
	req304.Header.Set("Authorization", "Bearer "+tok)
	req304.Header.Set("If-None-Match", etag)
	resp304, err := http.DefaultClient.Do(req304)
	if err != nil {
		t.Fatal(err)
	}
	resp304.Body.Close()
	if resp304.StatusCode != http.StatusNotModified {
		t.Fatalf("相同 ETag 应返回 304，实际 %d", resp304.StatusCode)
	}
	// 新增一条删除记录后 ETag 变化并返回 200
	core.LogDeletion(h.paths.DeleteLog, "/Volumes/Media0/Lib/set1/q.jpg", 3840, 2160, core.ReasonManual)
	req200, _ := http.NewRequest("GET", h.base+"/api/deletions", nil)
	req200.Header.Set("Authorization", "Bearer "+tok)
	req200.Header.Set("If-None-Match", etag)
	resp200, err := http.DefaultClient.Do(req200)
	if err != nil {
		t.Fatal(err)
	}
	var data2 map[string]any
	_ = json.NewDecoder(resp200.Body).Decode(&data2)
	etag2 := resp200.Header.Get("ETag")
	resp200.Body.Close()
	if resp200.StatusCode != 200 || etag2 == etag || data2["total"] != float64(2) {
		t.Fatalf("更新后应返回 200 且 total=2: status=%d etag=%q total=%v", resp200.StatusCode, etag2, data2["total"])
	}

	req, _ := http.NewRequest("GET", h.base+"/api/wallpapers/c.jpg/original", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	want, _ := os.ReadFile(filepath.Join(h.walls.dir, "c.jpg"))
	if resp.StatusCode != 200 || string(body) != string(want) || resp.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("original = %d %s %d 字节", resp.StatusCode, resp.Header.Get("Content-Type"), len(body))
	}
}

func TestRemoteSettingsMore(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")
	code, data := h.do(t, "POST", "/api/settings", tok, map[string]any{
		"balance_first": true, "incremental": true, "mode": "symlink",
		"min_width": 5120, "min_height": 2880, "archive_enabled": true,
	})
	if code != 200 {
		t.Fatalf("settings = %d %v", code, data)
	}
	got := data["settings"].(map[string]any)
	if got["balance_first"] != true || got["incremental"] != true || got["mode"] != "symlink" ||
		got["min_width"] != float64(5120) || got["min_height"] != float64(2880) || got["archive_enabled"] != true {
		t.Fatalf("响应里的设置没变: %v", got)
	}
	if presets, _ := got["min_presets"].([]any); len(presets) != len(resPresets) {
		t.Fatalf("预设 = %v", got["min_presets"])
	}
	h.tt.Frame()
	cfg := h.buildConfig()
	if !cfg.BalanceFirst || !cfg.Incremental || cfg.Mode != "symlink" || cfg.MinWidth != 5120 ||
		cfg.MinHeight != 2880 || !cfg.ArchiveEnabled {
		t.Fatalf("配置 = %+v", cfg)
	}
	if h.preset != 1 { // 5120×2880 是第二个预设 5K
		t.Fatalf("预设下标 = %d", h.preset)
	}
	// 对不上任何预设：桌面设置页切到「自定义」
	if code, _ := h.do(t, "POST", "/api/settings", tok, map[string]any{"min_width": 4000, "min_height": 2200}); code != 200 {
		t.Fatalf("自定义分辨率 = %d", code)
	}
	h.tt.Frame()
	if h.preset != len(resPresets) {
		t.Fatalf("自定义时预设下标 = %d", h.preset)
	}
	for _, bad := range []map[string]any{{"mode": "move"}, {"min_width": 0}, {"min_height": remoteMaxPixels + 1}} {
		if code, _ := h.do(t, "POST", "/api/settings", tok, bad); code != 400 {
			t.Fatalf("%v = %d，应该拒绝", bad, code)
		}
	}
}

func TestRemotePendingCancel(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")
	h.pending = []core.PendingDelete{
		{Path: "/Volumes/Media0/A/a.jpg", Wall: "a.jpg", AddedAt: time.Now()},
		{Path: "/Volumes/Media0/A/b.jpg", Wall: "b.jpg", AddedAt: time.Now()},
	}
	h.tt.Frame()
	_, st := h.do(t, "GET", "/api/state", tok, nil)
	if st["pending"] != float64(2) {
		t.Fatalf("pending = %v", st["pending"])
	}
	items, _ := st["pending_items"].([]any)
	if len(items) != 2 {
		t.Fatalf("pending_items = %v", st["pending_items"])
	}
	if first, _ := items[0].(map[string]any); first["wall"] != "a.jpg" {
		t.Fatalf("pending_items[0] = %v", items[0])
	}

	code, data := h.do(t, "POST", "/api/pending/cancel", tok, map[string]any{"path": "/Volumes/Media0/A/a.jpg"})
	if code != 200 || data["pending"] != float64(1) {
		t.Fatalf("取消一条 = %d %v", code, data)
	}
	if len(h.pending) != 1 || h.pending[0].Path != "/Volumes/Media0/A/b.jpg" {
		t.Fatalf("队列 = %+v", h.pending)
	}
	if code, _ := h.do(t, "POST", "/api/pending/cancel", tok, map[string]any{"all": true}); code != 200 {
		t.Fatalf("全部取消 = %d", code)
	}
	if len(h.pending) != 0 {
		t.Fatalf("队列没清空: %+v", h.pending)
	}
	if code, _ := h.do(t, "POST", "/api/pending/cancel", tok, map[string]any{}); code != 400 {
		t.Fatalf("空请求 = %d，应该拒绝", code)
	}
}

func TestRemoteMountsCheck(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")
	if code, data := h.do(t, "POST", "/api/mounts/check", tok, nil); code != 200 {
		t.Fatalf("mounts/check = %d %v", code, data)
	}
	_, st := h.do(t, "GET", "/api/state", tok, nil)
	dirs, _ := st["dirs"].([]any)
	if len(dirs) != 1 {
		t.Fatalf("dirs = %v", st["dirs"])
	}
	d := dirs[0].(map[string]any)
	if d["filter"] != true || d["path"] != "/Volumes/Media0/A" {
		t.Fatalf("dir = %v", d)
	}
}

func TestRemoteHero(t *testing.T) {
	h := newRemoteHarness(t)
	withWalls(t, h)
	h.walls.heroPath = h.walls.all[1]
	h.tt.Frame()
	tok := h.pair(t, "iPhone")
	_, data := h.do(t, "GET", "/api/wallpapers", tok, nil)
	if data["hero"] != "风景-b.jpg" {
		t.Fatalf("hero = %v", data["hero"])
	}
	req, _ := http.NewRequest("GET", h.base+"/api/wallpapers/风景-b.jpg/hero", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 || resp.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("hero 图 = %d %s", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
}

// 窗口隐藏时不调用 view()，手机改设置与不再选名单后仍应立即落盘，避免退出时丢失。
func TestRemotePersistsConfigWithoutViewFrame(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")

	callWithoutFrame := func(method, path string, body map[string]any) int {
		t.Helper()
		done := make(chan int, 1)
		go func() {
			b, _ := json.Marshal(body)
			req, _ := http.NewRequest(method, h.base+path, strings.NewReader(string(b)))
			req.Header.Set("Authorization", "Bearer "+tok)
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				done <- -1
				return
			}
			resp.Body.Close()
			done <- resp.StatusCode
		}()
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			h.mu.Lock()
			q := h.queue
			h.queue = nil
			h.mu.Unlock()
			for _, fn := range q {
				fn() // 只执行 a.update，不渲染 view()
			}
			select {
			case code := <-done:
				return code
			default:
				time.Sleep(5 * time.Millisecond)
			}
		}
		t.Fatalf("%s %s 超时", method, path)
		return 0
	}

	if code := callWithoutFrame("POST", "/api/settings", map[string]any{"sample_count": 77}); code != 200 {
		t.Fatalf("POST /api/settings = %d", code)
	}
	if code := callWithoutFrame("POST", "/api/excluded/add", map[string]any{"paths": []string{"/Volumes/Media0/A/x.jpg"}}); code != 200 {
		t.Fatalf("POST /api/excluded/add = %d", code)
	}
	cfg, err := core.LoadConfig(h.cfgPath)
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if cfg.SampleCount != 77 || len(cfg.Excluded) != 1 || cfg.Excluded[0] != "/Volumes/Media0/A/x.jpg" {
		t.Fatalf("未渲染 view 时配置应已落盘，实际 = %+v", cfg)
	}
}

// 手机离线回退提交的 ~/... 路径应展开为绝对路径写入 Excluded，且不与绝对路径重复。
func TestRemoteExcludedAddExpandsTilde(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")
	abs := core.ExpandUser("~/Pictures/Sample/a.jpg")
	if code, _ := h.do(t, "POST", "/api/excluded/add", tok, map[string]any{
		"paths": []string{"~/Pictures/Sample/a.jpg", abs},
	}); code != 200 {
		t.Fatalf("POST /api/excluded/add = %d", code)
	}
	if len(h.cfg.Excluded) != 1 || h.cfg.Excluded[0] != abs {
		t.Fatalf("应当展开 ~ 并去重为 %q，实际 = %q", abs, h.cfg.Excluded)
	}
}

// 验证大 JSON 响应支持 gzip 压缩，且 /api/log 与 /api/excluded 支持 ETag / 304。
func TestRemoteGzipAndRecordETags(t *testing.T) {
	h := newRemoteHarness(t)
	tok := h.pair(t, "iPhone")

	// 制造超过 gzipMinBytes（1024B）的日志与不再选名单
	for i := range 60 {
		h.appendLog(fmt.Sprintf("运行日志条目 #%03d：用于验证 gzip 压缩和条件缓存行为", i))
		h.cfg.Excluded = append(h.cfg.Excluded, fmt.Sprintf("/Volumes/Media0/Collection/IMG_%04d.jpg", i))
	}

	rawClient := &http.Client{
		Transport: &http.Transport{DisableCompression: true},
		Timeout:   5 * time.Second,
	}
	get := func(path, etag, acceptEnc string) (*http.Response, []byte) {
		t.Helper()
		type res struct {
			resp *http.Response
			body []byte
			err  error
		}
		done := make(chan res, 1)
		go func() {
			req, _ := http.NewRequest("GET", h.base+path, nil)
			req.Header.Set("Authorization", "Bearer "+tok)
			if etag != "" {
				req.Header.Set("If-None-Match", etag)
			}
			if acceptEnc != "" {
				req.Header.Set("Accept-Encoding", acceptEnc)
			}
			resp, err := rawClient.Do(req)
			if err != nil {
				done <- res{err: err}
				return
			}
			defer resp.Body.Close()
			var reader io.Reader = resp.Body
			if resp.Header.Get("Content-Encoding") == "gzip" {
				gz, err := gzip.NewReader(resp.Body)
				if err != nil {
					done <- res{err: err}
					return
				}
				defer gz.Close()
				reader = gz
			}
			b, err := io.ReadAll(reader)
			done <- res{resp: resp, body: b, err: err}
		}()
		var out res
		h.settle(t, h.tt, func() bool {
			select {
			case out = <-done:
				return true
			default:
				return false
			}
		})
		if out.err != nil {
			t.Fatalf("GET %s: %v", path, out.err)
		}
		return out.resp, out.body
	}

	// 1. /api/log：大响应触发 gzip，携带相同 ETag 返回 304，追加日志后 ETag 变化返回 200
	respLog, bodyLog := get("/api/log", "", "gzip")
	if respLog.StatusCode != 200 || respLog.Header.Get("Content-Encoding") != "gzip" {
		t.Fatalf("/api/log 应返回 200 + gzip，实际 status=%d enc=%q", respLog.StatusCode, respLog.Header.Get("Content-Encoding"))
	}
	var logPayload struct {
		Lines []string `json:"lines"`
	}
	if err := json.Unmarshal(bodyLog, &logPayload); err != nil || len(logPayload.Lines) < 60 {
		t.Fatalf("解压后日志解析失败: err=%v len=%d", err, len(logPayload.Lines))
	}
	logETag := respLog.Header.Get("ETag")
	if logETag == "" {
		t.Fatal("/api/log 缺少 ETag")
	}
	respLog304, _ := get("/api/log", logETag, "gzip")
	if respLog304.StatusCode != http.StatusNotModified {
		t.Fatalf("相同 ETag 请求 /api/log 应返回 304，实际 %d", respLog304.StatusCode)
	}
	h.appendLog("新追加的一行日志")
	respLog200, _ := get("/api/log", logETag, "gzip")
	if respLog200.StatusCode != 200 || respLog200.Header.Get("ETag") == logETag {
		t.Fatalf("日志变更后应返回 200 且 ETag 更新，实际 status=%d etag=%q", respLog200.StatusCode, respLog200.Header.Get("ETag"))
	}

	// 2. /api/excluded：大响应触发 gzip，带 ETag 返回 304，且 q=0 时不压缩
	respEx, bodyEx := get("/api/excluded", "", "gzip")
	if respEx.StatusCode != 200 || respEx.Header.Get("Content-Encoding") != "gzip" {
		t.Fatalf("/api/excluded 应返回 200 + gzip，实际 status=%d enc=%q", respEx.StatusCode, respEx.Header.Get("Content-Encoding"))
	}
	var exPayload struct {
		Items []remoteExcluded `json:"items"`
	}
	if err := json.Unmarshal(bodyEx, &exPayload); err != nil || len(exPayload.Items) != 60 {
		t.Fatalf("解压后不再选解析失败: err=%v len=%d", err, len(exPayload.Items))
	}
	exETag := respEx.Header.Get("ETag")
	if exETag == "" {
		t.Fatal("/api/excluded 缺少 ETag")
	}
	respEx304, _ := get("/api/excluded", exETag, "gzip")
	if respEx304.StatusCode != http.StatusNotModified {
		t.Fatalf("相同 ETag 请求 /api/excluded 应返回 304，实际 %d", respEx304.StatusCode)
	}
	respNoGz, _ := get("/api/excluded", "", "gzip;q=0")
	if respNoGz.StatusCode != 200 || respNoGz.Header.Get("Content-Encoding") != "" {
		t.Fatalf("gzip;q=0 不应压缩，实际 status=%d enc=%q", respNoGz.StatusCode, respNoGz.Header.Get("Content-Encoding"))
	}
}


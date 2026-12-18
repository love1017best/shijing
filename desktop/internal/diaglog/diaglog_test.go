package diaglog

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"testing"
)

func TestLoggerWriteRotateAndCrashOutput(t *testing.T) {
	t.Parallel()
	dataDir := t.TempDir()
	var mirror bytes.Buffer

	dl, err := OpenWithLimit(dataDir, 128, &mirror)
	if err != nil {
		t.Fatalf("OpenWithLimit 失败: %v", err)
	}
	defer dl.Close()

	// 初始 crash.log 不存在时应报告 0 字节
	if sz, mt := dl.CrashLogInfo(); sz != 0 || !mt.IsZero() {
		t.Fatalf("初始 crash.log 应为空，实际 size=%d modTime=%v", sz, mt)
	}

	// 安装 crash 输出后立即恢复，避免污染同一测试进程其他用例
	if err := dl.InstallCrashOutput(); err != nil {
		t.Fatalf("InstallCrashOutput 失败: %v", err)
	}
	defer func() { _ = debug.SetCrashOutput(nil, debug.CrashOptions{}) }()
	if _, err := os.Stat(dl.CrashPath()); err != nil {
		t.Fatalf("InstallCrashOutput 应创建 crash.log: %v", err)
	}

	// 连续写入超过 128 字节上限应触发轮转成 app.log.1
	dl.Printf("BOOT", "line-1 %s", strings.Repeat("a", 80))
	dl.Printf("START", "line-2 %s", strings.Repeat("b", 80))
	dl.Printf("QUIT", "line-3")

	cur, err := os.ReadFile(dl.AppPath())
	if err != nil {
		t.Fatalf("读当前 app.log 失败: %v", err)
	}
	prev, err := os.ReadFile(dl.AppPath() + ".1")
	if err != nil {
		t.Fatalf("轮转后应存在 app.log.1: %v", err)
	}
	if !strings.Contains(string(cur), "[QUIT] line-3") {
		t.Fatalf("当前 app.log 缺少最新日志: %s", cur)
	}
	if !strings.Contains(string(prev), "[BOOT] line-1") && !strings.Contains(string(prev), "[START] line-2") {
		t.Fatalf("轮转文件 app.log.1 缺少旧日志: %s", prev)
	}
	if !strings.Contains(mirror.String(), "[BOOT] line-1") || !strings.Contains(mirror.String(), "[QUIT] line-3") {
		t.Fatalf("mirror 应同步收到全部写入: %s", mirror.String())
	}
}

func TestLoggerStartupRotatesOversizeCrashLog(t *testing.T) {
	t.Parallel()
	dataDir := t.TempDir()
	logDir := Dir(dataDir)
	if err := os.MkdirAll(logDir, 0o755); err != nil {
		t.Fatal(err)
	}
	crashPath := filepath.Join(logDir, CrashLogName)
	big := bytes.Repeat([]byte("panic: boom\n"), 20)
	if err := os.WriteFile(crashPath, big, 0o644); err != nil {
		t.Fatal(err)
	}

	dl, err := OpenWithLimit(dataDir, 64, nil)
	if err != nil {
		t.Fatalf("OpenWithLimit 失败: %v", err)
	}
	defer dl.Close()

	if _, err := os.Stat(crashPath + ".1"); err != nil {
		t.Fatalf("超限 crash.log 启动时应轮转到 crash.log.1: %v", err)
	}
	if sz, _ := dl.CrashLogInfo(); sz != 0 {
		t.Fatalf("轮转后当前 crash.log 应为 0 字节，实际 %d", sz)
	}
}

func TestLoggerConcurrentAndNilSafe(t *testing.T) {
	t.Parallel()
	var nilLogger *Logger
	nilLogger.Printf("TEST", "noop")
	if _, err := nilLogger.Write([]byte("abc")); err != nil {
		t.Fatalf("nil Write 不应报错: %v", err)
	}
	if err := nilLogger.Close(); err != nil {
		t.Fatalf("nil Close 不应报错: %v", err)
	}

	dl, err := OpenWithLimit(t.TempDir(), 4096, nil)
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i := range 8 {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for j := range 20 {
				dl.Printf("CONC", "worker=%d iter=%d", id, j)
			}
		}(i)
	}
	wg.Wait()
	if err := dl.Close(); err != nil {
		t.Fatalf("Close 失败: %v", err)
	}
	if err := dl.Close(); err != nil {
		t.Fatalf("重复 Close 不应报错: %v", err)
	}
}

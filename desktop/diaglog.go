package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"time"
)

const (
	diagLogDirName  = "logs"
	appLogName      = "app.log"
	crashLogName    = "crash.log"
	diagLogMaxBytes = 2 << 20 // 单个日志文件达到 2 MiB 时轮转为 .1，保留最近一份
)

// diagLogger 将桌面端的生命周期事件、关键错误与标准库 log 持久化到数据目录下的 logs/app.log，
// 并负责把 Go 运行时的未捕获 panic / 致命错误转储接到 logs/crash.log。
// 所有方法均并发安全，nil 接收者为安全空操作（测试不初始化时无磁盘副作用）。
type diagLogger struct {
	mu        sync.Mutex
	dir       string
	appPath   string
	crashPath string
	maxBytes  int64
	f         *os.File
	size      int64
	pid       int
	mirror    io.Writer
}

// diagLogDir 返回数据目录下的诊断日志文件夹路径。
func diagLogDir(dataDir string) string {
	return filepath.Join(dataDir, diagLogDirName)
}

// openDiagLogger 在 dataDir/logs 下初始化诊断日志（必要时轮转超大旧日志）。
func openDiagLogger(dataDir string, mirror io.Writer) (*diagLogger, error) {
	return openDiagLoggerWithLimit(dataDir, diagLogMaxBytes, mirror)
}

func openDiagLoggerWithLimit(dataDir string, maxBytes int64, mirror io.Writer) (*diagLogger, error) {
	if maxBytes <= 0 {
		maxBytes = diagLogMaxBytes
	}
	dir := diagLogDir(dataDir)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	appPath := filepath.Join(dir, appLogName)
	crashPath := filepath.Join(dir, crashLogName)
	rotateIfOversize(appPath, maxBytes)
	rotateIfOversize(crashPath, maxBytes)

	f, err := os.OpenFile(appPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return nil, err
	}
	var size int64
	if fi, err := f.Stat(); err == nil {
		size = fi.Size()
	}
	return &diagLogger{
		dir:       dir,
		appPath:   appPath,
		crashPath: crashPath,
		maxBytes:  maxBytes,
		f:         f,
		size:      size,
		pid:       os.Getpid(),
		mirror:    mirror,
	}, nil
}

// installCrashOutput 将 Go 运行时的崩溃输出（未捕获 panic、fatal error、致命信号堆栈）
// 重定向到 logs/crash.log。调用后文件句柄由运行时自行持有，本方法立即关闭原文件描述符。
func (l *diagLogger) installCrashOutput() error {
	if l == nil {
		return nil
	}
	f, err := os.OpenFile(l.crashPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()
	return debug.SetCrashOutput(f, debug.CrashOptions{})
}

// crashLogInfo 返回 crash.log 当前大小与修改时间，用于启动时识别是否发生过崩溃。
func (l *diagLogger) crashLogInfo() (size int64, modTime time.Time) {
	if l == nil {
		return 0, time.Time{}
	}
	fi, err := os.Stat(l.crashPath)
	if err != nil {
		return 0, time.Time{}
	}
	return fi.Size(), fi.ModTime()
}

// printf 按统一格式写入一条带时间戳、PID 与分类标签的诊断日志。
func (l *diagLogger) printf(tag, format string, args ...any) {
	if l == nil {
		return
	}
	msg := strings.TrimRight(fmt.Sprintf(format, args...), "\r\n")
	line := fmt.Sprintf("%s [pid=%d] [%s] %s\n", time.Now().Format("2006-01-02 15:04:05.000"), l.pid, tag, msg)
	_, _ = l.Write([]byte(line))
}

// Write 实现 io.Writer，供标准库 log.SetOutput 直接复用并共享轮转与并发锁。
func (l *diagLogger) Write(p []byte) (int, error) {
	if l == nil || len(p) == 0 {
		return len(p), nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.f == nil {
		return 0, os.ErrClosed
	}
	if l.size > 0 && l.size+int64(len(p)) > l.maxBytes {
		_ = l.rotateLocked()
	}
	n, err := l.f.Write(p)
	l.size += int64(n)
	if l.mirror != nil {
		_, _ = l.mirror.Write(p)
	}
	return n, err
}

// Close 关闭日志文件；重复调用安全。
func (l *diagLogger) Close() error {
	if l == nil {
		return nil
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.f == nil {
		return nil
	}
	err := l.f.Close()
	l.f = nil
	return err
}

func (l *diagLogger) rotateLocked() error {
	if l.f != nil {
		_ = l.f.Close()
		l.f = nil
	}
	_ = os.Rename(l.appPath, l.appPath+".1")
	f, err := os.OpenFile(l.appPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return err
	}
	l.f = f
	l.size = 0
	return nil
}

func rotateIfOversize(path string, maxBytes int64) {
	fi, err := os.Stat(path)
	if err != nil || fi.Size() < maxBytes {
		return
	}
	_ = os.Rename(path, path+".1")
}

// isTerminal 判断文件描述符是否连接到交互式终端（开发运行时镜像输出到 stderr）。
func isTerminal(f *os.File) bool {
	if f == nil {
		return false
	}
	fi, err := f.Stat()
	return err == nil && fi.Mode()&os.ModeCharDevice != 0
}

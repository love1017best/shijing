package main

import (
	"os"
	"path/filepath"
	"testing"

	"desktop/internal/diaglog"
)

func TestAppDiagNilSafe(t *testing.T) {
	t.Parallel()
	var a app
	a.diagf("TEST", "nil app.diag should be safe")
}

func TestAboutPageOpenDiagLogDir(t *testing.T) {
	f, tt := newFakeApp(t)
	click(t, tt, "关于")

	click(t, tt, "诊断日志 在 Finder 中显示")

	want := diaglog.Dir(filepath.Dir(f.cfgPath))
	if len(f.opened) != 1 || f.opened[0] != want {
		t.Fatalf("点击诊断日志按钮应打开 %q，实际 opened=%v", want, f.opened)
	}
	if st, err := os.Stat(want); err != nil || !st.IsDir() {
		t.Fatalf("点击后日志目录应已创建: %v", err)
	}
}

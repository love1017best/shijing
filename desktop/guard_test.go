package main

import (
	"strings"
	"testing"
)

func TestInteractionGuards(t *testing.T) {
	t.Parallel()
	var a app
	if a.isBusy() || !a.pipelineIdle() {
		t.Fatal("初始状态应空闲")
	}
	if a.wallActionBlockedReason() != "" || a.profileSwitchBlockedReason() != "" || a.undoBlockedReason() != "" {
		t.Fatal("空闲状态不应返回阻塞原因")
	}

	// 运行中：三类操作均阻塞，且壁纸整理保留 iOS 依赖的关键字「正在换壁纸」
	a.running = true
	if !a.isBusy() || a.pipelineIdle() {
		t.Fatal("running=true 时应处于忙碌状态")
	}
	if got := a.wallActionBlockedReason(); !strings.Contains(got, "正在换壁纸") {
		t.Fatalf("壁纸整理阻塞文案应包含「正在换壁纸」，实际 %q", got)
	}
	if a.profileSwitchBlockedReason() == "" || a.undoBlockedReason() == "" {
		t.Fatal("running=true 时切方案和撤销均应阻塞")
	}
	a.running = false

	// 删除原图中：三类操作均阻塞，且 pipelineIdle 为 false
	a.deletingWalls = map[string]bool{"test.jpg": true}
	if !a.isBusy() || a.pipelineIdle() {
		t.Fatal("deletingWalls 非空时应处于忙碌状态")
	}
	if a.wallActionBlockedReason() != "正在删除原图，请稍候" ||
		a.profileSwitchBlockedReason() != "正在删除原图，请稍候" ||
		a.undoBlockedReason() != "正在删除原图，请稍候" {
		t.Fatalf("删除原图阻塞文案不一致: wall=%q profile=%q undo=%q",
			a.wallActionBlockedReason(), a.profileSwitchBlockedReason(), a.undoBlockedReason())
	}
	a.deletingWalls = nil

	// 待删队列执行中：pipelineIdle 为 false（阻止启动换批），但非阻塞主窗口单张交互
	a.pendingBusy = true
	if a.pipelineIdle() {
		t.Fatal("pendingBusy=true 时 pipelineIdle 应为 false")
	}
	if a.isBusy() {
		t.Fatal("pendingBusy=true 不应置 isBusy")
	}
}

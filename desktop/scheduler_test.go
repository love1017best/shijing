package main

import (
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"desktop/core"
)

func TestSchedulePlanIdleIsZero(t *testing.T) {
	t.Parallel()
	a := newHeadlessApp(t)
	now := time.Date(2026, 12, 26, 12, 0, 0, 0, time.Local)

	// 窗口隐藏、未开自动换、无待删原图：所有定时槽位必须为 0（完全休眠，无空闲唤醒）
	a.winVisible.Store(false)
	a.cfg.AutoRunHours = 0
	a.pending = nil
	if plan := a.computeSchedulePlan(now); plan != (schedulePlan{}) {
		t.Fatalf("空闲隐藏态计划应全为 0，实际 %+v", plan)
	}

	// 窗口可见但不在概览页时，不调度横幅轮播
	a.winVisible.Store(true)
	a.walls.all = []string{"/tmp/a.jpg", "/tmp/b.jpg"}
	a.walls.heroPath = "/tmp/a.jpg"
	a.page = pageSettings
	if plan := a.computeSchedulePlan(now); plan.heroNano != 0 {
		t.Fatalf("非概览页不应调度横幅轮播，实际 heroNano=%d", plan.heroNano)
	}

	// 回到概览页且满足轮播条件时，按 heroInterval 精确排期
	a.page = pageOverview
	plan := a.computeSchedulePlan(now)
	if want := now.Add(heroInterval).UnixNano(); plan.heroNano != want {
		t.Fatalf("概览页横幅计划时间不符: got=%d want=%d", plan.heroNano, want)
	}

	// 打开预览或开始运行后立即取消横幅计划
	a.preview = true
	if p := a.computeSchedulePlan(now); p.heroNano != 0 {
		t.Fatalf("预览打开时不应调度横幅轮播，实际 %d", p.heroNano)
	}
	a.preview = false
	a.running = true
	if p := a.computeSchedulePlan(now); p.heroNano != 0 {
		t.Fatalf("运行中不应调度横幅轮播，实际 %d", p.heroNano)
	}
}

func TestPendingProbeBackoffAndTargetedCheck(t *testing.T) {
	t.Parallel()
	if got := pendingProbeBackoff(0); got != time.Minute {
		t.Fatalf("misses=0 应为 1m，实际 %v", got)
	}
	if got := pendingProbeBackoff(1); got != 2*time.Minute {
		t.Fatalf("misses=1 应为 2m，实际 %v", got)
	}
	if got := pendingProbeBackoff(2); got != 5*time.Minute {
		t.Fatalf("misses=2 应为 5m，实际 %v", got)
	}
	if got := pendingProbeBackoff(10); got != 5*time.Minute {
		t.Fatalf("misses=10 应封顶 5m，实际 %v", got)
	}

	a := newHeadlessApp(t)
	okDir := t.TempDir()
	missDir := "/nonexistent/shijing/missing"
	a.cfg.FilterAndSampleDirs = []string{okDir, missDir}
	a.setMountState(okDir, mountOK)
	a.setMountState(missDir, mountMissing)

	var mu sync.Mutex
	var probed []string
	done := make(chan struct{}, 4)
	a.statDir = func(p string) bool {
		mu.Lock()
		probed = append(probed, p)
		mu.Unlock()
		done <- struct{}{}
		return false
	}

	a.pending = []core.PendingDelete{{Path: missDir + "/a.jpg", Wall: "a.jpg", AddedAt: time.Now()}}
	now := time.Now()
	a.runScheduledMaintenance(now)

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("等待定向挂载探测超时")
	}

	mu.Lock()
	gotProbed := append([]string(nil), probed...)
	mu.Unlock()
	if len(gotProbed) != 1 || gotProbed[0] != missDir {
		t.Fatalf("应仅探测未挂载目录 %q，不应触碰已挂载目录 %q；实际探测 %v", missDir, okDir, gotProbed)
	}
	if a.pendingProbeMisses != 1 {
		t.Fatalf("未挂载探测后 misses 应为 1，实际 %d", a.pendingProbeMisses)
	}
	if want := now.Add(2 * time.Minute); !a.pendingNextProbeAt.Equal(want) {
		t.Fatalf("下次探测时间应按退避推到 %v，实际 %v", want, a.pendingNextProbeAt)
	}
}

func TestBgSchedulerFiresOnDemandAndSleepsWhenIdle(t *testing.T) {
	t.Parallel()
	var heroHits atomic.Int32
	var slideHits atomic.Int32
	heroCh := make(chan struct{}, 2)
	slideCh := make(chan struct{}, 2)

	sched := newBgScheduler(scheduleCallbacks{
		onSlide: func(time.Time) {
			slideHits.Add(1)
			slideCh <- struct{}{}
		},
		onHero: func(time.Time) {
			heroHits.Add(1)
			heroCh <- struct{}{}
		},
	})
	defer sched.Stop()

	// 空计划等待 40ms 不应触发任何回调
	sched.Update(schedulePlan{})
	time.Sleep(40 * time.Millisecond)
	if heroHits.Load() != 0 || slideHits.Load() != 0 {
		t.Fatalf("空计划不应触发任何回调: hero=%d slide=%d", heroHits.Load(), slideHits.Load())
	}

	// 安排 25ms 后触发幻灯片，60ms 后触发横幅
	now := time.Now()
	sched.Update(schedulePlan{
		slideNano: now.Add(25 * time.Millisecond).UnixNano(),
		heroNano:  now.Add(60 * time.Millisecond).UnixNano(),
	})

	select {
	case <-slideCh:
	case <-time.After(time.Second):
		t.Fatal("幻灯片到期回调未触发")
	}
	select {
	case <-heroCh:
	case <-time.After(time.Second):
		t.Fatal("横幅到期回调未触发")
	}

	// 两个槽位派发后已自动清零，继续等待不应重复触发
	time.Sleep(50 * time.Millisecond)
	if slideHits.Load() != 1 || heroHits.Load() != 1 {
		t.Fatalf("到期回调不应重复触发: slide=%d hero=%d", slideHits.Load(), heroHits.Load())
	}
}

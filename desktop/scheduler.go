package main

import (
	"math"
	"sync"
	"time"
)

// schedulePlan 描述后台调度器三个槽位的下一次精确唤醒时间戳（UnixNano）；
// 值为 0 表示该槽位当前无需定时唤醒，全为 0 时调度器完全阻塞休眠（0 idle wakeups）。
type schedulePlan struct {
	slideNano int64
	heroNano  int64
	maintNano int64
}

func (p schedulePlan) earliest() int64 {
	var best int64
	for _, ts := range [...]int64{p.slideNano, p.heroNano, p.maintNano} {
		if ts > 0 && (best == 0 || ts < best) {
			best = ts
		}
	}
	return best
}

// scheduleCallbacks 定义各槽位到期时的派发动作（在独立 goroutine 中调用，通常切回主线程执行）。
type scheduleCallbacks struct {
	onSlide func(now time.Time)
	onHero  func(now time.Time)
	onMaint func(now time.Time)
}

// bgScheduler 用单个后台 goroutine + 单个按需 time.Timer 驱动所有定时任务：
// 窗口隐藏且未启用自动换/无待删原图时完全阻塞在通道上，不产生任何空闲唤醒。
type bgScheduler struct {
	mu     sync.Mutex
	plan   schedulePlan
	wakeCh chan struct{}
	stopCh chan struct{}
	doneCh chan struct{}
	once   sync.Once
	cb     scheduleCallbacks
	nowFn  func() time.Time
}

func newBgScheduler(cb scheduleCallbacks) *bgScheduler {
	s := &bgScheduler{
		wakeCh: make(chan struct{}, 1),
		stopCh: make(chan struct{}),
		doneCh: make(chan struct{}),
		cb:     cb,
		nowFn:  time.Now,
	}
	go s.loop()
	return s
}

// Update 更新下一次唤醒计划；仅当计划发生变化时才唤醒后台 goroutine 重设 Timer。
func (s *bgScheduler) Update(plan schedulePlan) {
	if s == nil {
		return
	}
	s.mu.Lock()
	changed := s.plan != plan
	if changed {
		s.plan = plan
	}
	s.mu.Unlock()
	if changed {
		select {
		case s.wakeCh <- struct{}{}:
		default:
		}
	}
}

// Stop 终止调度器并等待后台 goroutine 退出。
func (s *bgScheduler) Stop() {
	if s == nil {
		return
	}
	s.once.Do(func() {
		close(s.stopCh)
	})
	<-s.doneCh
}

func (s *bgScheduler) loop() {
	defer close(s.doneCh)
	var timer *time.Timer
	stopTimer := func() {
		if timer == nil {
			return
		}
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timer = nil
	}
	defer stopTimer()

	for {
		s.mu.Lock()
		plan := s.plan
		s.mu.Unlock()

		earliest := plan.earliest()
		if earliest == 0 {
			stopTimer()
			select {
			case <-s.stopCh:
				return
			case <-s.wakeCh:
				continue
			}
		}

		now := s.nowFn()
		wait := time.Duration(earliest - now.UnixNano())
		if wait <= 0 {
			s.dispatchDue(now)
			continue
		}

		if timer == nil {
			timer = time.NewTimer(wait)
		} else {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(wait)
		}

		select {
		case <-s.stopCh:
			return
		case <-s.wakeCh:
		case <-timer.C:
			s.dispatchDue(s.nowFn())
		}
	}
}

// dispatchDue 原子清零已到期的槽位并触发对应回调，防止主线程尚未处理完前重复派发。
func (s *bgScheduler) dispatchDue(now time.Time) {
	nowNano := now.UnixNano()
	var fireSlide, fireHero, fireMaint bool
	s.mu.Lock()
	if s.plan.slideNano > 0 && s.plan.slideNano <= nowNano {
		s.plan.slideNano = 0
		fireSlide = true
	}
	if s.plan.heroNano > 0 && s.plan.heroNano <= nowNano {
		s.plan.heroNano = 0
		fireHero = true
	}
	if s.plan.maintNano > 0 && s.plan.maintNano <= nowNano {
		s.plan.maintNano = 0
		fireMaint = true
	}
	s.mu.Unlock()

	if fireSlide && s.cb.onSlide != nil {
		s.cb.onSlide(now)
	}
	if fireHero && s.cb.onHero != nil {
		s.cb.onHero(now)
	}
	if fireMaint && s.cb.onMaint != nil {
		s.cb.onMaint(now)
	}
}

// scheduleState 保存按需后台调度所需的运行时状态（嵌入 app，仅主线程读写）。
type scheduleState struct {
	sched              *bgScheduler
	heroNextAt         time.Time
	pendingProbeMisses int
	pendingNextProbeAt time.Time
	autoRetryAt        time.Time
}

const (
	slideWaitPollInterval = 500 * time.Millisecond
	autoRetryInterval     = time.Minute
)

// pendingProbeBackoff 返回待删队列连续未挂载时的下次探测退避间隔：
// 第 1 次 1 分钟，第 2 次 2 分钟，第 3 次起 5 分钟，避免持续唤醒未挂载卷与 NAS 磁盘。
func pendingProbeBackoff(misses int) time.Duration {
	switch {
	case misses <= 0:
		return time.Minute
	case misses == 1:
		return 2 * time.Minute
	default:
		return 5 * time.Minute
	}
}

// canRotateHero 判断当前是否满足概览横幅轮播条件（仅在窗口可见且停留在概览页空闲时轮播）。
func (a *app) canRotateHero() bool {
	w := &a.walls
	return a.winVisible.Load() &&
		a.page == pageOverview &&
		!a.running &&
		!a.preview &&
		!a.slideOpen &&
		!w.loading &&
		!w.sliding &&
		w.heroPath != "" &&
		len(w.all) >= 2
}

func (a *app) computeSchedulePlan(now time.Time) schedulePlan {
	return schedulePlan{
		slideNano: a.nextSlideWake(now),
		heroNano:  a.nextHeroWake(now),
		maintNano: a.nextMaintWake(now),
	}
}

func (a *app) nextSlideWake(now time.Time) int64 {
	if !a.winVisible.Load() || !a.slideOpen {
		return 0
	}
	wake := a.slideNextWakeNano.Load()
	if wake <= 0 || wake == math.MaxInt64 {
		return 0
	}
	nowNano := now.UnixNano()
	if wake <= nowNano {
		// 等待下一张大图解码期间每 500ms 复查一次，避免紧循环
		return now.Add(slideWaitPollInterval).UnixNano()
	}
	return wake
}

func (a *app) nextHeroWake(now time.Time) int64 {
	if !a.canRotateHero() {
		a.heroNextAt = time.Time{}
		return 0
	}
	if a.heroNextAt.IsZero() {
		a.heroNextAt = now.Add(heroInterval)
	}
	return a.heroNextAt.UnixNano()
}

func (a *app) nextMaintWake(now time.Time) int64 {
	var best int64
	consider := func(t time.Time) {
		if t.IsZero() {
			return
		}
		ns := t.UnixNano()
		if best == 0 || ns < best {
			best = ns
		}
	}

	if len(a.pending) > 0 {
		if !a.running && !a.pendingBusy {
			if a.pendingNextProbeAt.IsZero() {
				a.pendingNextProbeAt = now.Add(pendingProbeBackoff(a.pendingProbeMisses))
			}
			consider(a.pendingNextProbeAt)
		}
	} else {
		a.pendingProbeMisses = 0
		a.pendingNextProbeAt = time.Time{}
	}

	if next := a.nextAutoRun(); !next.IsZero() && !a.running {
		if !a.autoRetryAt.IsZero() && a.autoRetryAt.After(next) {
			consider(a.autoRetryAt)
		} else {
			consider(next)
		}
	} else {
		a.autoRetryAt = time.Time{}
	}
	return best
}

// syncSchedule 重新计算三个槽位的精确到期时间并推送给后台调度器。
func (a *app) syncSchedule(now time.Time) {
	if a.sched == nil {
		return
	}
	a.sched.Update(a.computeSchedulePlan(now))
}

// resetPendingProbeBackoff 在队列新入队或图库恢复挂载时清零探测退避。
func (a *app) resetPendingProbeBackoff() {
	a.pendingProbeMisses = 0
	a.pendingNextProbeAt = time.Time{}
}

// runScheduledHero 在横幅到期时触发一次轮播，并排定下一次横幅切换时间。
func (a *app) runScheduledHero(now time.Time) {
	a.heroNextAt = time.Time{}
	if !a.canRotateHero() {
		return
	}
	a.heroNextAt = now.Add(heroInterval)
	a.advanceHero()
}

// runScheduledMaintenance 执行到期后的后台维护：待删原图定向挂载检查 + 定时自动换壁纸。
func (a *app) runScheduledMaintenance(now time.Time) {
	if len(a.pending) > 0 && !a.running && !a.pendingBusy &&
		(a.pendingNextProbeAt.IsZero() || !now.Before(a.pendingNextProbeAt)) {
		if a.unmountedCount() == 0 && !a.checkingMounts() {
			a.resetPendingProbeBackoff()
			a.maybeProcessPending()
		} else {
			a.checkPendingMounts()
			a.pendingProbeMisses++
			a.pendingNextProbeAt = now.Add(pendingProbeBackoff(a.pendingProbeMisses))
		}
	}

	if next := a.nextAutoRun(); !next.IsZero() && !a.running && !now.Before(next) {
		if a.canRun() {
			a.autoRetryAt = time.Time{}
			a.maybeAutoRun(now)
		} else {
			a.autoRetryAt = now.Add(autoRetryInterval)
		}
	}
}

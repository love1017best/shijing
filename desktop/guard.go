package main

// 桌面端统一交互守卫门面：集中管理「更换壁纸（running）」「执行待删队列（pendingBusy）」
// 与「单张删除原图（deletingOriginal）」之间的互斥检查及对外一致的 409 文案，
// 避免各页面与遥控接口分别手写条件导致漏检或文案漂移。

// isBusy 返回当前是否处于阻塞交互状态（正在更换壁纸或正在删除原图）。
func (a *app) isBusy() bool {
	return a.running || a.isDeletingOriginal()
}

// pipelineIdle 返回当前是否没有任何互斥后台任务（换批、待删队列、删原图均空闲）。
func (a *app) pipelineIdle() bool {
	return !a.running && !a.pendingBusy && !a.isDeletingOriginal()
}

// wallActionBlockedReason 返回壁纸整理操作（移出 / 不再选 / 删除原图）的阻塞原因；空闲时返回空字符串。
// 注意：运行中文案「正在换壁纸，等换完再整理」与 iOS 端 `msg.contains("正在换壁纸")` 契约绑定，不可单边修改。
func (a *app) wallActionBlockedReason() string {
	switch {
	case a.running:
		return "正在换壁纸，等换完再整理"
	case a.isDeletingOriginal():
		return "正在删除原图，请稍候"
	default:
		return ""
	}
}

// profileSwitchBlockedReason 返回切换配置方案的阻塞原因；空闲时返回空字符串。
func (a *app) profileSwitchBlockedReason() string {
	switch {
	case a.running:
		return "正在更换壁纸，等完成后再切换方案"
	case a.isDeletingOriginal():
		return "正在删除原图，请稍候"
	default:
		return ""
	}
}

// undoBlockedReason 返回撤销移出的阻塞原因；空闲时返回空字符串。
func (a *app) undoBlockedReason() string {
	switch {
	case a.running:
		return "正在更换壁纸，等更换完成后再撤销"
	case a.isDeletingOriginal():
		return "正在删除原图，请稍候"
	default:
		return ""
	}
}

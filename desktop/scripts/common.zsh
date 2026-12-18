# 构建、安装与发布脚本的公共配置和工具函数。
# 用法：source "${0:A:h}/common.zsh"

# 自动探测本机可用的最新版完整 Xcode：
#   1. 若 xcode-select 已指向完整 Xcode，优先沿用；
#   2. 否则扫描 /Applications/Xcode*.app，按 Info.plist 版本号选最新版；
#   3. 均未找到时回退默认路径（由调用方决定是否跳过 iOS 步骤）。
detect_developer_dir() {
	local sel app dev ver best_ver="" best_dir=""
	sel=$(xcode-select -p 2>/dev/null || true)
	if [[ -n "$sel" && -x "$sel/usr/bin/xcodebuild" ]]; then
		print -r -- "$sel"
		return 0
	fi
	for app in /Applications/Xcode*.app(N); do
		dev="$app/Contents/Developer"
		[[ -x "$dev/usr/bin/xcodebuild" ]] || continue
		ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist" 2>/dev/null || echo "0")
		if [[ -z "$best_dir" ]] || [[ "$(printf '%s\n%s\n' "$best_ver" "$ver" | sort -V | tail -1)" == "$ver" && "$ver" != "$best_ver" ]]; then
			best_ver=$ver
			best_dir=$dev
		fi
	done
	if [[ -n "$best_dir" ]]; then
		print -r -- "$best_dir"
	else
		print -r -- "/Applications/Xcode.app/Contents/Developer"
	fi
}

# Xcode 工具链路径（可在外部通过环境变量 DEVELOPER_DIR 覆盖）
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
	DEVELOPER_DIR=$(detect_developer_dir)
fi
export DEVELOPER_DIR

# 从 mygo.json 读取当前应用版本号（默认读 desktop/mygo.json）
read_version() {
	local file="${1:-mygo.json}"
	sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$file" | head -1
}

#!/bin/zsh
# 一键续签 iOS 免费签名并重新安装到已连接的 iPhone / iPad。
# 内部复用 install-ios.sh --refresh-signing：
#   备份旧描述文件 → 清理旧描述文件与旧 .app → 向 Apple 重新拉取 7 天签名（失败自动回滚）→ 并行装机并启动。
#
# 用法：
#   desktop/scripts/renew-ios.sh               一键续签并重装最新发布版到所有已连接的设备
#   desktop/scripts/renew-ios.sh --device Pad  只重装名称含「Pad」的设备（不区分大小写）
#   desktop/scripts/renew-ios.sh --current     用当前工作区代码续签并重装（默认装最新发布的 tag）
#   desktop/scripts/renew-ios.sh --status      只查看当前本机免费签名的到期时间，不执行续签
#   以上选项（除 --status）可以组合使用。
#
# 需要：Xcode 已登录 Apple ID、签名团队 ID 在 ios/ShiJing/Local.xcconfig、设备已连接且解锁。
set -uo pipefail

STATUS_ONLY=0
PASS_ARGS=()
while (( $# )); do
	case $1 in
	--status) STATUS_ONLY=1; shift ;;
	--current) PASS_ARGS+=(--current); shift ;;
	--device)
		[[ $# -ge 2 ]] || { echo "--device 后面要写设备名字里的一段"; exit 2; }
		PASS_ARGS+=(--device "$2")
		shift 2
		;;
	-h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "不认识的参数：$1（--help 看用法）"; exit 2 ;;
	esac
done

SCRIPTS=${0:A:h}
BUNDLE_ID=com.love1017best.shijing.ios

python3 "$SCRIPTS/profiles.py" status "$BUNDLE_ID"
if ((STATUS_ONLY)); then
	exit 0
fi

exec "$SCRIPTS/install-ios.sh" --refresh-signing "${PASS_ARGS[@]}"

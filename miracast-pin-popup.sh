#!/bin/bash
# miracast-pin-popup.sh
# 监听 miracle-sinkctl 的 PIN 事件，在 Linux 桌面自动弹出 PIN + 亮屏，连上后自动关闭。
#
# 用法：sudo miracast-pin-popup.sh [sinkctl日志路径]
# 依赖：zenity, xset, notify-send(可选)

set -u

LOG="${1:-/tmp/sinkctl_7612.log}"

# ==== 按需修改：桌面用户与显示环境 ====
# 这是弹出 PIN 窗口所需的图形环境参数，通常由 systemd 服务或手动脚本以 root 运行，
# 需要以桌面用户身份在正确 DISPLAY 上弹窗。
DISPLAY_USER="${DISPLAY_USER:-$SUDO_USER}"   # 桌面用户名（root 运行时会取 sudo 调用者）
DISPLAY_USER="${DISPLAY_USER:-$USER}"        # 兜底：当前用户
export DISPLAY="${DISPLAY:-:0}"
export XAUTHORITY="${XAUTHORITY:-/run/user/1000/gdm/Xauthority}"
RUNAS="sudo -u $DISPLAY_USER env DISPLAY=$DISPLAY XAUTHORITY=$XAUTHORITY"

# 当前显示的 PIN 弹窗 PID
PIN_PID=""
# 当前显示的 PIN
CUR_PIN=""

log() { echo "[$(date +%H:%M:%S)] $*"; }

# 亮屏
wake() {
    $RUNAS xset dpms force on 2>/dev/null
    $RUNAS xset -dpms 2>/dev/null
    $RUNAS xset s off 2>/dev/null
}

# 关闭 PIN 弹窗
close_pin() {
    # 按标题精准杀掉所有 zenity PIN 弹窗（比 PID 追踪可靠，避免孤儿进程）
    pkill -f 'zenity --info --title=Miracast 投屏 PIN' 2>/dev/null
    PIN_PID=""
    CUR_PIN=""
    log "关闭 PIN 弹窗"
}

# 弹出 PIN 弹窗（大号、置顶）
show_pin() {
    local pin="$1"
    # 先关旧弹窗
    close_pin
    CUR_PIN="$pin"
    log "弹出 PIN: $pin"
    wake  # 弹 PIN 时也亮屏

    # 用 zenity 弹一个醒目的 PIN 显示框（后台运行，记录 PID）
    # 注意：本机 zenity 不支持 --pango-markup / --no-wrap / --window-icon
    $RUNAS zenity --info \
        --title="Miracast 投屏 PIN" \
        --text="PIN: $pin\n\n请在投屏设备上输入此 PIN" \
        --width=520 --height=200 2>/dev/null &
    PIN_PID=$!
    log "PIN 弹窗 PID: $PIN_PID"
}

echo "[$(date +%H:%M:%S)] 开始监听 $LOG (PIN 弹窗)"

# 用 tail -F 持续跟踪日志
tail -n0 -F "$LOG" 2>/dev/null | while IFS= read -r line; do
    clean=$(printf '%s' "$line" | sed 's/\x1b\[[0-9;]*m//g')

    case "$clean" in
        # 新 PIN（PROV 或 GO NEG 事件里带 PIN）
        *"PIN:"*)
            pin=$(printf '%s' "$clean" | grep -oE '[0-9]{8}' | tail -1)
            if [ -n "$pin" ] && [ "$pin" != "$CUR_PIN" ]; then
                show_pin "$pin"
            fi
            ;;
        # 连接成功 → 关 PIN 弹窗
        *"SINK connected"*)
            log "投屏连接成功，关闭 PIN"
            close_pin
            # 保持常亮
            wake
            ;;
        # 断开 → 关 PIN（如果有残留），恢复熄屏
        *"SINK disconnected"*)
            close_pin
            $RUNAS xset +dpms 2>/dev/null
            log "投屏断开，恢复熄屏"
            ;;
        # FAIL → 关旧 PIN（连接失败）
        *"FAIL"*)
            log "连接失败，关闭 PIN 弹窗"
            close_pin
            ;;
    esac
done

#!/bin/bash
# miracast-service.sh — systemd 服务的执行体（前台阻塞，供 systemd 守护）
#
# 职责：
#   1. 清理旧现场
#   2. 起 wifid（7612，PIN 认证）
#   3. 起 sinkctl（FIFO 交互：set-friendly-name + run）
#   4. 起 PIN 弹窗守护（亮屏 + 弹 PIN + 常亮）
#   5. 前台 wait，任何关键进程退出即整体退出 → systemd 自动重启
#
# 本脚本由 systemd 调用，不要手动后台运行。

set -u

# 脚本所在目录（定位同目录脚本，避免硬编码个人路径）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==== 按需修改 ====
IFACE="wlx000e8e94aa6d"          # 投屏网卡（MT7612U，按实际接口名改）
FRIENDLY_NAME="tang-X5-Pro"      # 投屏显示名称（可改任意名字）
# ==== 以下一般不用改 ====
SINK_LOG="/tmp/sinkctl_7612.log"
WIFID_LOG="/tmp/wifid_7612.log"
PIN_POPUP="$SCRIPT_DIR/miracast-pin-popup.sh"
FIFO="/tmp/sink_7612.fifo"

log() { echo "[$(date +%H:%M:%S)] $*"; }

cleanup() {
    log "清理旧现场"
    pkill -x miracle-sinkctl 2>/dev/null
    pkill -x gst-launch-1.0 2>/dev/null
    pkill -x miracle-wifid 2>/dev/null
    pkill -f miracast-pin-popup.sh 2>/dev/null
    pkill -f miracast-screen-keepalive.sh 2>/dev/null
    # 只杀 miracle 的 supplicant（不杀 NM）
    for pid in $(pgrep -x wpa_supplicant); do
        args=$(tr '\0' ' ' < /proc/$pid/cmdline 2>/dev/null)
        case "$args" in *"/run/miracle/wifi"*) kill "$pid" 2>/dev/null;; esac
    done
    sleep 2
    # 完全重建 wifi 运行目录（清掉旧 socket / 配置 / 残留组）。
    # 稳定方案：Miracast 不持久化组，重连时靠 P2P_REJECT 让 Windows 回退。
    rm -rf /run/miracle/wifi
    mkdir -p /run/miracle/wifi
    # 清理旧日志文件（避免属主/权限残留导致 root 重定向失败）
    rm -f "$WIFID_LOG" "$SINK_LOG" /tmp/pinpopup.log /tmp/gst_soft.log /tmp/gst_hard.log
}

# systemd 停止信号处理
on_term() {
    log "收到终止信号，清理"
    pkill -x miracle-sinkctl 2>/dev/null
    pkill -x miracle-wifid 2>/dev/null
    pkill -f miracast-pin-popup.sh 2>/dev/null
    exit 0
}
trap on_term SIGTERM SIGINT

# ---- 主流程 ----
cleanup

log "确认网卡角色（7612 unmanaged）"
nmcli dev set "$IFACE" managed no 2>/dev/null
ip link set "$IFACE" up
sleep 1

log "起 wifid（PIN 认证）"
env miracle-wifid --log-level debug --config-methods "pbc" -i "$IFACE" \
    > "$WIFID_LOG" 2>&1 &
WIFID_PID=$!
sleep 4

# 检查 wifid 是否存活
if ! kill -0 "$WIFID_PID" 2>/dev/null; then
    log "wifid 启动失败"
    exit 1
fi

log "起 sinkctl"
IDX=$(cat /sys/class/net/$IFACE/ifindex)
rm -f "$FIFO"; mkfifo "$FIFO"
script -q -f -c "miracle-sinkctl" "$SINK_LOG" < "$FIFO" >/dev/null 2>&1 &
# 关键：保持 FIFO 写入端打开（否则 script 读到 EOF 会退出）
setsid sleep 86400 > "$FIFO" &
FIFO_KEEPER=$!
sleep 3
# 通过 FIFO 下发命令
{ echo "list"; sleep 1; echo "set-friendly-name $IDX $FRIENDLY_NAME"; sleep 1; echo "run $IDX"; } > "$FIFO" &
sleep 2
wpa_cli -p /run/miracle/wifi -i "$IFACE" set device_name "$FRIENDLY_NAME" 2>/dev/null

log "起 PIN 弹窗守护"
"$PIN_POPUP" "$SINK_LOG" > /tmp/pinpopup.log 2>&1 &
PIN_PID=$!

log "✅ sink 服务已就绪（wifid=$WIFID_PID, pin=$PIN_PID）"

# 记录初始 ifindex 和 supplicant PID。
# 关键（2026-12-16 确认的崩溃路径）：断开投屏→P2P 组拆除→mt76x2u 的
# supplicant 崩溃(HUP)→wifid 自动重启 supplicant，但：
#   - 有时 ifindex 变化（90→111）
#   - 有时 ifindex 不变，只是 supplicant PID 变化
# 两种情况 wifid 都【不会】重发 P2P_FIND、sinkctl 也【不会】重新 run，
# 导致 sink 停止广播 → 下次连不上。检测到任一变化就整体重启走完整流程。
INIT_IDX=$(cat /sys/class/net/$IFACE/ifindex 2>/dev/null)
# 等 supplicant 起来后记录其 PID（最多等 10s，每 0.5s 试一次）
INIT_WPAS_PID=""
for i in $(seq 1 20); do
    INIT_WPAS_PID=$(pgrep -f "wpa_supplicant.*-i $IFACE" | head -1)
    [ -n "$INIT_WPAS_PID" ] && break
    sleep 0.5
done
log "初始状态: ifindex=$INIT_IDX supplicant_pid=${INIT_WPAS_PID:-无}"

# ---- 前台守护循环：检测进程存活 + ifindex/supplicant PID 变化 ----
while true; do
    sleep 5
    # wifid 挂了 → 整体退出，systemd 重启
    if ! kill -0 "$WIFID_PID" 2>/dev/null; then
        log "wifid 退出，触发重启"
        exit 1
    fi
    # sinkctl 挂了 → 整体退出，systemd 重启
    if ! pgrep -x miracle-sinkctl >/dev/null 2>&1; then
        log "sinkctl 退出，触发重启"
        exit 1
    fi
    # supplicant PID 变化（崩溃重启）→ P2P_FIND/run 未恢复 → 整体重启
    CUR_WPAS_PID=$(pgrep -f "wpa_supplicant.*-i $IFACE" | head -1)
    if [ -n "$INIT_WPAS_PID" ]; then
        if [ -z "$CUR_WPAS_PID" ]; then
            log "supplicant 消失（grace period 或崩溃），触发整体重启自愈"
            exit 1
        elif [ "$CUR_WPAS_PID" != "$INIT_WPAS_PID" ]; then
            log "supplicant PID 变化 ($INIT_WPAS_PID → $CUR_WPAS_PID)，触发整体重启自愈"
            exit 1
        fi
    fi
    # ifindex 变化 → link 重建 → 整体重启
    CUR_IDX=$(cat /sys/class/net/$IFACE/ifindex 2>/dev/null)
    if [ -n "$CUR_IDX" ] && [ -n "$INIT_IDX" ] && [ "$CUR_IDX" != "$INIT_IDX" ]; then
        log "ifindex 变化 ($INIT_IDX → $CUR_IDX)，触发整体重启自愈"
        exit 1
    fi
done

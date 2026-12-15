#!/bin/bash
# miracast-start.sh — Miracast sink 一键启动（7612 网卡 + PIN 自动弹窗 + 屏幕常亮）
#
# 用法：sudo ./miracast-start.sh
# 前提：Intel(wlp1s0) 已由 NM 管理上网，7612(wlx000e8e94aa6d) 已摘出(unmanaged)
#
# 功能：
#   1. 7612 做 P2P sink（5G，PIN 认证）
#   2. Intel 只上网（不受影响）
#   3. 投屏设备请求连接时，Linux 桌面自动弹窗显示 PIN + 亮屏
#   4. 连接成功后 PIN 弹窗自动消失，屏幕保持常亮；断开后恢复熄屏

set -e

# 脚本所在目录（定位同目录脚本，避免硬编码个人路径）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==== 按需修改 ====
IFACE="wlx000e8e94aa6d"          # 7612 网卡（按实际接口名改）
FRIENDLY_NAME="tang-X5-Pro"      # 投屏显示名称（可改任意名字）
# ==== 以下一般不用改 ====
SINK_LOG="/tmp/sinkctl_7612.log"
PIN_POPUP="$SCRIPT_DIR/miracast-pin-popup.sh"

echo "=== [1/5] 清理旧现场 ==="
sudo pkill -x miracle-sinkctl 2>/dev/null || true
sudo pkill -x gst-launch-1.0 2>/dev/null || true
sudo pkill -x miracle-wifid 2>/dev/null || true
sudo pkill -f miracast-pin-popup.sh 2>/dev/null || true
sudo pkill -f miracast-screen-keepalive.sh 2>/dev/null || true
sleep 1
# 只杀 miracle 的 supplicant（不杀 NM）
for pid in $(pgrep -x wpa_supplicant); do
  args=$(tr '\0' ' ' < /proc/$pid/cmdline 2>/dev/null)
  case "$args" in *"/run/miracle/wifi"*) sudo kill "$pid" 2>/dev/null;; esac
done
sleep 2

echo "=== [2/5] 确认网卡角色 ==="
# 7612 必须 unmanaged
sudo nmcli dev set "$IFACE" managed no 2>/dev/null || true
sudo ip link set "$IFACE" up

echo "=== [3/5] 起 wifid（PIN 认证）==="
sudo rm -rf /run/miracle/wifi; sudo mkdir -p /run/miracle/wifi
sudo nohup env \
  miracle-wifid --log-level debug --config-methods "display pin" -i "$IFACE" \
  > /tmp/wifid_7612.log 2>&1 &
sleep 4

echo "=== [4/5] 起 sinkctl ==="
IDX=$(cat /sys/class/net/$IFACE/ifindex)
FIFO=/tmp/sink_7612.fifo; rm -f "$FIFO"; mkfifo "$FIFO"
sudo script -q -f -c "miracle-sinkctl" "$SINK_LOG" < "$FIFO" >/dev/null 2>&1 &
setsid sleep 86400 > "$FIFO" &
sleep 3
{ echo "list"; sleep 1; echo "set-friendly-name $IDX $FRIENDLY_NAME"; sleep 1; echo "run $IDX"; } > "$FIFO"
sleep 2
sudo /sbin/wpa_cli -p /run/miracle/wifi -i "$IFACE" set device_name "$FRIENDLY_NAME" 2>/dev/null || true

echo "=== [5/5] 起 PIN 弹窗监听（含亮屏/常亮）==="
sudo nohup "$PIN_POPUP" "$SINK_LOG" > /tmp/pinpopup.log 2>&1 &

echo
echo "✅ Miracast sink 已启动！"
echo "   - 网卡: $IFACE (7612), 显示名: $FRIENDLY_NAME"
echo "   - 信道: 5G (自动协商)"
echo "   - 认证: PIN (投屏设备请求连接时，本机屏幕自动弹 PIN + 亮屏)"
echo "   - 连接后: PIN 自动消失，屏幕常亮；断开后恢复熄屏"
echo
echo "   在投屏设备上 Win+K → 连接 '$FRIENDLY_NAME'，看本机屏幕的 PIN 弹窗输入即可。"
echo "   如需退出：sudo pkill -x miracle-sinkctl; sudo pkill -x miracle-wifid"

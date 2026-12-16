#!/bin/bash
# miracast-pin-popup.sh
# 监听 miracle-sinkctl 的 PIN 事件，在 Linux 桌面自动弹出 PIN + 亮屏，连上后自动关闭。
#
# 用法：sudo miracast-pin-popup.sh [sinkctl日志路径]
# 依赖：zenity, xset, notify-send(可选)

set -u

LOG="${1:-/tmp/sinkctl_7612.log}"

# ==== 桌面用户与显示环境（自动推断，一般不用改）====
# systemd 以 root 运行时 SUDO_USER/USER 都是 root，不能直接用。
# 从 gdm 的 Xauthority 文件所有者推断真正的桌面用户（最可靠）。
DISPLAY_USER="${DISPLAY_USER:-}"
if [ -z "$DISPLAY_USER" ]; then
    for xauth in /run/user/*/gdm/Xauthority; do
        [ -f "$xauth" ] || continue
        owner=$(stat -c '%U' "$xauth" 2>/dev/null)
        if [ -n "$owner" ] && [ "$owner" != "root" ]; then
            DISPLAY_USER="$owner"
            XAUTHORITY="$xauth"
            break
        fi
    done
fi
DISPLAY_USER="${DISPLAY_USER:-$SUDO_USER}"    # 兜底：sudo 调用者
DISPLAY_USER="${DISPLAY_USER:-$USER}"         # 兜底：当前用户
DISPLAY_NUM="${DISPLAY_NUM:-:0}"
XAUTHORITY="${XAUTHORITY:-/run/user/1000/gdm/Xauthority}"
# 桌面用户的 uid 与 session bus（GNOME 设置必须通过它生效）
DESKTOP_UID=$(id -u "$DISPLAY_USER" 2>/dev/null || echo 1000)
DBUS_SESSION="unix:path=/run/user/$DESKTOP_UID/bus"

export DISPLAY="$DISPLAY_NUM"
export XAUTHORITY="$XAUTHORITY"
RUNAS="sudo -u $DISPLAY_USER env DISPLAY=$DISPLAY_NUM XAUTHORITY=$XAUTHORITY DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION"

# 保存 GNOME 原始熄屏设置（只保存一次），断开时恢复
SAVED_STATE="/tmp/miracast-gnome-idle.saved"

# 当前显示的 PIN 弹窗 PID
PIN_PID=""
# 当前显示的 PIN
CUR_PIN=""

log() { echo "[$(date +%H:%M:%S)] $*"; }

# 亮屏 + 投屏期间长亮
# 关键：xset -dpms 只关 X server 层；GNOME 自己的 idle-delay(默认600s)
# 和 idle-dim 会照常熄屏/变暗，必须用 gsettings 临时禁用。
wake() {
    $RUNAS xset dpms force on 2>/dev/null
    $RUNAS xset -dpms 2>/dev/null
    $RUNAS xset s off 2>/dev/null

    # 首次调用保存原值
    if [ ! -f "$SAVED_STATE" ]; then
        old_delay=$($RUNAS gsettings get org.gnome.desktop.session idle-delay 2>/dev/null)
        old_dim=$($RUNAS gsettings get org.gnome.settings-daemon.plugins.power idle-dim 2>/dev/null)
        printf 'idle-delay=%s\nidle-dim=%s\n' "$old_delay" "$old_dim" > "$SAVED_STATE" 2>/dev/null
        log "保存 GNOME 熄屏设置: $old_delay / $old_dim"
    fi

    # 禁用 GNOME 自动熄屏/变暗（投屏期间长亮）
    $RUNAS gsettings set org.gnome.desktop.session idle-delay 0 2>/dev/null
    $RUNAS gsettings set org.gnome.settings-daemon.plugins.power idle-dim false 2>/dev/null
}

# 恢复 GNOME 熄屏设置（断开时）
restore_idle() {
    if [ -f "$SAVED_STATE" ]; then
        old_delay=$(grep '^idle-delay=' "$SAVED_STATE" | cut -d= -f2-)
        old_dim=$(grep '^idle-dim=' "$SAVED_STATE" | cut -d= -f2-)
        [ -n "$old_delay" ] && $RUNAS gsettings set org.gnome.desktop.session idle-delay "$old_delay" 2>/dev/null
        [ -n "$old_dim" ] && $RUNAS gsettings set org.gnome.settings-daemon.plugins.power idle-dim "$old_dim" 2>/dev/null
        rm -f "$SAVED_STATE"
        log "恢复 GNOME 熄屏设置: $old_delay / $old_dim"
    fi
    $RUNAS xset +dpms 2>/dev/null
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

# 清理 sink 侧 P2P 持久化组记录
# 关键：MiracleCast 不持久化组，但 wpa_supplicant 会在每次成功连接后自动
# 生成 P2P-PERSISTENT 组。残留的旧组会让源端下次发 invitation 走捷径，
# 导致 WPS PIN 校验失败（表现为"必须删掉 Windows 设备记录才能连"）。
# 断开/失败时清掉，保证下次是干净配对。
clear_p2p_group() {
    local conf iface nets n cleaned=""
    for conf in /run/miracle/wifi/*.conf; do
        [ -f "$conf" ] || continue
        iface=$(basename "$conf" | sed -E 's/-[0-9]+\.conf$//')
        nets=$(/sbin/wpa_cli -p /run/miracle/wifi -i "$iface" list_networks 2>/dev/null \
               | awk '/P2P-PERSISTENT/{print $1}')
        for n in $nets; do
            /sbin/wpa_cli -p /run/miracle/wifi -i "$iface" remove_network "$n" >/dev/null 2>&1
            cleaned="$cleaned $n"
        done
    done
    if [ -n "$cleaned" ]; then
        log "已清理 sink 侧 P2P 持久化组:$cleaned"
    fi
}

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
        # 断开 → 关 PIN（如果有残留），恢复熄屏，清理旧组
        *"SINK disconnected"*)
            close_pin
            restore_idle
            log "投屏断开，恢复熄屏"
            clear_p2p_group
            ;;
        # FAIL → 关旧 PIN（连接失败），清理可能残留的旧组
        *"FAIL"*)
            log "连接失败，关闭 PIN 弹窗"
            close_pin
            clear_p2p_group
            ;;
    esac
done

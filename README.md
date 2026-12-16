# Miracast Linux Sink

让 Windows 笔记本 / 安卓手机通过 **Win+K / 无线投屏** 把画面投到 Linux 机器上，Linux 机器作为 **Miracast 接收端（sink）**，在 5 GHz Wi-Fi Direct 链路上渲染画面 + 音频。

> 本项目基于 [MiracleCast](https://github.com/albfan/miraclecast)（补丁版），解决了其长期存在的 Windows→Linux 投屏无法出画面、RTP 端口、GO 角色、invitation 死循环等问题，并补齐了 **PBC 免 PIN 连接 + 屏幕常亮 + systemd 自启动/守护 + 崩溃自愈** 的完整生产化能力。

---

## 特性

- ✅ Windows **Win+K** / 安卓「无线投屏」直连，画面 + 音频渲染
- ✅ **5 GHz P2P**（ch36 / 80 MHz），比 2.4G 延迟明显更低
- ✅ **PBC 免 PIN 连接**：Win+K 直接连上，无需输入 PIN
- ✅ 投屏期间屏幕常亮，断开后自动恢复熄屏
- ✅ **systemd 自启动 + 守护 + 崩溃自愈**：supplicant 崩溃后 5 秒内自动恢复广播
- ✅ 上网卡与投屏卡**完全独立**，互不影响

---

## 硬件要求

| 角色 | 说明 |
|---|---|
| 投屏网卡 | 支持 P2P（Wi-Fi Direct）的网卡，推荐 **MT7612U**（实测 5G P2P 稳定）|
| 上网网卡 | 独立的另一张网卡，由 NetworkManager 管理（保持上网）|

> 关键：投屏卡和上网卡必须是**两张物理独立的网卡**。投屏卡会被从 NetworkManager 摘出、交给 MiracleCast 专职跑 P2P。

---

## 编译安装

### 1. 依赖

```bash
sudo apt update
sudo apt install -y \
  build-essential meson ninja-build git \
  libglib2.0-dev libudev-dev libsystemd-dev \
  libreadline-dev libgstreamer1.0-dev \
  gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
  gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly \
  gstreamer1.0-tools zenity x11-xserver-utils \
  wpa_supplicant
```

### 2. 克隆并打补丁

```bash
git clone https://github.com/MoraGG/miracast-linux-sink.git
cd miracast-linux-sink
git clone https://github.com/albfan/miraclecast.git miraclecast-src
cd miraclecast-src
# 打上本项目提供的兼容补丁（wpa2.10 兼容 + 双网卡共存 + invitation 修复）
patch -p1 < ../patches/wpa210-compat+coexist.patch
```

### 3. 编译

```bash
cd miraclecast-src
meson setup build
ninja -C build
sudo ninja -C build install
```

---

## 配置

### 1. 修改脚本里的网卡名和显示名

编辑 `miracast-service.sh`（或 `miracast-start.sh`），改这两行：

```bash
IFACE="wlx000e8e94aa6d"     # 你的投屏网卡接口名
FRIENDLY_NAME="tang-X5-Pro" # 投屏时显示的名称
```

查询你的网卡接口名：`ip link` 或 `nmcli dev`。

### 2. 配置桌面环境（用于投屏时长亮）

`miracast-pin-popup.sh` 会在投屏时通过 `gsettings` 禁止 GNOME 自动熄屏（无需输 PIN，PBC 模式）。
脚本会自动从 `gdm/Xauthority` 推断桌面用户。如需手动指定，编辑脚本和 `miracast-sink.service`：

- `DISPLAY=:0`：你的 X11 显示号（`echo $DISPLAY` 查看）
- `XAUTHORITY=/run/user/1000/gdm/Xauthority`：你的 X 授权文件（`echo $XAUTHORITY` 查看）
- `DISPLAY_USER`：桌面用户名（脚本会从 `$SUDO_USER` 自动推断）

### 3. 安装 systemd 服务

```bash
# 把 service 文件里的 /path/to 改成实际路径
sudo cp miracast-sink.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now miracast-sink
```

---

## 使用

```bash
# 查看状态
systemctl status miracast-sink

# 投屏：投屏设备上 Win+K（或无线投屏）→ 选择 FRIENDLY_NAME
# 1. 直接连接（PBC 免 PIN，无需输入任何验证码）
# 2. 连接成功后屏幕自动常亮
# 3. 断开后自动恢复熄屏
```

### 手动启动（不用 systemd 时）

```bash
sudo ./miracast-start.sh
```

---

## 关键排障（踩坑记录）

### 为什么之前画面出不来？（4 个致命 bug，已修复）

1. **sink 抢 GO 导致 7236 死锁**：必须让 Windows 当 GO（`p2p_go_intent=0`），sink 当 client 去 connect Windows 的 7236。
2. **RTP 端口误用 7236**：RTP 必须用独立端口（`rtsp_port + 1`），否则 Windows 在能力交换后放弃。
3. **缺 `wfd_connector_type` 字段**：需补 `07`。
4. **缺 `wfd_idr_request_capability` 字段**：需补 `1`。

### invitation 与重连

Windows 记住旧 P2P 组后，重连会发 `P2P-INVITATION` 想恢复旧组；sink 不持久化组，无法接受（`unknown-network`）。补丁在收到 invitation 时发 `P2P_REJECT` 明确拒绝，让 Windows 回退到正常 GO 协商。**注意：不要在 invitation 回调里主动发起 PBC connect——这会让 mt76x2u 的 wpa_supplicant 崩溃（HUP）。**

### 关于 PBC 免 PIN

本项目默认用 PBC（`config_methods=pbc`）实现免 PIN 连接。此前"PBC 不稳定"的说法源于在 invitation 回调里同步主动调用 pbc（会崩），而**自然协商走 PBC 完全稳定**。首次连接可稳定免 PIN。

### supplicant 崩溃自愈

mt76x2u 在断开投屏拆除 P2P 组时，wpa_supplicant 可能崩溃（HUP）。守护循环监测 supplicant PID，一旦变化就在 5 秒内整体重启服务，重新发起 P2P 广播，避免 sink"假在线"。

### 维护提醒

- `ninja install` 会覆盖 `/usr/bin/miracle-gst`，若改了 `rtpjitterbuffer latency`（默认已从 100 优化到 20），需同步改源码模板 `miraclecast-src/res/miracle-gst`。

---

## 目录结构

```
miracast-linux-sink/
├── README.md                 # 本文档
├── miracast-start.sh         # 手动一键启动（备用）
├── miracast-service.sh       # systemd 执行体（前台阻塞 + 守护循环）
├── miracast-pin-popup.sh     # 投屏亮屏/常亮 + 断开恢复（历史名，保留兼容）
├── miracast-sink.service     # systemd 服务单元
└── patches/
    └── wpa210-compat+coexist.patch   # MiracleCast 兼容补丁
```

---

## 已知限制

- **延迟**：Miracast 端到端仍有 H.264 采集+编码延迟（在 Windows 端）。5G 已到协议较优水平，但无法做到 <100ms。
- **重连**：Windows 记住旧 P2P 配对后，偶尔会卡在 invitation 阶段。若重连失败，在 Windows 设置里删除一次 `FRIENDLY_NAME` 设备记录再连即可。这是 Windows Miracast 配对缓存与 Linux wpa_supplicant P2P 的平台兼容差异，非本项目 bug（Android 端如 CastKu 因有框架级 `CONNECTION_REQUEST_ACCEPT` API 可做到免删记录重连，Linux wpa_supplicant 无等价机制）。
- **若需极低延迟**（游戏/鼠标完全跟手）：Miracast 协议到极限，需换 **Sunshine + Moonlight**（局域网串流，非 P2P，延迟 10-20ms）。

---

## License

本项目脚本与补丁采用 MIT License。MiracleCast 上游遵循其原始许可（LGPL v2.1+）。

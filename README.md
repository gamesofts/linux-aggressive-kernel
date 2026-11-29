# Linux Aggressive Kernel

[![Build Linux Aggressive Kernel](https://github.com/gamesofts/linux-aggressive-kernel/actions/workflows/build-aggressive-kernel.yml/badge.svg)](https://github.com/gamesofts/linux-aggressive-kernel/actions/workflows/build-aggressive-kernel.yml)

**Linux Aggressive Kernel** 是一个专为 **高延迟、丢包、跨境线路云服务器（VPS）** 打造的实验性 Linux 内核。

它基于最新官方稳定版 Linux（kernel.org 签名校验）与原版 **BBRv1** 深度调优，目标很单纯：**在晚高峰丢包严重、跨国延迟动辄 200ms 的链路下，依然把可用带宽稳稳跑出来，同时避免断流和卡死。**

- **开箱即用**：一键脚本自动安装内核、配置最优网络参数并保留原系统内核作为兜底。
- **全主流平台支持**：支持 `amd64 (x86_64)` 与 `arm64 (aarch64)`，提供 **DEB**（Debian / Ubuntu）与 **RPM**（CentOS / Rocky / AlmaLinux / Fedora / openSUSE）安装包。
- **现代构建**：基于 **Clang + ThinLTO** 编译，精简云主机用不到的桌面外设驱动，内置常见中转/代理所需的数据面加速能力。

---

## 为什么需要这个内核？

如果你用过海外 VPS（例如美西、欧洲或绕路亚太节点），大概率遇到过这种情况：**白天测速能跑满，一到晚高峰延迟飙到 200ms、丢包率涨到 5%～20%，单线程下载或看视频速度直接跌到个位数。**

不同拥塞控制算法在这种场景下的表现差异很大：

- **传统 CUBIC（大多数系统默认）**：把“丢包”直接等同于“网络塞车”，只要出现少量随机丢包就大幅砍半速度，高延迟丢包环境下几乎跑不动。
- **原版 BBRv1**：比 CUBIC 强得多，但在 5%～20% 丢包下仍会明显掉速；而且每 10 秒会把窗口硬砍到 4 个包去测延迟，容易引发周期性掉速甚至超时卡顿。
- **BBRv3（如 XanMod 内核默认）**：更强调低排队延迟与对共享链路的公平礼让，内置 **2% 丢包退避门槛**——一旦跨境链路丢包超过 2%，吞吐反而掉得比原版 BBRv1 还快。
- **Linux Aggressive Kernel（本项目）**：面向“**吞吐优先、抗丢包、不断流**”场景，在原版 BBRv1 基础上引入丢包自动补偿、更果断的带宽探测与更平滑的延迟探测，最大限度榨出跨境链路的可用带宽。

---

## 实测数据对比（200ms 延迟 · 100 Mbps 带宽）

为了直观对比效果，我们在同一套隔离实验环境（QEMU + 三节点 `netns` + `tc tbf/netem` + `iperf3`）下，对比了**原版 Linux BBRv1**、两大流行魔改内核（**XanMod BBRv3** 与 **BBRplus**）以及 **Linux Aggressive Kernel** 在 **200ms 往返延迟、100 Mbps 带宽**链路下不同随机丢包率的单线程实测表现：

| 丢包率 | 原版 Linux BBRv1 (`6.7.9`) | XanMod 魔改内核 (`7.3.6` BBRv3) | BBRplus 魔改内核 (`6.7.9`) | **Linux Aggressive Kernel (`7.3.6`)** | 相比原版 BBRv1 |
| :---: | :---: | :---: | :---: | :---: | :---: |
| **0%** | 82.42 Mbps | 69.25 Mbps | 82.34 Mbps | **84.75 Mbps** | 持平略优（排队延迟更低） |
| **2%** | 57.68 Mbps | 24.09 Mbps | 72.70 Mbps | **81.62 Mbps** | **1.4x** |
| **5%** | 36.48 Mbps | 11.34 Mbps | 59.13 Mbps | **79.74 Mbps** | **2.2x** |
| **10%** | 45.43 Mbps | 3.17 Mbps | 43.61 Mbps | **78.47 Mbps** | **1.7x** |
| **15%** | 15.13 Mbps | 1.93 Mbps | 26.76 Mbps | **72.95 Mbps** | **4.8x** |
| **20%** | 3.86 Mbps | 1.10 Mbps | 10.74 Mbps | **71.45 Mbps** | **18.5x** |

<details>
<summary>查看完整实测延迟、重传数据与复现条件</summary>

#### 平均 RTT 与重传包数参考（同一组实测）

| 丢包率 | 原版 BBRv1（RTT / 重传） | XanMod BBRv3（RTT / 重传） | BBRplus（RTT / 重传） | Linux Aggressive Kernel（RTT / 重传） |
| :---: | :---: | :---: | :---: | :---: |
| **0%** | 493 ms / 0 | 249 ms / 0 | 469 ms / 0 | 331 ms / 0 |
| **2%** | 217 ms / 1,491 | 205 ms / 650 | 395 ms / 1,830 | 321 ms / 2,075 |
| **5%** | 205 ms / 2,783 | 204 ms / 767 | 286 ms / 4,307 | 307 ms / 5,423 |
| **10%** | 218 ms / 6,697 | 203 ms / 443 | 209 ms / 6,419 | 280 ms / 11,468 |
| **15%** | 205 ms / 3,674 | 204 ms / 421 | 206 ms / 6,387 | 268 ms / 16,661 |
| **20%** | 205 ms / 1,341 | 203 ms / 393 | 206 ms / 3,531 | 230 ms / 24,288 |

#### 测试环境与方法

- **拓扑与链路**：`client <-> router <-> server` 独立三网络命名空间；路由器前向限速 `tbf rate 100mbit burst 128kb` 串联 `netem delay 100ms loss random X% limit 4200`（约 2.0 BDP 缓冲），反向延迟 `100ms`，合计基础 RTT 为 **200ms**。
- **流量与统计**：`iperf3 -P 1 -t 15`（单线程 TCP，包含冷启动阶段），每档独立运行 3 次取中位数（`Linux Aggressive Kernel` 在 10% 档位因 1 次 JSON 输出异常取其余 2 次均值）。
- **统一系统参数**：四个内核使用完全相同的 `fq` 队列与 sysctl 参数（64 MB 收发缓冲上限、`tcp_notsent_lowat=131072`、`tcp_slow_start_after_idle=0`、`tcp_ecn=0`、`tcp_no_metrics_save=1`）。
- **自行复现**：仓库内置了自动化测试脚本 [`tests/bench-netem.sh`](tests/bench-netem.sh)，可在安装目标内核的 Linux 主机上以 root 身份直接运行复现。

</details>

### 如何客观看待这组数据？

- **0% 无丢包（优质链路）**：原版 BBRv1、BBRplus 与本项目都能跑满带宽；本项目因为改进了排队排空和 `PROBE_RTT`，在保持更高吞吐的同时，排队延迟（331ms）还低于原版 BBRv1（493ms）和 BBRplus（469ms）。
- **2%～5% 丢包（日常跨境波动）**：XanMod（BBRv3）一旦撞上 2% 丢包门槛就会主动降速以维持极低延迟（~204ms）；本项目仍能维持在 **80 Mbps 左右**。
- **10%～20% 丢包（晚高峰恶劣线路）**：其余方案都会明显跌落，到 20% 丢包时原版 BBRv1 仅剩 3.86 Mbps、XanMod BBRv3 仅剩 1.10 Mbps，而本项目依然保持 **71.45 Mbps**。
- **代价与取舍**：更高的抗丢包吞吐是以**更多重传发包**和**适度更高的排队延迟**换来的。如果你的线路几乎不丢包、且更看重低抖动或对同链路其他流量的礼让，原版 BBR 或 XanMod（BBRv3）会更温和；如果你主要用来拯救高延迟、晚高峰丢包的跨境单线程速度，本项目会非常合适。

---

## 核心优化

1. **丢包自动补偿**
   借鉴 [Pixie](https://github.com/marywangran/pixie) 思路，根据近期真实丢包率自动提高发包速率（巡航最高 `1.50x`，探测最高 `1.75x`），把跨境链路路上随机丢掉的包直接补回来，避免晚高峰越丢包越慢。
2. **更快起速、更稳不掉速**
   - **更积极的带宽探测**：将探测倍率提升至 `1.50x`，带宽仍在爬升时持续探测，新建连接与长连接复用都能更快拉满速度。
   - **平滑延迟探测**：借鉴 BBRv2/v3，把原版 BBRv1 定期测最低延迟（`PROBE_RTT`）时硬砍到 4 个包的窗口调整为**保留 50% 带宽**（周期也从 10 秒放宽至 15 秒），消除每隔 10 秒掉一次速的周期性卡顿。
3. **调大 `fq` 队列上限**
   Linux 原生 `sch_fq` 默认单流只允许缓存 100 个包，在高延迟大带宽、WireGuard 或隧道转发下容易在本机队列先丢包限速。本内核默认将其提高到 `limit=32768`、`flow_plimit=2000`、`buckets=4096`，开箱即可跑满高 BDP 链路。
4. **云 VPS 数据面加速**
   采用 **Clang + ThinLTO** 编译优化网络收发热路径，精简云主机用不到的桌面外设驱动，内置 `nftables` Flowtable 快速转发、TPROXY 透明代理、策略路由与模块化 kTLS / WireGuard。

> 完整算法细节与实现原理见 [`docs/BBR-DESIGN.md`](docs/BBR-DESIGN.md)。

---

## 快速安装

### 方式一：直连 GitHub 安装（海外 VPS 推荐）

以 `root` 身份执行：

```bash
curl -fsSLO https://raw.githubusercontent.com/gamesofts/linux-aggressive-kernel/main/kernel.sh
bash kernel.sh
reboot
```

### 方式二：通过加速代理安装（无法直连 GitHub 时）

仓库提供了独立的代理版安装脚本 [`kernel-jsdelivr.sh`](kernel-jsdelivr.sh)（默认通过 `https://gh-proxy.org` 拉取 Release 附件，也可通过 `GITHUB_PROXY` 指定自己的 HTTPS 代理）：

```bash
curl -fsSLO https://cdn.jsdelivr.net/gh/gamesofts/linux-aggressive-kernel@main/kernel-jsdelivr.sh
bash kernel-jsdelivr.sh
reboot
```

如需自定义代理地址：

```bash
GITHUB_PROXY=https://your-proxy.example bash kernel-jsdelivr.sh
```

### 重启后验证是否生效

```bash
uname -r
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
```

看到内核版本带有 `-aggressive` 后缀，且拥塞控制为 `bbr`、默认队列为 `fq`，即表示安装成功。

---

## 适合谁用？有什么注意事项？

### 适合场景

- 中国大陆与海外之间的长距离、高延迟（150ms～300ms）跨境 VPS
- 晚高峰存在明显随机丢包或线路波动的云服务器
- 移动网络、无线网络、卫星链路等高丢包长链路
- NAT 转发、WireGuard / TLS 加密代理及高并发中转节点

### 注意事项

> [!WARNING]
> 本项目是**实验性内核**。相比标准 BBR 或 BBRv3，它在丢包场景下会更主动地探测与补发，重传流量更高、对同链路其他流量的抢占性更强。
> 建议先在可随时回滚的测试机或带 VNC 救援控制台的 VPS 上使用，并确保系统中保留一个可启动的发行版原生内核。

---

## 附录：默认配置详情

<details>
<summary>安装器写入的默认网络参数（/etc/sysctl.d/99-sysctl.conf）</summary>

```ini
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_notsent_lowat = 131072
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 1048576 67108864
net.ipv4.tcp_wmem = 4096 1048576 67108864
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 10
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_ecn = 0
```

</details>

<details>
<summary>云 VPS 精简驱动说明</summary>

针对云 VPS 场景，本内核在官方 `defconfig` 基础上保留了主流虚拟化（KVM / VirtIO / NVMe / ENA / GVE / Hyper-V / Xen）与网络能力，同时精简了云主机无用的桌面外设子系统：

- 禁用 Intel i915/Xe、AMD Radeon/AMDGPU、Nouveau 等显卡驱动。
- 禁用音频与多媒体子系统。
- 禁用蓝牙、Wi-Fi、NFC、CAN、IEEE 802.15.4、业余无线电等无线及专用通信子系统。
- 禁用 FireWire、PCMCIA、并口、Thunderbolt、USB Gadget、游戏控制器、红外遥控等外设支持。
- 将 Realtek PHY、tg3、e100、r8169 等依赖固件的有线网卡驱动改为模块，减少安装时的无关固件缺失告警。

</details>

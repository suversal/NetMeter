# NetMeter

<p align="center">
  <strong>macOS 原生全能网络工具箱 · 实时频谱监控 · 三口径流量对账 · AI 防泄露护航 · IP/VPS 体检 · 7 层排障中心</strong>
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/macOS-14.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" />
  <img alt="Language" src="https://img.shields.io/badge/Swift-5-F05138?style=flat-square&logo=swift&logoColor=white" />
  <img alt="Dependencies" src="https://img.shields.io/badge/Dependencies-Zero%203rd%20Party-34C759?style=flat-square" />
  <img alt="Storage" src="https://img.shields.io/badge/Storage-SQLite3%20WAL-5E5CE6?style=flat-square" />
</p>

**NetMeter** 是一款完全基于 macOS 原生技术栈（SwiftUI + Swift Charts + AppKit + SQLite3）打造的**全能网络监控与诊断工具箱**。**零第三方依赖**，无需安装完整 Xcode，仅凭 macOS Command Line Tools 即可一键编译打包。

它把 **iStat Menus 级实时频谱监控**、**宽带公网/局域网三口径对账**、**AI 账号防封护航**、**双出口 IP 纯净度与 VPS 直连验机**、**DNS/代理控制中心** 以及 **7 层网络协议栈排障工具箱** 整合进一个轻量原生应用之中。

---

## 界面预览

### 菜单栏微缩频谱与实时监控弹窗
> 60 秒居中镜像频谱 / 平滑曲线一键切换；绕过 Clash TUN 直采真实宽带双栈公网 IP 与代理出口；网关实时 `PING` 波动条与活跃进程速率排行。

<p align="center">
  <img src="docs/screenshots/popover.png" width="360" alt="菜单栏弹窗预览" />
</p>

### 12 模块全功能主面板
<table>
  <tr>
    <td width="50%" align="center">
      <strong>概览 · 实时趋势与三口径流量对账</strong><br />
      <img src="docs/screenshots/overview.png" alt="概览页面" />
    </td>
    <td width="50%" align="center">
      <strong>AI 护航 · 进程外联链路与防泄露审计</strong><br />
      <img src="docs/screenshots/ai-guard.png" alt="AI 护航页面" />
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <strong>IP 体检 · 双出口画像与 VPS 买前直连验机</strong><br />
      <img src="docs/screenshots/ip-audit.png" alt="IP 体检页面" />
    </td>
    <td width="50%" align="center">
      <strong>网络控制 · DNS 测速切换与系统代理总控</strong><br />
      <img src="docs/screenshots/network-control.png" alt="网络控制页面" />
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <strong>工具箱 · 7 层协议栈排障医生与 9 大网络工具</strong><br />
      <img src="docs/screenshots/toolbox.png" alt="工具箱页面" />
    </td>
    <td width="50%" align="center">
      <strong>历史 · 日/月趋势与 7×24 时段分布热力图</strong><br />
      <img src="docs/screenshots/history.png" alt="历史趋势页面" />
    </td>
  </tr>
</table>

---

## 核心功能详解

### 1. 菜单栏实时监控 & 双页签 Popover
- **四种状态栏样式**：支持「微缩镜像频谱 + 双行速率」、双行实时速率、仅公网上传速率、纯图标，支持全局切换 `KB/s · MB/s` 与 `Kbps · Mbps` 带宽单位，超过上传阈值自动变红告警。
- **居中镜像频谱 & 平滑面积曲线**：支持 `1m`（每秒滚动）、`5m`（5 秒整桶步进）、`10m`（10 秒整桶步进）及 `1h / 7h / 1 天 / 7 天 / 14 天 / 30 天` 多周期切换；鼠标悬停支持准星与防裁切浮动数据气泡。
- **两套高对比主题**：内置「经典橙蓝」与「iStat 霓虹粉蓝（`#FF4F9A` / `#2E8BFF`）」，全界面与菜单栏微缩频谱实时联动。
- **双路出口对照**：通过 `IP_BOUND_IF` 原生绑定物理网卡，绕过 Clash / Surge TUN 虚拟网卡直接探测真实宽带公网 IP，并与当前代理出口 IP 同屏对照（支持一键复制与小眼睛打码）。

### 2. 严谨的三口径流量核算与代理穿透归因
当宽带运营商提示「上行流量异常偏高」或需要核对家庭/办公账单时，NetMeter 严格拆账：
- **公网流量（WAN）**：基于套接字级增量的真实外网传输，精确追踪到具体应用、时段与远端去向。
- **局域网流量（LAN）**：自动识别 RFC1918 私网、链路本地、同链路全局单播 IPv6、组播及自定义 CIDR 网段（如 NAS / SMB 文件共享、隔空投送），绝不混入公网口径。
- **未归类开销**：`物理网卡总量 − 公网 − 局域网`（包含 App 未运行期间基于 `kern.boottime` 与 64 位网卡基线续算的差额、高速内网回传的纯 TCP ACK 与协议头开销），账目完全闭合。
- **代理穿透归因**：自动识别 Clash / Mihomo / sing-box 等本机代理进程，将经代理转发的应用实时速率与累计字节拆回真实客户端应用明细，且不重复计入全局公网总量。

### 3. AI 护航中心（防封与防泄露）
- **AI 进程链路实时观察**：监测 Claude Desktop、Claude Code CLI、ChatGPT、Codex、Cursor、Windsurf、Aider 等工具的真实外联链路（直连 / 经代理 / 经 TUN 虚拟网卡）。
- **多出口实测与防漂移保护**：一键对照国内、常规海外、Claude、ChatGPT 实测出口 IP 与地区；支持锁定基准出口 IP 并启用换节点防漏保护（支持通知提醒或温和挂起）。
- **本机 Clash / Mihomo 运行态核查**：直连 Mihomo 控制接口核实 `TUN 虚拟网卡`、`AI 策略组无 DIRECT 回退`、`15 项核心/遥测域名分流`、`STUN UDP 3478/5349/19302 拦截` 与 `Fake-IP` 状态，并提供仅复制或先备份后应用的配置建议。
- **环境一致性与防漏体检**：检测本机时区与代理出口时区反差、Chrome 语言首选项、`~/.claude/settings.json` 环境变量与本地大模型端口暴露风险。

### 4. IP 体检 & VPS 买前直连验机
- **9 维全景体检**：覆盖 6 大国际 RBL/DNSBL 黑名单（Spamhaus / SpamCop / Barracuda / SORBS / DroneBL / Tor）与欺诈风险评分、RDAP 原生 IP vs BGP 广播 IP 核验、家宽/机房 ASN 画像、主流流媒体与 AI 解锁检测、多源国内外分流矩阵、WebRTC/DNS 防泄露检测、Bufferbloat 缓冲膨胀测试与测速。
- **VPS 物理直连验机**：输入商家测试 IP，强制绕过本机 Clash/Surge TUN 走物理网卡直连实测去程骨干线路（电信 CN2 GIA / 联通 AS9929 / 移动 CMI 等）、丢包抖动与 IP 纯净度。

### 5. 网络控制中心 & 7 层网络工具箱
- **网络控制中心**：原生读取系统网络服务，支持多组公共/自定义 DNS 并发测速与一键切换、系统代理总控与死代理断网急救、按 Wi‑Fi SSID / 手机热点自动切换场景、多方案 `/etc/hosts` 原子托管，以及本机共享端口（AirPlay / SSH / SMB / VNC）与防火墙审计。
- **7 层智能排障医生**：从 L1 物理网卡与 Wi‑Fi 射频、L2 DHCP/ARP 冲突、L3 网关延迟、L4 Captive Portal 门户劫持、L5 残留 198.18 DNS 死锁、L6 系统代理与 TUN 隧道健康到 L7 外网连通与 MTU 黑洞逐层定位。
- **9 大内置网络工具**：可视化 MTR 路由追踪、多源 DNS 污染对比、HTTP/TLS 握手瀑布流与证书链核验、TCP 端口扫描与免 root 用户态端口转发（`>= 1024`）、路由表决策查询、Wi‑Fi 信道拥堵分析、Bonjour 服务发现、RDAP/WHOIS 与 CIDR 子网计算器、局域网扫描与远程唤醒（WoL）。

### 6. 智能场景提醒与对账报告
- **6 项智能贴心提醒（均带防抖冷却与独立开关）**：
  - 离开 / 锁屏期间后台大流量偷跑摘要
  - 大文件下载 / 上传完成提醒
  - AI 活跃会话期间代理出口跨国家切换提醒
  - 首次连接陌生 / 公共 Wi‑Fi 安全状态提醒
  - 新应用首次出现高上传 / 大下载提醒
  - 断网恢复连通通知
- **热点保护 & 配额预警**：个人热点会话独立计费与高耗流提醒、日/周期配额 80% / 100% 预警、每日/每周流量摘要。
- **报告导出**：一键生成正式双页 A4 排版 PDF 对账报告，支持按日 / 按应用导出 CSV 与 JSON（遵循 IP / MAC / SSID 隐私打码开关）。

---

## 架构概览

```text
Sources/NetMeter/
├── Collector/          # 后台采集引擎（1~2s sysctl 32位回绕感知采样 + 64位基线 + nettop 流式长连接归因 + 智能告警与事件引擎）
├── Storage/            # SQLite3 WAL 高性能持久化（16MB 页缓存 + 64MB mmap）、CSV/JSON/A4 PDF 对账导出
├── UI/
│   ├── DesignSystem/   # 统一视觉 Token、居中镜像频谱图、边界钳制浮动气泡与即时自定义 Tooltip
│   ├── MenuBar/        # NSStatusItem 紧凑双行/微缩频谱状态栏与双页签 Popover
│   ├── Dashboard/      # 12 模块主窗口（概览/实时连接/应用/去向/事件/历史/AI护航/IP体检/网络控制/工具箱/报告/设置）与 ⌘K 命令面板
│   └── Settings/       # 外观预览、通用设置、计费配额、智能提醒、位置指纹管理、UPnP 对账与数据管理
└── Util/               # 物理网卡绑定双栈探测、AI 防漏护航、IP/VPS 体检、网络控制、7层排障医生与网络工具箱
```

---

## 环境要求

- **操作系统**：macOS 14.0 (Sonoma) 及以上（原生支持 Apple Silicon `arm64` 与 Intel `x86_64`）
- **编译工具**：macOS Command Line Tools（`xcode-select --install`），无需安装完整 Xcode，不依赖 SwiftPM 或任何第三方库

---

## 编译、测试与安装

### 运行回归测试套件

```bash
./scripts/test.sh
```

回归测试会在 `build/` 中创建临时用户目录和 SQLite 数据库，结束后自动清理。可用 `TZ=Asia/Kathmandu ./scripts/test.sh` 指定测试进程的时区。

### 编译打包

```bash
# 构建当前架构原生包（arm64 或 x86_64）
./build.sh

# 或构建 Universal 通用二进制（arm64 + x86_64）
UNIVERSAL=1 ./build.sh
```

构建产物位于 `build/NetMeter.app`（自动生成 `AppIcon.icns` 并完成本地 ad-hoc 签名）。直接运行或安装到系统应用程序目录：

```bash
pkill -x NetMeter || true
open build/NetMeter.app
# 如需安装到 /Applications：
# ditto build/NetMeter.app /Applications/NetMeter.app && open -a /Applications/NetMeter.app
```

---

## 本地数据与隐私

所有流量统计、历史归档与个人配置均**仅保存在本地**，无任何遥测或后台上传：

```text
~/Library/Application Support/NetMeter/netmeter.sqlite
```

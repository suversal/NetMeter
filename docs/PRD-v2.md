# NetMeter 2.0 产品需求文档（PRD）

> 目标：把现有的菜单栏原型（`./NetMeter`）升级成一个**界面精致、功能完整、可日常使用**的 macOS 原生流量监控产品。
> 核心使用场景：用户怀疑运营商"上行流量过多"的说法，需要**可信地区分公网 / 局域网流量**，找出哪个 App 在占用公网上行，并能导出数据对账。

---

## 0. 硬性约束（必须遵守）

| 项 | 要求 |
|---|---|
| 构建环境 | **只有 Command Line Tools，没有 Xcode**。必须用 `swiftc` 直接编译，通过 `build.sh` 打包成 `.app`。不要用 SwiftPM，本机 SwiftPM 编译 manifest 会失败。 |
| 编译参数 | `swiftc -O -module-cache-path build/module-cache -target arm64-apple-macos14.0 -swift-version 5 ...`，必须能在沙箱外一键 `./build.sh` 构建成功、**零 error**。 |
| 技术栈 | SwiftUI + Swift Charts + AppKit（NSStatusItem / NSPopover / NSWindow），存储用系统 `libsqlite3`（`import SQLite3`，链接 `-lsqlite3`），**不引入任何第三方依赖**。 |
| 系统版本 | macOS 14+（本机是 macOS 27，arm64）。 |
| 签名 | ad-hoc（`codesign --force --deep --sign -`）。 |
| 语言 | 界面全部简体中文；数字单位用十进制（1 GB = 10⁹ B），与运营商口径一致。 |

## 1. 已验证的数据采集逻辑（必须保留，不要推翻）

这些坑已经踩过并验证过，新实现必须沿用：

1. **网卡总量**：`sysctl NET_RT_IFLIST2` 读 `if_msghdr2.ifm_data`。新版 macOS 对普通 App 返回的值**会在 32 位回绕并按 1KB 取整**，所以：
   - 增量必须用回绕感知算法（见 `Counters.delta`），采样间隔 ≤ 2 秒；
   - 64 位真实基线用 `/usr/sbin/netstat -ibn` 获取（从行尾取列，因为 Address 列可能为空）。
2. **只统计物理网卡**：`en*`、`pdp_ip*`。排除 `lo0`、`utun*`（VPN/代理 TUN，会和 en0 重复计算）、`awdl`、`bridge`、`llw`、`anpi` 等。
3. **按进程 + 按连接**：`/usr/bin/nettop -L 1 -x -n -t wifi -t wired -J bytes_in,bytes_out`（不带 `-P`，拿逐连接数据）。进程行和连接行交替出现，连接行包含 `<->`。按"进程.pid|连接"做 key 自己算增量；新出现的连接计入其全部累计。
4. **局域网判断**：对端地址属于 10/8、172.16/12、192.168/16、169.254/16、127/8、组播/广播、`fe80::/10`、`fc00::/7`、`ff00::/8`、`*`（未连接）时算局域网（见 `ProcessMonitor.isLAN`）。用户需要能在设置里**追加自定义局域网网段**（CIDR）。
5. **口径改为三类（重要，基于实测修正）**：实测 45 秒内网卡总上传 598 MB，nettop 识别出的局域网连接 287 MB、公网连接只有 2.4 MB，**约 300 MB 没被 nettop 连接级数据覆盖**。可能原因：内核 SMB 套接字的统计更新有延迟、两次采样之间连接关闭、TCP/IP 头开销、非套接字流量。因此不能再用"公网 = 总量 − 局域网"，否则公网会被严重高估，而这正是用户要拿去和运营商对质的数字。新口径：
   - **公网** = 公网连接增量之和（进程级可追溯）
   - **局域网** = 局域网连接增量之和
   - **未归类** = 网卡总量 − 公网 − 局域网（≥0），在 UI 上单独显示，并附说明
   实现者需要**调研并尽量缩小"未归类"**，例如缩短 nettop 采样间隔、对比 `nettop -P` 的进程累计和连接累计之差、检查 IPv6 连接或其他网卡类型，并在交付说明里写明调研结论。
   其余地方凡是"公网"，一律指上面这个口径。
6. **重启续算**：持久化 64 位累计值 + `kern.boottime`。同一次开机内重启 App，要补上中间漏掉的流量；新开机则从启动时开始统计。
7. `nettop` 和 `netstat` 在 App 沙箱里会失败，所以 App **不要**开启 App Sandbox。

现有源码：`Sources/NetMeter/Counters.swift`、`ProcessMonitor.swift`、`Store.swift`、`AppDelegate.swift`，可以重构，但上面的逻辑和数值必须保持一致。

## 2. 架构要求

```
Collector（后台队列）
 ├─ InterfaceSampler   每 2s：网卡增量 → 实时速率、总量
 ├─ FlowSampler        每 5s：nettop 连接 → 进程 × {公网,局域网} × {上,下}，以及当前活跃连接列表
 └─ 写入 Database（SQLite，WAL）
Database
 ├─ samples_minute(ts, wan_up, wan_down, lan_up, lan_down, total_up, total_down)   保留 7 天
 ├─ usage_hour(hour_ts, process, bundle_id, path, wan_up, wan_down, lan_up, lan_down)  保留 400 天
 ├─ totals_hour(hour_ts, total_up, total_down, lan_up, lan_down)                   保留 400 天
 └─ meta(key, value)   基线、boottime、设置
UI（MainActor，ObservableObject / @Observable）
 ├─ 菜单栏 StatusItem + Popover
 └─ 主窗口 Dashboard
```

- 采集与 UI 解耦，UI 只订阅数据。UI 关闭时采集照常进行。
- 实时速率保留最近 10 分钟的内存环形缓冲（2s 粒度）供图表使用。
- 每 30s 落盘一次，退出、睡眠前强制落盘。从旧版 `~/Library/Application Support/NetMeter/stats.json` 一次性迁移到 SQLite。
- 进程要能解析出 **App 名称和图标**：通过 pid → `NSRunningApplication(processIdentifier:)` 或 `proc_pidpath` → 向上找 `.app` bundle → `NSWorkspace.shared.icon(forFile:)`；找不到用系统通用图标。把 `kernel_task` 显示为「系统内核（文件共享/SMB 等）」，`avconferenced` 显示为「屏幕共享/FaceTime 媒体」，`verge-mihomo` 等代理核心显示「代理（Clash/mihomo）」，并做一张小的友好名称映射表。

## 3. 界面设计（重点：要"高级"）

整体风格：参考 macOS 原生的 iStat Menus / Little Snitch / 活动监视器的现代版。**原生 SwiftUI、毛玻璃材质（`.ultraThinMaterial` / `NSVisualEffectView`）、SF Symbols、圆角卡片、柔和渐变、等宽数字（`.monospacedDigit()`）、平滑动画（数值变化 `.contentTransition(.numericText())`）**，自动适配深色/浅色模式。
配色：**上传 = 橙色系**（`#FF9F0A` → `#FF6B00` 渐变），**下载 = 蓝青色系**（`#0A84FF` → `#5AC8FA`），局域网用灰紫色区分。全 App 统一。

### 3.1 菜单栏图标
- 可选显示模式（设置里切换）：
  1. 两行堆叠的小字：上面 `↑ 1.2 MB/s`，下面 `↓ 340 KB/s`（默认，9pt 等宽字体，固定宽度不抖动）
  2. 只显示公网上传速度
  3. 只显示图标（SF Symbol `arrow.up.arrow.down.circle`）
- 可选速率口径：网卡总计 / 仅公网（公网实时速率 = 最近 5s 网卡增量 − 同期局域网连接增量）。
- 公网上传超过告警阈值时，菜单栏数字变成橙红色。

### 3.2 Popover（点击菜单栏弹出，约 360×560）
从上到下：
1. **头部**：当前网络名（Wi-Fi SSID 或"以太网"）+ 网卡名 + 本机局域网 IP；右上角两个图标按钮：打开主窗口、设置。
2. **实时面板**：两个大数字（上传、下载），下面是 60 秒实时面积图（Swift Charts，上传/下载双色渐变填充，平滑曲线）。可切换"公网 / 全部"。
3. **今日卡片**（2×2 网格）：公网上传、公网下载、局域网上传、局域网下载。每张卡片显示今天的量，以及和昨天同时段相比的涨跌百分比。
4. **本计费周期**：一条进度条，显示本周期公网上传/下载（周期起始日可设置），如果设置了配额就显示配额百分比。
5. **公网上传 Top 5 应用**：App 图标 + 名称 + 上传量 + 占比细条；点击跳到主窗口的应用详情。
6. **底部**：「统计开始于 …」+ 退出按钮。

### 3.3 主窗口（约 1000×680，可缩放，`NavigationSplitView` 侧边栏）
侧边栏项（SF Symbols 图标）：

**① 概览**
- 顶部 4 个统计卡片：今日公网↑、今日公网↓、本月公网↑、本月公网↓（大号数字 + 迷你趋势线）。
- 实时速率大图（最近 10 分钟，可切换 1/5/10 分钟）。
- 今日 24 小时柱状图（每小时公网上/下，堆叠或分组，鼠标悬停显示数值 tooltip）。
- "公网 vs 局域网"环形图（今日上传构成）。

**② 应用**
- 时间范围分段控件：今天 / 昨天 / 近 7 天 / 近 30 天 / 本计费周期 / 自定义。
- 可排序 `Table`：图标、应用名、公网↑、公网↓、局域网↑、局域网↓、合计；顶部搜索框。
- 选中某行后，右侧详情栏显示该应用在所选时间范围的按小时/按天柱状图，以及它当前的活跃连接。

**③ 历史**
- 按日 / 按月切换的柱状图（公网上/下），可左右翻页。
- 下方表格：日期、公网↑、公网↓、局域网↑、局域网↓。
- 显示所选区间合计、日均、峰值日。

**④ 实时连接**
- 每 5s 刷新的活跃连接列表：应用（图标）、协议、本地端口、远端地址（可选反向 DNS，异步、有缓存、可在设置关闭）、类型标签（公网/局域网 胶囊）、当前上/下速率、累计。
- 过滤：仅公网 / 仅局域网 / 全部；按应用过滤。

**⑤ 设置**（也可用 `Settings` scene / ⌘,）
- 通用：登录时启动（用 `SMAppService.mainApp`，失败再退回 LaunchAgent plist）、菜单栏显示模式、速率口径、刷新间隔。
- 计费：计费周期起始日（1–28）、月度公网上传配额 / 下载配额（GB，可留空）。
- 告警：公网上传速率超过 X Mbps 并持续 N 分钟时发系统通知（`UserNotifications`）；日/月配额达到 80%、100% 时通知。告警要去抖，同一类告警 30 分钟内只发一次。
- 网络：自定义局域网网段（CIDR 列表，可增删）。
- 数据：导出 CSV（按日汇总 / 按应用按日明细）、导出 JSON、打开数据目录、清除所有数据（需二次确认）。
- 关于：版本号、数据口径说明（公网/局域网怎么判断、为什么偏保守）。

### 3.4 App 图标
- 制作一个正式的 App 图标：圆角方形，深色渐变底，中间是上下双向箭头，橙色（上）+ 蓝色（下）。用代码（CoreGraphics/AppKit 绘制到 1024×1024 PNG）在 build 时生成，然后用 `iconutil` 转成 `AppIcon.icns`，写进 Info.plist 的 `CFBundleIconFile`。

## 4. 质量要求
- 空闲时 CPU 平均 < 1%，内存 < 80 MB。nettop 子进程必须等它退出、不泄漏，超时（>8s）要 kill。
- 采集失败（nettop 不可用）时 UI 优雅降级：只显示网卡总量，并在界面提示"无法获取应用级数据"。
- 不能出现主线程卡顿：所有子进程调用和数据库写入都放在后台队列。
- 数值格式统一：`fmtBytes`（B/KB/MB/GB/TB，十进制）、速率同时可显示 Mbps。
- 代码结构清晰，按模块分文件：`Collector/`、`Storage/`、`UI/MenuBar/`、`UI/Dashboard/`、`UI/Settings/`、`Util/`。

## 5. 验收标准（我会逐条检查）
1. `./build.sh` 在干净目录下一次构建成功，生成带图标的 `build/NetMeter.app`，零 error。
2. 启动后菜单栏两行显示速率、宽度不抖；Popover 打开流畅，60s 实时图在动。
3. 在局域网内做 SMB 拷贝或屏幕共享时，流量计入**局域网**，公网数字基本不变。
4. 公网/局域网/总量三者一致：总量 ≈ 公网 + 局域网；网卡 64 位累计和 `netstat -ibn` 的 en0 一致（误差 < 1%）。
5. 退出后重新打开，今日数据不丢失，也不重复计算；旧 `stats.json` 能自动迁移。
6. 主窗口 5 个页面都能正常显示，图表有数据，Table 能排序，时间范围切换正确。
7. 设置项会被持久化，生效无需重启：菜单栏模式、计费起始日、告警阈值、自定义网段。
8. 导出的 CSV 能用 Numbers/Excel 正常打开，字段说明清楚。
9. 深色/浅色模式都好看，没有文字被截断、布局错位。
10. 空闲 CPU < 1%（用 `top -pid` 观察 1 分钟）。

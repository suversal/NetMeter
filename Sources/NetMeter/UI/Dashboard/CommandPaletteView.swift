import SwiftUI

/// A10 命令面板（⌘K）：支持快速执行测速、监听端口检查、排障快照导出，以及搜索跳转页面、活跃应用与公网去向
struct CommandPaletteView: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var recentDests: [DestinationSummaryRow] = []
    @State private var selectedIndex: Int = 0
    @FocusState private var isFocused: Bool

    private struct QuickActionItem: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let keywords: String
        let run: () -> Void
    }

    private var quickActions: [QuickActionItem] {
        let primaryBSD = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).bsdName
        return [
            QuickActionItem(
                id: "act_ai_guard",
                title: "打开 AI 护航中心并检测五大 AI 网关 TTFB",
                subtitle: "三跳链路透视、Claude/ChatGPT 出口与防漏审计、换节点防漏保护与规则建议",
                icon: "brain.head.profile",
                keywords: "ai guard claude chatgpt cursor codex 防封 护航 防漏 时区 ttfb",
                run: {
                    appState.selectedDashboardSection = .aiGuard
                    appState.refreshAIGuardNow(forceProcessRefresh: true)
                    appState.aiGuard.runGatewayHealthProbe()
                }
            ),
            QuickActionItem(
                id: "act_vps_bench",
                title: "VPS 买前物理直连验机与晚高峰稳定性压测",
                subtitle: "输入候选 VPS IP，自动绑定物理网卡绕过本地 TUN 代理，实测 CN2/9929 去程路由、TCP 真丢包与黑名单评级",
                icon: "server.rack",
                keywords: "vps 买前 验机 晚高峰 cn2 gia 9929 cmin2 丢包 压测 直连",
                run: {
                    appState.requestedIPAuditFilter = .vpsBench
                    appState.selectedDashboardSection = .ipAudit
                }
            ),
            QuickActionItem(
                id: "act_net_doctor",
                title: "一键运行 7 层断网与局域网排障医生",
                subtitle: "离线诊断 Wi‑Fi 干扰、DHCP/IP 冲突、网关丢包、酒店认证、残留 198.18 DNS 与死代理并一键修复",
                icon: "stethoscope",
                keywords: "doctor 断网 没网 排障 诊断 局域网 gateway dhcp dns 修复",
                run: {
                    appState.requestedToolboxTab = .doctor
                    appState.selectedDashboardSection = .toolbox
                    appState.networkDoctor.runSmartDiagnosis(appState: appState)
                }
            ),
            QuickActionItem(
                id: "act_ip_audit",
                title: "一键运行网络出口、流媒体解锁与隐私全面体检",
                subtitle: "原生/广播 IP、6 大黑名单、Netflix/AI 解锁、多源瀑布流、DNS/WebRTC 泄露、NAT 类型与 IPv6 评分",
                icon: "shield.lefthalf.filled.badge.checkmark",
                keywords: "ip audit webrtc dns leak split netflix nat ipv6 dnsbl 体检 分流 泄露 纯净度 流媒体 解锁 原生ip 黑名单",
                run: {
                    appState.requestedIPAuditFilter = .all
                    appState.selectedDashboardSection = .ipAudit
                    appState.ipAudit.runFullAudit(diagnostics: appState.diagnostics)
                }
            ),
            QuickActionItem(
                id: "act_bufferbloat",
                title: "运行 Bufferbloat 缓冲膨胀评级测速 (A+ ~ F)",
                subtitle: "对比空载与满载下载/上传延迟飙升幅度，诊断打游戏跳 Ping 与视频会议卡顿",
                icon: "waveform.path.ecg",
                keywords: "bufferbloat 缓冲膨胀 跳ping 游戏 队列 sqm waveform 测速",
                run: {
                    appState.requestedIPAuditFilter = .bufferbloat
                    appState.requestedScrollToBufferbloat = true
                    appState.selectedDashboardSection = .ipAudit
                    appState.ipAudit.runBufferbloatSpeedTest()
                }
            ),
            QuickActionItem(
                id: "act_speedtest",
                title: "测速与网络质量检测",
                subtitle: "测量当前网络的上下行带宽与满载响应表现",
                icon: "gauge.with.dots.needle.67percent",
                keywords: "speedtest 测速 带宽 bufferbloat rpm 延迟",
                run: {
                    appState.selectedDashboardSection = .toolbox
                    appState.speedTest.startTest(preferredPhysicalBSD: primaryBSD)
                }
            ),
            QuickActionItem(
                id: "act_ports",
                title: "查看本机监听端口",
                subtitle: "查看本地端口占用与局域网访问范围，支持快捷结束进程",
                icon: "server.rack",
                keywords: "port listen 端口 监听 lsof 3000 8080 暴露",
                run: {
                    appState.connectionsViewMode = .listeningPorts
                    appState.selectedDashboardSection = .connections
                }
            ),
            QuickActionItem(
                id: "act_diag_copy",
                title: "复制网络诊断信息",
                subtitle: "复制连接状态、公网 IP 与今日流量摘要，便于分享排障",
                icon: "doc.on.clipboard",
                keywords: "copy markdown 诊断 排障 复制 快照",
                run: {
                    _ = NetworkDiagnosticsService.copyDiagnosticSnapshotToClipboard(appState: appState)
                    appState.showDashboardToast("已复制网络诊断快照到剪贴板")
                }
            ),
            QuickActionItem(
                id: "act_dest_country",
                title: "按国家与地区查看流量去向",
                subtitle: "查看本机应用连接的远端国家与服务器归属分布",
                icon: "globe.asia.australia.fill",
                keywords: "country geoip 国家 地区 国旗 去向",
                run: {
                    appState.requestedDestinationsGroup = .country
                    appState.selectedDashboardSection = .destinations
                }
            ),
            QuickActionItem(
                id: "act_reset_session",
                title: "重置当前连接流量统计",
                subtitle: "清零本次网络连接（如个人热点）已累计的上传与下载流量",
                icon: "arrow.counterclockwise.circle",
                keywords: "hotspot session 热点 会话 清零 重置",
                run: {
                    appState.resetCurrentSessionMeter()
                    appState.showDashboardToast("已重置本次连接会话流量统计")
                }
            ),
            QuickActionItem(
                id: "act_flush_dns",
                title: "一键刷新本机 DNS 缓存",
                subtitle: "清理 dscacheutil 与 mDNSResponder 缓存，修复改解析后不生效",
                icon: "sparkles",
                keywords: "dns flush 缓存 刷新 解析",
                run: {
                    appState.networkControl.flushDNSCache(deepSystemFlush: false)
                    appState.showDashboardToast("已刷新本机 DNS 解析缓存")
                }
            ),
            QuickActionItem(
                id: "act_dns_benchmark",
                title: "DNS 并发测速与快切",
                subtitle: "实测阿里 / 腾讯 / Cloudflare / Google DNS 响应延迟并一键切换",
                icon: "globe.badge.chevron.backward",
                keywords: "dns switch 1.1.1.1 223.5.5.5 切换 测速",
                run: {
                    appState.requestedNetworkControlTab = .dns
                    appState.selectedDashboardSection = .networkControl
                    appState.networkControl.runDNSBenchmark()
                }
            ),
            QuickActionItem(
                id: "act_toggle_proxy",
                title: appState.networkControl.proxySnapshot.anyEnabled ? "关闭系统代理" : "开启本地系统代理",
                subtitle: "快速切换当前网卡 HTTP / HTTPS / SOCKS5 系统代理状态",
                icon: "arrow.triangle.branch",
                keywords: "proxy 代理 clash surge 7890 7897 开关",
                run: {
                    let cur = appState.networkControl.proxySnapshot.anyEnabled
                    appState.networkControl.setUnifiedSystemProxy(enabled: !cur)
                    appState.showDashboardToast(cur ? "已关闭系统代理" : "已开启本地系统代理")
                }
            ),
            QuickActionItem(
                id: "act_hosts",
                title: "打开多方案 Hosts 管理器",
                subtitle: "可视化切换开发/测试环境域名映射并写入 /etc/hosts",
                icon: "doc.text.below.ecg",
                keywords: "hosts switchhosts 域名 映射 本地开发",
                run: {
                    appState.requestedNetworkControlTab = .hosts
                    appState.selectedDashboardSection = .networkControl
                }
            ),
            QuickActionItem(
                id: "act_toolbox_mtr",
                title: "打开网络工具箱（MTR / DNS对比 / 证书 / 远程开机）",
                subtitle: "路由追踪、防污染查询、HTTP 握手瀑布、端口转发、Wi-Fi 信道与 WoL",
                icon: "wrench.and.screwdriver",
                keywords: "mtr traceroute dig ssl port wol wifi 工具箱 路由 唤醒",
                run: {
                    appState.requestedToolboxTab = .mtr
                    appState.selectedDashboardSection = .toolbox
                }
            ),
        ]
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var matchedQuickActions: [QuickActionItem] {
        guard !trimmedQuery.isEmpty else { return Array(quickActions.prefix(4)) }
        return quickActions.filter {
            $0.title.lowercased().contains(trimmedQuery)
                || $0.subtitle.lowercased().contains(trimmedQuery)
                || $0.keywords.lowercased().contains(trimmedQuery)
        }
    }

    private var matchedSections: [DashboardSection] {
        guard !trimmedQuery.isEmpty else { return DashboardSection.allCases }
        return DashboardSection.allCases.filter {
            $0.rawValue.lowercased().contains(trimmedQuery) || $0.group.rawValue.lowercased().contains(trimmedQuery)
        }
    }

    private var matchedApps: [AppUsageRow] {
        let source = appState.allTodayRealApps
        guard !trimmedQuery.isEmpty else { return Array(source.prefix(6)) }
        return source.filter {
            $0.displayName.lowercased().contains(trimmedQuery)
                || $0.process.lowercased().contains(trimmedQuery)
                || $0.bundleId.lowercased().contains(trimmedQuery)
                || $0.category.rawValue.lowercased().contains(trimmedQuery)
        }.prefix(8).map { $0 }
    }

    private var matchedDests: [DestinationSummaryRow] {
        guard !trimmedQuery.isEmpty else { return Array(recentDests.prefix(5)) }
        return recentDests.filter {
            $0.destKey.lowercased().contains(trimmedQuery)
                || $0.serviceName.lowercased().contains(trimmedQuery)
        }.prefix(8).map { $0 }
    }

    private enum PaletteEntry: Identifiable {
        case action(QuickActionItem)
        case section(DashboardSection)
        case app(AppUsageRow)
        case dest(DestinationSummaryRow)

        var id: String {
            switch self {
            case .action(let a): return "act_\(a.id)"
            case .section(let s): return "sec_\(s.rawValue)"
            case .app(let app): return "app_\(app.id)"
            case .dest(let d): return "dest_\(d.id)"
            }
        }
    }

    private var flattenedEntries: [PaletteEntry] {
        var list: [PaletteEntry] = []
        list.append(contentsOf: matchedQuickActions.map(PaletteEntry.action))
        list.append(contentsOf: matchedSections.map(PaletteEntry.section))
        list.append(contentsOf: matchedApps.map(PaletteEntry.app))
        list.append(contentsOf: matchedDests.map(PaletteEntry.dest))
        return list
    }

    var body: some View {
        let entries = flattenedEntries
        let clampedSelected = entries.isEmpty ? -1 : min(max(0, selectedIndex), entries.count - 1)
        let selectedEntryID: String? = (clampedSelected >= 0 && clampedSelected < entries.count) ? entries[clampedSelected].id : nil

        VStack(spacing: 0) {
            HStack(spacing: DS.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DS.Colors.download)
                TextField("搜索应用、域名或输入命令（↑↓ 选择，回车执行）…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($isFocused)
                    .onSubmit {
                        executeEntry(at: clampedSelected, in: entries)
                    }
                Button("ESC") {
                    dismiss()
                }
                .font(DS.Typography.monoCaption)
                .buttonStyle(.aurora)
                .controlSize(.small)
            }
            .padding(DS.Space.md)

            Divider()

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Space.md) {
                        if entries.isEmpty {
                            DSEmptyStateView(
                                symbol: "magnifyingglass",
                                title: "无匹配结果",
                                message: "请尝试其他应用名、域名或功能关键字（如 DNS、测速、端口、MTR）。"
                            )
                        }

                        if !matchedQuickActions.isEmpty {
                            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                                sectionHeader("快捷操作")
                                ForEach(matchedQuickActions) { act in
                                    let rowID = "act_\(act.id)"
                                    let isSel = (selectedEntryID == rowID)
                                    Button {
                                        act.run()
                                        dismiss()
                                    } label: {
                                        HStack(spacing: DS.Space.xs) {
                                            Image(systemName: act.icon)
                                                .foregroundStyle(DS.Colors.upload)
                                                .frame(width: 20)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(verbatim: act.title)
                                                    .font(DS.Typography.bodyMedium)
                                                Text(verbatim: act.subtitle)
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            Image(systemName: "return")
                                                .font(.system(size: 10))
                                                .foregroundStyle(isSel ? DS.Colors.download : Color.secondary.opacity(0.45))
                                        }
                                        .padding(.horizontal, DS.Space.xs)
                                        .padding(.vertical, 6)
                                        .background(
                                            (isSel ? DS.Colors.download.opacity(colorScheme == .dark ? 0.20 : 0.12) : DS.Colors.subtleFill(colorScheme)),
                                            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                                .strokeBorder(isSel ? DS.Colors.download.opacity(0.45) : Color.clear, lineWidth: 1)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .onHover { hovering in
                                        if hovering, let idx = entries.firstIndex(where: { $0.id == rowID }), selectedIndex != idx {
                                            selectedIndex = idx
                                        }
                                    }
                                    .id(rowID)
                                }
                            }
                        }

                        if !matchedSections.isEmpty {
                            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                                sectionHeader("导航页面")
                                ForEach(matchedSections) { sec in
                                    let rowID = "sec_\(sec.rawValue)"
                                    let isSel = (selectedEntryID == rowID)
                                    Button {
                                        appState.selectedDashboardSection = sec
                                        dismiss()
                                    } label: {
                                        HStack(spacing: DS.Space.xs) {
                                            Image(systemName: sec.icon)
                                                .foregroundStyle(DS.Colors.download)
                                                .frame(width: 20)
                                            Text(verbatim: sec.rawValue)
                                                .font(DS.Typography.bodyMedium)
                                            Text(verbatim: sec.group.rawValue)
                                                .font(DS.Typography.secondary)
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            if let key = sec.shortcutKey {
                                                Text(verbatim: "⌘\(String(key).uppercased())")
                                                    .font(DS.Typography.monoCaption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .padding(.horizontal, DS.Space.xs)
                                        .padding(.vertical, 6)
                                        .background(
                                            (isSel ? DS.Colors.download.opacity(colorScheme == .dark ? 0.20 : 0.12) : DS.Colors.subtleFill(colorScheme)),
                                            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                                .strokeBorder(isSel ? DS.Colors.download.opacity(0.45) : Color.clear, lineWidth: 1)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .onHover { hovering in
                                        if hovering, let idx = entries.firstIndex(where: { $0.id == rowID }), selectedIndex != idx {
                                            selectedIndex = idx
                                        }
                                    }
                                    .id(rowID)
                                }
                            }
                        }

                        if !matchedApps.isEmpty {
                            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                                sectionHeader("今日上传应用")
                                ForEach(matchedApps) { app in
                                    let rowID = "app_\(app.id)"
                                    let isSel = (selectedEntryID == rowID)
                                    Button {
                                        appState.openDashboard(section: .apps, focusProcess: app.process)
                                        dismiss()
                                    } label: {
                                        HStack(spacing: DS.Space.xs) {
                                            Image(nsImage: AppResolver.shared.icon(rawName: app.process, bundleId: app.bundleId, path: app.path))
                                                .resizable()
                                                .frame(width: 18, height: 18)
                                            Text(verbatim: app.displayName)
                                                .font(DS.Typography.bodyMedium)
                                            DSCategoryBadge(category: app.category)
                                            Spacer()
                                            Text(verbatim: "↑ \(Fmt.bytes(app.wanUp))")
                                                .font(DS.Typography.monoSmall)
                                                .monospacedDigit()
                                                .foregroundStyle(DS.Colors.upload)
                                        }
                                        .padding(.horizontal, DS.Space.xs)
                                        .padding(.vertical, 6)
                                        .background(
                                            (isSel ? DS.Colors.download.opacity(colorScheme == .dark ? 0.20 : 0.12) : DS.Colors.subtleFill(colorScheme)),
                                            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                                .strokeBorder(isSel ? DS.Colors.download.opacity(0.45) : Color.clear, lineWidth: 1)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .onHover { hovering in
                                        if hovering, let idx = entries.firstIndex(where: { $0.id == rowID }), selectedIndex != idx {
                                            selectedIndex = idx
                                        }
                                    }
                                    .id(rowID)
                                }
                            }
                        }

                        if !matchedDests.isEmpty {
                            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                                sectionHeader("公网域名与去向")
                                ForEach(matchedDests) { d in
                                    let rowID = "dest_\(d.id)"
                                    let isSel = (selectedEntryID == rowID)
                                    let cleanKey = DestinationAnalyzer.cleanDisplayKey(d.destKey)
                                    let shownKey = Fmt.maskIP(cleanKey, masked: appState.settings.maskPublicIPs)
                                    Button {
                                        if appState.sharedTimeRange == .today || appState.sharedTimeRange == .yesterday {
                                            appState.sharedTimeRange = .last7Days
                                        }
                                        appState.sharedSearchText = cleanKey
                                        appState.selectedDashboardSection = .destinations
                                        dismiss()
                                    } label: {
                                        HStack(spacing: DS.Space.xs) {
                                            Image(systemName: "globe")
                                                .foregroundStyle(DS.Colors.download)
                                                .frame(width: 18)
                                            Text(verbatim: shownKey)
                                                .font(DS.Typography.monoSmall)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .layoutPriority(1)
                                            DSServiceBadge(name: d.serviceName, isProxiedNode: d.isProxiedNode)
                                            Spacer()
                                            DSTableBytesText(bytes: d.wanUp, color: DS.Colors.upload, fontSize: 11.5)
                                        }
                                        .padding(.horizontal, DS.Space.xs)
                                        .padding(.vertical, 6)
                                        .background(
                                            (isSel ? DS.Colors.download.opacity(colorScheme == .dark ? 0.20 : 0.12) : DS.Colors.subtleFill(colorScheme)),
                                            in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                                .strokeBorder(isSel ? DS.Colors.download.opacity(0.45) : Color.clear, lineWidth: 1)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .onHover { hovering in
                                        if hovering, let idx = entries.firstIndex(where: { $0.id == rowID }), selectedIndex != idx {
                                            selectedIndex = idx
                                        }
                                    }
                                    .id(rowID)
                                }
                            }
                        }
                    }
                    .padding(DS.Space.md)
                }
                .onChange(of: selectedEntryID) { _, newID in
                    if let newID {
                        withAnimation(DS.Motion.hoverMicro) {
                            scrollProxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: 540, height: 450)
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            if !entries.isEmpty {
                selectedIndex = (clampedSelected + 1) % entries.count
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.upArrow) {
            if !entries.isEmpty {
                selectedIndex = (clampedSelected - 1 + entries.count) % entries.count
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onAppear {
            isFocused = true
            let now = Date()
            appState.db.queryDestinationsAsync(
                from: TimeBucket.startOfDay(now) - 7 * 86400,
                to: TimeBucket.endOfDay(now),
                locationFilter: appState.locationFilter
            ) { list in
                recentDests = list
            }
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    private func executeEntry(at index: Int, in entries: [PaletteEntry]) {
        guard index >= 0 && index < entries.count else { return }
        switch entries[index] {
        case .action(let act):
            act.run()
        case .section(let sec):
            appState.selectedDashboardSection = sec
        case .app(let app):
            appState.openDashboard(section: .apps, focusProcess: app.process)
        case .dest(let d):
            appState.sharedSearchText = DestinationAnalyzer.cleanDisplayKey(d.destKey)
            appState.selectedDashboardSection = .destinations
        }
        dismiss()
    }
}

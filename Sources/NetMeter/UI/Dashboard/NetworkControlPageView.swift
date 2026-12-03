import AppKit
import SwiftUI

/// 一站式系统网络控制中心：DNS 快切与并发测速、系统代理总控与死代理急救、网卡急救箱（IPv6 / DHCP 续租 / MTU / 网卡优先级 / 系统位置）、SSID 自动化规则与内置多方案 /etc/hosts 管理器
struct NetworkControlPageView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var control: NetworkControlService
    @Environment(\.colorScheme) private var colorScheme

    enum ControlTab: String, CaseIterable, Identifiable {
        case all = "全部控制"
        case dns = "DNS 与测速"
        case proxy = "系统代理"
        case interface = "网卡与位置"
        case automation = "SSID 自动化"
        case hosts = "Hosts 管理"

        var id: String { rawValue }
    }

    @State private var selectedTab: ControlTab
    @State private var customDNSName: String = ""
    @State private var customDNSServers: String = ""

    @State private var proxyHostDraft: String = "127.0.0.1"
    @State private var proxyPortDraft: String = "7890"
    @State private var pacURLDraft: String = ""
    @State private var bypassDomainsDraft: String = ""
    @State private var showPACAdvancedSection: Bool = false
    @State private var showBypassEditor: Bool = false

    @State private var newLocationName: String = ""
    @State private var ruleSSIDInput: String = ""
    @State private var ruleMatchHotspot: Bool = false
    @State private var ruleDNSPresetId: String = "dhcp"
    @State private var ruleProxyAction: SSIDProxyRuleAction = .keep
    @State private var ruleProxyPortText: String = "7890"

    @State private var selectedHostsProfileID: String = ""
    @State private var newHostsProfileName: String = ""
    @State private var showUnmanagedHostsPreview: Bool = false
    @State private var showTurnOffWiFiConfirm: Bool = false
    @State private var pendingDeleteDNSPreset: DNSPreset? = nil
    @State private var pendingDeleteSSIDRuleID: String? = nil
    @State private var pendingDeleteHostsProfileID: String? = nil

    init(appState: AppState, initialTab: ControlTab = .all) {
        self.appState = appState
        self._control = ObservedObject(wrappedValue: appState.networkControl)
        self._selectedTab = State(initialValue: appState.requestedNetworkControlTab ?? initialTab)
    }

    private func shouldShow(_ tab: ControlTab) -> Bool {
        selectedTab == .all || selectedTab == tab
    }

    private func maskIPIfNeeded(_ raw: String) -> String {
        Fmt.maskIP(raw, masked: appState.settings.maskPublicIPs)
    }

    var body: some View {
        VStack(spacing: 0) {
            topFilterSubbar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    if let banner = control.statusBanner {
                        feedbackBanner(banner.message, isError: banner.isError)
                    }

                    if let dead = control.deadProxyAlert {
                        deadProxyRescueBanner(dead)
                    }

                    if shouldShow(.dns) {
                        dnsControlAndBenchmarkCard
                    }
                    if shouldShow(.proxy) {
                        systemProxyControlCard
                    }
                    if shouldShow(.interface) {
                        interfaceAndLocationCard
                        systemSharingAndFirewallCard
                    }
                    if shouldShow(.automation) {
                        ssidAutomationCard
                    }
                    if shouldShow(.hosts) {
                        hostsManagerCard
                    }
                }
                .padding(DS.Space.md)
            }
        }
        .onAppear {
            if let req = appState.requestedNetworkControlTab {
                selectedTab = req
                appState.requestedNetworkControlTab = nil
            }
            let primaryBSD = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).bsdName
            control.refreshAllAsync(preferredBSD: primaryBSD)
            control.refreshSystemSharingAuditAsync()
            syncDraftsFromSnapshot()
            if selectedHostsProfileID.isEmpty, let first = control.hostsProfiles.first {
                selectedHostsProfileID = first.id
            }
        }
        .onChange(of: appState.requestedNetworkControlTab) { _, req in
            if let req {
                selectedTab = req
                appState.requestedNetworkControlTab = nil
            }
        }
        .onChange(of: control.proxySnapshot) { _, _ in
            syncDraftsFromSnapshot()
        }
    }

    private func syncDraftsFromSnapshot() {
        let p = control.proxySnapshot
        proxyHostDraft = p.anyEnabled ? p.httpHost : control.preferredProxyHost
        let portVal = p.httpEnabled ? p.httpPort : control.preferredProxyPort
        proxyPortDraft = String(portVal)
        pacURLDraft = p.autoProxyURL
        if p.autoProxyEnabled && !showPACAdvancedSection {
            showPACAdvancedSection = true
        }
        bypassDomainsDraft = p.bypassDomains.joined(separator: ", ")
        ruleProxyPortText = String(control.preferredProxyPort)
    }

    // MARK: - Top Subbar

    private var topFilterSubbar: some View {
        let svcLabel = control.activeService.map { "\($0.serviceName) (\($0.bsdDevice))" } ?? control.selectedServiceName
        let normSvcLabel = svcLabel.replacingOccurrences(of: "\u{2011}", with: "-")
        let isWiFiService = normSvcLabel.localizedCaseInsensitiveContains("wi-fi")
            || normSvcLabel.localizedCaseInsensitiveContains("wifi")
            || normSvcLabel.contains("无线")

        return HStack(spacing: DS.Space.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ControlTab.allCases) { tab in
                        DSFilterPill(
                            title: tab.rawValue,
                            isSelected: selectedTab == tab
                        ) {
                            selectedTab = tab
                        }
                        .focusEffectDisabled()
                    }
                }
                .padding(.vertical, 2)
            }

            Spacer(minLength: 6)

            // 当前操作网卡服务切换器
            Menu {
                ForEach(control.services) { svc in
                    Button {
                        control.selectService(svc.serviceName)
                    } label: {
                        let status = svc.ipv4Address.isEmpty ? "未连接" : maskIPIfNeeded(svc.ipv4Address)
                        let title = "\(svc.serviceName) (\(svc.bsdDevice) · \(status))"
                        if svc.serviceName == control.selectedServiceName {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(verbatim: title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isWiFiService ? "wifi" : "cable.connector.horizontal")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    Text(verbatim: svcLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.plain)
            .dsPointingHand()
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
            )
            .fixedSize()

            Button {
                control.refreshAllAsync()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                    )
            }
            .buttonStyle(.plain)
            .dsPointingHand()
            .fixedSize()
            .accessibilityLabel("刷新系统网络配置状态")
            .dsTooltip("刷新系统网络配置状态", id: "netctrl_refresh", preferredEdge: .bottom)
        }
        .padding(.horizontal, DS.Space.md)
        .frame(height: 40)
    }

    private func feedbackBanner(_ text: String, isError: Bool) -> some View {
        let tint = isError ? DS.Colors.statusAnomaly : DS.Colors.statusNormal
        return HStack(spacing: DS.Space.xs) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(tint)
            Text(verbatim: text)
                .font(DS.Typography.secondaryMedium)
                .lineLimit(2)
            Spacer()
            Button {
                control.statusBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示横幅")
        }
        .padding(DS.Space.sm)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.8)
        )
    }

    private func deadProxyRescueBanner(_ alert: DeadProxyAlert) -> some View {
        HStack(spacing: DS.Space.sm) {
            Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                .font(.system(size: 18))
                .foregroundStyle(DS.Colors.statusAnomaly)

            VStack(alignment: .leading, spacing: 2) {
                Text("检测到残留系统代理导致断网风险")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DS.Colors.statusAnomaly)
                Text(verbatim: alert.detail)
                    .font(DS.Typography.secondary)
                    .foregroundStyle(.primary.opacity(0.88))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                control.disableDeadProxyImmediately()
            } label: {
                Text("一键关闭恢复联网")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(DS.Colors.statusAnomaly, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(DS.Space.md)
        .background(DS.Colors.statusAnomaly.opacity(colorScheme == .dark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(DS.Colors.statusAnomaly.opacity(0.42), lineWidth: 1)
        )
    }

    // MARK: - 1. DNS 快切、并发测速与缓存刷新卡片

    private var dnsControlAndBenchmarkCard: some View {
        let activeDNSList = control.activeService?.configuredDNS ?? []
        let routerDNSList = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).dnsServers

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(alignment: .center, spacing: DS.Space.sm) {
                    Image(systemName: "globe.badge.chevron.backward")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("DNS 快速切换与并发测速")
                            .font(DS.Typography.sectionTitle)
                        let shownRouterDNS = routerDNSList.map { maskIPIfNeeded($0) }.joined(separator: ", ")
                        let shownActiveDNS = activeDNSList.map { maskIPIfNeeded($0) }.joined(separator: " · ")
                        Text(verbatim: activeDNSList.isEmpty
                             ? "当前模式：跟随路由器 DHCP（实际生效：\(routerDNSList.isEmpty ? "自动" : shownRouterDNS)）"
                             : "当前手动指定 DNS：\(shownActiveDNS)")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Button {
                        control.flushDNSCache(deepSystemFlush: false)
                    } label: {
                        Label("刷新缓存", systemImage: "sparkles")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .dsTooltip("清理本机 dscacheutil 与 mDNS 解析缓存", id: "dns_flush_light")

                    Button {
                        control.runDNSBenchmark()
                    } label: {
                        HStack(spacing: 5) {
                            if control.isBenchmarkingDNS {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10.5))
                            }
                            Text(control.isBenchmarkingDNS ? "正在测速…" : "并发测速推荐")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 26)
                        .background(DS.Colors.downloadGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(control.isBenchmarkingDNS)
                    .fixedSize()
                }

                // 预设网格（双列自适应，一键切换）
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(control.allDNSPresets) { preset in
                        let isSelected: Bool = {
                            if preset.servers.isEmpty { return activeDNSList.isEmpty }
                            guard let first = preset.servers.first else { return false }
                            return activeDNSList.contains(first)
                        }()
                        let bench = control.dnsBenchmarks.first(where: { $0.presetId == preset.id })

                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: preset.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .lineLimit(1)
                                    if isSelected {
                                        Text("当前使用")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(DS.Colors.statusNormal)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 1)
                                            .background(DS.Colors.statusNormal.opacity(0.14), in: Capsule())
                                            .fixedSize()
                                    }
                                    if let ms = bench?.avgLatencyMs {
                                        let isFastest = control.dnsBenchmarks.first?.presetId == preset.id
                                        Text(String(format: "%.1f ms%@", ms, isFastest ? " · 最快" : ""))
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isFastest ? DS.Colors.download : .secondary)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 1)
                                            .background((isFastest ? DS.Colors.download : Color.primary).opacity(0.10), in: Capsule())
                                            .fixedSize()
                                    }
                                }

                                Text(verbatim: preset.isBuiltIn ? preset.serversDisplay : maskIPIfNeeded(preset.serversDisplay))
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if !preset.isBuiltIn {
                                Button {
                                    pendingDeleteDNSPreset = preset
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .fixedSize()
                                .accessibilityLabel("删除自定义 DNS 预设 \(preset.name)")
                            }

                            Button(isSelected ? "重新应用" : "切换") {
                                control.applyDNSPreset(preset)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .font(.system(size: 11, weight: .medium))
                            .fixedSize()
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                                .fill(isSelected ? DS.Colors.download.opacity(colorScheme == .dark ? 0.14 : 0.08) : DS.Colors.subtleFill(colorScheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                                .strokeBorder(isSelected ? DS.Colors.download.opacity(0.38) : DS.Colors.cardBorder(colorScheme), lineWidth: 0.9)
                        )
                    }
                }

                Divider().opacity(0.5)

                // 添加自定义 DNS 组合行
                HStack(spacing: DS.Space.xs) {
                    Text("自定义预设")
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(.secondary)
                        .fixedSize()

                    TextField("名称（如：公司内网 DNS）", text: $customDNSName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: 155)

                    TextField("DNS 地址，多个以逗号分隔（如 10.0.0.2, 223.5.5.5）", text: $customDNSServers)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                    Button("保存预设") {
                        control.addCustomDNSPreset(name: customDNSName, serversText: customDNSServers)
                        if !customDNSName.isEmpty && !customDNSServers.isEmpty {
                            customDNSName = ""
                            customDNSServers = ""
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("深度重置系统 DNS") {
                        control.flushDNSCache(deepSystemFlush: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .dsTooltip("通过管理员权限重启 mDNSResponder 守护进程，彻底解决顽固解析残留", id: "dns_deep_flush")
                }
            }
            .confirmationDialog(
                "确认删除自定义 DNS 预设「\(pendingDeleteDNSPreset?.name ?? "")」？",
                isPresented: Binding(
                    get: { pendingDeleteDNSPreset != nil },
                    set: { if !$0 { pendingDeleteDNSPreset = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除预设", role: .destructive) {
                    if let preset = pendingDeleteDNSPreset {
                        control.removeCustomDNSPreset(id: preset.id)
                    }
                    pendingDeleteDNSPreset = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteDNSPreset = nil
                }
            }
        }
    }

    // MARK: - 2. 系统代理总控卡片

    private var systemProxyControlCard: some View {
        let snap = control.proxySnapshot
        let activeTUN = appState.diagnostics.activeTunnels.first(where: \.isProxyTunnel)
        let hasTUNProxy = (activeTUN != nil) || (appState.diagnostics.detectedProxyModeLabel == "TUN")

        let (badgeLevel, badgeText): (InsightLevel, String) = {
            if snap.anyEnabled {
                return (.normal, "系统代理已开启 (\(snap.summaryLabel))")
            }
            if let tun = activeTUN {
                return (.normal, "TUN 隧道已接管 (\(tun.bsdName))")
            }
            if hasTUNProxy {
                return (.normal, "TUN 隧道已接管")
            }
            return (.notice, "系统代理未启用")
        }()

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DS.Colors.lan)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("macOS 系统代理总控台")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "此处修改的是 macOS「系统设置 › 网络 › 代理」中的系统级 HTTP/HTTPS/SOCKS5 参数，不会启动或退出 Clash / Surge 等第三方代理软件本身。",
                                id: "netctrl_hint_sysproxy"
                            )
                            DSStatusBadge(level: badgeLevel, customText: badgeText)
                        }
                        Text("管理当前网卡的系统级 HTTP / HTTPS / SOCKS5 代理参数（前提是本地代理软件已在对应端口运行）")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Button {
                        _ = control.copyTerminalProxyCommand()
                    } label: {
                        Label("复制终端代理命令", systemImage: "apple.terminal")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .dsPointingHand()
                    .fixedSize()

                    Toggle(
                        snap.anyEnabled ? "系统代理已开" : "开启系统代理",
                        isOn: Binding(
                            get: { snap.httpEnabled || snap.httpsEnabled || snap.socksEnabled },
                            set: { newVal in
                                let port = Int(proxyPortDraft) ?? control.preferredProxyPort
                                control.setUnifiedSystemProxy(enabled: newVal, host: proxyHostDraft, port: port)
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .dsPointingHand()
                    .fixedSize()
                }

                if hasTUNProxy && !snap.anyEnabled {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(DS.Colors.statusNormal)
                        Text(verbatim: "检测到代理工具已开启 TUN 虚拟网卡（\(activeTUN?.bsdName ?? "utun")）在内核层接管流量，当前已处于代理上网状态，无需重复打开「系统代理」开关。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Colors.statusNormal.opacity(0.09), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }

                HStack(spacing: DS.Space.sm) {
                    Text("本地代理端口地址")
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(.secondary)
                        .fixedSize()

                    TextField("127.0.0.1", text: $proxyHostDraft)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: 130)

                    Text("端口")
                        .font(DS.Typography.secondaryMedium)
                        .foregroundStyle(.secondary)
                        .fixedSize()

                    TextField("7897", text: $proxyPortDraft)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: 74)

                    ForEach([7897, 7890, 6152, 10808], id: \.self) { quickPort in
                        Button {
                            proxyPortDraft = String(quickPort)
                        } label: {
                            Text(verbatim: ":\(quickPort)")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .dsPointingHand()
                        .fixedSize()
                    }

                    Button("写入系统代理并开启") {
                        guard let port = Int(proxyPortDraft.trimmingCharacters(in: .whitespaces)),
                              (1...65535).contains(port) else {
                            control.showFeedback("代理端口无效，请输入 1 ~ 65535 之间的整数", isError: true)
                            return
                        }
                        control.setUnifiedSystemProxy(enabled: true, host: proxyHostDraft, port: port)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .dsPointingHand()
                    .fixedSize()

                    Spacer(minLength: 0)
                }

                Divider().opacity(0.5)

                // 高级折叠区：PAC 自动代理脚本与内网忽略域名（附清晰通俗说明）
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        withAnimation(DS.Motion.panelTransition) {
                            showPACAdvancedSection.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showPACAdvancedSection ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 12)
                            Text("高级选项：PAC 自动分流脚本与内网忽略域名")
                                .font(DS.Typography.secondaryMedium)
                                .foregroundStyle(.secondary)
                            if snap.autoProxyEnabled {
                                Text("PAC 已启用")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(DS.Colors.statusNormal)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(DS.Colors.statusNormal.opacity(0.14), in: Capsule())
                            }
                            Spacer()
                            Text(showPACAdvancedSection ? "收起" : "展开配置")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .dsPointingHand()

                    if showPACAdvancedSection {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("说明：PAC（代理自动配置脚本）用于公司内网或旧版代理客户端下发 `.pac` 分流规则网址，让浏览器判断哪些域名走代理；使用 Clash / Surge 等自带规则分流的工具时无需配置此项。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: DS.Space.sm) {
                                Text("PAC 脚本网址")
                                    .font(DS.Typography.secondaryMedium)
                                    .foregroundStyle(.secondary)
                                    .fixedSize()

                                TextField("示例：http://127.0.0.1:7890/proxy.pac", text: $pacURLDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)

                                Button(snap.autoProxyEnabled ? "关闭 PAC" : "启用 PAC") {
                                    control.setPACAutoProxy(enabled: !snap.autoProxyEnabled, url: pacURLDraft)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .dsPointingHand()
                                .fixedSize()

                                Button(showBypassEditor ? "收起忽略列表" : "编辑忽略域名 (\(snap.bypassDomains.count))") {
                                    showBypassEditor.toggle()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .dsPointingHand()
                                .fixedSize()
                            }

                            if showBypassEditor {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("不走系统代理的内网网段与本地地址（逗号分隔）：")
                                        .font(DS.Typography.secondary)
                                        .foregroundStyle(.secondary)
                                    HStack(spacing: DS.Space.xs) {
                                        TextField("127.0.0.1, localhost, *.local, 192.168.0.0/16", text: $bypassDomainsDraft)
                                            .textFieldStyle(.roundedBorder)
                                            .controlSize(.small)
                                        Button("保存忽略列表") {
                                            control.updateBypassDomains(bypassDomainsDraft)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .dsPointingHand()
                                        .fixedSize()
                                    }
                                }
                                .padding(10)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                        }
                        .padding(10)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                }
            }
        }
    }

    // MARK: - 3. 网卡参数急救箱与系统网络位置卡片

    private var interfaceAndLocationCard: some View {
        let svc = control.activeService
        let curIPv6 = svc?.ipv6Mode ?? .automatic
        let curMTU = svc?.mtu ?? 1500

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DS.Colors.upload)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("网卡参数急救与路由优先级")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "当 Clash / Surge / 企业 VPN 强退导致网页打不开（残留死代理或 198.18 劫持 DNS）时，点击右侧「VPN 强退断网急救」即可一键清代理、恢复 DHCP DNS 并刷缓存。",
                                id: "netctrl_hint_rescue"
                            )
                        }
                        Text("一键切换 IPv6、续租 DHCP、调整 MTU、切换系统网络位置及多网卡主次顺序")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    Button {
                        control.runVPNCrashFullEmergencyRescue()
                    } label: {
                        Label("VPN / 代理强退断网急救", systemImage: "cross.case.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DS.Colors.upload)
                    .controlSize(.small)
                    .disabled(control.isBusy)
                    .fixedSize()
                }

                // 快捷开关矩阵
                VStack(spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text("IPv6 协议模式")
                                    .font(DS.Typography.bodyMedium)
                                DSInfoHint(
                                    text: "部分老旧光猫或单栈代理节点未配置 IPv6 转发，会导致双栈网站优先尝试 IPv6 超时转圈 3~5 秒；临时改为「仅本地链路」可立竿见影提速。",
                                    id: "netctrl_hint_ipv6"
                                )
                            }
                            Text("部分宽带或代理环境下 IPv6 路由不通会导致网页加载缓慢，可临时关闭排障")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        DSSegmentedControl(
                            selection: Binding(
                                get: { curIPv6 },
                                set: { control.setIPv6Mode($0) }
                            ),
                            options: IPv6ConfigMode.allCases.map { DSSegmentedOption($0, $0.rawValue) }
                        )
                    }

                    Divider().opacity(0.45)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Wi‑Fi 电源、DHCP 续租与 MTU 帧长")
                                .font(DS.Typography.bodyMedium)
                            let shownSvcIP = svc?.ipv4Address.isEmpty == false ? maskIPIfNeeded(svc!.ipv4Address) : "未分配"
                            Text(verbatim: "当前网卡 \(svc?.bsdDevice ?? "en0") · IP \(shownSvcIP) · 当前 MTU \(curMTU)")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)

                        Button(control.wifiPowerOn ? "关闭 Wi‑Fi…" : "开启 Wi‑Fi") {
                            if control.wifiPowerOn {
                                showTurnOffWiFiConfirm = true
                            } else {
                                control.setWiFiPower(true)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .confirmationDialog(
                            "确认关闭本机 Wi‑Fi 无线电源？",
                            isPresented: $showTurnOffWiFiConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("关闭 Wi‑Fi", role: .destructive) {
                                control.setWiFiPower(false)
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("若当前未连接有线以太网，关闭 Wi‑Fi 将立即中断网络连接。")
                        }

                        Button("DHCP 重新续租") {
                            control.renewDHCPLease()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()

                        Menu {
                            Button("标准以太网 / Wi‑Fi (1500)") { control.setInterfaceMTU(1500) }
                            Button("PPPoE 光猫拨号优化 (1492)") { control.setInterfaceMTU(1492) }
                            Button("WireGuard / VPN 隧道防分片 (1420)") { control.setInterfaceMTU(1420) }
                            Button("高兼容保守排障 (1400)") { control.setInterfaceMTU(1400) }
                        } label: {
                            Text("MTU: \(curMTU)")
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    Divider().opacity(0.45)

                    // 系统网络位置切换与新建
                    HStack(spacing: DS.Space.xs) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("macOS 系统网络位置 (Location)")
                                .font(DS.Typography.bodyMedium)
                            Text("按办公/居家隔离整套 IP、DNS 与代理系统级配置文件")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)

                        Menu {
                            ForEach(control.networkLocations, id: \.self) { loc in
                                Button {
                                    control.switchSystemNetworkLocation(loc)
                                } label: {
                                    if loc == control.currentSystemLocation {
                                        Label(loc, systemImage: "checkmark")
                                    } else {
                                        Text(verbatim: loc)
                                    }
                                }
                            }
                        } label: {
                            Text(verbatim: "位置：\(control.currentSystemLocation)")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .controlSize(.small)
                        .fixedSize()

                        TextField("新位置名称", text: $newLocationName)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 110)

                        Button("新建位置") {
                            control.createSystemNetworkLocation(newLocationName)
                            newLocationName = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }

                if control.services.count > 1 {
                    Divider().opacity(0.5)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("多网卡服务优先级顺序（同时连接有线与 Wi‑Fi 时，排第 1 的网卡承载默认流量）")
                            .font(DS.Typography.secondaryMedium)
                            .foregroundStyle(.secondary)

                        ForEach(control.services.prefix(5)) { item in
                            HStack(spacing: 8) {
                                Text(verbatim: "#\(item.orderIndex)")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(item.orderIndex == 1 ? DS.Colors.download : .secondary)
                                    .frame(width: 24, alignment: .leading)

                                Text(verbatim: item.serviceName)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)

                                Text(verbatim: item.bsdDevice)
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(DS.Colors.subtleFill(colorScheme), in: Capsule())

                                if !item.ipv4Address.isEmpty {
                                    Text(verbatim: maskIPIfNeeded(item.ipv4Address))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(DS.Colors.statusNormal)
                                }

                                Spacer()

                                if item.orderIndex == 1 {
                                    Text("当前首选")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(DS.Colors.download)
                                } else {
                                    Button("设为首选") {
                                        control.promoteServiceToTopPriority(item.serviceName)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .fixedSize()
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    // MARK: - 4. SSID 场景自动化规则卡片

    private var ssidAutomationCard: some View {
        let curSSID = appState.activeLocation?.ssid ?? ""
        let maskedCurSSID = Fmt.maskSSID(curSSID, masked: appState.settings.maskPublicIPs)
        let addRuleAction = {
            let targetSSID = ruleMatchHotspot ? "__HOTSPOT__" : ruleSSIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !targetSSID.isEmpty else {
                control.showFeedback("请输入要匹配的 Wi‑Fi 名称或勾选手机热点", isError: true)
                return
            }
            let rule = SSIDAutomationRule(
                id: "ssid_\(targetSSID.lowercased())",
                matchSSID: targetSSID,
                isEnabled: true,
                dnsPresetId: ruleDNSPresetId == "__KEEP__" ? nil : ruleDNSPresetId,
                proxyAction: ruleProxyAction,
                localProxyPort: Int(ruleProxyPortText) ?? control.preferredProxyPort
            )
            control.upsertSSIDRule(rule)
            ruleSSIDInput = ""
            control.showFeedback("已保存场景规则：\(rule.displayTrigger)")
        }

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "wifi.router")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DS.Colors.statusNormal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("按 Wi‑Fi / 热点自动切换配置")
                            .font(DS.Typography.sectionTitle)
                        Text("切换无线网络时自动套用指定的 DNS 方案与系统代理开关（如连公司内网自动切内网 DNS、连热点自动关代理）")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }

                if !appState.toolbox.wifiLocationAuthorized {
                    HStack(spacing: 8) {
                        Image(systemName: "location.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(DS.Colors.statusNotice)
                        Text("macOS 需要定位服务权限才能向应用返回真实 Wi‑Fi 名称 (SSID)，否则仅可匹配任意手机热点。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Button(appState.toolbox.wifiLocationNotDetermined ? "授权定位权限" : "打开定位设置…") {
                            appState.toolbox.requestWiFiSSIDAuthorization(autoPromptOnly: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }
                    .padding(8.5)
                    .background(DS.Colors.statusNotice.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(DS.Colors.statusNotice.opacity(0.28), lineWidth: 0.8)
                    )
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.Space.xs) {
                        ssidTriggerEditorControls(curSSID: curSSID, maskedCurSSID: maskedCurSSID)
                        ssidActionPickersAndButton(onAdd: addRuleAction)
                        Spacer(minLength: 0)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: DS.Space.xs) {
                            ssidTriggerEditorControls(curSSID: curSSID, maskedCurSSID: maskedCurSSID)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: DS.Space.xs) {
                            ssidActionPickersAndButton(onAdd: addRuleAction)
                            Spacer(minLength: 0)
                        }
                    }
                }

                if control.ssidRules.isEmpty {
                    Text("暂未配置自动化规则。添加后每次网络环境变更将自动执行对应操作。")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(spacing: 6) {
                        ForEach(control.ssidRules) { rule in
                            let dnsLabel = rule.dnsPresetId.flatMap { id in control.allDNSPresets.first(where: { $0.id == id })?.name } ?? "保持原 DNS"
                            let shownTrigger: String = {
                                guard appState.settings.maskPublicIPs,
                                      !rule.matchSSID.isEmpty,
                                      rule.matchSSID != "__HOTSPOT__" else {
                                    return rule.displayTrigger
                                }
                                return rule.displayTrigger.replacingOccurrences(
                                    of: rule.matchSSID,
                                    with: Fmt.maskSSID(rule.matchSSID, masked: true)
                                )
                            }()
                            HStack(spacing: 10) {
                                Toggle("", isOn: Binding(
                                    get: { rule.isEnabled },
                                    set: { val in
                                        var updated = rule
                                        updated.isEnabled = val
                                        control.upsertSSIDRule(updated)
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)

                                Text(verbatim: shownTrigger)
                                    .font(.system(size: 12, weight: .semibold))

                                Text(verbatim: "→ DNS: \(dnsLabel) · 代理: \(rule.proxyAction.rawValue)")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                Spacer()

                                Button {
                                    pendingDeleteSSIDRuleID = rule.id
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("删除自动化场景规则")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        }
                    }
                }
            }
            .confirmationDialog(
                "确认删除该自动化场景规则？",
                isPresented: Binding(
                    get: { pendingDeleteSSIDRuleID != nil },
                    set: { if !$0 { pendingDeleteSSIDRuleID = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除规则", role: .destructive) {
                    if let id = pendingDeleteSSIDRuleID {
                        control.deleteSSIDRule(id: id)
                    }
                    pendingDeleteSSIDRuleID = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteSSIDRuleID = nil
                }
            }
        }
    }

    @ViewBuilder
    private func ssidTriggerEditorControls(curSSID: String, maskedCurSSID: String) -> some View {
        Toggle("匹配任意手机热点", isOn: $ruleMatchHotspot)
            .toggleStyle(.checkbox)
            .font(DS.Typography.secondary)
            .fixedSize()

        if !ruleMatchHotspot {
            TextField("Wi‑Fi 名称 (SSID)", text: $ruleSSIDInput)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 145)

            if !curSSID.isEmpty {
                Button("填入当前 (\(maskedCurSSID))") {
                    ruleSSIDInput = curSSID
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func ssidActionPickersAndButton(onAdd: @escaping () -> Void) -> some View {
        Picker("DNS", selection: $ruleDNSPresetId) {
            Text("不修改 DNS").tag("__KEEP__")
            ForEach(control.allDNSPresets) { p in
                Text(p.name).tag(p.id)
            }
        }
        .controlSize(.small)
        .frame(width: 165)

        Picker("代理", selection: $ruleProxyAction) {
            ForEach(SSIDProxyRuleAction.allCases) { act in
                Text(act.rawValue).tag(act)
            }
        }
        .controlSize(.small)
        .frame(width: 165)

        Button("添加规则", action: onAdd)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize()
    }

    // MARK: - 5. 内置多方案 /etc/hosts 可视化管理器

    private var hostsManagerCard: some View {
        let conflicts = control.detectHostsConflicts()
        let selectedIdx = control.hostsProfiles.firstIndex(where: { $0.id == selectedHostsProfileID }) ?? control.hostsProfiles.indices.first

        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: "doc.text.below.ecg")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("多方案 Hosts 域名映射管理")
                            .font(DS.Typography.sectionTitle)
                        Text("支持多套开发/测试环境方案叠加开关，安全隔离原系统 /etc/hosts 内容并自动刷新解析缓存")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Button(showUnmanagedHostsPreview ? "隐藏原系统记录" : "查看原系统 Hosts") {
                        showUnmanagedHostsPreview.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button {
                        control.applyHostsProfilesToSystem()
                    } label: {
                        Label("应用到系统 Hosts", systemImage: "checkmark.shield.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 27)
                            .background(DS.Colors.downloadGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                if !conflicts.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(conflicts, id: \.self) { msg in
                            HStack(spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(DS.Colors.statusNotice)
                                Text(verbatim: "冲突提示：\(msg)")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(DS.Colors.statusNotice)
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Colors.statusNotice.opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }

                HStack(alignment: .top, spacing: DS.Space.md) {
                    // 左侧方案列表
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(control.hostsProfiles) { profile in
                            let isCurrent = (selectedIdx != nil && control.hostsProfiles[selectedIdx!].id == profile.id)
                            HStack(spacing: 7) {
                                Toggle("", isOn: Binding(
                                    get: { profile.isEnabled },
                                    set: { val in
                                        var p = profile
                                        p.isEnabled = val
                                        p.updatedAt = Date()
                                        control.updateHostsProfile(p)
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.checkbox)

                                Button {
                                    selectedHostsProfileID = profile.id
                                } label: {
                                    Text(verbatim: profile.name)
                                        .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .dsPointingHand()

                                if control.hostsProfiles.count > 1 {
                                    Button {
                                        pendingDeleteHostsProfileID = profile.id
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .dsPointingHand()
                                    .accessibilityLabel("删除 Hosts 方案 \(profile.name)")
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6.5)
                            .background(
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .fill(isCurrent ? DS.Colors.download.opacity(0.15) : DS.Colors.subtleFill(colorScheme))
                            )
                        }

                        HStack(spacing: 5) {
                            TextField("新方案名…", text: $newHostsProfileName)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                            Button {
                                let newID = control.addHostsProfile(name: newHostsProfileName)
                                selectedHostsProfileID = newID
                                newHostsProfileName = ""
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .bold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                            .accessibilityLabel("新建 Hosts 方案")
                        }
                    }
                    .frame(width: 196)

                    // 右侧方案文本编辑器
                    if let idx = selectedIdx {
                        let currentProfile = control.hostsProfiles[idx]
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(verbatim: "编辑方案：\(currentProfile.name)")
                                    .font(DS.Typography.secondaryMedium)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("格式：IP 地址 + 空格 + 域名（# 开头为注释）")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                            }

                            TextEditor(text: Binding(
                                get: { control.hostsProfiles[idx].content },
                                set: { newText in
                                    var updated = control.hostsProfiles[idx]
                                    updated.content = newText
                                    updated.updatedAt = Date()
                                    control.updateHostsProfile(updated)
                                }
                            ))
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 156, maxHeight: 220)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                            )
                        }
                        .frame(maxWidth: .infinity)
                    }
                }

                if showUnmanagedHostsPreview {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("系统 /etc/hosts 基础保留内容（只读保护，不会被覆盖）：")
                            .font(DS.Typography.secondaryMedium)
                            .foregroundStyle(.secondary)
                        Text(verbatim: control.systemHostsUnmanagedPreview)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                }
            }
            .confirmationDialog(
                "确认删除该 Hosts 方案？",
                isPresented: Binding(
                    get: { pendingDeleteHostsProfileID != nil },
                    set: { if !$0 { pendingDeleteHostsProfileID = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除方案", role: .destructive) {
                    if let id = pendingDeleteHostsProfileID {
                        control.deleteHostsProfile(id: id)
                        selectedHostsProfileID = control.hostsProfiles.first?.id ?? ""
                    }
                    pendingDeleteHostsProfileID = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteHostsProfileID = nil
                }
            }
        }
    }

    // MARK: - 6. macOS 系统共享、防火墙与开发冲突端口透视卡片

    private var systemSharingAndFirewallCard: some View {
        let wifiMAC = appState.diagnostics.wifiDetail.macAddress
        let shownWifiMAC = Fmt.maskMAC(wifiMAC, masked: appState.settings.maskPublicIPs)
        return DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    Image(systemName: "lock.desktopcomputer")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DS.Colors.download)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("macOS 系统共享服务、应用防火墙与开发端口冲突透视")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "排查本地 5000 端口被隔空播放占用、公共 Wi‑Fi 下 SSH/SMB 共享裸奔以及系统应用防火墙开关状态，点击右侧按钮可直达系统设置。",
                                id: "netctrl_hint_sharing"
                            )
                        }
                        Text(verbatim: "应用防火墙：\(control.appFirewallEnabled == true ? "已开启保护" : (control.appFirewallEnabled == false ? "未开启（公共 Wi‑Fi 建议开启）" : "检测中"))"
                             + (wifiMAC.isEmpty ? "" : " · 当前 Wi‑Fi 硬件/私有 MAC：\(shownWifiMAC)"))
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    if let fwURL = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                        Button("防火墙与私有地址设置…") {
                            NSWorkspace.shared.open(fwURL)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    Button {
                        control.refreshSystemSharingAuditAsync()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel("刷新系统共享与防火墙状态")
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(control.systemSharingItems) { item in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: item.title)
                                        .font(.system(size: 12, weight: .bold))
                                    Text(verbatim: item.portLabel)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Text(verbatim: item.impactNote)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            VStack(alignment: .trailing, spacing: 5) {
                                DSStatusBadge(
                                    level: item.isListening ? .notice : .normal,
                                    customText: item.isListening ? "已开启监听" : "已关闭"
                                )
                                if let url = URL(string: item.settingsURLString) {
                                    Button("系统设置") {
                                        NSWorkspace.shared.open(url)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .fixedSize()
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                        )
                    }
                }
            }
        }
    }
}

import AppKit
import SwiftUI

/// 全能网络排障与无线局域网工具箱：复活并全面超越经典 Network Utility
struct ToolboxPageView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var toolbox: NetworkToolboxService
    @ObservedObject private var doctor: NetworkDoctorService
    @Environment(\.colorScheme) private var colorScheme

    enum ToolKind: String, CaseIterable, Identifiable {
        case doctor = "排障医生"
        case mtr = "MTR 追踪"
        case dnsDiff = "DNS 对比"
        case httpSSL = "HTTP 证书"
        case ports = "端口转发"
        case route = "路由分流"
        case wifi = "Wi‑Fi 信道"
        case lanWoL = "局域网/WoL"
        case whoisSubnet = "WHOIS/子网"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .doctor: return "stethoscope"
            case .mtr: return "point.bottomleft.forward.to.point.topright.scurvepath"
            case .dnsDiff: return "magnifyingglass.circle"
            case .httpSSL: return "lock.shield"
            case .ports: return "door.left.hand.open"
            case .route: return "arrow.triangle.swap"
            case .wifi: return "wifi.circle"
            case .lanWoL: return "power.circle"
            case .whoisSubnet: return "number.square"
            }
        }
    }

    @State private var selectedTool: ToolKind

    // 各子工具输入状态
    @State private var mtrTarget: String = "github.com"
    @State private var dnsDomain: String = "github.com"
    @State private var dnsRecordType: DNSQueryRecordType = .A
    @State private var httpURLInput: String = "https://www.apple.com"

    @State private var portHostInput: String = "127.0.0.1"
    @State private var portListInput: String = "22, 80, 443, 3000, 3306, 5432, 6379, 7890, 8080"
    @State private var pfTitleInput: String = ""
    @State private var pfListenPortText: String = "8080"
    @State private var pfTargetHostText: String = "127.0.0.1"
    @State private var pfTargetPortText: String = "3000"

    @State private var routeQueryTarget: String = "api.openai.com"
    @State private var routeFamilyFilter: String = "IPv4"

    @State private var wolNameInput: String = ""
    @State private var wolMACInput: String = ""
    @State private var wolIPInput: String = ""

    @State private var whoisInput: String = "apple.com"
    @State private var cidrInput: String = "192.168.31.107/24"
    @State private var showRawWhois: Bool = false
    @State private var pendingDeletePFRuleID: String? = nil
    @State private var pendingDeleteLANFavID: String? = nil
    @State private var copiedBonjourID: String? = nil

    init(appState: AppState, initialTool: ToolKind = .doctor) {
        self.appState = appState
        self._toolbox = ObservedObject(wrappedValue: appState.toolbox)
        self._doctor = ObservedObject(wrappedValue: appState.networkDoctor)
        self._selectedTool = State(initialValue: appState.requestedToolboxTab ?? initialTool)
    }

    private func maskIPIfNeeded(_ raw: String) -> String {
        Fmt.maskIP(raw, masked: appState.settings.maskPublicIPs)
    }

    private var emptyToolboxFilterPlaceholder: some View {
        HStack(spacing: DS.Space.sm) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text("无匹配筛选结果")
                .font(DS.Typography.secondaryMedium)
                .foregroundStyle(.secondary)
            Spacer()
            Button("清除筛选") {
                appState.toolboxSearchText = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
    }

    var body: some View {
        VStack(spacing: 0) {
            toolSelectorBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    if let toast = toolbox.toastBanner {
                        toastView(toast.message, isError: toast.isError)
                    }

                    switch selectedTool {
                    case .doctor:
                        networkDoctorSection
                    case .mtr:
                        mtrToolSection
                    case .dnsDiff:
                        dnsDiffToolSection
                    case .httpSSL:
                        httpWaterfallToolSection
                    case .ports:
                        portProbeAndForwardSection
                    case .route:
                        routeInspectorSection
                    case .wifi:
                        wifiChannelAnalyzerSection
                    case .lanWoL:
                        lanAndWakeOnLANSection
                    case .whoisSubnet:
                        whoisAndSubnetSection
                    }
                }
                .padding(DS.Space.md)
            }
        }
        .onAppear {
            let explicitReq = appState.requestedToolboxTab
            if let req = explicitReq {
                selectedTool = req
                appState.requestedToolboxTab = nil
            }
            let isAutomatedCapture = CommandLine.arguments.contains("--render-v4-screens")
                || CommandLine.arguments.contains("--verify-hover-layout")
            if explicitReq == .doctor && !isAutomatedCapture && !doctor.isDiagnosing {
                doctor.runSmartDiagnosis(appState: appState)
            } else if selectedTool == .route && toolbox.routingTable.isEmpty {
                toolbox.refreshSystemRoutingTable()
            } else if selectedTool == .lanWoL && toolbox.discoveredLANDevices.isEmpty {
                toolbox.scanLANDevices(localIP: appState.networkSummary.localIP)
                doctor.scanBonjourServices()
            }
        }
        .onDisappear {
            toolbox.stopVisualMTR()
        }
        .onChange(of: appState.requestedToolboxTab) { _, req in
            if let req {
                selectedTool = req
                appState.requestedToolboxTab = nil
                if req == .doctor {
                    doctor.runSmartDiagnosis(appState: appState)
                }
            }
        }
        .onChange(of: selectedTool) { _, newTool in
            if newTool == .route && toolbox.routingTable.isEmpty {
                toolbox.refreshSystemRoutingTable()
            } else if newTool == .wifi {
                let isAutomatedCapture = CommandLine.arguments.contains("--render-v4-screens")
                    || CommandLine.arguments.contains("--verify-hover-layout")
                if !isAutomatedCapture && toolbox.wifiLocationNotDetermined {
                    toolbox.requestWiFiSSIDAuthorization(autoPromptOnly: true)
                }
                if toolbox.scannedWiFiList.isEmpty {
                    toolbox.scanWiFiChannels()
                }
            } else if newTool == .lanWoL {
                if toolbox.discoveredLANDevices.isEmpty {
                    toolbox.scanLANDevices(localIP: appState.networkSummary.localIP)
                }
                if doctor.bonjourServices.isEmpty {
                    doctor.scanBonjourServices()
                }
            } else if newTool == .whoisSubnet {
                let curIP = appState.networkSummary.localIP
                if curIP.contains(".") && cidrInput == "192.168.31.107/24" {
                    let prefix = curIP.hasPrefix("172.20.10.") ? 28 : 24
                    cidrInput = "\(curIP)/\(prefix)"
                    doctor.updateSubnetCalculation(cidrInput: cidrInput)
                }
            }
        }
    }

    private var toolSelectorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(ToolKind.allCases) { tool in
                    DSFilterPill(
                        title: tool.rawValue,
                        isSelected: selectedTool == tool
                    ) {
                        selectedTool = tool
                    }
                    .focusEffectDisabled()
                }
            }
            .padding(.horizontal, DS.Space.md)
            .frame(height: 40)
        }
    }

    private func toastView(_ text: String, isError: Bool) -> some View {
        let tint = isError ? DS.Colors.statusAnomaly : DS.Colors.statusNormal
        return HStack(spacing: DS.Space.xs) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(tint)
            Text(verbatim: text)
                .font(DS.Typography.secondaryMedium)
            Spacer()
        }
        .padding(DS.Space.sm)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
    }

    private func quickPresetRow(title: String = "快捷目标：", items: [String], onPick: @escaping (String) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize()
            ForEach(items, id: \.self) { item in
                Button(item) {
                    onPick(item)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .dsPointingHand()
                .fixedSize()
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 1. 可视化路由追踪 MTR

    private var mtrToolSection: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("可视化路由追踪 (MTR / Traceroute)")
                            .font(DS.Typography.sectionTitle)
                        Text("逐跳探测从本机网关、城域网、骨干出口到目标机房的实时延迟、抖动、丢包率与归属地")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("绕过代理直连追踪", isOn: $toolbox.mtrBypassProxy)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(DS.Typography.secondary)
                        .disabled(toolbox.isRunningMTR)
                        .dsPointingHand()
                        .fixedSize()
                }

                HStack(spacing: DS.Space.xs) {
                    TextField("输入目标域名或 IP（如 github.com / 1.1.1.1）", text: $mtrTarget)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .onSubmit {
                            toolbox.startVisualMTR(target: mtrTarget, diagnostics: appState.diagnostics)
                        }

                    if toolbox.isRunningMTR {
                        Button("停止") {
                            toolbox.stopVisualMTR()
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                    } else {
                        Button {
                            toolbox.startVisualMTR(target: mtrTarget, diagnostics: appState.diagnostics)
                        } label: {
                            Label("开始追踪", systemImage: "play.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 28)
                                .background(DS.Colors.downloadGradient, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .fixedSize()
                    }
                }

                quickPresetRow(items: ["223.5.5.5", "1.1.1.1", "www.baidu.com", "github.com", "api.openai.com"]) { pick in
                    mtrTarget = pick
                    toolbox.startVisualMTR(target: pick, diagnostics: appState.diagnostics)
                }

                if !toolbox.mtrStatusText.isEmpty {
                    HStack(spacing: 6) {
                        if toolbox.isRunningMTR {
                            ProgressView().controlSize(.mini)
                        }
                        Text(verbatim: toolbox.mtrStatusText)
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                }

                if toolbox.mtrHops.isEmpty && !toolbox.isRunningMTR {
                    HStack(spacing: DS.Space.md) {
                        mtrGuideBadge(icon: "house.fill", title: "1. 本地网关与光猫", desc: "检查首跳延迟与内网无线丢包")
                        mtrGuideBadge(icon: "building.2.fill", title: "2. 城域网与骨干出口", desc: "识别晚高峰运营商拥塞跳点")
                        mtrGuideBadge(icon: "globe.asia.australia.fill", title: "3. 国际海缆与机房", desc: "逐跳标注国家地区与平均抖动")
                    }
                    .padding(.top, 4)
                }

                if !toolbox.mtrHops.isEmpty {
                    let q = appState.toolboxSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let visibleHops = q.isEmpty ? toolbox.mtrHops : toolbox.mtrHops.filter {
                        $0.ipAddress.lowercased().contains(q)
                            || $0.hostname.lowercased().contains(q)
                            || $0.stageHint.lowercased().contains(q)
                    }
                    let maxAvg = max(50.0, toolbox.mtrHops.compactMap(\.avgMs).max() ?? 100.0)
                    if visibleHops.isEmpty && !q.isEmpty {
                        emptyToolboxFilterPlaceholder
                    } else {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                Text("跳数").frame(width: 34, alignment: .leading)
                                Text("路由节点 IP / 主机名").frame(minWidth: 165, maxWidth: .infinity, alignment: .leading)
                                Text("归属地 / 阶段").frame(width: 175, alignment: .leading)
                                Text("丢包").frame(width: 50, alignment: .trailing)
                                Text("平均延迟").frame(width: 135, alignment: .trailing)
                                Text("最小 / 最大 / 抖动").frame(width: 130, alignment: .trailing)
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(DS.Colors.subtleFill(colorScheme))

                            ForEach(visibleHops) { hop in
                                let geo = hop.ipAddress == "*" ? nil : appState.diagnostics.cachedGeoBadge(for: hop.ipAddress)
                                Divider().opacity(0.35)
                                HStack(spacing: 8) {
                                    Text(verbatim: "#\(hop.hopNumber)")
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 34, alignment: .leading)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: hop.ipAddress == "*" ? "* (不响应 ICMP)" : maskIPIfNeeded(hop.ipAddress))
                                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                                            .foregroundStyle(hop.ipAddress == "*" ? .tertiary : .primary)
                                            .lineLimit(1)
                                        if !hop.hostname.isEmpty && hop.hostname != hop.ipAddress {
                                            Text(verbatim: maskIPIfNeeded(hop.hostname))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(minWidth: 165, maxWidth: .infinity, alignment: .leading)

                                    HStack(spacing: 4) {
                                        if let geo, !geo.displayText.isEmpty {
                                            Text(verbatim: geo.displayText)
                                                .font(.system(size: 10.5, weight: .medium))
                                                .lineLimit(1)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(DS.Colors.subtleFill(colorScheme), in: Capsule())
                                        }
                                        Text(verbatim: hop.stageHint)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(width: 175, alignment: .leading)
                                    .clipped()

                                    Text(verbatim: hop.ipAddress == "*" ? "—" : String(format: "%.0f%%", hop.lossPercent))
                                        .font(.system(size: 11.5, weight: hop.lossPercent > 0 ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(hop.ipAddress == "*" ? Color.secondary.opacity(0.55) : (hop.lossPercent >= 25 ? DS.Colors.statusAnomaly : (hop.lossPercent > 0 ? DS.Colors.statusNotice : DS.Colors.statusNormal)))
                                        .frame(width: 50, alignment: .trailing)

                                    HStack(spacing: 6) {
                                        if let avg = hop.avgMs {
                                            GeometryReader { g in
                                                ZStack(alignment: .trailing) {
                                                    Capsule().fill(Color.primary.opacity(0.06))
                                                    Capsule()
                                                        .fill(avg > 150 ? DS.Colors.statusNotice : DS.Colors.download)
                                                        .frame(width: max(4, g.size.width * min(1.0, avg / maxAvg)))
                                                }
                                            }
                                            .frame(width: 56, height: 5)
                                            Text(String(format: "%.1f ms", avg))
                                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(.primary)
                                        } else {
                                            Text("—").font(DS.Typography.monoCaption).foregroundStyle(.tertiary)
                                        }
                                    }
                                    .frame(width: 135, alignment: .trailing)

                                    Text(verbatim: {
                                        guard let mn = hop.minMs, let mx = hop.maxMs else { return "—" }
                                        let jit = hop.jitterMs.map { String(format: "±%.1f", $0) } ?? "—"
                                        return String(format: "%.0f/%.0f (%@)", mn, mx, jit)
                                    }())
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 130, alignment: .trailing)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                        )
                    }
                }
            }
        }
    }

    // MARK: - 2. 多路 DNS 深度查询与防污染对比

    private var dnsDiffToolSection: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("多路 DNS 深度解析与污染对比")
                        .font(DS.Typography.sectionTitle)
                    Text("并发向系统默认 DNS、阿里、腾讯、Cloudflare 与 Google 发起原生查询，秒级识别域名劫持、污染或 Fake-IP 分流")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: DS.Space.xs) {
                    TextField("输入要查询的域名（如 github.com / openai.com）", text: $dnsDomain)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .onSubmit {
                            toolbox.runDNSComparison(domain: dnsDomain, recordType: dnsRecordType)
                        }

                    DSSegmentedControl(
                        selection: $dnsRecordType,
                        options: DNSQueryRecordType.allCases.map { DSSegmentedOption($0, $0.rawValue) }
                    )

                    Button {
                        toolbox.runDNSComparison(domain: dnsDomain, recordType: dnsRecordType)
                    } label: {
                        HStack(spacing: 5) {
                            if toolbox.isQueryingDNS { ProgressView().controlSize(.mini) }
                            Text("对比查询")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 28)
                        .background(DS.Colors.downloadGradient, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                quickPresetRow(items: ["github.com", "www.google.com", "api.openai.com", "www.qq.com", "apple.com"]) { pick in
                    dnsDomain = pick
                    toolbox.runDNSComparison(domain: pick, recordType: dnsRecordType)
                }

                if !toolbox.dnsDiffVerdict.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(DS.Colors.download)
                        Text(verbatim: toolbox.dnsDiffVerdict)
                            .font(DS.Typography.secondaryMedium)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Colors.download.opacity(0.10), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }

                if !toolbox.dnsDiffResults.isEmpty {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(toolbox.dnsDiffResults) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(verbatim: item.resolverName)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Text(verbatim: maskIPIfNeeded(item.resolverIP))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let ms = item.latencyMs {
                                        Text(String(format: "%.1f ms", ms))
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(DS.Colors.statusNormal)
                                    } else {
                                        Text("超时")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(DS.Colors.statusAnomaly)
                                    }
                                }

                                if let tag = item.noteTag {
                                    Text(verbatim: tag)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(DS.Colors.statusNotice)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(DS.Colors.statusNotice.opacity(0.14), in: Capsule())
                                }

                                if item.records.isEmpty {
                                    Text(verbatim: item.latencyMs == nil ? "未收到上游响应" : "无记录 (\(item.rcodeText))")
                                        .font(DS.Typography.secondary)
                                        .foregroundStyle(.tertiary)
                                } else {
                                    VStack(alignment: .leading, spacing: 3) {
                                        ForEach(item.records.prefix(5), id: \.self) { rec in
                                            Text(verbatim: maskIPIfNeeded(rec))
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .textSelection(.enabled)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous)
                                    .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - 3. HTTP/HTTPS 分阶段握手瀑布与 SSL 证书体检

    private var httpWaterfallToolSection: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("HTTP / HTTPS 分阶段握手瀑布与证书体检")
                        .font(DS.Typography.sectionTitle)
                    Text("精确拆解 DNS 解析、TCP 连接、TLS 加密握手、首字节等待 (TTFB) 与证书剩余有效期")
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: DS.Space.xs) {
                    TextField("https://www.apple.com", text: $httpURLInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .onSubmit {
                            toolbox.runHTTPInspection(rawURL: httpURLInput)
                        }

                    Button {
                        toolbox.runHTTPInspection(rawURL: httpURLInput)
                    } label: {
                        HStack(spacing: 5) {
                            if toolbox.isProbingHTTP { ProgressView().controlSize(.mini) }
                            Text("发起诊断")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 28)
                        .background(DS.Colors.downloadGradient, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                quickPresetRow(items: ["https://www.apple.com", "https://github.com", "https://www.qq.com", "https://cloudflare.com"]) { pick in
                    httpURLInput = pick
                    toolbox.runHTTPInspection(rawURL: pick)
                }

                if let res = toolbox.httpResult {
                    if let err = res.errorMessage {
                        toastView("请求失败：\(err)", isError: true)
                    } else {
                        // 核心指标概览行
                        HStack(spacing: 10) {
                            httpMetricBox(
                                label: "HTTP 状态",
                                value: "\(res.statusCode)",
                                sub: res.protocolName.uppercased(),
                                tint: (200..<400).contains(res.statusCode) ? DS.Colors.statusNormal : DS.Colors.statusNotice
                            )
                            httpMetricBox(
                                label: "总响应耗时",
                                value: String(format: "%.0f ms", res.totalMs),
                                sub: "远端 \(maskIPIfNeeded(res.remoteAddress))",
                                tint: DS.Colors.download
                            )
                            httpMetricBox(
                                label: "加密协议与证书",
                                value: res.tlsVersion,
                                sub: res.certIssuer,
                                tint: DS.Colors.lan
                            )
                            httpMetricBox(
                                label: "证书到期日",
                                value: res.certDaysRemaining.map { "\($0) 天后" } ?? res.certValidUntil,
                                sub: res.certValidUntil,
                                tint: (res.certDaysRemaining ?? 99) < 14 ? DS.Colors.statusAnomaly : DS.Colors.statusNormal
                            )
                        }

                        // 分阶段耗时瀑布条
                        let total = max(1.0, res.totalMs)
                        let stages: [(name: String, ms: Double, color: Color)] = [
                            ("DNS 解析", res.dnsMs, DS.Colors.lan),
                            ("TCP 三次握手", res.tcpMs, DS.Colors.download),
                            ("TLS 安全握手", res.tlsMs, DS.Colors.categoryAI),
                            ("发送 HTTP 请求", res.requestSendMs, DS.Colors.categoryBrowser),
                            ("等待首字节 (TTFB)", res.ttfbMs, DS.Colors.upload),
                            ("响应内容传输", res.transferMs, DS.Colors.statusNormal),
                        ]

                        VStack(alignment: .leading, spacing: 8) {
                            Text("连接阶段耗时瀑布分解")
                                .font(DS.Typography.secondaryMedium)
                                .foregroundStyle(.secondary)

                            ForEach(Array(stages.enumerated()), id: \.offset) { idx, st in
                                let startFrac = stages.prefix(idx).reduce(0.0) { $0 + $1.ms } / total
                                let widthFrac = max(0.015, st.ms / total)
                                HStack(spacing: 10) {
                                    Text(st.name)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .frame(width: 120, alignment: .leading)

                                    GeometryReader { g in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.primary.opacity(0.06))
                                            Capsule()
                                                .fill(st.color)
                                                .frame(width: max(5, g.size.width * min(1.0, widthFrac)))
                                                .offset(x: min(max(0, g.size.width - 6), g.size.width * startFrac))
                                        }
                                    }
                                    .frame(height: 8)

                                    Text(String(format: "%.1f ms", st.ms))
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .frame(width: 74, alignment: .trailing)
                                }
                            }
                        }
                        .padding(12)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                    }
                }
            }
        }
    }

    private func mtrGuideBadge(icon: String, title: String, desc: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(DS.Colors.download)
                .frame(width: 24, height: 24)
                .background(DS.Colors.download.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(desc)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .frame(maxWidth: .infinity)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
    }

    private func httpMetricBox(label: String, value: String, sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
            Text(verbatim: sub)
                .font(DS.Typography.monoCaption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
    }

    // MARK: - 4. TCP 端口连通性探测 & 本机端口转发

    private var portProbeAndForwardSection: some View {
        VStack(spacing: DS.Space.md) {
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text("远端 / 内网 TCP 端口连通性探测")
                                    .font(DS.Typography.sectionTitle)
                                DSInfoHint(
                                    text: "开启 Clash TUN 等虚拟网卡时，未绑定的连接会被代理在本地 0.5ms 代答握手导致误报全端口开放；默认绑定物理网卡直连即可测出远端服务器真实的端口开放状态。",
                                    id: "tb_hint_portscan"
                                )
                            }
                            Text("并发实测目标主机多个端口的真实开放状态与 TCP 握手耗时（支持单端口与区间如 8000-8010）")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("绕过代理直连实测", isOn: $toolbox.portScanBypassProxy)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(DS.Typography.secondary)
                            .disabled(toolbox.isProbingPorts)
                            .dsPointingHand()
                            .fixedSize()
                    }

                    HStack(spacing: DS.Space.xs) {
                        TextField("目标主机 / IP", text: $portHostInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 175)
                            .onSubmit {
                                let primaryBSD = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).bsdName
                                toolbox.runPortScan(host: portHostInput, portsInput: portListInput, preferredPhysicalBSD: primaryBSD)
                            }

                        TextField("端口列表（如 22, 80, 443, 3306, 8080）", text: $portListInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .onSubmit {
                                let primaryBSD = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).bsdName
                                toolbox.runPortScan(host: portHostInput, portsInput: portListInput, preferredPhysicalBSD: primaryBSD)
                            }

                        Button {
                            let primaryBSD = appState.diagnostics.detail(for: appState.diagnostics.primaryInterfaceKind).bsdName
                            toolbox.runPortScan(host: portHostInput, portsInput: portListInput, preferredPhysicalBSD: primaryBSD)
                        } label: {
                            HStack(spacing: 5) {
                                if toolbox.isProbingPorts { ProgressView().controlSize(.mini) }
                                Text("开始探测")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 28)
                            .background(DS.Colors.downloadGradient, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .dsPointingHand()
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        Text("端口模板：").font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("Web 服务 (80/443/8080/8443)") { portListInput = "80, 443, 8080, 8443" }.buttonStyle(.bordered).controlSize(.mini).dsPointingHand()
                        Button("开发数据库 (22/3000/3306/5432/6379/27017)") { portListInput = "22, 3000, 3306, 5432, 6379, 27017" }.buttonStyle(.bordered).controlSize(.mini).dsPointingHand()
                        Button("NAS 与内网服务 (22/80/445/3389/5000/9000)") { portListInput = "22, 80, 445, 3389, 5000, 9000" }.buttonStyle(.bordered).controlSize(.mini).dsPointingHand()
                        Spacer()
                        if !toolbox.portScanResolvedSummary.isEmpty {
                            Text(verbatim: maskIPIfNeeded(toolbox.portScanResolvedSummary))
                                .font(DS.Typography.monoCaption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !toolbox.portProbeResults.isEmpty {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            ForEach(toolbox.portProbeResults) { item in
                                HStack {
                                    Circle()
                                        .fill(item.isOpen ? DS.Colors.statusNormal : Color.secondary.opacity(0.35))
                                        .frame(width: 7, height: 7)
                                    Text(verbatim: "\(item.port)")
                                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    Text(verbatim: item.serviceName)
                                        .font(DS.Typography.secondary)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(verbatim: item.connectMs.map { String(format: "%.1f ms", $0) } ?? "未开放")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(item.isOpen ? DS.Colors.statusNormal : Color.secondary.opacity(0.55))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                        }
                    }
                }
            }

            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("本机端口映射转发 (pfctl Anchor)")
                                .font(DS.Typography.sectionTitle)
                            Text("将本机低位或对外端口流量无损转发至开发服务端口（如 80 → 127.0.0.1:3000），独立锚点零污染系统防火墙")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("应用转发规则") {
                            toolbox.applyPortForwardRulesToPF()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: DS.Space.xs) {
                        TextField("备注名", text: $pfTitleInput)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 120)
                        Text("监听端口").font(DS.Typography.secondary).foregroundStyle(.secondary).fixedSize()
                        TextField("8080", text: $pfListenPortText)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 68)
                        Text("→ 目标地址").font(DS.Typography.secondary).foregroundStyle(.secondary).fixedSize()
                        TextField("127.0.0.1", text: $pfTargetHostText)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 120)
                        Text("端口").font(DS.Typography.secondary).foregroundStyle(.secondary).fixedSize()
                        TextField("3000", text: $pfTargetPortText)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 68)
                        Button("添加规则") {
                            let lPort = Int(pfListenPortText.trimmingCharacters(in: .whitespaces)) ?? 0
                            let tPort = Int(pfTargetPortText.trimmingCharacters(in: .whitespaces)) ?? 0
                            toolbox.addPortForwardRule(
                                title: pfTitleInput,
                                listenPort: lPort,
                                targetHost: pfTargetHostText,
                                targetPort: tPort
                            )
                            if (1...65535).contains(lPort) && (1...65535).contains(tPort) {
                                pfTitleInput = ""
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        Spacer()
                    }

                    ForEach(toolbox.portForwardRules) { rule in
                        HStack {
                            Toggle("", isOn: Binding(
                                get: { rule.isEnabled },
                                set: { _ in toolbox.togglePortForwardRule(id: rule.id) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)

                            Text(verbatim: rule.title)
                                .font(.system(size: 12, weight: .semibold))
                            Text(verbatim: "本机 :\(rule.listenPort) → \(maskIPIfNeeded(rule.targetHost)):\(rule.targetPort)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if toolbox.activeUserSpacePorts.contains(rule.listenPort) {
                                Text("监听中")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(DS.Colors.statusNormal)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(DS.Colors.statusNormal.opacity(0.14), in: Capsule())
                            }
                            Spacer()
                            Button {
                                pendingDeletePFRuleID = rule.id
                            } label: {
                                Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("删除端口映射规则 \(rule.title)")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                }
                .confirmationDialog(
                    "确认删除该端口映射规则？",
                    isPresented: Binding(
                        get: { pendingDeletePFRuleID != nil },
                        set: { if !$0 { pendingDeletePFRuleID = nil } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button("删除规则", role: .destructive) {
                        if let id = pendingDeletePFRuleID {
                            toolbox.removePortForwardRule(id: id)
                        }
                        pendingDeletePFRuleID = nil
                    }
                    Button("取消", role: .cancel) {
                        pendingDeletePFRuleID = nil
                    }
                }
            }
        }
    }

    // MARK: - 5. 路由分流透视与系统路由表

    private var routeInspectorSection: some View {
        let q = appState.toolboxSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredRoutes = toolbox.routingTable.filter { r in
            guard r.family == routeFamilyFilter else { return false }
            if q.isEmpty { return true }
            return r.destination.lowercased().contains(q)
                || r.gateway.lowercased().contains(q)
                || r.interfaceName.lowercased().contains(q)
        }

        return VStack(spacing: DS.Space.md) {
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("目标分流出口透视 (route get)")
                            .font(DS.Typography.sectionTitle)
                        Text("输入任意域名或 IP，秒查系统内核将其分发至物理网卡直连、Clash TUN 还是企业 VPN 隧道")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: DS.Space.xs) {
                        TextField("输入域名或 IP（如 api.openai.com / 192.168.31.1）", text: $routeQueryTarget)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .onSubmit {
                                toolbox.lookupRouteDecision(target: routeQueryTarget)
                            }

                        Button("查询分流路径") {
                            toolbox.lookupRouteDecision(target: routeQueryTarget)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .fixedSize()
                    }

                    quickPresetRow(items: ["www.qq.com", "github.com", "api.openai.com", "100.100.100.100"]) { pick in
                        routeQueryTarget = pick
                        toolbox.lookupRouteDecision(target: pick)
                    }

                    if let dec = toolbox.routeDecision {
                        HStack(spacing: 12) {
                            Image(systemName: dec.isTunnel ? "network.badge.shield.half.filled" : "cable.connector")
                                .font(.system(size: 20))
                                .foregroundStyle(dec.isTunnel ? DS.Colors.lan : DS.Colors.statusNormal)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: dec.verdictHeadline)
                                    .font(.system(size: 13, weight: .bold))
                                Text(verbatim: "解析 IP: \(maskIPIfNeeded(dec.resolvedIP)) · 出口网卡: \(dec.interfaceName) · 下一跳网关: \(maskIPIfNeeded(dec.gateway)) · 标志: \(dec.flags)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(12)
                        .background((dec.isTunnel ? DS.Colors.lan : DS.Colors.statusNormal).opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
                    }
                }
            }

            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    HStack {
                        Text("本机内核路由表")
                            .font(DS.Typography.sectionTitle)
                        Spacer()
                        DSSegmentedControl(
                            selection: $routeFamilyFilter,
                            options: [
                                DSSegmentedOption("IPv4", "IPv4 路由"),
                                DSSegmentedOption("IPv6", "IPv6 路由"),
                            ]
                        )
                        Button("刷新路由表") {
                            toolbox.refreshSystemRoutingTable()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    if filteredRoutes.isEmpty && !q.isEmpty {
                        emptyToolboxFilterPlaceholder
                    } else {
                        VStack(spacing: 0) {
                            HStack {
                                Text("目标网段 (Destination)").frame(maxWidth: .infinity, alignment: .leading)
                                Text("下一跳网关 (Gateway)").frame(width: 210, alignment: .leading)
                                Text("标志").frame(width: 80, alignment: .leading)
                                Text("网络接口").frame(width: 90, alignment: .trailing)
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DS.Colors.subtleFill(colorScheme))

                            ForEach(filteredRoutes.prefix(60)) { r in
                                Divider().opacity(0.3)
                                HStack {
                                    Text(verbatim: maskIPIfNeeded(r.destination))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(verbatim: maskIPIfNeeded(r.gateway))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .frame(width: 210, alignment: .leading)
                                    Text(verbatim: r.flags)
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 80, alignment: .leading)
                                    Text(verbatim: r.interfaceName)
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(r.interfaceName.hasPrefix("utun") ? DS.Colors.lan : DS.Colors.download)
                                        .frame(width: 90, alignment: .trailing)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5.5)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
                    }
                }
            }
        }
    }

    // MARK: - 6. Wi-Fi 无线信道拥堵分析

    private var wifiChannelAnalyzerSection: some View {
        DSCard(padding: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wi‑Fi 无线环境扫描与信道拥堵分析")
                            .font(DS.Typography.sectionTitle)
                        Text("扫描周边 2.4GHz / 5GHz 无线接入点的同频与邻频干扰强度，为家中路由器推荐最干净的抗干扰信道")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        toolbox.scanWiFiChannels()
                    } label: {
                        HStack(spacing: 5) {
                            if toolbox.isScanningWiFi { ProgressView().controlSize(.mini) }
                            Text(toolbox.isScanningWiFi ? "正在扫描…" : "重新扫描无线环境")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .frame(height: 28)
                        .background(DS.Colors.downloadGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                if !toolbox.wifiLocationAuthorized || toolbox.wifiSSIDRedactedHint {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DS.Colors.statusNotice)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(toolbox.wifiLocationNotDetermined
                                 ? "需要一次性授予定位权限以显示真实 Wi‑Fi 名称 (SSID)"
                                 : "请在系统定位服务中勾选 NetMeter 以显示真实 Wi‑Fi 名称")
                                .font(.system(size: 12, weight: .bold))
                            Text("macOS 14+ 要求应用获得定位授权后才向其返回周边路由器名称与 MAC（不会上传或记录任何地理位置）。授权后自动刷新完整列表。")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            toolbox.requestWiFiSSIDAuthorization(autoPromptOnly: false)
                        } label: {
                            Text(toolbox.wifiLocationNotDetermined ? "一键授权显示 Wi‑Fi 名称" : "打开定位服务勾选 NetMeter…")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(DS.Colors.download)
                        .controlSize(.small)
                        .fixedSize()
                    }
                    .padding(10)
                    .background(DS.Colors.statusNotice.opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                            .strokeBorder(DS.Colors.statusNotice.opacity(0.32), lineWidth: 0.8)
                    )
                }

                if !toolbox.wifiRecommendation.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(DS.Colors.statusNormal)
                        Text(verbatim: toolbox.wifiRecommendation)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.Colors.statusNormal.opacity(0.11), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }

                if !toolbox.channelBars24G.isEmpty || !toolbox.channelBars5G.isEmpty {
                    HStack(alignment: .top, spacing: DS.Space.md) {
                        channelCongestionColumn(title: "2.4 GHz 信道拥堵度", bars: toolbox.channelBars24G)
                        channelCongestionColumn(title: "5 GHz 主信道拥堵度", bars: toolbox.channelBars5G)
                    }
                }

                if !toolbox.scannedWiFiList.isEmpty {
                    let q = appState.toolboxSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let visibleAPs = q.isEmpty ? toolbox.scannedWiFiList : toolbox.scannedWiFiList.filter {
                        $0.ssid.lowercased().contains(q)
                            || $0.vendorLabel.lowercased().contains(q)
                            || $0.bsdOrBSSID.lowercased().contains(q)
                    }
                    if visibleAPs.isEmpty && !q.isEmpty {
                        emptyToolboxFilterPlaceholder
                    } else {
                        VStack(spacing: 0) {
                            HStack {
                                Text("Wi‑Fi 名称 (SSID) / 硬件厂商").frame(maxWidth: .infinity, alignment: .leading)
                                Text("加密方式").frame(width: 82, alignment: .leading)
                                Text("频段").frame(width: 66, alignment: .leading)
                                Text("信道与频宽").frame(width: 106, alignment: .leading)
                                Text("信号 / 信噪比").frame(width: 132, alignment: .trailing)
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DS.Colors.subtleFill(colorScheme))

                            ForEach(visibleAPs.prefix(30)) { ap in
                                Divider().opacity(0.3)
                                HStack(spacing: 6) {
                                    HStack(spacing: 6) {
                                        Image(systemName: ap.signalBars >= 4 ? "wifi" : "wifi", variableValue: Double(ap.signalBars) / 4.0)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(ap.rssi >= -65 ? DS.Colors.statusNormal : (ap.rssi >= -76 ? DS.Colors.statusNotice : .secondary))
                                            .frame(width: 16)

                                        VStack(alignment: .leading, spacing: 1) {
                                            HStack(spacing: 5) {
                                                Text(verbatim: Fmt.maskSSID(ap.ssid, masked: appState.settings.maskPublicIPs))
                                                    .font(.system(size: 12, weight: ap.isCurrentConnected ? .bold : .medium))
                                                    .lineLimit(1)
                                                if ap.isCurrentConnected {
                                                    Text("当前连接")
                                                        .font(.system(size: 9.5, weight: .semibold))
                                                        .foregroundStyle(DS.Colors.statusNormal)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(DS.Colors.statusNormal.opacity(0.14), in: Capsule())
                                                }
                                                if !ap.vendorLabel.isEmpty {
                                                    Text(verbatim: ap.vendorLabel)
                                                        .font(.system(size: 9.5))
                                                        .foregroundStyle(.secondary)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                                        .lineLimit(1)
                                                }
                                            }
                                            if ap.bsdOrBSSID.contains(":") {
                                                Text(verbatim: "BSSID \(Fmt.maskMAC(ap.bsdOrBSSID, masked: appState.settings.maskPublicIPs))")
                                                    .font(.system(size: 9.5, design: .monospaced))
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    Text(verbatim: ap.securityLabel)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 82, alignment: .leading)
                                        .lineLimit(1)

                                    Text(verbatim: ap.bandLabel)
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 66, alignment: .leading)

                                    Text(verbatim: "Ch \(ap.channelNumber) · \(ap.widthLabel)")
                                        .font(DS.Typography.monoCaption)
                                        .frame(width: 106, alignment: .leading)

                                    Text(verbatim: "\(ap.rssi) dBm · \(ap.snr)dB")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(ap.rssi >= -62 ? DS.Colors.statusNormal : (ap.rssi >= -75 ? DS.Colors.statusNotice : .secondary))
                                        .frame(width: 132, alignment: .trailing)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6.5)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8))
                    }
                }
            }
        }
    }

    private func channelCongestionColumn(title: String, bars: [WiFiChannelCongestionBar]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(DS.Typography.secondaryMedium)
                .foregroundStyle(.secondary)

            ForEach(bars) { b in
                HStack(spacing: 8) {
                    Text(verbatim: "Ch \(b.channel)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .frame(width: 52, alignment: .leading)

                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.07))
                            Capsule()
                                .fill(b.isRecommended ? DS.Colors.statusNormal : (b.congestionScore > 60 ? DS.Colors.statusAnomaly : DS.Colors.statusNotice))
                                .frame(width: max(6, g.size.width * (b.congestionScore / 100.0)))
                        }
                    }
                    .frame(height: 7)

                    if b.isRecommended {
                        Text("推荐")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(DS.Colors.statusNormal)
                            .frame(width: 34, alignment: .trailing)
                    } else {
                        Text(verbatim: "\(b.apCount) 个")
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control + 2, style: .continuous))
    }

    // MARK: - 7. 局域网设备收藏、端口探活与远程开机 (Wake-on-LAN)

    private var lanAndWakeOnLANSection: some View {
        let onlineMACSet = Set(toolbox.discoveredLANDevices.map { $0.macAddress.lowercased() })

        return VStack(spacing: DS.Space.md) {
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("收藏设备与一键远程开机 (Wake-on-LAN)")
                            .font(DS.Typography.sectionTitle)
                        Text("保存家庭 NAS、台式机或软路由 MAC 地址，通过原生 UDP 广播魔术包一键远程唤醒")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: DS.Space.xs) {
                        TextField("设备名称（如：书房 PC / 群晖 NAS）", text: $wolNameInput)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 175)
                        TextField("MAC 地址 (AA:BB:CC:DD:EE:FF)", text: $wolMACInput)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 195)
                        TextField("IP 提示（选填）", text: $wolIPInput)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 125)

                        Button("收藏设备") {
                            toolbox.saveOrUpdateLANFavorite(mac: wolMACInput, ip: wolIPInput, customName: wolNameInput)
                            wolNameInput = ""
                            wolMACInput = ""
                            wolIPInput = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()

                        Button("立即唤醒此 MAC") {
                            toolbox.sendWakeOnLAN(macAddress: wolMACInput, hintIP: wolIPInput)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(wolMACInput.trimmingCharacters(in: .whitespaces).isEmpty)

                        Spacer()
                    }

                    if !toolbox.savedLANDevices.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(toolbox.savedLANDevices) { fav in
                                let isOnline = onlineMACSet.contains(fav.macAddress.lowercased())
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(isOnline ? DS.Colors.statusNormal : Color.secondary.opacity(0.4))
                                        .frame(width: 7.5, height: 7.5)
                                    Text(verbatim: fav.customName)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Text(verbatim: Fmt.maskMAC(fav.macAddress, masked: appState.settings.maskPublicIPs))
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                    if !fav.lastIP.isEmpty {
                                        Text(verbatim: maskIPIfNeeded(fav.lastIP))
                                            .font(DS.Typography.monoCaption)
                                            .foregroundStyle(DS.Colors.download)
                                    }
                                    Spacer()

                                    Button {
                                        toolbox.sendWakeOnLAN(macAddress: fav.macAddress, hintIP: fav.lastIP)
                                    } label: {
                                        Label("远程开机 (WoL)", systemImage: "bolt.horizontal.fill")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .fixedSize()

                                    if !fav.lastIP.isEmpty {
                                        Button("探测端口") {
                                            toolbox.probeLANDeviceCommonPorts(ip: fav.lastIP)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .fixedSize()
                                    }

                                    Button {
                                        pendingDeleteLANFavID = fav.id
                                    } label: {
                                        Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("删除收藏设备 \(fav.customName)")
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                            }
                        }
                    }
                }
                .confirmationDialog(
                    "确认删除该收藏局域网设备？",
                    isPresented: Binding(
                        get: { pendingDeleteLANFavID != nil },
                        set: { if !$0 { pendingDeleteLANFavID = nil } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button("删除收藏", role: .destructive) {
                        if let id = pendingDeleteLANFavID {
                            toolbox.removeLANFavorite(id: id)
                        }
                        pendingDeleteLANFavID = nil
                    }
                    Button("取消", role: .cancel) {
                        pendingDeleteLANFavID = nil
                    }
                }
            }

            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    HStack {
                        Text("当前局域网在线设备扫描")
                            .font(DS.Typography.sectionTitle)
                        Spacer()
                        Button {
                            toolbox.scanLANDevices(localIP: appState.networkSummary.localIP)
                        } label: {
                            HStack(spacing: 5) {
                                if toolbox.isScanningLAN { ProgressView().controlSize(.mini) }
                                Text(toolbox.isScanningLAN ? "正在扫描…" : "扫描局域网设备")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    let q = appState.toolboxSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let visibleLAN = q.isEmpty ? toolbox.discoveredLANDevices : toolbox.discoveredLANDevices.filter {
                        $0.ipAddress.lowercased().contains(q)
                            || $0.macAddress.lowercased().contains(q)
                            || $0.displayName.lowercased().contains(q)
                    }
                    if visibleLAN.isEmpty && !q.isEmpty {
                        emptyToolboxFilterPlaceholder
                    }
                    ForEach(visibleLAN) { dev in
                        let openPorts = toolbox.lanOpenPortsByIP[dev.ipAddress] ?? []
                        let vendor = OUIVendorLookup.identify(
                            mac: dev.macAddress,
                            ip: dev.ipAddress,
                            isGateway: dev.isGatewayOrSelfHint.contains("网关")
                        )
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(verbatim: maskIPIfNeeded(dev.displayName))
                                        .font(.system(size: 12.5, weight: .semibold))
                                    if !vendor.isEmpty {
                                        Text(verbatim: vendor)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 1)
                                            .background(Color.primary.opacity(0.06), in: Capsule())
                                    }
                                    if !dev.isGatewayOrSelfHint.isEmpty {
                                        Text(verbatim: dev.isGatewayOrSelfHint)
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(DS.Colors.download)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(DS.Colors.download.opacity(0.12), in: Capsule())
                                    }
                                    if !openPorts.isEmpty {
                                        Text(verbatim: "开放: \(openPorts.map(String.init).joined(separator: "/"))")
                                            .font(DS.Typography.monoCaption)
                                            .foregroundStyle(DS.Colors.statusNormal)
                                    }
                                }
                                Text(verbatim: "\(maskIPIfNeeded(dev.ipAddress)) · MAC \(Fmt.maskMAC(dev.macAddress, masked: appState.settings.maskPublicIPs)) · \(dev.interfaceName)")
                                    .font(DS.Typography.monoCaption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()

                            Button("探测服务") {
                                toolbox.probeLANDeviceCommonPorts(ip: dev.ipAddress)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .fixedSize()

                            if openPorts.contains(80) || openPorts.contains(443) || openPorts.contains(5000) || dev.isGatewayOrSelfHint.contains("网关") {
                                Button("打开后台") {
                                    let urlStr = openPorts.contains(5000) ? "http://\(dev.ipAddress):5000" : "http://\(dev.ipAddress)"
                                    if let u = URL(string: urlStr) { NSWorkspace.shared.open(u) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .fixedSize()
                            }

                            Button("收藏 / WoL") {
                                toolbox.saveOrUpdateLANFavorite(mac: dev.macAddress, ip: dev.ipAddress, customName: vendor.isEmpty ? dev.displayName : vendor)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .fixedSize()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    }
                }
            }

            // Bonjour / mDNS 零配置服务广播发现卡片
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Bonjour / mDNS 局域网服务自动发现")
                                .font(DS.Typography.sectionTitle)
                            Text("零配置嗅探局域网内正在广播的 SMB 文件共享盘、群晖/NAS、SSH 主机、AirPlay 投屏与网络打印机")
                                .font(DS.Typography.secondary)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            doctor.scanBonjourServices()
                        } label: {
                            HStack(spacing: 5) {
                                if doctor.isScanningBonjour { ProgressView().controlSize(.mini) }
                                Text(doctor.isScanningBonjour ? "正在嗅探…" : "扫描 Bonjour 服务")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    if doctor.bonjourServices.isEmpty {
                        Text(doctor.isScanningBonjour ? "正在监听本地局域网 mDNS 多播服务广播…" : "当前子网暂未发现广播中的 SMB / SSH / AirPlay / 打印机服务（手机热点通常会隔离局域网多播）。")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(doctor.bonjourServices) { svc in
                            HStack(spacing: 10) {
                                Text(verbatim: svc.categoryBadge)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(DS.Colors.download)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(DS.Colors.download.opacity(0.13), in: Capsule())

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: svc.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Text(verbatim: "\(svc.hostName)\(svc.ipAddress.isEmpty ? "" : " (\(maskIPIfNeeded(svc.ipAddress)))") · 端口 \(svc.port)")
                                        .font(DS.Typography.monoCaption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()

                                if svc.serviceType.contains("_smb") {
                                    Button("在访达挂载") {
                                        let host = svc.ipAddress.isEmpty ? svc.hostName : svc.ipAddress
                                        if let u = URL(string: "smb://\(host)") { NSWorkspace.shared.open(u) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                } else if svc.serviceType.contains("_http") {
                                    Button("打开网页") {
                                        let host = svc.ipAddress.isEmpty ? svc.hostName : svc.ipAddress
                                        if let u = URL(string: "http://\(host):\(svc.port)") { NSWorkspace.shared.open(u) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                } else if svc.serviceType.contains("_ssh") {
                                    let isCopied = copiedBonjourID == svc.id
                                    Button(isCopied ? "已复制 ✓" : "复制 SSH 命令") {
                                        let host = svc.ipAddress.isEmpty ? svc.hostName : svc.ipAddress
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString("ssh -p \(svc.port) \(host)", forType: .string)
                                        copiedBonjourID = svc.id
                                        Task { @MainActor in
                                            try? await Task.sleep(nanoseconds: 1_400_000_000)
                                            if copiedBonjourID == svc.id {
                                                copiedBonjourID = nil
                                            }
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .tint(isCopied ? DS.Colors.statusNormal : nil)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    // MARK: - 0. 智能断网与局域网 7 层排障医生 (Smart Network Doctor)

    private var networkDoctorSection: some View {
        let lvl = doctor.overallLevel
        return VStack(spacing: DS.Space.md) {
            // 结论总览与一键自愈卡片
            DSCard(padding: DS.Space.md) {
                HStack(alignment: .center, spacing: DS.Space.md) {
                    ZStack {
                        Circle()
                            .fill((doctor.isDiagnosing ? DS.Colors.download : lvl.color).opacity(0.14))
                            .frame(width: 52, height: 52)
                        if doctor.isDiagnosing {
                            ProgressView().controlSize(.regular)
                        } else {
                            Image(systemName: lvl == .normal ? "checkmark.shield.fill" : (lvl == .notice ? "exclamationmark.shield.fill" : "wrench.and.screwdriver.fill"))
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(lvl.color)
                        }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: doctor.isDiagnosing ? "正在逐层隔离检测局域网、网关、DNS、代理与外网…" : doctor.overallVerdictTitle)
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(lvl == .anomaly && !doctor.isDiagnosing ? DS.Colors.statusAnomaly : .primary)
                        Text(verbatim: maskIPIfNeeded(doctor.overallVerdictDetail))
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    if let fix = doctor.primaryQuickFix, !doctor.isDiagnosing {
                        Button {
                            doctor.performQuickFix(fix, appState: appState) { targetTab in
                                selectedTool = targetTab
                            }
                        } label: {
                            Label(fix.buttonTitle, systemImage: "wand.and.stars")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(lvl == .anomaly ? DS.Colors.statusAnomaly : DS.Colors.download)
                        .controlSize(.regular)
                        .fixedSize()
                    }

                    Button {
                        doctor.runSmartDiagnosis(appState: appState)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "stethoscope")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(doctor.isDiagnosing ? "诊断中…" : (doctor.hasCompletedOnce ? "重新全面排障" : "开始全面排障"))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .frame(height: 28)
                        .background(DS.Colors.downloadGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(doctor.isDiagnosing)
                    .fixedSize()
                }
            }

            // 手机热点省流哨兵提醒（连接 iPhone / Android 热点时自动浮现）
            if doctor.isConstrainedHotspot {
                DSCard(padding: DS.Space.md) {
                    HStack(spacing: 10) {
                        Image(systemName: "personalhotspot")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(DS.Colors.statusNotice)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("手机个人热点省流提醒（检测到受限流量链路）")
                                .font(.system(size: 12.5, weight: .bold))
                            if doctor.hotspotHogApps.isEmpty {
                                Text("当前未发现大额消耗热点的异常应用，后台流量处于安静状态。")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                            } else {
                                let summary = doctor.hotspotHogApps
                                    .map { "\($0.name) (\(Fmt.bytes($0.todayWanBytes)))" }
                                    .joined(separator: " · ")
                                Text(verbatim: "今日主要外网流量消耗应用：\(summary)")
                                    .font(DS.Typography.secondary)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Button("应用流量排行") {
                            appState.selectedDashboardSection = .apps
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
            }

            // 7 层故障隔离树列表
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    HStack {
                        Text("7 层网络协议栈逐跳故障定位")
                            .font(DS.Typography.sectionTitle)
                        Spacer()
                        Text("从本机网卡 → 路由器 → 门户拦截 → DNS → 代理隧道 → 运营商外网")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.tertiary)
                    }

                    ForEach(doctor.steps) { step in
                        doctorStepRow(step)
                    }
                }
            }
        }
    }

    private func doctorStepRow(_ step: DoctorDiagnosticStep) -> some View {
        let tint: Color = {
            switch step.state {
            case .healthy: return DS.Colors.statusNormal
            case .warning: return DS.Colors.statusNotice
            case .broken: return DS.Colors.statusAnomaly
            case .checking: return DS.Colors.download
            case .pending: return Color.secondary.opacity(0.45)
            }
        }()

        return HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.15))
                    .frame(width: 26, height: 26)
                if step.state == .checking {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(verbatim: "L\(step.layerIndex)")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(tint)
                }
            }
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(verbatim: step.title)
                        .font(.system(size: 12.5, weight: .bold))
                    Text(verbatim: step.state.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(tint.opacity(0.13), in: Capsule())
                    if !step.latencyText.isEmpty {
                        Text(verbatim: step.latencyText)
                            .font(DS.Typography.monoCaption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let fix = step.quickFix {
                        Button(fix.buttonTitle) {
                            doctor.performQuickFix(fix, appState: appState) { targetTab in
                                selectedTool = targetTab
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(step.state == .broken ? DS.Colors.statusAnomaly : DS.Colors.download)
                        .controlSize(.mini)
                        .fixedSize()
                    }
                }

                Text(verbatim: maskIPIfNeeded(step.headline))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(step.state == .broken ? DS.Colors.statusAnomaly : .primary)

                if !step.detail.isEmpty {
                    Text(verbatim: maskIPIfNeeded(step.detail))
                        .font(DS.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .background(
            step.state == .broken
                ? DS.Colors.statusAnomaly.opacity(colorScheme == .dark ? 0.12 : 0.07)
                : DS.Colors.subtleFill(colorScheme),
            in: RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control + 1, style: .continuous)
                .strokeBorder(
                    step.state == .broken ? DS.Colors.statusAnomaly.opacity(0.42) : DS.Colors.cardBorder(colorScheme),
                    lineWidth: 0.85
                )
        )
    }

    // MARK: - 8. 原生 Port-43 WHOIS 查询 & CIDR 子网掩码规划计算器

    private var whoisAndSubnetSection: some View {
        VStack(spacing: DS.Space.md) {
            // CIDR / 子网掩码实时计算器
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("IPv4 子网掩码与 CIDR 规划计算器")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "CIDR 斜杠数字代表网络前缀位数（如 /24 含 254 个可用主机，/30 含 2 个点对点主机），用于配置路由器静态路由、Docker 网段或代理分流。",
                                id: "toolbox_hint_cidr"
                            )
                        }
                        Text("输入 IP/前缀（如 192.168.31.107/24 或 10.0.8.0/22），实时计算网段起止可用 IP、广播地址、掩码与反掩码")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: DS.Space.xs) {
                        TextField("例如 192.168.1.10/24", text: $cidrInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .frame(maxWidth: 260)
                            .onChange(of: cidrInput) { _, val in
                                doctor.updateSubnetCalculation(cidrInput: val)
                            }

                        ForEach([16, 22, 24, 26, 28, 30], id: \.self) { pfx in
                            Button {
                                let baseIP = cidrInput.split(separator: "/").first.map(String.init) ?? "192.168.1.1"
                                cidrInput = "\(baseIP)/\(pfx)"
                                doctor.updateSubnetCalculation(cidrInput: cidrInput)
                            } label: {
                                Text(verbatim: "/\(pfx)")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Spacer()
                    }

                    if let sub = doctor.subnetResult {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                            subnetInfoTile("网络地址 (Network)", "\(sub.networkAddress)/\(sub.prefixLength)")
                            subnetInfoTile("子网掩码 (Netmask)", sub.subnetMask)
                            subnetInfoTile("广播地址 (Broadcast)", sub.broadcastAddress)
                            subnetInfoTile("可用主机 IP 范围", "\(sub.firstUsableIP) ~ \(sub.lastUsableIP)")
                            subnetInfoTile("可用主机容量", "\(sub.usableHostCount) 台终端")
                            subnetInfoTile("反掩码 / 网段属性", "\(sub.wildcardMask) · \(sub.scopeType)")
                        }
                    } else {
                        Text("请输入合法的 IPv4/CIDR 格式，例如 192.168.31.1/24")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(DS.Colors.statusNotice)
                    }
                }
            }

            // 原生 Port-43 递归 WHOIS 查询器
            DSCard(padding: DS.Space.md) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("域名与公网 IP 权威 RDAP / WHOIS 双引擎查询")
                                .font(DS.Typography.sectionTitle)
                            DSInfoHint(
                                text: "优先走 RFC 9083 标准 HTTPS RDAP (443 端口) 穿透代理与运营商封锁，未收录顶级域自动回退 TCP 43 端口直连权威注册局。",
                                id: "toolbox_hint_whois"
                            )
                        }
                        Text("支持开启 Clash/Surge TUN 代理环境下秒查域名注册商、到期日、NS 服务器及 IP 段归属机构（兼容 .com/.net/.cn/.jp/.io 等全后缀）")
                            .font(DS.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: DS.Space.xs) {
                        TextField("输入域名或公网 IP（如 openai.com / 1.1.1.1）", text: $whoisInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .onSubmit { doctor.runWHOISQuery(target: whoisInput) }

                        Button {
                            doctor.runWHOISQuery(target: whoisInput)
                        } label: {
                            HStack(spacing: 4) {
                                if doctor.isQueryingWHOIS { ProgressView().controlSize(.mini) }
                                Text("查询 WHOIS")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(doctor.isQueryingWHOIS)
                        .fixedSize()
                    }

                    quickPresetRow(items: ["apple.com", "openai.com", "cloudflare.com", "1.1.1.1", "8.8.8.8"]) { pick in
                        whoisInput = pick
                        doctor.runWHOISQuery(target: pick)
                    }

                    if let w = doctor.whoisResult {
                        if let err = w.errorMessage {
                            Text(verbatim: err)
                                .font(DS.Typography.secondary)
                                .foregroundStyle(DS.Colors.statusAnomaly)
                        } else {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                                subnetInfoTile("注册商 / 所属机构", w.registrarOrOrg)
                                subnetInfoTile("权威 WHOIS 服务器", w.serverUsed)
                                subnetInfoTile("注册 / 分配日期", w.createdDate)
                                subnetInfoTile("到期日期 (Expiry)", w.expiryDate)
                                subnetInfoTile("NS 服务器 / 网段范围", w.nameServersOrCIDR)
                                subnetInfoTile("状态标识", w.statusSummary)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Button {
                                        withAnimation(DS.Motion.panelTransition) {
                                            showRawWhois.toggle()
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: showRawWhois ? "chevron.down" : "chevron.right")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(DS.Colors.download)
                                                .frame(width: 12)
                                            Text(showRawWhois ? "收起原始 WHOIS 报文" : "展开原始 WHOIS 报文")
                                                .font(DS.Typography.secondaryMedium)
                                                .foregroundStyle(.primary)
                                            Spacer()
                                            Text(showRawWhois ? "点击收起" : "点击查看完整报文")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .dsPointingHand()

                                    if showRawWhois {
                                        Button("复制报文") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(w.rawText, forType: .string)
                                            toolbox.showToast("已复制原始 WHOIS 报文")
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .dsPointingHand()
                                        .fixedSize()
                                    }
                                }

                                if showRawWhois {
                                    ScrollView {
                                        Text(verbatim: w.rawText)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(8)
                                    }
                                    .frame(maxHeight: 220)
                                    .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func subnetInfoTile(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
        }
        .padding(9.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.Colors.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(DS.Colors.cardBorder(colorScheme), lineWidth: 0.8)
        )
    }
}

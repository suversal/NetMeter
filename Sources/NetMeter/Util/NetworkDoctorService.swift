import AppKit
import CoreWLAN
import Darwin
import Foundation

// MARK: - 1. 7-Layer Smart Network Doctor Models

enum DoctorStepState: String, Equatable, Sendable {
    case pending = "待检查"
    case checking = "检查中…"
    case healthy = "正常"
    case warning = "留意"
    case broken = "故障根因"

    var level: InsightLevel {
        switch self {
        case .healthy: return .normal
        case .pending, .checking, .warning: return .notice
        case .broken: return .anomaly
        }
    }
}

enum DoctorQuickFixAction: Equatable, Sendable {
    case enableWiFiPower
    case renewDHCP(bsd: String)
    case openCaptivePortal(url: String)
    case resetCleanDNSAndFlush
    case disableDeadSystemProxy
    case lowerMTUTo1452
    case openWiFiChannelTool
    case openAppsTrafficPage

    var buttonTitle: String {
        switch self {
        case .enableWiFiPower: return "一键开启 Wi‑Fi"
        case .renewDHCP: return "一键续租 DHCP"
        case .openCaptivePortal: return "打开认证登录页"
        case .resetCleanDNSAndFlush: return "重置纯净 DNS 并清缓存"
        case .disableDeadSystemProxy: return "一键关闭失效系统代理"
        case .lowerMTUTo1452: return "一键调优 MTU (1452)"
        case .openWiFiChannelTool: return "分析信道干扰"
        case .openAppsTrafficPage: return "查看消耗流量应用"
        }
    }
}

struct DoctorDiagnosticStep: Identifiable, Equatable, Sendable {
    let id: String
    let layerIndex: Int
    let title: String
    let subtitle: String
    var state: DoctorStepState = .pending
    var headline: String = "等待诊断"
    var detail: String = ""
    var latencyText: String = ""
    var quickFix: DoctorQuickFixAction? = nil
}

struct HotspotHogAppItem: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let totalRateBytesPerSec: Double
    let todayWanBytes: UInt64
}

// MARK: - 2. Bonjour / mDNS Zero-Config LAN Service Discovery Models

struct BonjourDiscoveredService: Identifiable, Equatable, Sendable {
    var id: String { "\(serviceType)|\(name)|\(hostName):\(port)" }
    let name: String
    let serviceType: String
    let categoryBadge: String       // 如 "SMB 共享盘" / "SSH 终端" / "NAS/网页" / "AirPlay" / "打印机"
    let hostName: String
    let ipAddress: String
    let port: Int
}

// MARK: - 3. CIDR Subnet Calculator & WHOIS Models

struct SubnetCalculationResult: Equatable, Sendable {
    let inputCIDR: String
    let ipAddress: String
    let prefixLength: Int
    let subnetMask: String
    let wildcardMask: String
    let networkAddress: String
    let broadcastAddress: String
    let firstUsableIP: String
    let lastUsableIP: String
    let usableHostCount: UInt64
    let scopeType: String
}

struct WHOISQueryResult: Equatable, Sendable {
    var target: String = ""
    var serverUsed: String = ""
    var registrarOrOrg: String = ""
    var createdDate: String = ""
    var expiryDate: String = ""
    var nameServersOrCIDR: String = ""
    var statusSummary: String = ""
    var rawText: String = ""
    var errorMessage: String? = nil
}

// MARK: - 4. Offline MAC OUI Hardware Vendor Lookup

enum OUIVendorLookup {
    private static let table: [String: String] = [
        "00:11:32": "群晖 Synology NAS", "90:09:D0": "群晖 Synology NAS",
        "24:5E:BE": "威联通 QNAP NAS", "00:08:9B": "威联通 QNAP NAS",
        "B8:27:EB": "树莓派 Raspberry Pi", "DC:A6:32": "树莓派 Raspberry Pi", "E4:5F:01": "树莓派 Raspberry Pi", "28:CD:C1": "树莓派 Raspberry Pi",
        "00:50:56": "VMware 虚拟机", "00:0C:29": "VMware 虚拟机", "00:1C:42": "Parallels 虚拟机", "02:42:AC": "Docker 容器",
        "04:CF:8C": "小米 / 米家设备", "28:6C:07": "小米路由器 / 设备", "64:90:C1": "小米设备", "78:11:DC": "小米设备", "8C:DE:F9": "小米路由器",
        "04:92:26": "华硕 ASUS 路由", "08:60:6E": "华硕 ASUS", "2C:FD:A1": "华硕 ASUS 路由", "F0:2F:74": "华硕 ASUS",
        "14:75:90": "TP-Link 路由/设备", "50:C7:BF": "TP-Link", "EC:08:6B": "TP-Link", "60:32:B1": "TP-Link",
        "78:D2:94": "NETGEAR 网件", "A0:40:A0": "NETGEAR 网件",
        "24:5A:4C": "Ubiquiti UniFi", "74:83:C2": "Ubiquiti UniFi", "F0:9F:C2": "Ubiquiti UniFi",
        "48:46:FB": "华为 Huawei", "88:28:B3": "华为路由/终端", "C8:D1:5E": "华为 Huawei",
        "24:0A:C4": "乐鑫 ESP32 (智能家居)", "30:AE:A4": "乐鑫 ESP32", "84:F3:EB": "乐鑫 ESP8266",
        "3C:22:FB": "Apple 设备", "F0:18:98": "Apple 设备", "BC:D0:74": "Apple 设备", "A4:83:E7": "Apple 设备",
    ]

    static func identify(mac: String, ip: String = "", isGateway: Bool = false) -> String {
        let parts = mac.uppercased().split(separator: ":").map { s -> String in
            s.count == 1 ? "0\(s)" : String(s)
        }
        guard parts.count == 6 else { return "" }
        let prefix = "\(parts[0]):\(parts[1]):\(parts[2])"
        if let exact = table[prefix] {
            return exact
        }
        if ip == "172.20.10.1" && isGateway {
            return "iPhone 个人热点网关"
        }
        if let firstByte = UInt8(parts[0], radix: 16), (firstByte & 0x02) != 0 {
            return isGateway ? "无线网关 / 热点" : "移动终端 (私有随机 MAC)"
        }
        return ""
    }
}

// MARK: - Main Network Doctor & Utility Service

@MainActor
final class NetworkDoctorService: ObservableObject {
    @Published var isDiagnosing: Bool = false
    @Published var hasCompletedOnce: Bool = false
    @Published var overallVerdictTitle: String = "点击「开始全面排障」，逐层检查局域网、网关、DNS、代理与外网故障"
    @Published var overallVerdictDetail: String = "断网时亦可离线运行：自动区分「Wi‑Fi 弱信号 / IP 冲突 / 路由器死机 / 酒店认证拦截 / 残留 198.18 DNS 死锁 / 代理节点掉线 / MTU 黑洞」。"
    @Published var overallLevel: InsightLevel = .normal
    @Published var primaryQuickFix: DoctorQuickFixAction? = nil
    @Published var steps: [DoctorDiagnosticStep] = NetworkDoctorService.initialSteps

    // 手机热点省流哨兵
    @Published var isConstrainedHotspot: Bool = false
    @Published var hotspotHogApps: [HotspotHogAppItem] = []

    // Bonjour 零配置局域网服务发现
    @Published var bonjourServices: [BonjourDiscoveredService] = []
    @Published var isScanningBonjour: Bool = false
    private var activeBonjourCollector: BonjourBatchCollector? = nil

    // WHOIS 与 CIDR 子网计算器
    @Published var whoisResult: WHOISQueryResult? = nil
    @Published var isQueryingWHOIS: Bool = false
    @Published var subnetResult: SubnetCalculationResult? = NetworkDoctorService.calculateSubnet(cidrInput: "192.168.31.107/24")

    nonisolated static let initialSteps: [DoctorDiagnosticStep] = [
        DoctorDiagnosticStep(id: "l1_phy", layerIndex: 1, title: "物理网卡与 Wi‑Fi 射频", subtitle: "无线开关、信号强度 RSSI、环境底噪与信噪比 SNR"),
        DoctorDiagnosticStep(id: "l2_dhcp", layerIndex: 2, title: "DHCP 地址与局域网冲突", subtitle: "本机内网 IP 分配、169.254 自定址异常与 ARP 重复冲突"),
        DoctorDiagnosticStep(id: "l3_gw", layerIndex: 3, title: "路由器网关延迟与丢包", subtitle: "电脑到路由器内网一跳实测，隔离内网卡顿与外网故障"),
        DoctorDiagnosticStep(id: "l4_portal", layerIndex: 4, title: "酒店/校园网门户认证拦截", subtitle: "Captive Portal 强制网页登录劫持检测"),
        DoctorDiagnosticStep(id: "l5_dns", layerIndex: 5, title: "DNS 解析与代理残留死锁", subtitle: "对比系统 DNS 与物理网卡直连 DNS，捕获 198.18 残留断网"),
        DoctorDiagnosticStep(id: "l6_proxy", layerIndex: 6, title: "系统代理与 TUN 隧道健康", subtitle: "对比物理网卡直连与默认隧道，识别代理客户端挂掉导致全机断网"),
        DoctorDiagnosticStep(id: "l7_wan", layerIndex: 7, title: "外网连通、MTU 黑洞与时钟", subtitle: "国内外双线可达性、PPPoE/VPN 大包不分片黑洞与 HTTPS 证书时钟校验"),
    ]

    // MARK: - Run 7-Layer Interactive Fault Isolation

    func runSmartDiagnosis(appState: AppState) {
        guard !isDiagnosing else { return }
        isDiagnosing = true
        primaryQuickFix = nil

        var reset = Self.initialSteps
        for i in reset.indices {
            reset[i].state = .checking
            reset[i].headline = "正在逐层检测…"
        }
        steps = reset

        let localIP = appState.networkSummary.localIP
        let todayAppsSnapshot = appState.allTodayRealApps
        let controlProxySnap = appState.networkControl.proxySnapshot
        let activeDNSServers = appState.networkControl.activeService?.configuredDNS ?? []

        Task { @MainActor [weak self] in
            guard let self else { return }
            await appState.diagnostics.ensurePublicIPsReady()

            let hw = appState.diagnostics.hardwareStatus
            let wifiDet = appState.diagnostics.wifiDetail
            let ethDet = appState.diagnostics.ethernetDetail
            let fallbackPhys = NetworkInfoReader.primaryPhysicalInterface() ?? "en0"
            let primaryBSD = hw.ethernetConnected
                ? (ethDet.bsdName.isEmpty ? fallbackPhys : ethDet.bsdName)
                : (wifiDet.bsdName.isEmpty ? fallbackPhys : wifiDet.bsdName)
            let primaryDetail = hw.ethernetConnected ? ethDet : wifiDet
            let primaryIP = primaryDetail.ipv4Address
            let primaryIPv6 = primaryDetail.ipv6Addresses.first(where: { $0.isPublic })?.address
                ?? primaryDetail.ipv6Addresses.first(where: { !$0.address.lowercased().hasPrefix("fe80:") })?.address
                ?? ((localIP.contains(":") && !localIP.lowercased().hasPrefix("fe80:")) ? localIP : "")
            let gatewayIP = hw.gatewayIP
            let hasUTun = appState.diagnostics.activeTunnels.contains(where: \.isProxyTunnel)

            let (outcome, constrained) = await Task.detached(priority: .userInitiated) {
                let isConstrained = Self.isPrimaryInterfaceConstrained(bsd: primaryBSD) || localIP.hasPrefix("172.20.10.")
                let res = Self.executeSevenLayerChecksSync(
                    hw: hw,
                    wifiDet: wifiDet,
                    ethDet: ethDet,
                    primaryBSD: primaryBSD,
                    primaryIP: primaryIP,
                    primaryIPv6: primaryIPv6,
                    gatewayIP: gatewayIP,
                    hasUTun: hasUTun,
                    proxySnap: controlProxySnap,
                    configuredDNS: activeDNSServers,
                    isConstrained: isConstrained
                )
                return (res, isConstrained)
            }.value

            self.isConstrainedHotspot = constrained
            if constrained {
                let hogs = todayAppsSnapshot
                    .filter { $0.wanUp > 5_000_000 || $0.wanDown > 15_000_000 }
                    .prefix(4)
                    .map { row in
                        HotspotHogAppItem(
                            name: row.displayName,
                            totalRateBytesPerSec: 0,
                            todayWanBytes: row.wanUp &+ row.wanDown
                        )
                    }
                self.hotspotHogApps = Array(hogs)
            } else {
                self.hotspotHogApps = []
            }

            self.steps = outcome.steps
            self.overallVerdictTitle = outcome.verdictTitle
            self.overallVerdictDetail = outcome.verdictDetail
            self.overallLevel = outcome.level
            self.primaryQuickFix = outcome.primaryFix
            self.hasCompletedOnce = true
            self.isDiagnosing = false
        }
    }

    func performQuickFix(_ action: DoctorQuickFixAction, appState: AppState, switchToTool: ((ToolboxPageView.ToolKind) -> Void)? = nil) {
        switch action {
        case .enableWiFiPower:
            appState.networkControl.setWiFiPower(true)
        case .renewDHCP(let bsd):
            appState.networkControl.renewDHCPLease(bsdDevice: bsd)
        case .openCaptivePortal(let urlStr):
            if let u = URL(string: urlStr.trimmingCharacters(in: .whitespacesAndNewlines)),
               let scheme = u.scheme?.lowercased(),
               ["http", "https"].contains(scheme),
               let host = u.host, !host.isEmpty {
                NSWorkspace.shared.open(u)
            }
        case .resetCleanDNSAndFlush:
            if let ali = appState.networkControl.allDNSPresets.first(where: { $0.id == "alidns" }) {
                appState.networkControl.applyDNSPreset(ali)
            }
            appState.networkControl.flushDNSCache(deepSystemFlush: false)
        case .disableDeadSystemProxy:
            appState.networkControl.setUnifiedSystemProxy(enabled: false)
        case .lowerMTUTo1452:
            appState.networkControl.setInterfaceMTU(1452)
        case .openWiFiChannelTool:
            switchToTool?(.wifi)
        case .openAppsTrafficPage:
            appState.selectedDashboardSection = .apps
        }
    }

    // MARK: - 7-Layer Core Diagnostic Logic

    private nonisolated static func executeSevenLayerChecksSync(
        hw: InterfaceHardwareStatus,
        wifiDet: NetworkInterfaceDetail,
        ethDet: NetworkInterfaceDetail,
        primaryBSD: String,
        primaryIP: String,
        primaryIPv6: String,
        gatewayIP: String,
        hasUTun: Bool,
        proxySnap: SystemProxySnapshot,
        configuredDNS: [String],
        isConstrained: Bool
    ) -> (steps: [DoctorDiagnosticStep], verdictTitle: String, verdictDetail: String, level: InsightLevel, primaryFix: DoctorQuickFixAction?) {
        var list = initialSteps

        // ---------- L1: 物理网卡与无线射频 ----------
        if !hw.wifiConnected && !hw.ethernetConnected {
            let wifiOff = (wifiDet.wifiDetail?.powerOn == false)
            list[0].state = .broken
            list[0].headline = wifiOff ? "Wi‑Fi 无线网卡处于关闭状态，且未插入有线网线" : "未连接任何 Wi‑Fi 或有线以太网"
            list[0].detail = wifiOff
                ? "请先打开系统 Wi‑Fi 开关并连接路由器热点。"
                : "本机物理链路未就绪，请检查右上角 Wi‑Fi 是否连接、扩展坞网线是否松动。"
            list[0].quickFix = wifiOff ? .enableWiFiPower : nil
            for idx in 1..<list.count {
                list[idx].state = .pending
                list[idx].headline = "依赖上层物理网卡恢复连接后继续检测"
            }
            return (list, "定位到断网根因：本机未连接任何物理网络", list[0].detail, .anomaly, list[0].quickFix)
        } else if hw.ethernetConnected {
            list[0].state = .healthy
            list[0].headline = "有线以太网已连接 (\(ethDet.bsdName))"
            list[0].detail = "协商速率 \(ethDet.linkSpeedText.isEmpty ? "全双工有线" : ethDet.linkSpeedText)，抗干扰能力显著优于无线连接。"
        } else if let radio = wifiDet.wifiDetail {
            let rssi = radio.rssiDbm ?? -55
            let snr = radio.snrDb ?? 35
            list[0].latencyText = "\(rssi) dBm"
            if rssi <= -76 || snr < 16 {
                list[0].state = .warning
                list[0].headline = "Wi‑Fi 信号偏弱或干扰较大 (\(rssi) dBm · 信噪比 \(snr) dB)"
                list[0].detail = "当前信道 \(radio.channelText)，信号衰减明显，容易引发间歇性断流、视频卡顿与丢包，建议靠近路由器或切换至干净的 5GHz 信道。"
                list[0].quickFix = .openWiFiChannelTool
            } else {
                list[0].state = .healthy
                list[0].headline = "Wi‑Fi 射频信号优良 (\(rssi) dBm · SNR \(snr) dB)"
                list[0].detail = "\(radio.phyModeText) · 信道 \(radio.channelText) · 握手速率 \(radio.txRateText)" + (isConstrained ? " · 当前为手机热点省流模式" : "")
            }
        } else {
            list[0].state = .healthy
            list[0].headline = "无线网卡已激活 (\(primaryBSD))"
        }

        // ---------- L2: DHCP 地址与局域网 ARP 冲突 ----------
        let isIPv6Only = (primaryIP.isEmpty || primaryIP.hasPrefix("169.254.")) && !primaryIPv6.isEmpty
        if isIPv6Only {
            list[1].state = .warning
            list[1].latencyText = "IPv6-Only"
            list[1].headline = "当前仅分配到 IPv6 地址（未获 IPv4：\(primaryIPv6)）"
            list[1].detail = "常见于手机热点切换时 DHCPv4 暂未下发（两台 iPhone 热点共用 172.20.10.1 易触发租约/ARP 冲突）或纯 IPv6 网络；若代理/TUN 仅走 IPv4 出口可能导致断网。可点击右侧尝试续租 DHCPv4，并继续核查下方 DNS 与代理隧道。"
            list[1].quickFix = .renewDHCP(bsd: primaryBSD)
        } else if primaryIP.isEmpty || primaryIP.hasPrefix("169.254.") {
            list[1].state = .broken
            list[1].headline = primaryIP.hasPrefix("169.254.")
                ? "获取到无效自定址 IP (\(primaryIP)) — 路由器 DHCP 分配失败"
                : "网卡未分配到有效局域网 IPv4 地址"
            list[1].detail = "常见原因：主路由器 DHCP 地址池耗尽、软路由旁路由网关未响应、或 Wi‑Fi 密码握手异常。点击右侧可强制重新向路由器申请 DHCP 租约。"
            list[1].quickFix = .renewDHCP(bsd: primaryBSD)
            for idx in 2..<list.count {
                list[idx].state = .pending
                list[idx].headline = "等待获取有效局域网 IP 地址"
            }
            return (list, "定位到断网根因：路由器 DHCP 未分配有效内网 IP", list[1].detail, .anomaly, list[1].quickFix)
        } else {
            let arpCheck = inspectARPConflictsAndGateway(gatewayIP: gatewayIP)
            if let conflictMsg = arpCheck.conflictMessage {
                list[1].state = .broken
                list[1].headline = "检测到局域网 ARP 地址异常：\(conflictMsg)"
                list[1].detail = "局域网内可能存在另一台设备手动设置了相同静态 IP，或开启了错误的双 DHCP 服务器导致网关 MAC 漂移。"
                list[1].quickFix = .renewDHCP(bsd: primaryBSD)
            } else {
                list[1].state = .healthy
                list[1].latencyText = primaryIP
                list[1].headline = "本机内网 IP 正常 (\(primaryIP))，未发现局域网 IP 冲突"
                list[1].detail = "默认网关 \(gatewayIP.isEmpty ? "—" : gatewayIP)" + (arpCheck.gatewayVendor.isEmpty ? "" : "（识别设备：\(arpCheck.gatewayVendor)）")
            }
        }

        // ---------- L3: 局域网网关 Ping 延迟、抖动与丢包 ----------
        var gatewayReachable = false
        if gatewayIP.isEmpty {
            list[2].state = .warning
            if isIPv6Only {
                list[2].headline = "纯 IPv6 链路（无 IPv4 默认网关），继续检测上层"
                list[2].detail = "当前接口仅持有 IPv6 地址，已跳过 IPv4 网关 Ping 并继续检查 DNS、代理 TUN 与外网连通性。"
            } else {
                list[2].headline = "未读取到局域网默认网关地址"
                list[2].detail = "可能是纯点对点链路或静态路由配置缺失。"
            }
        } else {
            let gwPing = pingHostStats(host: gatewayIP, count: 4, interfaceBSD: primaryBSD)
            if gwPing.received == 0 {
                // 部分手机热点或企业开启了禁 Ping，补测网关 TCP 53/80 端口是否存活
                let gwTCPAlive = quickTCPConnect(host: gatewayIP, port: 53, timeoutMs: 500)
                    || quickTCPConnect(host: gatewayIP, port: 80, timeoutMs: 500)
                if gwTCPAlive {
                    gatewayReachable = true
                    list[2].state = .healthy
                    list[2].headline = "网关 (\(gatewayIP)) 二层/端口可达（网关禁用了 ICMP 回显）"
                    list[2].detail = "路由器/热点正常在线，仅屏蔽了 Ping 响应。"
                } else {
                    list[2].state = .broken
                    list[2].headline = "局域网网关 (\(gatewayIP)) 100% 丢包无响应"
                    list[2].detail = "电脑与路由器之间的内网链路不通！请检查路由器是否死机断电、是否误设了错误的静态旁路由网关 IP，或处于访客 Wi‑Fi 隔离。"
                    list[2].quickFix = .renewDHCP(bsd: primaryBSD)
                }
            } else {
                gatewayReachable = true
                let lossPct = Int(round(Double(4 - gwPing.received) / 4.0 * 100.0))
                list[2].latencyText = String(format: "%.1f ms", gwPing.avgMs)
                if lossPct > 0 || gwPing.avgMs > 35 || gwPing.jitterMs > 20 {
                    list[2].state = .warning
                    list[2].headline = String(format: "内网到路由器延迟偏高或丢包 (平均 %.1f ms · 抖动 %.1f ms · 丢包 %d%%)", gwPing.avgMs, gwPing.jitterMs, lossPct)
                    list[2].detail = "重要提示：卡顿发生在「您电脑到路由器」这段局域网内（而非运营商宽带问题）！常见于隔墙 2.4G 干扰、无线中继器或劣质扩展坞网口。"
                    list[2].quickFix = .openWiFiChannelTool
                } else {
                    list[2].state = .healthy
                    list[2].headline = String(format: "内网路由器网关极速稳定 (平均 %.1f ms · 0%% 丢包)", gwPing.avgMs)
                    list[2].detail = "局域网一跳传输质量优秀（抖动 ±\(String(format: "%.1f", gwPing.jitterMs)) ms）。"
                }
            }
        }

        // ---------- L4: 酒店 / 机场 / 校园网 Captive Portal 强制认证页拦截 ----------
        let captive = checkCaptivePortalOnPhysicalInterface(interfaceBSD: primaryBSD)
        if captive.isIntercepted {
            list[3].state = .broken
            list[3].headline = "当前 Wi‑Fi 需要完成网页门户登录认证 (Captive Portal)"
            list[3].detail = "酒店、机场、商场或校园网网关正在拦截所有外网流量并重定向至登录页（\(captive.portalURL)）。若开启了代理或自定义 DNS 导致弹不出登录框，请点击右侧按钮直接打开。"
            list[3].quickFix = .openCaptivePortal(url: captive.portalURL)
            return (list, "定位到断网根因：当前公共 Wi‑Fi 需网页认证后才能上网", list[3].detail, .anomaly, list[3].quickFix)
        } else if captive.probeSucceeded {
            list[3].state = .healthy
            list[3].headline = "未检测到公共 Wi‑Fi 门户认证劫持"
            list[3].detail = "Apple Captive 探针 HTTP 200 Success 校验通过，内网网关正常放行外网报文。"
        } else {
            list[3].state = .warning
            list[3].headline = "门户认证探针超时无响应（待确认）"
            list[3].detail = "物理网卡连接 captive.apple.com 超时或未收到有效响应，暂无法确认无门户拦截，继续向下排查 DNS 与上级链路。"
        }

        // ---------- L5: 系统 DNS 解析 vs 物理网卡直连 223.5.5.5 DNS ----------
        let sysDNSStart = DispatchTime.now().uptimeNanoseconds
        let sysResolvedBaidu = resolveSystemIPv4(hostname: "www.baidu.com")
        let sysDNSMs = Double(DispatchTime.now().uptimeNanoseconds - sysDNSStart) / 1_000_000.0
        let directAliDNSWorks = queryDirectUDPDNS(server: "223.5.5.5", domain: "www.baidu.com", interfaceBSD: primaryBSD)

        let hasOrphanFakeDNS = configuredDNS.contains { $0.hasPrefix("198.18.") || $0.hasPrefix("198.19.") || $0 == "127.0.0.1" }
            && !hasUTun && !proxySnap.anyEnabled

        if sysResolvedBaidu == nil && directAliDNSWorks {
            list[4].state = .broken
            list[4].headline = hasOrphanFakeDNS
                ? "系统残留了已退出的代理 DNS (\(configuredDNS.joined(separator: ", ")))，导致全机无法解析域名！"
                : "外网 IP 链路其实是通的，但当前系统 DNS 服务器完全无响应！"
            list[4].detail = "典型症状：微信/QQ 能收发文字消息，但浏览器所有网页都打不开（DNS_PROBE_FINISHED_BAD_CONFIG）。点击右侧一键切换至纯净公共 DNS 即可立即恢复上网！"
            list[4].quickFix = .resetCleanDNSAndFlush
            return (list, "定位到断网根因：系统 DNS 解析失效（外网物理链路正常）", list[4].detail, .anomaly, list[4].quickFix)
        } else if hasOrphanFakeDNS {
            list[4].state = .warning
            list[4].headline = "检测到网卡手动填写了本地/代理 DNS (\(configuredDNS.joined(separator: ", ")))"
            list[4].detail = "关闭代理客户端后极易导致全机断网，建议恢复为 DHCP 自动或公共纯净 DNS。"
            list[4].quickFix = .resetCleanDNSAndFlush
        } else if let ip = sysResolvedBaidu {
            list[4].state = .healthy
            list[4].latencyText = String(format: "%.0f ms", sysDNSMs)
            list[4].headline = ip.hasPrefix("198.18.")
                ? "系统 DNS 由 TUN Fake-IP 正常接管 (\(ip))"
                : "系统域名解析工作正常 (\(ip))"
            list[4].detail = configuredDNS.isEmpty ? "当前使用路由器下发默认 DNS" : "当前活跃 DNS：\(configuredDNS.joined(separator: ", "))"
        } else {
            list[4].state = .broken
            list[4].headline = "系统 DNS 与外部公共 DNS (223.5.5.5) 均无法解析"
            list[4].detail = "光猫或上级运营商宽带未拨号成功（PON 灯闪烁 / 欠费 / 光纤中断），或手机热点无蜂窝信号。"
        }

        // ---------- L6: 系统代理死端口 & TUN 隧道假死隔离对比 ----------
        if proxySnap.httpEnabled || proxySnap.httpsEnabled || proxySnap.socksEnabled {
            let pHost = proxySnap.httpEnabled ? proxySnap.httpHost : (proxySnap.httpsEnabled ? proxySnap.httpsHost : proxySnap.socksHost)
            let pPort = proxySnap.httpEnabled ? proxySnap.httpPort : (proxySnap.httpsEnabled ? proxySnap.httpsPort : proxySnap.socksPort)
            if pPort > 0 && !quickTCPConnect(host: pHost, port: UInt16(pPort), timeoutMs: 450) {
                list[5].state = .broken
                list[5].headline = "系统代理指向了已关闭的端口 (\(pHost):\(pPort))，阻断了所有网页请求！"
                list[5].detail = "代理软件退出时未清理系统代理开关（浏览器报错 ERR_PROXY_CONNECTION_FAILED）。点击右侧按钮一键关闭失效系统代理即可秒级恢复！"
                list[5].quickFix = .disableDeadSystemProxy
                return (list, "定位到断网根因：系统代理残留死端口 (\(pHost):\(pPort))", list[5].detail, .anomaly, list[5].quickFix)
            }
        }

        // 对比「绑定物理网卡直连百度」与「走当前默认路由/TUN 访问百度 & 海外」
        let physicalDirectHTTP = probePhysicalDirectHTTP(url: "https://www.baidu.com", interfaceBSD: primaryBSD)
        let defaultDomesticHTTP = CurlHTTPProbe.fetchSync("https://www.baidu.com", timeout: 6.5, mode: .v4Only, maxBytes: 2048)
        let defaultGlobalHTTP = CurlHTTPProbe.fetchSync("https://1.1.1.1/cdn-cgi/trace", timeout: 9.0, mode: .v4Only, maxBytes: 2048)

        if physicalDirectHTTP.ok && defaultDomesticHTTP == nil && (hasUTun || proxySnap.anyEnabled) {
            list[5].state = .broken
            list[5].headline = "物理宽带/热点本身完好，但代理客户端 (TUN/代理) 卡死阻断了全机流量！"
            list[5].detail = "绕过隧道直连物理网卡 (\(primaryBSD)) 可正常上网，但经过当前虚拟网卡/代理的所有请求均超时。请切换代理节点、更新订阅或暂时退出代理软件。"
            list[5].quickFix = proxySnap.anyEnabled ? .disableDeadSystemProxy : nil
            return (list, "定位到断网根因：宽带正常，当前代理隧道/节点异常阻断了上网", list[5].detail, .anomaly, list[5].quickFix)
        } else if hasUTun && defaultDomesticHTTP != nil && defaultGlobalHTTP == nil {
            list[5].state = .warning
            list[5].headline = "国内分流正常，但海外代理节点当前无法连通"
            list[5].detail = "TUN 虚拟网卡已开启，国内直连网站正常打开，但国际节点无响应（可能是当前选中的代理节点离线或手机热点封阻了该端口协议）。"
        } else if hasUTun || proxySnap.anyEnabled {
            list[5].state = .healthy
            list[5].headline = "代理与虚拟网卡分流工作正常"
            list[5].detail = "本地代理端口与隧道转发均处于健康在线状态。"
        } else {
            list[5].state = .healthy
            list[5].headline = "当前处于纯净物理直连模式（无死代理残留）"
            list[5].detail = "未开启系统代理或虚拟网卡接管。"
        }

        // ---------- L7: 外网双线可达、MTU 1472 大包不分片黑洞与 HTTPS 系统时钟校验 ----------
        if !physicalDirectHTTP.ok && defaultDomesticHTTP == nil {
            list[6].state = .broken
            list[6].headline = gatewayReachable
                ? "电脑到路由器正常，但路由器/光猫无法连接外部互联网！"
                : "外部互联网完全不可达"
            list[6].detail = "局域网内部正常，故障出在「光猫拨号 / 运营商宽带外线 / 手机热点欠费停机」。请检查光猫 LOS 红灯或重启光猫。"
            return (list, "定位到断网根因：路由器至运营商外网中断（局域网内部正常）", list[6].detail, .anomaly, nil)
        }

        // 检查系统时钟偏差（超过 5 分钟会导致全网 TLS 证书验证失败）
        if let skewSec = physicalDirectHTTP.clockSkewSeconds, abs(skewSec) > 300 {
            let mins = Int(abs(skewSec) / 60)
            list[6].state = .broken
            list[6].headline = "本机系统时间偏差达 \(mins) 分钟，会导致全网 HTTPS 网站报证书不安全！"
            list[6].detail = "请打开「系统设置 → 通用 → 日期与时间」开启自动设置时间。"
            return (list, "定位到异常：本机系统时钟严重偏差导致 HTTPS 握手报错", list[6].detail, .anomaly, nil)
        }

        // 检查 DF 不分片大包 (1472 payload + 28 IP/ICMP = 1500 标准以太网帧；若 PPPoE/VPN 压缩了 MTU 且丢弃 ICMP PTB 会引发网页转圈黑洞)
        let df1472Pass = testDontFragmentPing(host: "223.5.5.5", payloadSize: 1472, interfaceBSD: primaryBSD)
        let df1424Pass = df1472Pass ? true : testDontFragmentPing(host: "223.5.5.5", payloadSize: 1424, interfaceBSD: primaryBSD)

        if !df1472Pass && df1424Pass {
            list[6].state = .warning
            list[6].headline = "检测到 PPPoE / 隧道大包分片受限（MTU 低于 1500）"
            list[6].detail = "若遇到「能 Ping 通、能发消息，但部分大图网页或 SSH 卡死转圈」，点击右侧将网卡 MTU 调优至 1452 即可根治。"
            list[6].quickFix = .lowerMTUTo1452
        } else {
            list[6].state = .healthy
            if let ms = defaultDomesticHTTP?.handshakeMs {
                list[6].latencyText = String(format: "%.0f ms", ms)
            }
            list[6].headline = defaultGlobalHTTP != nil
                ? "国内外双线互联网、MTU 大包传输与系统时钟全部健康！"
                : "国内互联网、MTU 传输与系统时钟健康（当前未开国际代理）"
            list[6].detail = "7 层网络协议栈逐跳核验均正常通过。"
        }

        // 汇总最终结论
        if let firstBroken = list.first(where: { $0.state == .broken }) {
            return (list, "发现故障根因：\(firstBroken.headline)", firstBroken.detail, .anomaly, firstBroken.quickFix)
        }
        if let firstWarn = list.first(where: { $0.state == .warning }) {
            return (list, "网络可用，但存在 1 项潜在隐患：\(firstWarn.title)", "\(firstWarn.headline)。\(firstWarn.detail)", .notice, firstWarn.quickFix)
        }
        return (
            list,
            "全链路 7 层体检满分通过 · 局域网与互联网状态极佳",
            isConstrained
                ? "当前连接的是手机个人热点（已激活省流监测），内网网关、DNS、代理隧道与外网链路均健康稳定。"
                : "物理射频、DHCP、路由器网关、DNS、代理分流与外网大包传输全部处于最佳工作状态。",
            .normal,
            isConstrained ? .openAppsTrafficPage : nil
        )
    }

    // MARK: - Bonjour / mDNS LAN Zero-Config Discovery

    func scanBonjourServices() {
        guard !isScanningBonjour else { return }
        isScanningBonjour = true
        bonjourServices = []

        let collector = BonjourBatchCollector()
        activeBonjourCollector = collector
        Task { @MainActor [weak self] in
            let found = await collector.discoverAll(durationSeconds: 2.4)
            guard let self else { return }
            self.bonjourServices = found
            self.activeBonjourCollector = nil
            self.isScanningBonjour = false
        }
    }

    // MARK: - Dual-Engine RDAP (HTTPS 443) + Port-43 WHOIS Query

    func runWHOISQuery(target rawTarget: String) {
        var cleaned = rawTarget
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .split(separator: "/").first.map(String.init) ?? ""
        if let colon = cleaned.lastIndex(of: ":"), cleaned.filter({ $0 == ":" }).count == 1 {
            cleaned = String(cleaned[..<colon])
        }
        guard !cleaned.isEmpty, !isQueryingWHOIS else { return }

        isQueryingWHOIS = true
        Task { @MainActor [weak self] in
            let result = await Self.performResilientWHOIS(query: cleaned)
            self?.whoisResult = result
            self?.isQueryingWHOIS = false
        }
    }

    // MARK: - Instant IPv4 CIDR / Subnet Mask Calculator

    func updateSubnetCalculation(cidrInput: String) {
        subnetResult = Self.calculateSubnet(cidrInput: cidrInput)
    }

    nonisolated static func calculateSubnet(cidrInput: String) -> SubnetCalculationResult? {
        let trimmed = cidrInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/")
        guard let ipPart = parts.first else { return nil }
        let prefixLen: Int = {
            if parts.count >= 2, let p = Int(parts[1]), (0...32).contains(p) {
                return p
            }
            return 24
        }()

        let octets = ipPart.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return nil }

        let ipU32 = (UInt32(octets[0]) << 24) | (UInt32(octets[1]) << 16) | (UInt32(octets[2]) << 8) | UInt32(octets[3])
        let maskU32: UInt32 = prefixLen == 0 ? 0 : (UInt32.max << (32 - prefixLen))
        let wildU32: UInt32 = ~maskU32
        let netU32: UInt32 = ipU32 & maskU32
        let bcastU32: UInt32 = netU32 | wildU32

        let firstUsable: UInt32
        let lastUsable: UInt32
        let hostCount: UInt64
        if prefixLen == 32 {
            firstUsable = netU32
            lastUsable = netU32
            hostCount = 1
        } else if prefixLen == 31 {
            firstUsable = netU32
            lastUsable = bcastU32
            hostCount = 2
        } else {
            firstUsable = netU32 &+ 1
            lastUsable = bcastU32 &- 1
            hostCount = (UInt64(1) << (32 - prefixLen)) - 2
        }

        let fmt: (UInt32) -> String = { v in
            "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
        }

        let scope: String = {
            if octets[0] == 10 { return "RFC 1918 私网 (A 类大型局域网 10.0.0.0/8)" }
            if octets[0] == 172 && (16...31).contains(octets[1]) {
                return octets[1] == 20 && octets[2] == 10
                    ? "iOS 个人热点专用私网段 (172.20.10.0/28)"
                    : "RFC 1918 私网 (B 类局域网 / Docker 网段)"
            }
            if octets[0] == 192 && octets[1] == 168 { return "RFC 1918 私网 (C 类家庭/办公局域网)" }
            if octets[0] == 100 && (64...127).contains(octets[1]) { return "RFC 6598 运营商大内网 CGNAT / Tailscale 网段" }
            if octets[0] == 198 && (18...19).contains(octets[1]) { return "RFC 2544 基准测试段 (Clash / Surge Fake-IP 虚拟网段)" }
            if octets[0] == 169 && octets[1] == 254 { return "APIPA 链路本地自定址 (DHCP 故障特征段)" }
            if octets[0] == 127 { return "Loopback 本机回环网段" }
            return "全球公网单播 IPv4 网段"
        }()

        return SubnetCalculationResult(
            inputCIDR: "\(fmt(ipU32))/\(prefixLen)",
            ipAddress: fmt(ipU32),
            prefixLength: prefixLen,
            subnetMask: fmt(maskU32),
            wildcardMask: fmt(wildU32),
            networkAddress: fmt(netU32),
            broadcastAddress: fmt(bcastU32),
            firstUsableIP: fmt(firstUsable),
            lastUsableIP: fmt(lastUsable),
            usableHostCount: hostCount,
            scopeType: scope
        )
    }

    // MARK: - Low-Level Probe Primitives

    private nonisolated static func isPrimaryInterfaceConstrained(bsd: String) -> Bool {
        guard let out = SafeProcessRunner.run(executable: "/sbin/ifconfig", arguments: [bsd], timeout: 1.5),
              !out.timedOut,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return false
        }
        return text.contains("constrained")
    }

    private nonisolated static func inspectARPConflictsAndGateway(gatewayIP: String) -> (conflictMessage: String?, gatewayVendor: String) {
        guard let out = SafeProcessRunner.run(executable: "/usr/sbin/arp", arguments: ["-an"], timeout: 2.0),
              !out.timedOut else {
            return (nil, "")
        }
        let text = String(decoding: out.stdout, as: UTF8.self)
        var macsByIP: [String: Set<String>] = [:]
        var gwVendor = ""

        for line in text.split(whereSeparator: \.isNewline) {
            let s = String(line)
            guard let lp = s.firstIndex(of: "("), let rp = s.firstIndex(of: ")"), lp < rp else { continue }
            let ip = String(s[s.index(after: lp)..<rp])
            if s.contains("incomplete") && ip == gatewayIP && !gatewayIP.isEmpty {
                return ("网关 (\(gatewayIP)) ARP 二层地址未解析 (incomplete)", "")
            }
            guard let atRange = s.range(of: " at ") else { continue }
            let afterAt = s[atRange.upperBound...]
            guard let macTok = afterAt.split(separator: " ").first else { continue }
            let mac = String(macTok).uppercased()
            guard mac.contains(":") && mac != "FF:FF:FF:FF:FF:FF" else { continue }
            macsByIP[ip, default: []].insert(mac)
            if ip == gatewayIP {
                gwVendor = OUIVendorLookup.identify(mac: mac, ip: ip, isGateway: true)
            }
        }

        for (ip, macs) in macsByIP where macs.count > 1 {
            return ("IP \(ip) 同时对应多个 MAC 地址 (\(macs.joined(separator: " / ")))", gwVendor)
        }
        return (nil, gwVendor)
    }

    private nonisolated static func pingHostStats(host: String, count: Int, interfaceBSD: String) -> (received: Int, avgMs: Double, jitterMs: Double) {
        var args = ["-n", "-c", String(count), "-i", "0.2", "-W", "700"]
        if !interfaceBSD.isEmpty {
            args.append(contentsOf: ["-b", interfaceBSD])
        }
        args.append(host)
        guard let out = SafeProcessRunner.run(executable: "/sbin/ping", arguments: args, timeout: 4.5) else {
            return (0, 0, 0)
        }
        let text = String(decoding: out.stdout, as: UTF8.self)
        var rtts: [Double] = []
        for line in text.split(whereSeparator: \.isNewline) {
            if let r = line.range(of: "time=") {
                let sub = line[r.upperBound...]
                let numStr = sub.split(separator: " ").first.map(String.init) ?? ""
                if let v = Double(numStr) { rtts.append(v) }
            }
        }
        guard !rtts.isEmpty else { return (0, 0, 0) }
        let avg = rtts.reduce(0, +) / Double(rtts.count)
        var jitter = 0.0
        if rtts.count >= 2 {
            var diffSum = 0.0
            for i in 1..<rtts.count { diffSum += abs(rtts[i] - rtts[i - 1]) }
            jitter = diffSum / Double(rtts.count - 1)
        }
        return (rtts.count, avg, jitter)
    }

    private nonisolated static func testDontFragmentPing(host: String, payloadSize: Int, interfaceBSD: String) -> Bool {
        var args = ["-n", "-D", "-c", "1", "-W", "900", "-s", String(payloadSize)]
        if !interfaceBSD.isEmpty {
            args.append(contentsOf: ["-b", interfaceBSD])
        }
        args.append(host)
        guard let out = SafeProcessRunner.run(executable: "/sbin/ping", arguments: args, timeout: 2.0),
              !out.timedOut,
              out.status == 0 else {
            return false
        }
        let text = String(decoding: out.stdout, as: UTF8.self)
        return text.contains("bytes from") || text.contains("time=")
    }

    private nonisolated static func checkCaptivePortalOnPhysicalInterface(interfaceBSD: String) -> (probeSucceeded: Bool, isIntercepted: Bool, portalURL: String) {
        let marker = "\n__NM_CAP__\n"
        var args = ["-s", "--max-time", "3.2", "--noproxy", "*", "-w", "\(marker)%{http_code}\t%{redirect_url}"]
        if !interfaceBSD.isEmpty {
            args.append(contentsOf: ["--interface", interfaceBSD])
        }
        args.append("http://captive.apple.com/hotspot-detect.html")

        // 先尝试通过物理网卡绑定 UDP DNS 解析 captive.apple.com，防止系统 Fake-IP (198.18.*) 导致绑定物理网卡 SYN 超时
        if !interfaceBSD.isEmpty,
           let realIP = NetworkDiagnosticsService.resolveHostViaBoundUDPDNS("captive.apple.com", interfaceBSD: interfaceBSD, ipv6: false) {
            args.insert(contentsOf: ["--resolve", "captive.apple.com:80:\(realIP)"], at: 0)
        }

        guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 4.2),
              !out.timedOut else {
            return (false, false, "")
        }
        let full = String(decoding: out.stdout, as: UTF8.self)
        guard let range = full.range(of: marker, options: .backwards) else { return (false, false, "") }
        let body = String(full[..<range.lowerBound])
        let meta = String(full[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = meta.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        let code = Int(parts.first ?? "0") ?? 0
        let redir = parts.count > 1 ? parts[1] : ""

        if (300...399).contains(code) && !redir.isEmpty {
            return (true, true, redir)
        }
        if code == 200 && !body.contains("Success") && body.count > 15 {
            return (true, true, "http://captive.apple.com")
        }
        if code == 200 && body.contains("Success") {
            return (true, false, "")
        }
        return (false, false, "")
    }

    private nonisolated static func resolveSystemIPv4(hostname: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }
        var addr = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buf)
    }

    private nonisolated static func queryDirectUDPDNS(server: String, domain: String, interfaceBSD: String) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let idx = if_nametoindex(interfaceBSD)
        if idx > 0 {
            var bound = idx
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &bound, socklen_t(MemoryLayout<UInt32>.size))
        }
        var tv = timeval(tv_sec: 1, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var pkt: [UInt8] = [0x9A, 0x2B, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        for label in domain.split(separator: ".") {
            pkt.append(UInt8(label.utf8.count))
            pkt.append(contentsOf: label.utf8)
        }
        pkt.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01])

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(53).bigEndian
        inet_pton(AF_INET, server, &dst.sin_addr)

        let sent = pkt.withUnsafeBytes { raw in
            withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, pkt.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == pkt.count else { return false }
        var resp = [UInt8](repeating: 0, count: 256)
        let n = recv(fd, &resp, resp.count, 0)
        return n >= 12 && resp[0] == 0x9A && resp[1] == 0x2B && (resp[3] & 0x0F) == 0
    }

    private nonisolated static func quickTCPConnect(host: String, port: UInt16, timeoutMs: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &dst.sin_addr) == 1 else { return false }

        let rc = withUnsafePointer(to: &dst) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, Int32(timeoutMs))
        guard pr > 0 else { return false }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
        return soErr == 0
    }

    private nonisolated static func probePhysicalDirectHTTP(url: String, interfaceBSD: String) -> (ok: Bool, clockSkewSeconds: TimeInterval?) {
        var args = ["-sI", "-4", "--max-time", "4.0", "--noproxy", "*"]
        if !interfaceBSD.isEmpty {
            args.append(contentsOf: ["--interface", interfaceBSD])
            if let u = URL(string: url), let host = u.host,
               let realIP = NetworkDiagnosticsService.resolveHostViaBoundUDPDNS(host, interfaceBSD: interfaceBSD, ipv6: false) {
                let port = u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80)
                args.append(contentsOf: ["--resolve", "\(host):\(port):\(realIP)"])
            }
        }
        args.append(url)
        guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 5.0),
              !out.timedOut, out.status == 0 else {
            return (false, nil)
        }
        let headers = String(decoding: out.stdout, as: UTF8.self)
        guard headers.contains("HTTP/") else { return (false, nil) }

        var skew: TimeInterval? = nil
        for line in headers.split(whereSeparator: \.isNewline) {
            if line.lowercased().hasPrefix("date:") {
                let rawDate = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.timeZone = TimeZone(secondsFromGMT: 0)
                df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let serverDate = df.date(from: rawDate) {
                    skew = Date().timeIntervalSince(serverDate)
                }
                break
            }
        }
        return (true, skew)
    }

    // MARK: - Dual-Engine RDAP over HTTPS (443) + Port-43 WHOIS Implementation

    private nonisolated static func performResilientWHOIS(query: String) async -> WHOISQueryResult {
        let normalizedTarget = normalizeWhoisDomainOrIP(query)

        // Engine 1: 优先走现代 ICANN 标准 RDAP over HTTPS (TCP 443)，100% 穿透 Clash TUN、系统代理与封禁 43 端口的防火墙
        if let rdapHit = await queryRDAPOverHTTPS(target: normalizedTarget) {
            return rdapHit
        }

        // Engine 2: 对尚未接入公共 RDAP 的后缀（如 .cn / .hk / .jp）回退原生 TCP 43 直查对应注册局
        return await Task.detached(priority: .userInitiated) {
            performPort43WHOIS(query: normalizedTarget)
        }.value
    }

    private nonisolated static func normalizeWhoisDomainOrIP(_ raw: String) -> String {
        let lower = raw.lowercased()
        var v4 = in_addr()
        if inet_pton(AF_INET, lower, &v4) == 1 { return lower }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, lower, &v6) == 1 { return lower }

        let parts = lower.split(separator: ".").map(String.init)
        guard parts.count >= 3 else { return lower }
        let twoPartSuffixes: Set<String> = ["com.cn", "net.cn", "org.cn", "gov.cn", "co.uk", "co.jp", "com.hk", "com.tw", "org.tw"]
        let lastTwo = "\(parts[parts.count - 2]).\(parts[parts.count - 1])"
        if twoPartSuffixes.contains(lastTwo), parts.count >= 3 {
            return "\(parts[parts.count - 3]).\(lastTwo)"
        }
        return lastTwo
    }

    private nonisolated static func queryRDAPOverHTTPS(target: String) async -> WHOISQueryResult? {
        var v4 = in_addr()
        var v6 = in6_addr()
        let isIP = inet_pton(AF_INET, target, &v4) == 1 || inet_pton(AF_INET6, target, &v6) == 1

        var endpoints: [String] = []
        if isIP {
            endpoints = [
                "https://rdap.org/ip/\(target)",
                "https://rdap.arin.net/registry/ip/\(target)",
                "https://rdap.apnic.net/ip/\(target)",
            ]
        } else {
            let tld = target.split(separator: ".").last.map(String.init) ?? ""
            if tld == "com" || tld == "net" {
                endpoints.append("https://rdap.verisign.com/\(tld)/v1/domain/\(target)")
            } else if tld == "org" {
                endpoints.append("https://rdap.publicinterestregistry.org/rdap/domain/\(target)")
            } else if tld == "dev" || tld == "app" || tld == "page" {
                endpoints.append("https://pubapi.registry.google/rdap/domain/\(target)")
            }
            endpoints.append("https://rdap.org/domain/\(target)")
        }

        for ep in endpoints {
            guard let res = await CurlHTTPProbe.fetch(ep, timeout: 12.0, mode: .v4Only, maxBytes: 65_536),
                  (200...299).contains(res.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any] else {
                continue
            }

            let serverHost = res.effectiveURL?.host ?? URL(string: ep)?.host ?? "rdap.org"
            var registrar = ""
            if let entities = json["entities"] as? [[String: Any]] {
                for ent in entities {
                    let roles = (ent["roles"] as? [String]) ?? []
                    let name = extractVCardFN(from: ent)
                    if roles.contains("registrar"), !name.isEmpty {
                        registrar = name
                        break
                    } else if registrar.isEmpty, !name.isEmpty {
                        registrar = name
                    }
                }
            }
            if registrar.isEmpty {
                registrar = ((json["name"] as? String) ?? (json["handle"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }

            var created = ""
            var expiry = ""
            var updated = ""
            if let events = json["events"] as? [[String: Any]] {
                for ev in events {
                    let action = ((ev["eventAction"] as? String) ?? "").lowercased()
                    let dateStr = formatISO8601Short((ev["eventDate"] as? String) ?? "")
                    if action.contains("registration"), created.isEmpty {
                        created = dateStr
                    } else if action.contains("expiration"), expiry.isEmpty {
                        expiry = dateStr
                    } else if action.contains("last changed") || action.contains("transfer"), updated.isEmpty {
                        updated = dateStr
                    }
                }
            }

            var nsOrCIDR: [String] = []
            if let nss = json["nameservers"] as? [[String: Any]] {
                for ns in nss.prefix(4) {
                    if let ldh = ns["ldhName"] as? String, !ldh.isEmpty {
                        nsOrCIDR.append(ldh.lowercased())
                    }
                }
            }
            if nsOrCIDR.isEmpty, let cidrs = json["cidr0_cidrs"] as? [[String: Any]] {
                for c in cidrs.prefix(3) {
                    let pfx = (c["v4prefix"] as? String) ?? (c["v6prefix"] as? String) ?? ""
                    let len = c["length"].map { "\($0)" } ?? ""
                    if !pfx.isEmpty && !len.isEmpty {
                        nsOrCIDR.append("\(pfx)/\(len)")
                    }
                }
            }
            if nsOrCIDR.isEmpty,
               let sAddr = json["startAddress"] as? String,
               let eAddr = json["endAddress"] as? String {
                nsOrCIDR.append("\(sAddr) - \(eAddr)")
            }

            let statuses = ((json["status"] as? [String]) ?? []).prefix(3).joined(separator: ", ")
            let prettyData = (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])) ?? res.data
            let prettyStr = String(decoding: prettyData.prefix(8000), as: UTF8.self)

            var summaryHeader = [
                "# RDAP over HTTPS (RFC 9083) — 权威源: \(serverHost)",
                "Query: \(target)",
                "Registrar / Network: \(registrar.isEmpty ? "—" : registrar)",
                "Created: \(created.isEmpty ? "—" : created)",
                "Expires / Updated: \(expiry.isEmpty ? (updated.isEmpty ? "—" : updated) : expiry)",
                "NameServers / CIDR: \(nsOrCIDR.isEmpty ? "—" : nsOrCIDR.joined(separator: ", "))",
                "Status: \(statuses.isEmpty ? "active" : statuses)",
                "",
            ].joined(separator: "\n")
            summaryHeader += prettyStr

            return WHOISQueryResult(
                target: target,
                serverUsed: "\(serverHost) (HTTPS RDAP)",
                registrarOrOrg: registrar.isEmpty ? "已返回 RDAP 权威注册记录" : registrar,
                createdDate: created.isEmpty ? "—" : created,
                expiryDate: expiry.isEmpty ? (updated.isEmpty ? "—" : "更新于 \(updated)") : expiry,
                nameServersOrCIDR: nsOrCIDR.isEmpty ? "—" : nsOrCIDR.joined(separator: ", "),
                statusSummary: statuses.isEmpty ? "Active" : statuses,
                rawText: summaryHeader,
                errorMessage: nil
            )
        }
        return nil
    }

    private nonisolated static func extractVCardFN(from entity: [String: Any]) -> String {
        guard let vcard = entity["vcardArray"] as? [Any],
              vcard.count >= 2,
              let props = vcard[1] as? [[Any]] else {
            return ""
        }
        for prop in props where prop.count >= 4 {
            let key = ((prop[0] as? String) ?? "").lowercased()
            if key == "fn" || key == "org" {
                if let val = prop[3] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return val.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return ""
    }

    private nonisolated static func formatISO8601Short(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        return String(raw.prefix(19)).replacingOccurrences(of: "T", with: " ")
    }

    private nonisolated static func performPort43WHOIS(query: String) -> WHOISQueryResult {
        // 按后缀直连对应权威注册局，避免 whois.iana.org:43 被代理拦截
        let tld = query.split(separator: ".").last?.lowercased() ?? ""
        let directTLDMap: [String: String] = [
            "cn": "whois.cnnic.cn",
            "hk": "whois.hkirc.hk",
            "tw": "whois.twnic.net.tw",
            "jp": "whois.jprs.jp",
            "kr": "whois.kr",
            "uk": "whois.nic.uk",
            "io": "whois.nic.io",
            "ai": "whois.nic.ai",
            "me": "whois.nic.me",
            "co": "whois.nic.co",
        ]

        var targetServer = directTLDMap[tld] ?? "whois.iana.org"
        var ianaResp = ""
        if targetServer == "whois.iana.org" {
            ianaResp = queryTCPWhoisServer(server: "whois.iana.org", query: query, timeoutSec: 5)
            for line in ianaResp.split(whereSeparator: \.isNewline) {
                let lower = line.lowercased()
                if lower.hasPrefix("refer:") || lower.hasPrefix("whois:") {
                    let s = line.drop(while: { $0 != ":" }).dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty {
                        targetServer = s
                        break
                    }
                }
            }
        }

        let finalRaw: String
        if targetServer != "whois.iana.org" {
            let sub = queryTCPWhoisServer(server: targetServer, query: query, timeoutSec: 7)
            finalRaw = sub.isEmpty ? ianaResp : sub
        } else {
            finalRaw = ianaResp
        }

        guard !finalRaw.isEmpty else {
            return WHOISQueryResult(
                target: query,
                serverUsed: targetServer,
                errorMessage: "HTTPS RDAP 未收录该后缀，且回退传统 WHOIS 端口 (TCP 43) 被当前网络或代理拦截"
            )
        }

        var registrar = ""
        var created = ""
        var expiry = ""
        var nsList: [String] = []
        var statusList: [String] = []

        for line in finalRaw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !val.isEmpty else { continue }

            if registrar.isEmpty && (key == "registrar" || key == "sponsoring registrar" || key == "orgname" || key == "org-name" || key == "netname" || key == "descr") {
                registrar = val
            } else if created.isEmpty && (key.contains("creation date") || key == "created" || key == "registration time" || key == "regdate") {
                created = val
            } else if expiry.isEmpty && (key.contains("expiry date") || key.contains("expiration") || key == "paid-till") {
                expiry = val
            } else if key == "name server" || key == "nserver" || key == "cidr" || key == "inetnum" || key == "route" {
                if nsList.count < 4 { nsList.append(val) }
            } else if key == "domain status" || key == "status" {
                if statusList.count < 2 {
                    statusList.append(String(val.split(separator: " ").first ?? Substring(val)))
                }
            }
        }

        return WHOISQueryResult(
            target: query,
            serverUsed: targetServer,
            registrarOrOrg: registrar.isEmpty ? "已返回原始注册记录" : registrar,
            createdDate: created.isEmpty ? "—" : created,
            expiryDate: expiry.isEmpty ? "—" : expiry,
            nameServersOrCIDR: nsList.isEmpty ? "—" : nsList.joined(separator: ", "),
            statusSummary: statusList.isEmpty ? "Active" : statusList.joined(separator: ", "),
            rawText: String(finalRaw.prefix(8000)),
            errorMessage: nil
        )
    }

    private nonisolated static func queryTCPWhoisServer(server: String, query: String, timeoutSec: Int) -> String {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(server, "43", &hints, &res) == 0, let first = res else { return "" }
        defer { freeaddrinfo(first) }

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return "" }
        defer { close(fd) }

        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard Darwin.connect(fd, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0 else { return "" }
        let payload = Array("\(query)\r\n".utf8)
        _ = payload.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress, payload.count, 0)
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count < 32_768 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Bonjour / mDNS Concurrent Browser Collector

@MainActor
private final class BonjourBatchCollector: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var services: [NetService] = []
    private var typeCategoryMap: [String: String] = [:]

    func discoverAll(durationSeconds: TimeInterval) async -> [BonjourDiscoveredService] {
        let specs: [(type: String, badge: String)] = [
            ("_smb._tcp.", "SMB 文件共享/NAS"),
            ("_afpovertcp._tcp.", "AFP 时间机器/NAS"),
            ("_ssh._tcp.", "SSH 远程主机"),
            ("_http._tcp.", "局域网网页后台"),
            ("_airplay._tcp.", "AirPlay 投屏"),
            ("_raop._tcp.", "AirPlay 音频接收器"),
            ("_companion-link._tcp.", "Apple 生态协同设备"),
            ("_ipp._tcp.", "网络打印机"),
            ("_hap._tcp.", "HomeKit 智能配件"),
        ]
        for s in specs {
            typeCategoryMap[s.type] = s.badge
            let b = NetServiceBrowser()
            b.delegate = self
            browsers.append(b)
            b.searchForServices(ofType: s.type, inDomain: "local.")
        }

        try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
        browsers.forEach { $0.stop() }

        var results: [BonjourDiscoveredService] = []
        var seen = Set<String>()
        for svc in services {
            let host = (svc.hostName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let ip = extractFirstIPv4(from: svc.addresses ?? [])
            let port = max(0, svc.port)
            let badge = typeCategoryMap[svc.type] ?? svc.type
            let item = BonjourDiscoveredService(
                name: svc.name,
                serviceType: svc.type,
                categoryBadge: badge,
                hostName: host.isEmpty ? "local" : host,
                ipAddress: ip,
                port: port
            )
            if !seen.contains(item.id) {
                seen.insert(item.id)
                results.append(item)
            }
        }
        browsers.removeAll()
        services.removeAll()
        return results.sorted {
            if $0.categoryBadge != $1.categoryBadge { return $0.categoryBadge < $1.categoryBadge }
            return $0.name < $1.name
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        Task { @MainActor in
            service.delegate = self
            self.services.append(service)
            service.resolve(withTimeout: 1.6)
        }
    }

    private func extractFirstIPv4(from datas: [Data]) -> String {
        for d in datas where d.count >= MemoryLayout<sockaddr_in>.size {
            let fam = d.withUnsafeBytes { raw in
                raw.load(as: sockaddr.self).sa_family
            }
            if fam == sa_family_t(AF_INET) {
                var sin = d.withUnsafeBytes { $0.load(as: sockaddr_in.self).sin_addr }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    return String(cString: buf)
                }
            }
        }
        return ""
    }
}

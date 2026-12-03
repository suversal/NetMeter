import AppKit
import CFNetwork
import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

struct InterfaceHardwareStatus: Equatable, Sendable {
    var wifiConnected: Bool = false
    var wifiInterface: String = ""
    var wifiSummary: String = "未连接"

    var ethernetConnected: Bool = false
    var ethernetInterface: String = ""
    var ethernetSummary: String = "未连接"

    var gatewayIP: String = ""
}

struct GeoIPBadge: Equatable, Sendable {
    var flag: String        // 如 "🇨🇳", "🇺🇸", "🇭🇰"
    var shortLabel: String  // 如 "电信", "美国", "香港"

    var displayText: String {
        if flag.isEmpty && shortLabel.isEmpty { return "" }
        if shortLabel.isEmpty { return flag }
        if flag.isEmpty { return shortLabel }
        return "\(flag) \(shortLabel)"
    }
}

enum HoveredInterfaceKind: String, Equatable, Sendable {
    case wifi
    case ethernet
}

struct WiFiRadioDetail: Equatable, Sendable {
    var powerOn: Bool = false
    var ssid: String = ""
    var phyModeText: String = ""       // 如 "802.11ax (5GHz)"
    var txRateText: String = ""        // 如 "1080 Mbps"
    var rssiDbm: Int? = nil            // 如 -47
    var noiseDbm: Int? = nil           // 如 -94
    var snrDb: Int? = nil              // 如 47
    var channelText: String = ""       // 如 "149 (80 MHz)"
    var securityText: String = ""      // 如 "WPA3 个人级"
}

struct ActiveTunnelInfo: Identifiable, Equatable, Sendable {
    var id: String { bsdName }
    var bsdName: String                // 如 "utun4" / "utun1024"
    var displayName: String            // 如 "Tailscale" / "TUN 代理"
    var ipv4: String = ""
    var ipv6: String = ""
    var mtu: Int = 0

    var isProxyTunnel: Bool {
        !LANClassifier.isOverlayOrCGNAT(ipv4, isV6: false) && !LANClassifier.isOverlayOrCGNAT(ipv6, isV6: true)
    }
}

struct NetworkInterfaceDetail: Equatable, Sendable {
    var kind: HoveredInterfaceKind
    var bsdName: String = ""           // 如 "en0"
    var hardwarePortName: String = ""  // 如 "Wi‑Fi" / "USB 10/100/1000 LAN"
    var macAddress: String = ""        // 如 "72:22:6D:0D:AF:5B"
    var mtu: Int = 0                   // 如 1500
    var isConnected: Bool = false
    var linkSpeedText: String = ""     // 如 "1080 Mbps" / "1 Gbps"
    var ipv4Address: String = ""       // 如 "172.20.10.2"
    var subnetMask: String = ""        // 如 "255.255.255.240"
    var routerIP: String = ""          // 如 "172.20.10.1"
    var dnsServers: [String] = []      // 如 ["114.114.114.114"]
    var ipv6Addresses: [LocalInterfaceAddress] = []
    var wifiDetail: WiFiRadioDetail? = nil
}

struct LinkHopMetric: Equatable, Sendable {
    var title: String
    var detail: String
    var latencyMs: Double? = nil
    var level: InsightLevel
}

struct SegmentedLinkHealth: Equatable, Sendable {
    var score: Int = 100
    var overallLevel: InsightLevel = .normal
    var summaryLabel: String = "正在检测网络质量…"
    var physicalHop: LinkHopMetric = LinkHopMetric(title: "本地连接", detail: "检测中", level: .normal)
    var gatewayHop: LinkHopMetric = LinkHopMetric(title: "路由器", detail: "—", level: .normal)
    var internetHop: LinkHopMetric = LinkHopMetric(title: "互联网", detail: "—", level: .normal)
    var dnsHop: LinkHopMetric = LinkHopMetric(title: "DNS 解析", detail: "—", level: .normal)
    var captivePortalDetected: Bool = false
}

struct LocalInterfaceAddress: Identifiable, Equatable, Sendable {
    var id: String { "\(bsdName)|\(address)" }
    let bsdName: String             // 如 "en0", "en1"
    var interfaceLabel: String      // 如 "有线 en0", "Wi‑Fi en1"
    let address: String             // 完整 IPv4 或 IPv6
    let isIPv6: Bool
    let kindBadge: String           // 如 "内网 IPv4", "电信公网 IPv6", "内网 IPv6"
    let flag: String                // 公网 IPv6 时带 "🇨🇳" 等
    let isPublic: Bool
}

private actor GeoIPMemoryCache {
    static let shared = GeoIPMemoryCache()
    private var cache: [String: GeoIPBadge] = [:]

    func get(_ ip: String) -> GeoIPBadge? {
        cache[ip]
    }

    func set(_ ip: String, badge: GeoIPBadge) {
        if cache.count >= 1024 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[ip] = badge
    }
}

actor BoundDirectProfileCache {
    static let shared = BoundDirectProfileCache()
    private var cache: [String: ExitIPProfile] = [:]

    func get(_ ip: String) -> ExitIPProfile? {
        cache[ip.lowercased()]
    }

    func set(_ ip: String, profile: ExitIPProfile) {
        if cache.count >= 256 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[ip.lowercased()] = profile
    }
}

/// v3.5+ 增强实时网络诊断服务：
/// 1. 绑定物理网卡绕过 Clash TUN (utun) 的真实宽带双栈公网 IP（IPv4 + IPv6）+ 代理/全局路由双栈出口 IP
/// 2. 内存缓存的 GeoIP 国旗 Emoji 与运营商/地区短标签（离线前缀兜底 + 在线轻量查询）
/// 3. getifaddrs + CoreWLAN + SCDynamicStore 零子进程全量网卡参数（MAC、Wi‑Fi 模式/RSSI/噪音/SNR/信道、子网掩码、路由器、DNS、活跃隧道）
/// 4. 严格仅在 Popover 打开期间运行的 /sbin/ping 实时延迟与射频刷新监测（关闭即 0% CPU）
@MainActor
final class NetworkDiagnosticsService: ObservableObject {
    @Published var hardwareStatus: InterfaceHardwareStatus = InterfaceHardwareStatus()
    @Published var localAddresses: [LocalInterfaceAddress] = []
    @Published var wifiDetail: NetworkInterfaceDetail = NetworkInterfaceDetail(kind: .wifi, bsdName: "en0", hardwarePortName: "Wi‑Fi")
    @Published var ethernetDetail: NetworkInterfaceDetail = NetworkInterfaceDetail(kind: .ethernet, hardwarePortName: "以太网")
    @Published var activeTunnels: [ActiveTunnelInfo] = []

    var primaryInterfaceKind: HoveredInterfaceKind {
        if hardwareStatus.ethernetConnected && !hardwareStatus.wifiConnected {
            return .ethernet
        }
        if hardwareStatus.wifiConnected {
            return .wifi
        }
        return hardwareStatus.ethernetConnected ? .ethernet : .wifi
    }

    func detail(for kind: HoveredInterfaceKind) -> NetworkInterfaceDetail {
        switch kind {
        case .wifi: return wifiDetail
        case .ethernet: return ethernetDetail
        }
    }

    @Published var directPublicIP: String = "查询中…"
    @Published var directPublicIPv6: String = ""
    @Published var directGeoBadge: GeoIPBadge? = nil
    @Published var directGeoBadgeV6: GeoIPBadge? = nil

    @Published var proxyPublicIP: String = "检测中…"
    @Published var proxyPublicIPv6: String = ""
    @Published var proxyGeoBadge: GeoIPBadge? = nil
    @Published var proxyGeoBadgeV6: GeoIPBadge? = nil
    @Published var detectedProxyModeLabel: String? = nil   // 如 ":7897" 或 "TUN"

    @Published var isRefreshingIPs: Bool = false

    @Published var latestPingMs: Double? = nil
    @Published var pingTimedOut: Bool = false
    @Published var pingHistoryMs: [Double?] = Array(repeating: nil, count: 12)
    @Published var activePingDisplayTarget: String = "网关"
    @Published var jitterMs: Double? = nil
    @Published var packetLossPercent: Double = 0
    @Published var linkHealth: SegmentedLinkHealth = SegmentedLinkHealth()
    @Published var remoteGeoBadges: [String: GeoIPBadge] = [:]

    private let workerQueue = DispatchQueue(label: "com.local.netmeter.diagnostics", qos: .utility)
    private var pingTimer: DispatchSourceTimer? = nil
    private var isPopoverOpen: Bool = false
    private var isPinging: Bool = false
    private var isProbingLinkHealth: Bool = false
    private var pingTickCounter: Int = 0
    private var recordedPingSamples: [Double?] = []
    private var lastCaptiveCheckIP: String = ""
    private var cachedCaptivePortalDetected: Bool = false
    private var inFlightGeoKeys: Set<String> = []
    private var lastKnownLocalIP: String = ""
    private var hasFetchedInitialIPs: Bool = false
    private var extraHintProxyPorts: [Int] = []

    private var currentPreset: PingTargetPreset = .gateway
    private var currentCustomHost: String = "1.1.1.1"

    func configure(preset: PingTargetPreset, customHost: String) {
        let changed = (preset != currentPreset) || (customHost != currentCustomHost)
        currentPreset = preset
        currentCustomHost = customHost.trimmingCharacters(in: .whitespacesAndNewlines)
        updateActivePingDisplayTarget()
        if changed {
            recordedPingSamples.removeAll()
            jitterMs = nil
            packetLossPercent = 0
            if isPopoverOpen {
                pingHistoryMs = Array(repeating: nil, count: 12)
                latestPingMs = nil
                pingTimedOut = false
                triggerSinglePing()
            }
        }
    }

    func updateDiscoveredProxyPorts(_ ports: [Int]) {
        extraHintProxyPorts = ports
    }

    func notifyLocalIPMaybeChanged(_ newLocalIP: String) {
        guard !newLocalIP.isEmpty, newLocalIP != "—", newLocalIP != lastKnownLocalIP else { return }
        lastKnownLocalIP = newLocalIP
        refreshNetworkAndIPs(force: true)
    }

    func setPopoverVisible(_ visible: Bool) {
        guard isPopoverOpen != visible else { return }
        isPopoverOpen = visible
        if visible {
            refreshHardwareStatusAsync()
            if !hasFetchedInitialIPs || directPublicIP == "获取失败" {
                refreshNetworkAndIPs(force: false)
            }
            startPingTimer()
        } else {
            stopPingTimer()
        }
    }

    func refreshHardwareStatusAsync() {
        workerQueue.async { [weak self] in
            let snap = Self.readHardwareAndAddressesSync()
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyHardwareSnapshot(snap)
            }
        }
    }

    private func applyHardwareSnapshot(_ snap: HardwareInventorySnapshot) {
        if hardwareStatus != snap.status { hardwareStatus = snap.status }
        if localAddresses != snap.addresses { localAddresses = snap.addresses }
        if wifiDetail != snap.wifiDetail { wifiDetail = snap.wifiDetail }
        if ethernetDetail != snap.ethernetDetail { ethernetDetail = snap.ethernetDetail }
        if activeTunnels != snap.tunnels { activeTunnels = snap.tunnels }
        updateActivePingDisplayTarget()
    }

    /// 供主窗口「IP 体检」直接打开时调用：确保本机网卡快照与物理直连/代理公网 IP 已完成首轮探测，避免直连出口显示「待检测」
    func ensurePublicIPsReady() async {
        if localAddresses.isEmpty {
            let snap = await Task.detached(priority: .userInitiated) {
                Self.readHardwareAndAddressesSync()
            }.value
            applyHardwareSnapshot(snap)
        }
        if !directPublicIP.contains(".") && directPublicIPv6.isEmpty && !isRefreshingIPs {
            refreshNetworkAndIPs(force: false)
        }
        // 等待正在进行的公网 IP 探测收敛（上限 4.2 秒，不阻塞后续超时降级）
        for _ in 0..<28 {
            if !isRefreshingIPs && (directPublicIP.contains(".") || !directPublicIPv6.isEmpty || directPublicIP == "获取失败") {
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private var refreshGeneration: UInt64 = 0

    func refreshNetworkAndIPs(force: Bool) {
        if isRefreshingIPs && !force { return }
        refreshGeneration &+= 1
        let curGen = refreshGeneration
        isRefreshingIPs = true
        hasFetchedInitialIPs = true
        if force {
            directPublicIP = "查询中…"
            directPublicIPv6 = ""
            directGeoBadge = nil
            directGeoBadgeV6 = nil
            proxyPublicIP = "检测中…"
            proxyPublicIPv6 = ""
            proxyGeoBadge = nil
            proxyGeoBadgeV6 = nil
        }

        let hintPorts = extraHintProxyPorts
        workerQueue.async { [weak self] in
            let snap = Self.readHardwareAndAddressesSync()
            let primaryBSD: String = {
                if let sysPrimary = NetworkInfoReader.primaryPhysicalInterface(),
                   snap.addresses.contains(where: { $0.bsdName == sysPrimary }) {
                    return sysPrimary
                }
                if snap.status.ethernetConnected && !snap.status.ethernetInterface.isEmpty {
                    return snap.status.ethernetInterface
                }
                if snap.status.wifiConnected && !snap.status.wifiInterface.isEmpty {
                    return snap.status.wifiInterface
                }
                return snap.addresses.first?.bsdName ?? "en0"
            }()
            let hasUTun = Self.hasActiveTunnelInterfaceSync()

            DispatchQueue.main.async {
                guard let self, self.refreshGeneration == curGen else { return }
                self.applyHardwareSnapshot(snap)
            }

            Task.detached(priority: .utility) {
                async let dV4Task = Self.fetchDirectBoundIP(interfaceBSD: primaryBSD, ipv6: false)
                // 严禁在外部 IPv6 回显失败时用本机地址冒充已验证的公网出口 IPv6（本机 IPv6 已在双栈明细独立呈现）
                async let dV6Task = Self.fetchDirectBoundIP(interfaceBSD: primaryBSD, ipv6: true, fallbackInterfaceV6: "")
                async let proxyTask = Self.fetchProxyOrTunnelExitIPs(hintPorts: hintPorts, hasUTun: hasUTun)

                let (dV4, dV6, pRes) = await (dV4Task, dV6Task, proxyTask)

                // 若 TUN 未改变出口（无代理端口且默认路由 IP 与物理网卡直连 IP 完全一致），归类为未开启代理
                let isUnproxiedSameExit = (pRes.modeLabel == "TUN")
                    && (pRes.v4 == dV4)
                    && (pRes.v6.isEmpty || pRes.v6 == dV6)
                let finalProxyV4 = isUnproxiedSameExit ? "未开启代理" : pRes.v4
                let finalProxyV6 = isUnproxiedSameExit ? "" : pRes.v6
                let finalModeLabel: String? = isUnproxiedSameExit ? nil : pRes.modeLabel

                // 并发解析唯一出口公网 IP 的 GeoIP 国旗与运营商/国家短标签（优先离线库，在线仅走 HTTPS）
                async let gDV4 = Self.resolveGeoIPBadge(for: dV4, interfaceBSD: primaryBSD)
                async let gDV6 = Self.resolveGeoIPBadge(for: dV6, interfaceBSD: primaryBSD)
                async let gPV4 = Self.resolveGeoIPBadge(for: finalProxyV4, proxyArg: pRes.curlProxyArg)
                async let gPV6 = Self.resolveGeoIPBadge(for: finalProxyV6, proxyArg: pRes.curlProxyArg)

                let (bDV4, bDV6, bPV4, bPV6) = await (gDV4, gDV6, gPV4, gPV6)

                await MainActor.run { [weak self] in
                    guard let self, self.refreshGeneration == curGen else { return }
                    self.directPublicIP = dV4
                    self.directPublicIPv6 = dV6
                    self.directGeoBadge = bDV4
                    self.directGeoBadgeV6 = bDV6

                    self.proxyPublicIP = finalProxyV4
                    self.proxyPublicIPv6 = finalProxyV6
                    self.proxyGeoBadge = bPV4
                    self.proxyGeoBadgeV6 = bPV6
                    self.detectedProxyModeLabel = finalModeLabel
                    self.isRefreshingIPs = false
                }
            }
        }
    }

    // MARK: - Ping Lifecycle (Strict 0% Background CPU When Closed)

    private func updateActivePingDisplayTarget() {
        switch currentPreset {
        case .gateway:
            let gw = hardwareStatus.gatewayIP
            activePingDisplayTarget = gw.isEmpty ? "网关 (未就绪)" : "网关 \(gw)"
        case .aliDNS:
            activePingDisplayTarget = "223.5.5.5"
        case .custom:
            let h = currentCustomHost.isEmpty ? "1.1.1.1" : currentCustomHost
            activePingDisplayTarget = h
        }
    }

    private func resolvedPingHost() -> String {
        switch currentPreset {
        case .gateway:
            return hardwareStatus.gatewayIP
        case .aliDNS:
            return "223.5.5.5"
        case .custom:
            let clean = currentCustomHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".:-"))
            if !clean.isEmpty && !clean.hasPrefix("-") && clean.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
                return clean
            }
            return "1.1.1.1"
        }
    }

    private func startPingTimer() {
        stopPingTimer()
        pingTickCounter = 0
        triggerSinglePing()
        refreshLinkHealthAsync()
        let timer = DispatchSource.makeTimerSource(queue: workerQueue)
        timer.schedule(deadline: .now() + .milliseconds(2500), repeating: .milliseconds(2500), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isPopoverOpen else { return }
                self.pingTickCounter &+= 1
                self.refreshHardwareStatusAsync()
                self.triggerSinglePing()
                if self.pingTickCounter % 2 == 0 {
                    self.refreshLinkHealthAsync()
                }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func stopPingTimer() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    private func triggerSinglePing() {
        guard isPopoverOpen, !isPinging else { return }
        let host = resolvedPingHost()
        guard !host.isEmpty else {
            pingTimedOut = true
            latestPingMs = nil
            return
        }
        isPinging = true
        workerQueue.async { [weak self] in
            let ms = Self.runSinglePingSync(host: host)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isPinging = false
                guard self.isPopoverOpen else { return }
                self.latestPingMs = ms
                self.pingTimedOut = (ms == nil)
                var hist = self.pingHistoryMs
                hist.append(ms)
                if hist.count > 12 {
                    hist.removeFirst(hist.count - 12)
                }
                self.pingHistoryMs = hist

                self.recordedPingSamples.append(ms)
                if self.recordedPingSamples.count > 24 {
                    self.recordedPingSamples.removeFirst(self.recordedPingSamples.count - 24)
                }
                self.recomputeJitterAndLoss()
            }
        }
    }

    private func recomputeJitterAndLoss() {
        let total = recordedPingSamples.count
        guard total > 0 else {
            packetLossPercent = 0
            jitterMs = nil
            return
        }
        let failed = recordedPingSamples.filter { $0 == nil }.count
        packetLossPercent = Double(failed) / Double(total) * 100.0

        let valid = recordedPingSamples.compactMap { $0 }
        if valid.count >= 2 {
            var diffSum: Double = 0
            for i in 1..<valid.count {
                diffSum += abs(valid[i] - valid[i - 1])
            }
            jitterMs = diffSum / Double(valid.count - 1)
        } else {
            jitterMs = nil
        }
    }

    private nonisolated static func runSinglePingSync(host: String, boundInterface: String? = nil, waitMs: Int = 1000) -> Double? {
        var args = ["-n", "-c", "1", "-W", "\(waitMs)"]
        if let bsd = boundInterface, !bsd.isEmpty {
            args += ["-b", bsd]
        }
        args.append(host)
        guard let out = SafeProcessRunner.run(
            executable: "/sbin/ping",
            arguments: args,
            timeout: Double(waitMs) / 1000.0 + 0.6
        ), !out.timedOut, out.status == 0,
        let text = String(data: out.stdout, encoding: .utf8) else {
            return nil
        }

        if let range = text.range(of: "time=") {
            let after = text[range.upperBound...]
            let numStr = after.prefix { $0.isNumber || $0 == "." }
            if let val = Double(numStr) {
                return val
            }
        }
        return nil
    }

    // MARK: - Multi-NIC Hardware + Wi-Fi Radio + IPv4/IPv6 + Router/DNS + Tunnel Inventory (Zero Subprocess)

    private struct HardwareInventorySnapshot: Sendable {
        var status: InterfaceHardwareStatus
        var addresses: [LocalInterfaceAddress]
        var wifiDetail: NetworkInterfaceDetail
        var ethernetDetail: NetworkInterfaceDetail
        var tunnels: [ActiveTunnelInfo]
    }

    private struct ServiceNetConfig {
        var router: String = ""
        var subnetMask: String = ""
        var dnsServers: [String] = []
    }

    private nonisolated static func readHardwareAndAddressesSync() -> HardwareInventorySnapshot {
        var status = InterfaceHardwareStatus()
        var wifiBSDSet = Set<String>()
        var ethBSDList: [(bsd: String, name: String)] = []
        var portNameByBSD: [String: String] = [:]
        var scMACByBSD: [String: String] = [:]

        if let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for iface in list {
                guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String?, bsd.hasPrefix("en"),
                      let type = SCNetworkInterfaceGetInterfaceType(iface) as String? else { continue }
                let disp = (SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?) ?? bsd
                let normDisp = disp.replacingOccurrences(of: "\u{2011}", with: "-")
                portNameByBSD[bsd] = disp
                if let mac = SCNetworkInterfaceGetHardwareAddressString(iface) as String?, !mac.isEmpty {
                    scMACByBSD[bsd] = mac.uppercased()
                }
                if type == (kSCNetworkInterfaceTypeIEEE80211 as String)
                    || normDisp.localizedCaseInsensitiveContains("wi-fi")
                    || normDisp.localizedCaseInsensitiveContains("wifi")
                    || normDisp.localizedCaseInsensitiveContains("airport")
                    || normDisp.contains("无线") {
                    wifiBSDSet.insert(bsd)
                } else {
                    ethBSDList.append((bsd, disp))
                }
            }
        }

        // 若某块 en* 是 CoreWLAN 接口但未在上面命中，补充标记为 Wi‑Fi
        var cwCandidates = Set(["en0", "en1"])
        if let cwNames = CWWiFiClient.shared().interfaceNames() {
            cwCandidates.formUnion(cwNames)
        }
        for candidate in cwCandidates.sorted() where CWWiFiClient.shared().interface(withName: candidate) != nil {
            wifiBSDSet.insert(candidate)
            if portNameByBSD[candidate] == nil {
                portNameByBSD[candidate] = "Wi‑Fi"
            }
            ethBSDList.removeAll { $0.bsd == candidate }
        }

        var ipv4ByBSD: [String: String] = [:]
        var globalIPv6ByBSD: [String: String] = [:]
        var netmaskByBSD: [String: String] = [:]
        var baudByBSD: [String: UInt64] = [:]
        var mtuByBSD: [String: Int] = [:]
        var liveMACByBSD: [String: String] = [:]
        var collected: [LocalInterfaceAddress] = []
        var seenKey = Set<String>()
        var utunMap: [String: ActiveTunnelInfo] = [:]

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { freeifaddrs(first) }
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = ptr {
                let flags = Int32(cur.pointee.ifa_flags)
                let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
                let name = String(cString: cur.pointee.ifa_name)

                if (name.hasPrefix("en") || name.hasPrefix("pdp_ip")), let addr = cur.pointee.ifa_addr {
                    let fam = Int32(addr.pointee.sa_family)
                    if fam == AF_LINK {
                        if let dataPtr = cur.pointee.ifa_data {
                            let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                            if ifData.ifi_baudrate > 0 {
                                baudByBSD[name] = UInt64(ifData.ifi_baudrate)
                            }
                            if ifData.ifi_mtu > 0 {
                                mtuByBSD[name] = Int(ifData.ifi_mtu)
                            }
                        }
                        if let mac = extractLinkMAC(addr), !mac.isEmpty {
                            liveMACByBSD[name] = mac
                        }
                    } else if isUp && (fam == AF_INET || fam == AF_INET6) {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                            let rawHost = String(cString: hostname)
                            let cleanIP = String(rawHost.split(separator: "%", maxSplits: 1).first ?? Substring(rawHost))
                            let lower = cleanIP.lowercased()

                            let ifaceLabel: String = {
                                if wifiBSDSet.contains(name) { return "Wi‑Fi \(name)" }
                                if name.hasPrefix("pdp_ip") { return "蜂窝 \(name)" }
                                return "有线 \(name)"
                            }()

                            if fam == AF_INET {
                                if !cleanIP.hasPrefix("127.") && !cleanIP.hasPrefix("169.254.") {
                                    if ipv4ByBSD[name] == nil { ipv4ByBSD[name] = cleanIP }
                                    if netmaskByBSD[name] == nil,
                                       let maskPtr = cur.pointee.ifa_netmask,
                                       maskPtr.pointee.sa_family == UInt8(AF_INET) {
                                        var maskBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                                        if getnameinfo(maskPtr, socklen_t(maskPtr.pointee.sa_len), &maskBuf, socklen_t(maskBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                                            netmaskByBSD[name] = String(cString: maskBuf)
                                        }
                                    }
                                    let dedup = "\(name)|\(cleanIP)"
                                    if !seenKey.contains(dedup) {
                                        seenKey.insert(dedup)
                                        collected.append(LocalInterfaceAddress(
                                            bsdName: name,
                                            interfaceLabel: ifaceLabel,
                                            address: cleanIP,
                                            isIPv6: false,
                                            kindBadge: "内网 IPv4",
                                            flag: "",
                                            isPublic: false
                                        ))
                                    }
                                }
                            } else if fam == AF_INET6 {
                                if lower != "::1" && !lower.hasPrefix("fe80:") {
                                    let v6Meta = classifyIPv6Address(lower)
                                    if v6Meta.isPublic && !LANClassifier.isFakeIP(lower, isV6: true) && globalIPv6ByBSD[name] == nil {
                                        globalIPv6ByBSD[name] = lower
                                    }
                                    let dedup = "\(name)|\(lower)"
                                    if !seenKey.contains(dedup) {
                                        seenKey.insert(dedup)
                                        collected.append(LocalInterfaceAddress(
                                            bsdName: name,
                                            interfaceLabel: ifaceLabel,
                                            address: lower,
                                            isIPv6: true,
                                            kindBadge: v6Meta.kind,
                                            flag: v6Meta.flag,
                                            isPublic: v6Meta.isPublic
                                        ))
                                    }
                                }
                            }
                        }
                    }
                } else if name.hasPrefix("utun"), let addr = cur.pointee.ifa_addr {
                    let fam = Int32(addr.pointee.sa_family)
                    if fam == AF_LINK, let dataPtr = cur.pointee.ifa_data {
                        let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                        if ifData.ifi_mtu > 0 {
                            var entry = utunMap[name] ?? ActiveTunnelInfo(bsdName: name, displayName: "VPN 隧道")
                            entry.mtu = Int(ifData.ifi_mtu)
                            utunMap[name] = entry
                        }
                    } else if isUp && (fam == AF_INET || fam == AF_INET6) {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                            let rawHost = String(cString: hostname)
                            let cleanIP = String(rawHost.split(separator: "%", maxSplits: 1).first ?? Substring(rawHost))
                            let lower = cleanIP.lowercased()
                            if fam == AF_INET, !cleanIP.hasPrefix("169.254."), !cleanIP.hasPrefix("127.") {
                                var entry = utunMap[name] ?? ActiveTunnelInfo(bsdName: name, displayName: "VPN 隧道")
                                entry.ipv4 = cleanIP
                                entry.displayName = classifyTunnelDisplayName(ipv4: cleanIP, ipv6: entry.ipv6)
                                utunMap[name] = entry
                            } else if fam == AF_INET6, lower != "::1", !lower.hasPrefix("fe80:") {
                                var entry = utunMap[name] ?? ActiveTunnelInfo(bsdName: name, displayName: "VPN 隧道")
                                if entry.ipv6.isEmpty { entry.ipv6 = lower }
                                entry.displayName = classifyTunnelDisplayName(ipv4: entry.ipv4, ipv6: entry.ipv6)
                                utunMap[name] = entry
                            }
                        }
                    }
                }
                ptr = cur.pointee.ifa_next
            }
        }

        // 兜底归类：若 getifaddrs 发现持有有效 IPv4/IPv6 的活跃 en* / pdp_ip* 网卡未被 SCNetworkInterfaceCopyAll 返回（如受限环境、热插拔扩展坞、雷雳网卡），确保 100% 归入 Wi‑Fi 或有线网卡，绝不同时报告「Wi‑Fi 未连接 + 无有线网卡」
        let activePhysicalBSDs = Set(ipv4ByBSD.keys).union(globalIPv6ByBSD.keys)
            .filter { $0.hasPrefix("en") || $0.hasPrefix("pdp_ip") }
            .sorted()
        for bsd in activePhysicalBSDs {
            if !wifiBSDSet.contains(bsd) && !ethBSDList.contains(where: { $0.bsd == bsd }) {
                if NetworkInfoReader.isWiFiInterface(bsd, hwPorts: portNameByBSD)
                    || (bsd == "en0" && ipv4ByBSD[bsd]?.hasPrefix("172.20.10.") == true) {
                    wifiBSDSet.insert(bsd)
                    if portNameByBSD[bsd] == nil {
                        portNameByBSD[bsd] = "Wi‑Fi"
                    }
                } else {
                    let fallbackPortName = bsd.hasPrefix("pdp_ip")
                        ? "蜂窝移动网络"
                        : (portNameByBSD[bsd] ?? "以太网 (\(bsd))")
                    ethBSDList.append((bsd, fallbackPortName))
                }
            }
        }

        for idx in collected.indices {
            let b = collected[idx].bsdName
            if wifiBSDSet.contains(b) {
                collected[idx].interfaceLabel = "Wi‑Fi \(b)"
            } else if b.hasPrefix("pdp_ip") {
                collected[idx].interfaceLabel = "蜂窝 \(b)"
            } else {
                collected[idx].interfaceLabel = "有线 \(b)"
            }
        }

        // 排序：IPv4 优先 -> 公网 IPv6 次之 -> 内网 ULA 最后；同级按 en0 优先
        collected.sort { a, b in
            func rank(_ x: LocalInterfaceAddress) -> Int {
                if !x.isIPv6 { return 0 }
                if x.isPublic { return 1 }
                return 2
            }
            let ra = rank(a)
            let rb = rank(b)
            if ra != rb { return ra < rb }
            if a.bsdName != b.bsdName { return a.bsdName < b.bsdName }
            return a.address < b.address
        }

        let (serviceConfigs, globalDNS) = readServiceRoutingAndDNSSync()
        let hasActiveIP: (String) -> Bool = { ipv4ByBSD[$0] != nil || globalIPv6ByBSD[$0] != nil }

        // 1. Wi-Fi 状态与完整射频详情
        let sortedWifiBSDs = Array(wifiBSDSet).sorted()
        let selectedWifiBSD = sortedWifiBSDs.first(where: { hasActiveIP($0) }) ?? sortedWifiBSDs.first ?? "en0"
        var wifiDetail = NetworkInterfaceDetail(
            kind: .wifi,
            bsdName: selectedWifiBSD,
            hardwarePortName: portNameByBSD[selectedWifiBSD] ?? "Wi‑Fi",
            macAddress: liveMACByBSD[selectedWifiBSD] ?? scMACByBSD[selectedWifiBSD] ?? "",
            mtu: mtuByBSD[selectedWifiBSD] ?? 0
        )

        if sortedWifiBSDs.contains(selectedWifiBSD) || CWWiFiClient.shared().interface(withName: selectedWifiBSD) != nil {
            status.wifiInterface = selectedWifiBSD
            let cw = CWWiFiClient.shared().interface(withName: selectedWifiBSD)
            let powerOn = cw?.powerOn() ?? hasActiveIP(selectedWifiBSD)
            let rssi = cw?.rssiValue() ?? 0
            let noise = cw?.noiseMeasurement() ?? 0
            let tx = cw?.transmitRate() ?? 0
            let isConn = hasActiveIP(selectedWifiBSD) || (powerOn && rssi != 0)

            var radio = WiFiRadioDetail(powerOn: powerOn)
            if let ssid = cw?.ssid(), !ssid.isEmpty {
                radio.ssid = ssid
            }
            let phyStr = formatPHYMode(cw?.activePHYMode() ?? .modeNone)
            let bandStr = formatChannelBand(cw?.wlanChannel()?.channelBand ?? .bandUnknown)
            if !phyStr.isEmpty && !bandStr.isEmpty {
                radio.phyModeText = "\(phyStr) (\(bandStr))"
            } else {
                radio.phyModeText = !phyStr.isEmpty ? phyStr : bandStr
            }
            if tx > 0 {
                radio.txRateText = String(format: "%.0f Mbps", tx)
            }
            if rssi != 0 {
                radio.rssiDbm = rssi
            }
            if noise != 0 {
                radio.noiseDbm = noise
            }
            if rssi != 0 && noise != 0 {
                radio.snrDb = rssi - noise
            }
            if let ch = cw?.wlanChannel(), ch.channelNumber > 0 {
                let wStr = formatChannelWidth(ch.channelWidth)
                radio.channelText = wStr.isEmpty ? "\(ch.channelNumber)" : "\(ch.channelNumber) (\(wStr))"
            }
            if let sec = cw?.security() {
                radio.securityText = formatWiFiSecurity(sec)
            }
            wifiDetail.wifiDetail = radio
            wifiDetail.isConnected = isConn
            wifiDetail.linkSpeedText = radio.txRateText

            if isConn {
                status.wifiConnected = true
                var parts: [String] = []
                if !radio.ssid.isEmpty {
                    parts.append(radio.ssid)
                } else {
                    parts.append("\(selectedWifiBSD) 已连接")
                }
                if rssi != 0 {
                    parts.append("\(rssi) dBm")
                }
                if tx > 0 {
                    parts.append(String(format: "%.0f Mbps", tx))
                }
                status.wifiSummary = parts.joined(separator: " · ")
            } else {
                status.wifiSummary = powerOn ? "未连接" : "已关闭"
            }

            let wIPv4 = ipv4ByBSD[selectedWifiBSD] ?? ""
            let wSvc = serviceConfigs[selectedWifiBSD]
            wifiDetail.ipv4Address = wIPv4
            wifiDetail.subnetMask = netmaskByBSD[selectedWifiBSD] ?? wSvc?.subnetMask ?? ""
            wifiDetail.routerIP = {
                if let r = wSvc?.router, !r.isEmpty { return r }
                return wIPv4.isEmpty ? "" : LocationDetector.currentGatewayIP(preferredInterface: selectedWifiBSD, localIP: wIPv4)
            }()
            wifiDetail.dnsServers = resolveInterfaceDNS(serviceDNS: wSvc?.dnsServers ?? [], globalDNS: globalDNS)
            wifiDetail.ipv6Addresses = collected.filter { $0.bsdName == selectedWifiBSD && $0.isIPv6 }
        }

        // 2. 以太网状态与完整链路详情
        let selectedEth = ethBSDList.first(where: { hasActiveIP($0.bsd) }) ?? ethBSDList.first
        let ethBSD = selectedEth?.bsd ?? ""
        let ethRateStr = ethBSD.isEmpty ? "" : formatLinkBaudrate(baudByBSD[ethBSD] ?? 0)
        var ethernetDetail = NetworkInterfaceDetail(
            kind: .ethernet,
            bsdName: ethBSD,
            hardwarePortName: selectedEth?.name ?? "以太网",
            macAddress: ethBSD.isEmpty ? "" : (liveMACByBSD[ethBSD] ?? scMACByBSD[ethBSD] ?? ""),
            mtu: ethBSD.isEmpty ? 0 : (mtuByBSD[ethBSD] ?? 0),
            isConnected: !ethBSD.isEmpty && hasActiveIP(ethBSD),
            linkSpeedText: ethRateStr
        )

        if let activeEth = selectedEth, hasActiveIP(activeEth.bsd) {
            status.ethernetConnected = true
            status.ethernetInterface = activeEth.bsd
            status.ethernetSummary = ethRateStr.isEmpty ? "\(activeEth.bsd) · 已连接" : "\(activeEth.bsd) · 已连接 · \(ethRateStr)"

            let eIPv4 = ipv4ByBSD[activeEth.bsd] ?? ""
            let eSvc = serviceConfigs[activeEth.bsd]
            ethernetDetail.ipv4Address = eIPv4
            ethernetDetail.subnetMask = netmaskByBSD[activeEth.bsd] ?? eSvc?.subnetMask ?? ""
            ethernetDetail.routerIP = {
                if let r = eSvc?.router, !r.isEmpty { return r }
                return eIPv4.isEmpty ? "" : LocationDetector.currentGatewayIP(preferredInterface: activeEth.bsd, localIP: eIPv4)
            }()
            ethernetDetail.dnsServers = resolveInterfaceDNS(serviceDNS: eSvc?.dnsServers ?? [], globalDNS: globalDNS)
            ethernetDetail.ipv6Addresses = collected.filter { $0.bsdName == activeEth.bsd && $0.isIPv6 }
        } else {
            status.ethernetConnected = false
            status.ethernetInterface = ethBSD
            status.ethernetSummary = ethBSD.isEmpty ? "无有线网卡" : "未连接"
        }

        // 3. 默认物理网关
        let primaryBSD = status.ethernetConnected ? status.ethernetInterface : (status.wifiConnected ? status.wifiInterface : "en0")
        let primaryIP = ipv4ByBSD[primaryBSD] ?? ""
        status.gatewayIP = LocationDetector.currentGatewayIP(preferredInterface: primaryBSD, localIP: primaryIP)

        let activeTunnels = utunMap.values
            .filter { !$0.ipv4.isEmpty || !$0.ipv6.isEmpty }
            .sorted { a, b in
                if a.displayName != b.displayName { return a.displayName < b.displayName }
                return a.bsdName < b.bsdName
            }

        return HardwareInventorySnapshot(
            status: status,
            addresses: collected,
            wifiDetail: wifiDetail,
            ethernetDetail: ethernetDetail,
            tunnels: activeTunnels
        )
    }

    private nonisolated static func extractLinkMAC(_ addr: UnsafePointer<sockaddr>) -> String? {
        let sdl = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
        let alen = Int(sdl.sdl_alen)
        let nlen = Int(sdl.sdl_nlen)
        let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8
        let macStart = dataOffset + nlen
        guard alen == 6, macStart + 6 <= Int(sdl.sdl_len) else { return nil }
        let rawBytes = UnsafeRawPointer(addr).assumingMemoryBound(to: UInt8.self)
        let bytes = (0..<6).map { rawBytes[macStart + $0] }
        if bytes.allSatisfy({ $0 == 0 }) || bytes.allSatisfy({ $0 == 0xFF }) {
            return nil
        }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    private nonisolated static func readServiceRoutingAndDNSSync() -> (byBSD: [String: ServiceNetConfig], globalDNS: [String]) {
        guard let store = SCDynamicStoreCreate(nil, "NetMeterDiag" as CFString, nil, nil) else {
            return ([:], [])
        }
        var byBSD: [String: ServiceNetConfig] = [:]
        var globalDNS: [String] = []

        if let gDict = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
           let servers = gDict["ServerAddresses"] as? [String] {
            globalDNS = servers.filter { !$0.isEmpty }
        }

        if let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/.*/IPv4" as CFString) as? [String] {
            for k in keys {
                guard let dict = SCDynamicStoreCopyValue(store, k as CFString) as? [String: Any],
                      let bsd = dict["InterfaceName"] as? String, !bsd.isEmpty else { continue }
                var cfg = byBSD[bsd] ?? ServiceNetConfig()
                if let router = dict["Router"] as? String,
                   !router.isEmpty, !router.hasPrefix("198.18."), !router.hasPrefix("198.19.") {
                    cfg.router = router
                }
                if let masks = dict["SubnetMasks"] as? [String], let firstMask = masks.first, !firstMask.isEmpty {
                    cfg.subnetMask = firstMask
                }

                // 提取 ServiceID 读取该物理服务专属的手动/DHCP DNS
                let parts = k.split(separator: "/")
                if parts.count >= 4 {
                    let svcID = String(parts[3])
                    var dnsList: [String] = []
                    if let setupDNS = SCDynamicStoreCopyValue(store, "Setup:/Network/Service/\(svcID)/DNS" as CFString) as? [String: Any],
                       let sAddrs = setupDNS["ServerAddresses"] as? [String] {
                        dnsList.append(contentsOf: sAddrs)
                    }
                    if let stateDNS = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(svcID)/DNS" as CFString) as? [String: Any],
                       let dAddrs = stateDNS["ServerAddresses"] as? [String] {
                        for d in dAddrs where !dnsList.contains(d) {
                            dnsList.append(d)
                        }
                    }
                    if !dnsList.isEmpty {
                        cfg.dnsServers = dnsList
                    }
                }
                byBSD[bsd] = cfg
            }
        }
        return (byBSD, globalDNS)
    }

    private nonisolated static func resolveInterfaceDNS(serviceDNS: [String], globalDNS: [String]) -> [String] {
        func sanitize(_ rawList: [String], ipv4Only: Bool) -> [String] {
            var out: [String] = []
            for raw in rawList {
                let clean = String(raw.split(separator: "%", maxSplits: 1).first ?? Substring(raw))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = clean.lowercased()
                guard !clean.isEmpty,
                      !clean.hasPrefix("198.18."),
                      !clean.hasPrefix("198.19."),
                      !lower.hasPrefix("fe80:") else { continue }
                if ipv4Only && clean.contains(":") { continue }
                if !out.contains(clean) {
                    out.append(clean)
                }
            }
            return out
        }

        let v4Service = sanitize(serviceDNS, ipv4Only: true)
        if !v4Service.isEmpty { return Array(v4Service.prefix(3)) }

        let v4Global = sanitize(globalDNS, ipv4Only: true)
        if !v4Global.isEmpty { return Array(v4Global.prefix(3)) }

        let anyClean = sanitize(serviceDNS + globalDNS, ipv4Only: false)
        return Array(anyClean.prefix(2))
    }

    private nonisolated static func classifyTunnelDisplayName(ipv4: String, ipv6: String) -> String {
        if (!ipv4.isEmpty && LANClassifier.isOverlayOrCGNAT(ipv4, isV6: false))
            || (!ipv6.isEmpty && LANClassifier.isOverlayOrCGNAT(ipv6, isV6: true)) {
            return "Tailscale"
        }
        if LANClassifier.isFakeIP(ipv4, isV6: false)
            || ipv4.hasPrefix("198.19.")
            || ipv4.hasPrefix("172.19.")
            || LANClassifier.isFakeIP(ipv6, isV6: true) {
            return "TUN 代理"
        }
        return "VPN 隧道"
    }

    private nonisolated static func formatPHYMode(_ mode: CWPHYMode) -> String {
        switch mode {
        case .modeNone: return ""
        case .mode11a: return "802.11a"
        case .mode11b: return "802.11b"
        case .mode11g: return "802.11g"
        case .mode11n: return "802.11n"
        case .mode11ac: return "802.11ac"
        case .mode11ax: return "802.11ax"
        case .mode11be: return "802.11be"
        @unknown default: return "802.11"
        }
    }

    private nonisolated static func formatChannelBand(_ band: CWChannelBand) -> String {
        switch band {
        case .bandUnknown: return ""
        case .band2GHz: return "2.4GHz"
        case .band5GHz: return "5GHz"
        case .band6GHz: return "6GHz"
        @unknown default: return ""
        }
    }

    private nonisolated static func formatChannelWidth(_ width: CWChannelWidth) -> String {
        switch width {
        case .widthUnknown: return ""
        case .width20MHz: return "20 MHz"
        case .width40MHz: return "40 MHz"
        case .width80MHz: return "80 MHz"
        case .width160MHz: return "160 MHz"
        @unknown default:
            return width.rawValue == 5 ? "320 MHz" : ""
        }
    }

    private nonisolated static func formatWiFiSecurity(_ sec: CWSecurity) -> String {
        switch sec {
        case .none: return "开放网络"
        case .WEP, .dynamicWEP: return "WEP"
        case .wpaPersonal, .wpaPersonalMixed: return "WPA 个人级"
        case .wpa2Personal, .personal: return "WPA2 个人级"
        case .wpa3Personal: return "WPA3 个人级"
        case .wpa3Transition: return "WPA2/WPA3"
        case .wpaEnterprise, .wpaEnterpriseMixed: return "WPA 企业级"
        case .wpa2Enterprise, .enterprise: return "WPA2 企业级"
        case .wpa3Enterprise: return "WPA3 企业级"
        case .OWE, .oweTransition: return "OWE 增强开放"
        case .unknown: return ""
        @unknown default: return ""
        }
    }

    private nonisolated static func hasActiveTunnelInterfaceSync() -> Bool {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return false }
        defer { freeifaddrs(first) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let name = String(cString: cur.pointee.ifa_name)
            if isUp, name.hasPrefix("utun"), let addr = cur.pointee.ifa_addr {
                let fam = Int32(addr.pointee.sa_family)
                if fam == AF_INET {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: hostname)
                        if !ip.hasPrefix("169.254.")
                            && !ip.hasPrefix("127.")
                            && !LANClassifier.isOverlayOrCGNAT(ip, isV6: false) {
                            return true
                        }
                    }
                } else if fam == AF_INET6 {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let raw = String(cString: hostname)
                        let clean = String(raw.split(separator: "%", maxSplits: 1).first ?? Substring(raw)).lowercased()
                        if LANClassifier.isFakeIP(clean, isV6: true)
                            && !LANClassifier.isOverlayOrCGNAT(clean, isV6: true) {
                            return true
                        }
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return false
    }

    private nonisolated static func classifyIPv6Address(_ lower: String) -> (kind: String, flag: String, isPublic: Bool) {
        if lower.hasPrefix("240e:") {
            return ("电信公网 IPv6", "🇨🇳", true)
        } else if lower.hasPrefix("2408:") {
            return ("联通公网 IPv6", "🇨🇳", true)
        } else if lower.hasPrefix("2409:") {
            return ("移动公网 IPv6", "🇨🇳", true)
        } else if lower.hasPrefix("240a:") {
            return ("广电公网 IPv6", "🇨🇳", true)
        } else if lower.hasPrefix("fc") || lower.hasPrefix("fd") {
            return ("内网 ULA", "", false)
        } else if lower.hasPrefix("2") || lower.hasPrefix("3") {
            return ("公网 IPv6", "", true)
        }
        return ("IPv6", "", false)
    }

    private nonisolated static func formatLinkBaudrate(_ bps: UInt64) -> String {
        guard bps > 0 else { return "" }
        if bps >= 1_000_000_000 {
            let g = Double(bps) / 1_000_000_000.0
            return g.truncatingRemainder(dividingBy: 1.0) == 0 ? String(format: "%.0f Gbps", g) : String(format: "%.1f Gbps", g)
        } else if bps >= 1_000_000 {
            return String(format: "%.0f Mbps", Double(bps) / 1_000_000.0)
        }
        return ""
    }

    // MARK: - True TUN-Bypassing Direct WAN IP (IP_BOUND_IF UDP DNS + curl --resolve --interface) & Proxy/TUN Exit IP

    private struct DirectEchoCandidate {
        let host: String
        let port: Int
        let url: String
    }

    private nonisolated static func fetchDirectBoundIP(
        interfaceBSD: String,
        ipv6: Bool,
        fallbackInterfaceV6: String = ""
    ) async -> String {
        if ipv6 {
            let v6Candidates: [DirectEchoCandidate] = [
                DirectEchoCandidate(host: "6.ipw.cn", port: 443, url: "https://6.ipw.cn"),
                DirectEchoCandidate(host: "api6.ipify.org", port: 443, url: "https://api6.ipify.org"),
            ]
            for c in v6Candidates {
                if let realAAAA = resolveViaBoundUDPDNS(domain: c.host, interfaceBSD: interfaceBSD, qtype: 28) {
                    if let ip6 = runCurlForPlainIP(args: [
                        "-s", "--interface", interfaceBSD, "--noproxy", "*",
                        "--resolve", "\(c.host):\(c.port):[\(realAAAA)]",
                        "--max-time", "4", "-6", c.url
                    ], expectIPv6: true) {
                        return ip6
                    }
                }
            }
            // 若局域网拦截外部 UDP 53，仅在系统解析未返回 Fake-IPv6 (fdfe:dcba::/32 等) 时使用显式 --resolve 兜底
            for c in v6Candidates {
                if let sysAAAA = resolveNonFakeSystemIP(host: c.host, ipv6: true),
                   let ip6 = runCurlForPlainIP(args: [
                       "-s", "--interface", interfaceBSD, "--noproxy", "*",
                       "--resolve", "\(c.host):\(c.port):[\(sysAAAA)]",
                       "--max-time", "3.5", "-6", c.url
                   ], expectIPv6: true) {
                    return ip6
                }
            }
            return fallbackInterfaceV6
        }

        // IPv4：全量使用毫秒级响应的 HTTPS 加密回显，并直接从物理网卡响应报文提取运营商/省份画像写入本地缓存（杜绝二次经代理解析泄露真实宽带 IP）
        let candidates: [DirectEchoCandidate] = [
            DirectEchoCandidate(host: "api.bilibili.com", port: 443, url: "https://api.bilibili.com/x/web-interface/zone"),
            DirectEchoCandidate(host: "myip.ipip.net", port: 443, url: "https://myip.ipip.net"),
            DirectEchoCandidate(host: "whois.pconline.com.cn", port: 443, url: "https://whois.pconline.com.cn/ipJson.jsp?json=true"),
            DirectEchoCandidate(host: "checkip.amazonaws.com", port: 443, url: "https://checkip.amazonaws.com"),
            DirectEchoCandidate(host: "api.ipify.org", port: 443, url: "https://api.ipify.org"),
        ]

        var resolvedHostCache: [String: String] = [:]
        for c in candidates {
            let realA: String? = {
                if let hit = resolvedHostCache[c.host] { return hit }
                if let queried = resolveViaBoundUDPDNS(domain: c.host, interfaceBSD: interfaceBSD, qtype: 1) {
                    resolvedHostCache[c.host] = queried
                    return queried
                }
                return nil
            }()

            if let realA {
                if let ip = await runBoundDirectEchoAndCacheGeo(
                    candidate: c,
                    resolvedIP: realA,
                    interfaceBSD: interfaceBSD,
                    maxTime: "4"
                ) {
                    return ip
                }
            }
        }

        // 兜底：若局域网防火墙拦截外部 UDP 53，必须先校验系统 DNS 返回值绝非 Fake-IP (198.18.0.0/15)，严禁向物理网卡 en0 发送目的为 198.18.* 的 SYN 包
        for c in candidates {
            if let safeSysA = resolveNonFakeSystemIP(host: c.host, ipv6: false),
               let ip = await runBoundDirectEchoAndCacheGeo(
                   candidate: c,
                   resolvedIP: safeSysA,
                   interfaceBSD: interfaceBSD,
                   maxTime: "3.5"
               ) {
                return ip
            }
        }

        return "获取失败"
    }

    private nonisolated static func runBoundDirectEchoAndCacheGeo(
        candidate: DirectEchoCandidate,
        resolvedIP: String,
        interfaceBSD: String,
        maxTime: String
    ) async -> String? {
        let args = [
            "-s", "--interface", interfaceBSD, "--noproxy", "*",
            "--resolve", "\(candidate.host):\(candidate.port):\(resolvedIP)",
            "--max-time", maxTime, "-4", candidate.url
        ]
        guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 5.5),
              !out.timedOut, out.status == 0, !out.stdout.isEmpty else {
            return nil
        }

        if candidate.host == "api.bilibili.com",
           let json = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any],
           let d = json["data"] as? [String: Any],
           let addr = d["addr"] as? String,
           isValidIPLiteral(addr, expectIPv6: false),
           !LANClassifier.isFakeIP(addr, isV6: false) {
            let country = (d["country"] as? String) ?? "中国"
            let prov = (d["province"] as? String) ?? ""
            let city = (d["city"] as? String) ?? ""
            let isp = (d["isp"] as? String) ?? ""
            let cc = (country.contains("中国") || country.uppercased() == "CN") ? "CN" : ""
            if !cc.isEmpty || !isp.isEmpty {
                let badge = buildConciseGeoBadge(countryCode: cc.isEmpty ? "CN" : cc, country: country, region: prov, isp: isp)
                await GeoIPMemoryCache.shared.set(addr.lowercased(), badge: badge)
                let prof = ExitIPProfile(
                    ip: addr,
                    country: country,
                    countryCode: cc.isEmpty ? "CN" : cc,
                    region: prov,
                    city: city,
                    isp: isp,
                    org: isp,
                    asn: "",
                    timezone: "Asia/Shanghai",
                    isMobile: isp.contains("移动") || isp.localizedCaseInsensitiveContains("mobile"),
                    isProxyFlagged: false,
                    isHostingDatacenter: false
                )
                await BoundDirectProfileCache.shared.set(addr, profile: prof)
            }
            return addr
        }

        if candidate.host == "whois.pconline.com.cn" {
            let gbkEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            let str = String(data: out.stdout, encoding: String.Encoding(rawValue: gbkEnc))
                ?? String(decoding: out.stdout, as: UTF8.self)
            if let sIdx = str.firstIndex(of: "{"),
               let eIdx = str.lastIndex(of: "}"),
               let subData = String(str[sIdx...eIdx]).data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: subData) as? [String: Any],
               let ip = json["ip"] as? String,
               isValidIPLiteral(ip, expectIPv6: false),
               !LANClassifier.isFakeIP(ip, isV6: false) {
                let pro = ((json["pro"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let city = ((json["city"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let addrDesc = ((json["addr"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let badge = buildConciseGeoBadge(countryCode: "CN", country: "中国", region: pro, isp: addrDesc)
                await GeoIPMemoryCache.shared.set(ip.lowercased(), badge: badge)
                let prof = ExitIPProfile(
                    ip: ip,
                    country: "中国",
                    countryCode: "CN",
                    region: pro,
                    city: city,
                    isp: addrDesc,
                    org: addrDesc,
                    asn: "",
                    timezone: "Asia/Shanghai",
                    isMobile: addrDesc.contains("移动"),
                    isProxyFlagged: false,
                    isHostingDatacenter: false
                )
                await BoundDirectProfileCache.shared.set(ip, profile: prof)
                return ip
            }
        }

        let rawText = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.host == "myip.ipip.net", let extracted = extractFirstIPv4(from: rawText) {
            if rawText.contains("中国") {
                let badge = buildConciseGeoBadge(countryCode: "CN", country: "中国", region: "", isp: rawText)
                await GeoIPMemoryCache.shared.set(extracted.lowercased(), badge: badge)
                let prof = ExitIPProfile(
                    ip: extracted,
                    country: "中国",
                    countryCode: "CN",
                    region: "",
                    city: "",
                    isp: badge.shortLabel,
                    org: badge.shortLabel,
                    asn: "",
                    timezone: "Asia/Shanghai",
                    isMobile: rawText.contains("移动"),
                    isProxyFlagged: false,
                    isHostingDatacenter: false
                )
                await BoundDirectProfileCache.shared.set(extracted, profile: prof)
            }
            return extracted
        }

        if isValidIPLiteral(rawText, expectIPv6: false), !LANClassifier.isFakeIP(rawText, isV6: false), !rawText.hasPrefix("127.") {
            return rawText
        }
        return extractFirstIPv4(from: rawText)
    }

    private nonisolated static func resolveNonFakeSystemIP(host: String, ipv6: Bool) -> String? {
        var hints = addrinfo()
        hints.ai_family = ipv6 ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }

        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cur {
            if ipv6, entry.pointee.ai_family == AF_INET6 {
                var a6 = entry.pointee.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &a6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    let s = String(cString: buf).lowercased()
                    if !LANClassifier.isFakeIP(s, isV6: true) && !LANClassifier.isPrivateV6(s) {
                        return s
                    }
                }
            } else if !ipv6, entry.pointee.ai_family == AF_INET {
                var a4 = entry.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &a4, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let s = String(cString: buf)
                    if !LANClassifier.isFakeIP(s, isV6: false)
                        && !s.hasPrefix("198.19.")
                        && !s.hasPrefix("127.")
                        && !s.hasPrefix("0.") {
                        return s
                    }
                }
            }
            cur = entry.pointee.ai_next
        }
        return nil
    }

    /// 供 VPS 验机与直连体检调用：绑定物理网卡解析真实主机 IP（自动过滤 Fake-IP）
    nonisolated static func resolveHostViaBoundUDPDNS(_ rawHost: String, interfaceBSD: String, ipv6: Bool = false) -> String? {
        var cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: cleaned), let h = url.host, !h.isEmpty {
            cleaned = h
        } else if let slashIdx = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slashIdx])
        }
        if cleaned.hasPrefix("["), let closeIdx = cleaned.firstIndex(of: "]") {
            cleaned = String(cleaned[cleaned.index(after: cleaned.startIndex)..<closeIdx])
        } else if let colonIdx = cleaned.lastIndex(of: ":"), cleaned.filter({ $0 == ":" }).count == 1 {
            cleaned = String(cleaned[..<colonIdx])
        }
        guard !cleaned.isEmpty else { return nil }

        if isValidIPLiteral(cleaned, expectIPv6: ipv6) {
            guard !LANClassifier.isFakeIP(cleaned, isV6: ipv6) else { return nil }
            return ipv6 ? cleaned.lowercased() : cleaned
        }

        if let bound = resolveViaBoundUDPDNS(domain: cleaned, interfaceBSD: interfaceBSD, qtype: ipv6 ? 28 : 1) {
            return bound
        }
        return resolveNonFakeSystemIP(host: cleaned, ipv6: ipv6)
    }

    private nonisolated static func resolveIPv4ViaBoundUDPDNS(domain: String, interfaceBSD: String) -> String? {
        resolveViaBoundUDPDNS(domain: domain, interfaceBSD: interfaceBSD, qtype: 1)
    }

    /// 绑定指定物理网卡 (IP_BOUND_IF / IPV6_BOUND_IF) 直接向公共 DNS (223.5.5.5 / 119.29.29.29 / 114.114.114.114) 发送 RFC 1035 A(1) / AAAA(28) 记录查询，100% 绕过 TUN 与 Fake-IP
    nonisolated static func resolveViaBoundUDPDNS(domain: String, interfaceBSD: String, qtype: UInt16 = 1) -> String? {
        let ifIndex = if_nametoindex(interfaceBSD)
        guard ifIndex > 0 else { return nil }

        let labels = domain.split(separator: ".").map(String.init)
        guard !labels.isEmpty, labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 }) else { return nil }

        let txIDHi = UInt8.random(in: 1...254)
        let txIDLo = UInt8.random(in: 1...254)
        var packet: [UInt8] = [
            txIDHi, txIDLo,
            0x01, 0x00,   // Standard query, RD = 1
            0x00, 0x01,   // QDCOUNT = 1
            0x00, 0x00,   // ANCOUNT = 0
            0x00, 0x00,   // NSCOUNT = 0
            0x00, 0x00,   // ARCOUNT = 0
        ]
        for label in labels {
            packet.append(UInt8(label.utf8.count))
            packet.append(contentsOf: label.utf8)
        }
        packet.append(0x00)
        packet.append(contentsOf: [UInt8(qtype >> 8), UInt8(qtype & 0xFF), 0x00, 0x01]) // QTYPE = A(1)/AAAA(28), QCLASS = IN(1)

        func parseAnswerFromResponse(_ resp: [UInt8], count n: Int) -> String? {
            guard n >= 12,
                  resp[0] == txIDHi, resp[1] == txIDLo,
                  (resp[2] & 0x80) != 0,
                  (resp[3] & 0x0F) == 0 else {
                return nil
            }
            let qdCount = (Int(resp[4]) << 8) | Int(resp[5])
            let anCount = (Int(resp[6]) << 8) | Int(resp[7])
            guard anCount > 0 else { return nil }

            var offset = 12
            for _ in 0..<qdCount {
                guard let nextOff = skipDNSName(resp, limit: n, from: offset), nextOff + 4 <= n else {
                    return nil
                }
                offset = nextOff + 4
            }

            for _ in 0..<anCount {
                guard let nameEnd = skipDNSName(resp, limit: n, from: offset), nameEnd + 10 <= n else {
                    break
                }
                let rtype = (UInt16(resp[nameEnd]) << 8) | UInt16(resp[nameEnd + 1])
                let rdlen = (Int(resp[nameEnd + 8]) << 8) | Int(resp[nameEnd + 9])
                let rdataStart = nameEnd + 10
                guard rdataStart + rdlen <= n else { break }

                if qtype == 1 && rtype == 1 && rdlen == 4 {
                    let ip = "\(resp[rdataStart]).\(resp[rdataStart + 1]).\(resp[rdataStart + 2]).\(resp[rdataStart + 3])"
                    if !LANClassifier.isFakeIP(ip, isV6: false)
                        && !ip.hasPrefix("198.19.")
                        && !ip.hasPrefix("127.")
                        && !ip.hasPrefix("0.") {
                        return ip
                    }
                } else if qtype == 28 && rtype == 28 && rdlen == 16 {
                    var raw6 = Array(resp[rdataStart..<(rdataStart + 16)])
                    var cbuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &raw6, &cbuf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        let ip6 = String(cString: cbuf).lowercased()
                        if !LANClassifier.isFakeIP(ip6, isV6: true)
                            && !LANClassifier.isPrivateV6(ip6) {
                            return ip6
                        }
                    }
                }
                offset = rdataStart + rdlen
            }
            return nil
        }

        var anyV4Sent = false
        for dnsServer in ["223.5.5.5", "119.29.29.29", "114.114.114.114"] {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            defer { close(fd) }

            var boundIdx = ifIndex
            guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &boundIdx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                continue
            }

            var tv = timeval(tv_sec: 1, tv_usec: 300_000)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = UInt16(53).bigEndian
            inet_pton(AF_INET, dnsServer, &dst.sin_addr)

            let sent = packet.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, base, packet.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sent == packet.count else { continue }
            anyV4Sent = true

            var resp = [UInt8](repeating: 0, count: 512)
            let n = recv(fd, &resp, resp.count, 0)
            if let hit = parseAnswerFromResponse(resp, count: n) {
                return hit
            }
        }

        // 纯 IPv6 网络环境下通过 IPV6_BOUND_IF 向阿里/腾讯公共 IPv6 DNS 查询
        if !anyV4Sent {
            for dns6 in ["2400:3200::1", "2402:4e00::"] {
                let fd6 = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
                guard fd6 >= 0 else { continue }
                defer { close(fd6) }

                var boundIdx = ifIndex
                guard setsockopt(fd6, IPPROTO_IPV6, IPV6_BOUND_IF, &boundIdx, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                    continue
                }
                var tv = timeval(tv_sec: 1, tv_usec: 300_000)
                _ = setsockopt(fd6, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                _ = setsockopt(fd6, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var dst6 = sockaddr_in6()
                dst6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                dst6.sin6_family = sa_family_t(AF_INET6)
                dst6.sin6_port = UInt16(53).bigEndian
                guard inet_pton(AF_INET6, dns6, &dst6.sin6_addr) == 1 else { continue }

                let sent6 = packet.withUnsafeBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return withUnsafePointer(to: &dst6) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            sendto(fd6, base, packet.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                        }
                    }
                }
                guard sent6 == packet.count else { continue }

                var resp = [UInt8](repeating: 0, count: 512)
                let n = recv(fd6, &resp, resp.count, 0)
                if let hit = parseAnswerFromResponse(resp, count: n) {
                    return hit
                }
            }
        }
        return nil
    }

    private nonisolated static func skipDNSName(_ buf: [UInt8], limit: Int, from start: Int) -> Int? {
        var pos = start
        var steps = 0
        while pos < limit && steps < 64 {
            let len = Int(buf[pos])
            if len == 0 {
                return pos + 1
            }
            if (len & 0xC0) == 0xC0 {
                return (pos + 1 < limit) ? (pos + 2) : nil
            }
            pos += 1 + len
            steps += 1
        }
        return nil
    }

    private nonisolated static func fetchCloudflareTraceExit(
        proxyArg: String?,
        ipv6: Bool = false,
        timeoutSec: Double = 11.0
    ) async -> (ip: String, countryCode: String)? {
        let urls = ipv6
            ? ["https://www.cloudflare.com/cdn-cgi/trace", "https://[2606:4700:4700::1111]/cdn-cgi/trace"]
            : ["https://chatgpt.com/cdn-cgi/trace", "https://www.cloudflare.com/cdn-cgi/trace", "https://1.1.1.1/cdn-cgi/trace"]

        let maxTimeStr = String(format: "%.1f", timeoutSec)
        for u in urls {
            var args = ["-s", "-A", "Mozilla/5.0", "--max-time", maxTimeStr, ipv6 ? "-6" : "-4"]
            if let proxyArg, !proxyArg.isEmpty {
                args += ["-x", proxyArg]
            }
            args.append(u)

            guard let out = SafeProcessRunner.run(
                executable: "/usr/bin/curl",
                arguments: args,
                timeout: timeoutSec + 1.5
            ), !out.timedOut, out.status == 0,
            let text = String(data: out.stdout, encoding: .utf8),
            text.contains("ip=") else {
                continue
            }

            var foundIP = ""
            var foundLoc = ""
            for line in text.split(whereSeparator: \.isNewline) {
                if line.hasPrefix("ip=") {
                    foundIP = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                } else if line.hasPrefix("loc=") {
                    foundLoc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                }
            }

            if isValidIPLiteral(foundIP, expectIPv6: ipv6),
               !foundIP.hasPrefix("198.18."), !foundIP.hasPrefix("198.19."), !foundIP.hasPrefix("127.") {
                if foundLoc.count == 2 && foundLoc != "XX" {
                    let seedBadge = buildConciseGeoBadge(countryCode: foundLoc, country: foundLoc, region: "", isp: "")
                    await GeoIPMemoryCache.shared.set(foundIP.lowercased(), badge: seedBadge)
                }
                return (ipv6 ? foundIP.lowercased() : foundIP, foundLoc)
            }
        }
        return nil
    }

    private nonisolated static func fetchProxyOrTunnelExitIPs(
        hintPorts: [Int],
        hasUTun: Bool
    ) async -> (v4: String, v6: String, modeLabel: String?, curlProxyArg: String?) {
        // 1. 系统代理明确开启时：优先通过代理端口抓 Cloudflare Trace（规避系统慢 DNS 与无 UA 403 拦截）
        if let activeSysProxy = detectActiveSystemProxyEndpoint() {
            var v4 = ""
            if let trace = await fetchCloudflareTraceExit(proxyArg: activeSysProxy.curlProxy, ipv6: false, timeoutSec: 7.5) {
                v4 = trace.ip
            } else {
                for u in ["https://api.ipify.org", "https://checkip.amazonaws.com", "https://api.ip.sb/ip"] {
                    if let hit = runCurlForPlainIP(args: ["-s", "-A", "Mozilla/5.0", "-x", activeSysProxy.curlProxy, "--max-time", "7", "-4", u], expectIPv6: false, runnerTimeout: 8.5) {
                        v4 = hit
                        break
                    }
                }
            }
            var v6 = ""
            if let trace6 = await fetchCloudflareTraceExit(proxyArg: activeSysProxy.curlProxy, ipv6: true, timeoutSec: 4.5) {
                v6 = trace6.ip
            } else {
                for u in ["https://api6.ipify.org", "https://6.ipw.cn"] {
                    if let hit = runCurlForPlainIP(args: ["-s", "-A", "Mozilla/5.0", "-x", activeSysProxy.curlProxy, "--max-time", "4", "-6", u], expectIPv6: true, runnerTimeout: 5.5) {
                        v6 = hit
                        break
                    }
                }
            }
            if !v4.isEmpty {
                return (v4, v6, ":\(activeSysProxy.port)", activeSysProxy.curlProxy)
            }
        }

        // 2. TUN 模式（utun 接管路由）：
        //    ① 若本机同内核混合端口（如 Clash/Mihomo :7897 / Surge :6152）在线，优先走本地端口发域名给代理内核解析（0ms 绕开本机 114.114.114.114 等慢 DNS 5.8s 阻塞），且探测国际分流域名确保分流模式下准确拿到海外代理出口；
        //    ② 若为无本地端口的纯 TUN（Sing-box / WireGuard），给予充足 11s 超时穿透系统 DNS 回退窗口并兜底 1.1.1.1 字面量。
        if hasUTun {
            let localPort = detectActiveLocalProxyPort(hintPorts: hintPorts)
            let fastProxyArg = localPort.map { "http://127.0.0.1:\($0)" }

            if let fastProxyArg,
               let trace = await fetchCloudflareTraceExit(proxyArg: fastProxyArg, ipv6: false, timeoutSec: 7.5) {
                let v6 = (await fetchCloudflareTraceExit(proxyArg: fastProxyArg, ipv6: true, timeoutSec: 4.0))?.ip ?? ""
                return (trace.ip, v6, "TUN", fastProxyArg)
            }

            var v4 = ""
            if let trace = await fetchCloudflareTraceExit(proxyArg: nil, ipv6: false, timeoutSec: 11.5) {
                v4 = trace.ip
            } else {
                for u in ["https://api.ipify.org", "https://checkip.amazonaws.com", "https://api.ip.sb/ip"] {
                    if let hit = runCurlForPlainIP(args: ["-s", "-A", "Mozilla/5.0", "--max-time", "11", "-4", u], expectIPv6: false, runnerTimeout: 12.5) {
                        v4 = hit
                        break
                    }
                }
            }
            var v6 = ""
            if let trace6 = await fetchCloudflareTraceExit(proxyArg: nil, ipv6: true, timeoutSec: 5.5) {
                v6 = trace6.ip
            }
            if !v4.isEmpty {
                return (v4, v6, "TUN", fastProxyArg)
            }
        }

        return ("未开启代理", "", nil, nil)
    }

    private nonisolated static func runCurlForPlainIP(
        args: [String],
        expectIPv6: Bool,
        allowExtractFromText: Bool = false,
        runnerTimeout: TimeInterval = 6.5
    ) -> String? {
        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: args,
            timeout: runnerTimeout
        ), !out.timedOut, out.status == 0,
        let raw = String(data: out.stdout, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidIPLiteral(trimmed, expectIPv6: expectIPv6) {
            if !expectIPv6 && (trimmed.hasPrefix("198.18.") || trimmed.hasPrefix("198.19.") || trimmed.hasPrefix("127.")) {
                return nil
            }
            return expectIPv6 ? trimmed.lowercased() : trimmed
        }
        if allowExtractFromText && !expectIPv6, let extracted = extractFirstIPv4(from: trimmed) {
            return extracted
        }
        return nil
    }

    private nonisolated static func extractFirstIPv4(from text: String) -> String? {
        let tokens = text.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted)
        for tok in tokens where tok.count >= 7 && tok.count <= 15 {
            if isValidIPLiteral(tok, expectIPv6: false),
               !tok.hasPrefix("198.18."), !tok.hasPrefix("198.19."), !tok.hasPrefix("127."), !tok.hasPrefix("0.") {
                return tok
            }
        }
        return nil
    }

    private nonisolated static func isValidIPLiteral(_ s: String, expectIPv6: Bool? = nil) -> Bool {
        guard !s.isEmpty && s.count <= 45 else { return false }
        var sin = in_addr()
        if inet_pton(AF_INET, s, &sin) == 1 {
            return expectIPv6 != true
        }
        var sin6 = in6_addr()
        if inet_pton(AF_INET6, s, &sin6) == 1 {
            return expectIPv6 != false
        }
        return false
    }

    // MARK: - GeoIP Country Flag Emoji + Region/ISP Resolver (Cached Per Unique IP, Zero Proxy Leak for Direct IP)

    /// 供「IP 体检」获取本机真实宽带直连出口画像：严格限定在离线库 / 物理网卡直连缓存 / 绑定物理网卡通道，绝不将真实家庭宽带 IP 发送至代理节点
    nonisolated static func cachedOrFetchBoundDirectProfile(for ip: String, interfaceBSD: String) async -> ExitIPProfile? {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidIPLiteral(trimmed, expectIPv6: false), !LANClassifier.isFakeIP(trimmed, isV6: false) else {
            return nil
        }
        if let cached = await BoundDirectProfileCache.shared.get(trimmed) {
            return cached
        }
        let bsd = interfaceBSD.isEmpty ? (NetworkInfoReader.primaryPhysicalInterface() ?? "en0") : interfaceBSD

        // 1. 尝试绑定物理网卡向国内 Bilibili / 太平洋 IP 库拉取本机直连画像（无需在 URL 中拼接 IP）
        let domCandidates: [DirectEchoCandidate] = [
            DirectEchoCandidate(host: "api.bilibili.com", port: 443, url: "https://api.bilibili.com/x/web-interface/zone"),
            DirectEchoCandidate(host: "whois.pconline.com.cn", port: 443, url: "https://whois.pconline.com.cn/ipJson.jsp?json=true"),
        ]
        for c in domCandidates {
            if let realA = resolveHostViaBoundUDPDNS(c.host, interfaceBSD: bsd, ipv6: false) {
                _ = await runBoundDirectEchoAndCacheGeo(candidate: c, resolvedIP: realA, interfaceBSD: bsd, maxTime: "4")
                if let hit = await BoundDirectProfileCache.shared.get(trimmed) {
                    return hit
                }
            }
        }

        // 2. 若需补充 ASN/时区（例如身处海外使用非 CN 宽带直连），严格绑定 --interface <bsd> --noproxy * 查询 ipwho.is
        if let apiA = resolveHostViaBoundUDPDNS("ipwho.is", interfaceBSD: bsd, ipv6: false) {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
            let args = [
                "-s", "--interface", bsd, "--noproxy", "*",
                "--resolve", "ipwho.is:443:\(apiA)",
                "--max-time", "4.0", "-4",
                "https://ipwho.is/\(encoded)?lang=zh-CN"
            ]
            if let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 5.0),
               !out.timedOut, out.status == 0,
               let json = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any],
               (json["success"] as? Bool) != false {
                let conn = json["connection"] as? [String: Any]
                let tz = json["timezone"] as? [String: Any]
                let isp = (conn?["isp"] as? String) ?? ""
                let org = (conn?["org"] as? String) ?? isp
                let asnNum = conn?["asn"].map { "AS\($0)" } ?? ""
                let prof = ExitIPProfile(
                    ip: (json["ip"] as? String) ?? trimmed,
                    country: (json["country"] as? String) ?? "",
                    countryCode: (json["country_code"] as? String) ?? "",
                    region: (json["region"] as? String) ?? "",
                    city: (json["city"] as? String) ?? "",
                    isp: isp,
                    org: org,
                    asn: asnNum,
                    timezone: (tz?["id"] as? String) ?? TimeZone.current.identifier,
                    isMobile: isp.contains("移动") || isp.localizedCaseInsensitiveContains("mobile"),
                    isProxyFlagged: false,
                    isHostingDatacenter: false
                )
                await BoundDirectProfileCache.shared.set(trimmed, profile: prof)
                return prof
            }
        }

        // 3. 离线前缀库保底（零网络外发）
        if let offline = OfflineGeoIPDatabase.lookup(ipOrKey: trimmed) {
            let isCN = offline.flag == "🇨🇳"
            return ExitIPProfile(
                ip: trimmed,
                country: isCN ? "中国" : offline.shortLabel,
                countryCode: isCN ? "CN" : "",
                region: "",
                city: "",
                isp: offline.shortLabel,
                org: offline.shortLabel,
                asn: "",
                timezone: isCN ? "Asia/Shanghai" : TimeZone.current.identifier,
                isMobile: offline.shortLabel.contains("移动"),
                isProxyFlagged: false,
                isHostingDatacenter: false
            )
        }

        return ExitIPProfile(
            ip: trimmed,
            country: "直连公网",
            countryCode: "",
            region: "",
            city: "",
            isp: "物理网卡直连",
            org: "",
            asn: "",
            timezone: TimeZone.current.identifier,
            isMobile: false,
            isProxyFlagged: false,
            isHostingDatacenter: false
        )
    }

    private nonisolated static func resolveGeoIPBadge(
        for ip: String,
        interfaceBSD: String? = nil,
        proxyArg: String? = nil
    ) async -> GeoIPBadge? {
        guard isValidIPLiteral(ip), !LANClassifier.isFakeIP(ip) else { return nil }
        let lower = ip.lowercased()

        // 1. 优先查本地零延迟离线前缀库与直连探测阶段已提取的内存缓存
        if let offline = OfflineGeoIPDatabase.lookup(ipOrKey: lower) {
            return offline
        }
        if let cached = await GeoIPMemoryCache.shared.get(lower) {
            return cached
        }

        let encodedIP = lower.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? lower

        // 2. 隐私红线：当 interfaceBSD 非空（解析本机真实宽带 ISP 公网 IP）时，第一次尝试就必须强制绑定物理网卡 + --noproxy * + 绑定 DNS，严禁走默认路由或代理隧道泄露真实 IP！
        if let bsd = interfaceBSD, !bsd.isEmpty {
            let isV6 = lower.contains(":")
            if !isV6 {
                if let apiA = resolveHostViaBoundUDPDNS("ipwho.is", interfaceBSD: bsd, ipv6: false),
                   let badge = queryIPWhoIsGeo(
                       baseArgs: ["-s", "--interface", bsd, "--noproxy", "*", "--resolve", "ipwho.is:443:\(apiA)", "--max-time", "3.5", "-4"],
                       ip: encodedIP
                   ) {
                    await GeoIPMemoryCache.shared.set(lower, badge: badge)
                    return badge
                }
                if let sbA = resolveHostViaBoundUDPDNS("api.ip.sb", interfaceBSD: bsd, ipv6: false),
                   let badge = queryIPSbGeo(
                       baseArgs: ["-s", "--interface", bsd, "--noproxy", "*", "--resolve", "api.ip.sb:443:\(sbA)", "--max-time", "3.5", "-4"],
                       ip: encodedIP
                   ) {
                    await GeoIPMemoryCache.shared.set(lower, badge: badge)
                    return badge
                }
            } else {
                if let apiAAAA = resolveHostViaBoundUDPDNS("ipwho.is", interfaceBSD: bsd, ipv6: true),
                   let badge = queryIPWhoIsGeo(
                       baseArgs: ["-s", "--interface", bsd, "--noproxy", "*", "--resolve", "ipwho.is:443:[\(apiAAAA)]", "--max-time", "3.5", "-6"],
                       ip: encodedIP
                   ) {
                    await GeoIPMemoryCache.shared.set(lower, badge: badge)
                    return badge
                }
            }
            return nil
        }

        // 3. 仅当 interfaceBSD == nil（解析代理/隧道自身的落地出口 IP）时，通过代理通道查询 HTTPS GeoIP
        var primaryArgs: [String] = ["-s", "--max-time", "3.5"]
        if let proxyArg, !proxyArg.isEmpty {
            primaryArgs += ["-x", proxyArg]
        }

        if let badge = queryIPSbGeo(baseArgs: primaryArgs, ip: encodedIP)
            ?? queryIPWhoIsGeo(baseArgs: primaryArgs, ip: encodedIP) {
            await GeoIPMemoryCache.shared.set(lower, badge: badge)
            return badge
        }
        return nil
    }

    private nonisolated static func queryIPWhoIsGeo(baseArgs: [String], ip: String) -> GeoIPBadge? {
        let url = "https://ipwho.is/\(ip)"
        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: baseArgs + [url],
            timeout: 4.2
        ), !out.timedOut, out.status == 0,
        let dict = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any],
        (dict["success"] as? Bool) != false else {
            return nil
        }

        let code = ((dict["country_code"] as? String) ?? "").uppercased()
        guard !code.isEmpty else { return nil }
        let country = (dict["country"] as? String) ?? code
        let region = (dict["region"] as? String) ?? ""
        let conn = dict["connection"] as? [String: Any]
        let isp = ((conn?["isp"] as? String) ?? "") + " " + ((conn?["org"] as? String) ?? "")
        return buildConciseGeoBadge(countryCode: code, country: country, region: region, isp: isp)
    }

    private nonisolated static func queryIPSbGeo(baseArgs: [String], ip: String) -> GeoIPBadge? {
        let url = "https://api.ip.sb/geoip/\(ip)"
        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: baseArgs + [url],
            timeout: 4.2
        ), !out.timedOut, out.status == 0,
        let dict = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any] else {
            return nil
        }

        let code = ((dict["country_code"] as? String) ?? "").uppercased()
        guard !code.isEmpty else { return nil }
        let country = (dict["country"] as? String) ?? code
        let isp = ((dict["isp"] as? String) ?? "") + " " + ((dict["organization"] as? String) ?? "")
        return buildConciseGeoBadge(countryCode: code, country: country, region: "", isp: isp)
    }

    private nonisolated static func buildConciseGeoBadge(
        countryCode: String,
        country: String,
        region: String,
        isp: String
    ) -> GeoIPBadge {
        let flag = isoCountryFlag(countryCode)
        let lowerISP = isp.lowercased()

        if countryCode == "CN" {
            var carrier = ""
            if lowerISP.contains("telecom") || lowerISP.contains("chinanet") || isp.contains("电信") {
                carrier = "电信"
            } else if lowerISP.contains("unicom") || isp.contains("联通") {
                carrier = "联通"
            } else if lowerISP.contains("mobile") || lowerISP.contains("cmnet") || isp.contains("移动") {
                carrier = "移动"
            } else if lowerISP.contains("cernet") || isp.contains("教育") {
                carrier = "教育网"
            }
            let cleanReg = region
                .replacingOccurrences(of: "省", with: "")
                .replacingOccurrences(of: "市", with: "")
                .replacingOccurrences(of: "维吾尔自治区", with: "")
                .replacingOccurrences(of: "壮族自治区", with: "")
                .replacingOccurrences(of: "回族自治区", with: "")
                .replacingOccurrences(of: "自治区", with: "")
            if !cleanReg.isEmpty && !carrier.isEmpty && cleanReg.count <= 3 {
                return GeoIPBadge(flag: flag, shortLabel: "\(cleanReg)\(carrier)")
            }
            return GeoIPBadge(flag: flag, shortLabel: !carrier.isEmpty ? carrier : (!cleanReg.isEmpty ? cleanReg : "中国"))
        }

        let zhMap: [String: String] = [
            "US": "美国", "HK": "香港", "TW": "台湾", "MO": "澳门", "JP": "日本",
            "SG": "新加坡", "KR": "韩国", "GB": "英国", "DE": "德国", "FR": "法国",
            "NL": "荷兰", "CA": "加拿大", "AU": "澳洲", "RU": "俄罗斯", "IN": "印度",
        ]
        let shortCountry: String = {
            if let mapped = zhMap[countryCode] { return mapped }
            let cleaned = country.replacingOccurrences(of: "中国", with: "")
            if !cleaned.isEmpty && cleaned.count <= 5 { return cleaned }
            return countryCode
        }()
        return GeoIPBadge(flag: flag, shortLabel: shortCountry)
    }

    nonisolated static func isoCountryFlag(_ countryCode: String) -> String {
        let upper = countryCode.uppercased()
        guard upper.count == 2 else { return "" }
        var scalars = String.UnicodeScalarView()
        for u in upper.unicodeScalars {
            guard u.value >= 65 && u.value <= 90,
                  let indicator = UnicodeScalar(0x1F1E6 + (u.value - 65)) else {
                return ""
            }
            scalars.append(indicator)
        }
        return String(scalars)
    }

    private nonisolated static func detectActiveSystemProxyEndpoint() -> (port: Int, curlProxy: String)? {
        guard let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        func bracketedHost(_ raw: String) -> String {
            (raw.contains(":") && !raw.hasPrefix("[")) ? "[\(raw)]" : raw
        }
        if (dict[kCFNetworkProxiesHTTPSEnable as String] as? Int) == 1,
           let host = dict[kCFNetworkProxiesHTTPSProxy as String] as? String, !host.isEmpty,
           let p = dict[kCFNetworkProxiesHTTPSPort as String] as? Int, p > 0 {
            if host != "127.0.0.1" && host != "localhost" && host != "::1" {
                return (p, "http://\(bracketedHost(host)):\(p)")
            } else if isLocalTCPPortOpen(port: UInt16(clamping: p)) {
                return (p, "http://127.0.0.1:\(p)")
            }
        }
        if (dict[kCFNetworkProxiesHTTPEnable as String] as? Int) == 1,
           let host = dict[kCFNetworkProxiesHTTPProxy as String] as? String, !host.isEmpty,
           let p = dict[kCFNetworkProxiesHTTPPort as String] as? Int, p > 0 {
            if host != "127.0.0.1" && host != "localhost" && host != "::1" {
                return (p, "http://\(bracketedHost(host)):\(p)")
            } else if isLocalTCPPortOpen(port: UInt16(clamping: p)) {
                return (p, "http://127.0.0.1:\(p)")
            }
        }
        if (dict[kCFNetworkProxiesSOCKSEnable as String] as? Int) == 1,
           let host = dict[kCFNetworkProxiesSOCKSProxy as String] as? String, !host.isEmpty,
           let p = dict[kCFNetworkProxiesSOCKSPort as String] as? Int, p > 0 {
            if host != "127.0.0.1" && host != "localhost" && host != "::1" {
                return (p, "socks5h://\(bracketedHost(host)):\(p)")
            } else if isLocalTCPPortOpen(port: UInt16(clamping: p)) {
                return (p, "socks5h://127.0.0.1:\(p)")
            }
        }
        return nil
    }

    private nonisolated static func detectActiveLocalProxyPort(hintPorts: [Int]) -> Int? {
        var candidates: [Int] = []
        if let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            if (dict[kCFNetworkProxiesHTTPEnable as String] as? Int) == 1,
               let host = dict[kCFNetworkProxiesHTTPProxy as String] as? String,
               (host == "127.0.0.1" || host == "localhost"),
               let p = dict[kCFNetworkProxiesHTTPPort as String] as? Int, p > 0 {
                candidates.append(p)
            }
        }
        for p in hintPorts + [7897, 7890, 7891, 6152, 10808, 1087, 1080] where !candidates.contains(p) {
            candidates.append(p)
        }
        for port in candidates {
            if isLocalTCPPortOpen(port: UInt16(clamping: port)) {
                return port
            }
        }
        return nil
    }

    private nonisolated static func isLocalTCPPortOpen(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, 100)
        guard pr > 0 && (pfd.revents & Int16(POLLOUT)) != 0 else { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
    }

    // MARK: - 4-Hop Segmented Link Health (Physical -> Gateway -> Internet -> DNS + Captive Portal)

    func refreshLinkHealthAsync() {
        guard !isProbingLinkHealth else { return }
        isProbingLinkHealth = true

        let hw = hardwareStatus
        let wDetail = wifiDetail
        let eDetail = ethernetDetail
        let curJitter = jitterMs
        let curLoss = packetLossPercent
        let localIP = eDetail.isConnected ? eDetail.ipv4Address : wDetail.ipv4Address
        let needCaptiveCheck = !localIP.isEmpty && localIP != lastCaptiveCheckIP
        let prevCaptive = cachedCaptivePortalDetected

        workerQueue.async { [weak self] in
            let health = Self.probeSegmentedLinkHealthSync(
                hw: hw,
                wifi: wDetail,
                ethernet: eDetail,
                jitterMs: curJitter,
                lossPct: curLoss,
                checkCaptive: needCaptiveCheck,
                previousCaptive: prevCaptive
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProbingLinkHealth = false
                if needCaptiveCheck {
                    self.lastCaptiveCheckIP = localIP
                    self.cachedCaptivePortalDetected = health.captivePortalDetected
                }
                if self.linkHealth != health {
                    self.linkHealth = health
                }
            }
        }
    }

    private nonisolated static func probeSegmentedLinkHealthSync(
        hw: InterfaceHardwareStatus,
        wifi: NetworkInterfaceDetail,
        ethernet: NetworkInterfaceDetail,
        jitterMs: Double?,
        lossPct: Double,
        checkCaptive: Bool,
        previousCaptive: Bool
    ) -> SegmentedLinkHealth {
        var score = 100

        // 1. 本地连接跳
        let primaryBSD: String
        let physHop: LinkHopMetric
        if ethernet.isConnected {
            primaryBSD = ethernet.bsdName
            let spd = ethernet.linkSpeedText.isEmpty ? "全双工" : ethernet.linkSpeedText
            physHop = LinkHopMetric(title: "有线连接", detail: spd, latencyMs: nil, level: .normal)
        } else if wifi.isConnected {
            primaryBSD = wifi.bsdName
            let rssi = wifi.wifiDetail?.rssiDbm ?? -55
            let snr = wifi.wifiDetail?.snrDb ?? 35
            let lvl: InsightLevel
            if snr >= 26 && rssi >= -67 {
                lvl = .normal
            } else if snr >= 15 && rssi >= -77 {
                lvl = .notice
                score -= 14
            } else {
                lvl = .anomaly
                score -= 32
            }
            physHop = LinkHopMetric(title: "Wi‑Fi 信号", detail: "\(rssi)dBm · SNR \(snr)dB", latencyMs: nil, level: lvl)
        } else {
            return SegmentedLinkHealth(
                score: 0,
                overallLevel: .anomaly,
                summaryLabel: "当前未连接网络",
                physicalHop: LinkHopMetric(title: "本地连接", detail: "未连接", level: .anomaly),
                gatewayHop: LinkHopMetric(title: "路由器", detail: "不可达", level: .anomaly),
                internetHop: LinkHopMetric(title: "互联网", detail: "不可达", level: .anomaly),
                dnsHop: LinkHopMetric(title: "DNS 解析", detail: "不可达", level: .anomaly),
                captivePortalDetected: false
            )
        }

        // 2. 路由器跳
        let gwIP = hw.gatewayIP
        let gwHop: LinkHopMetric
        if gwIP.isEmpty {
            gwHop = LinkHopMetric(title: "路由器", detail: "未获取网关", level: .notice)
            score -= 12
        } else if let gwMs = runSinglePingSync(host: gwIP, waitMs: 750) {
            let lvl: InsightLevel = gwMs < 20 ? .normal : (gwMs <= 75 ? .notice : .anomaly)
            if lvl == .notice { score -= 12 }
            if lvl == .anomaly { score -= 28 }
            gwHop = LinkHopMetric(
                title: "路由器",
                detail: gwMs < 10 ? String(format: "%.1f ms", gwMs) : String(format: "%.0f ms", gwMs),
                latencyMs: gwMs,
                level: lvl
            )
        } else {
            gwHop = LinkHopMetric(title: "路由器", detail: "无响应", level: .notice)
            score -= 6
        }

        // 3. 互联网跳（优先绑定物理网卡 Ping 223.5.5.5）
        let wanMs = runSinglePingSync(host: "223.5.5.5", boundInterface: primaryBSD, waitMs: 900)
            ?? runSinglePingSync(host: "223.5.5.5", waitMs: 900)
        let wanHop: LinkHopMetric
        if let ms = wanMs {
            let lvl: InsightLevel = ms < 65 ? .normal : (ms <= 160 ? .notice : .anomaly)
            if lvl == .notice { score -= 14 }
            if lvl == .anomaly { score -= 30 }
            wanHop = LinkHopMetric(title: "互联网", detail: String(format: "%.0f ms", ms), latencyMs: ms, level: lvl)
        } else {
            wanHop = LinkHopMetric(title: "互联网", detail: "连接超时", level: .anomaly)
            score -= 40
        }

        // 4. DNS 解析耗时跳（原生 UDP Socket 毫秒级计时）
        let preferredDNS = (ethernet.isConnected ? ethernet.dnsServers.first : wifi.dnsServers.first) ?? "223.5.5.5"
        let dnsMs = measureUDPDNSLatencyMs(domain: "www.apple.com", dnsServer: preferredDNS, interfaceBSD: primaryBSD)
            ?? measureUDPDNSLatencyMs(domain: "www.qq.com", dnsServer: "223.5.5.5", interfaceBSD: primaryBSD)
        let dnsHop: LinkHopMetric
        if let ms = dnsMs {
            let lvl: InsightLevel = ms < 45 ? .normal : (ms <= 135 ? .notice : .anomaly)
            if lvl == .notice { score -= 10 }
            if lvl == .anomaly { score -= 22 }
            dnsHop = LinkHopMetric(title: "DNS 解析", detail: String(format: "%.0f ms", ms), latencyMs: ms, level: lvl)
        } else {
            dnsHop = LinkHopMetric(title: "DNS 解析", detail: "解析失败", level: .anomaly)
            score -= 25
        }

        // 5. 结合连续抖动与丢包扣分
        if lossPct >= 10 {
            score -= 30
        } else if lossPct > 0 {
            score -= 14
        }
        if let j = jitterMs {
            if j > 35 { score -= 18 }
            else if j > 15 { score -= 8 }
        }

        // 6. 门户网页认证检测（Captive Portal）
        let captive: Bool
        if checkCaptive {
            captive = detectCaptivePortalSync(interfaceBSD: primaryBSD)
        } else {
            captive = previousCaptive
        }
        if captive {
            score = min(score, 45)
        }

        let finalScore = min(100, max(0, score))
        let overallLevel: InsightLevel = finalScore >= 80 ? .normal : (finalScore >= 55 ? .notice : .anomaly)
        let summary: String = {
            if captive {
                return "需要登录 Wi‑Fi 认证页面"
            }
            if wanHop.level == .anomaly && physHop.level == .normal {
                return "内网连接正常，外部互联网无法访问"
            }
            if physHop.level == .anomaly {
                return "Wi‑Fi 信号较弱或受干扰，建议靠近路由器"
            }
            if gwHop.level == .anomaly {
                return "路由器响应较慢，建议检查局域网负载"
            }
            if dnsHop.level == .anomaly {
                return "域名解析较慢，建议更换公共 DNS"
            }
            if lossPct > 0 || (jitterMs ?? 0) > 20 {
                return "网络略有波动，通话或会议可能偶有卡顿"
            }
            return "网络连接极佳 · 通话、游戏与超清视频流畅"
        }()

        return SegmentedLinkHealth(
            score: finalScore,
            overallLevel: overallLevel,
            summaryLabel: summary,
            physicalHop: physHop,
            gatewayHop: gwHop,
            internetHop: wanHop,
            dnsHop: dnsHop,
            captivePortalDetected: captive
        )
    }

    private nonisolated static func measureUDPDNSLatencyMs(domain: String, dnsServer: String, interfaceBSD: String) -> Double? {
        guard !dnsServer.contains(":") else { return nil }
        let labels = domain.split(separator: ".").map(String.init)
        guard !labels.isEmpty else { return nil }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let ifIndex = if_nametoindex(interfaceBSD)
        if ifIndex > 0 {
            var boundIdx = ifIndex
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &boundIdx, socklen_t(MemoryLayout<UInt32>.size))
        }

        var tv = timeval(tv_sec: 0, tv_usec: 850_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var packet: [UInt8] = [0x5A, 0x31, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        for label in labels {
            packet.append(UInt8(label.utf8.count))
            packet.append(contentsOf: label.utf8)
        }
        packet.append(0x00)
        packet.append(contentsOf: [0x00, 0x01, 0x00, 0x01])

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(53).bigEndian
        guard inet_pton(AF_INET, dnsServer, &dst.sin_addr) == 1 else { return nil }

        let t0 = CFAbsoluteTimeGetCurrent()
        let sent = packet.withUnsafeBytes { rawBuf -> Int in
            guard let base = rawBuf.baseAddress else { return -1 }
            return withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, base, packet.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { return nil }

        var resp = [UInt8](repeating: 0, count: 512)
        let n = recv(fd, &resp, resp.count, 0)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        guard n >= 12, resp[0] == 0x5A, resp[1] == 0x31, (resp[2] & 0x80) != 0 else { return nil }
        return max(0.5, elapsedMs)
    }

    private nonisolated static func detectCaptivePortalSync(interfaceBSD: String) -> Bool {
        var args = ["-s", "-L", "--max-redirs", "0", "--max-time", "2.2"]
        if !interfaceBSD.isEmpty {
            args += ["--interface", interfaceBSD, "--noproxy", "*"]
        }
        args += ["-w", "\n%{http_code}", "http://captive.apple.com/hotspot-detect.html"]
        guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 2.8),
              !out.timedOut, out.status == 0,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return false
        }
        let lines = text.split(whereSeparator: \.isNewline)
        guard let codeLine = lines.last else { return false }
        if codeLine.hasPrefix("30") {
            return true
        }
        if codeLine == "200" && !text.contains("Success") {
            return true
        }
        return false
    }

    // MARK: - Public Remote Target GeoIP Batch Resolver (for Connections & Destinations 3D Grouping)

    func cachedGeoBadge(for rawTarget: String) -> GeoIPBadge? {
        let key = Self.normalizeGeoLookupKey(rawTarget)
        guard !key.isEmpty else { return nil }
        if let mem = remoteGeoBadges[key] {
            return mem
        }
        if let instant = Self.offlineGeoHeuristic(for: key) {
            return instant
        }
        return nil
    }

    func prefetchGeoBadges(for rawTargets: [String]) {
        // 100% 纯本地离线解析：绝不将用户实时访问的目标服务器 IP 批量外发至第三方服务器
        var offlineUpdates: [String: GeoIPBadge] = [:]
        for raw in rawTargets {
            let key = Self.normalizeGeoLookupKey(raw)
            guard !key.isEmpty, remoteGeoBadges[key] == nil else { continue }
            if let offline = Self.offlineGeoHeuristic(for: key) {
                offlineUpdates[key] = offline
            }
        }
        if !offlineUpdates.isEmpty {
            var next = remoteGeoBadges
            if next.count > 2048 { next.removeAll(keepingCapacity: true) }
            for (k, v) in offlineUpdates { next[k] = v }
            remoteGeoBadges = next
        }
    }

    nonisolated static func normalizeGeoLookupKey(_ rawTarget: String) -> String {
        var s = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let r = s.range(of: " (代理节点)") {
            s = String(s[..<r.lowerBound])
        }
        if s.hasSuffix(".0/24") {
            s = String(s.dropLast(5)) + ".1"
        } else if s.hasSuffix("::/48") {
            s = String(s.dropLast(5)) + "::1"
        }
        return s
    }

    nonisolated static func offlineGeoHeuristic(for key: String) -> GeoIPBadge? {
        if let cidrHit = OfflineGeoIPDatabase.lookup(ipOrKey: key) {
            return cidrHit
        }
        if key.hasPrefix("240e:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "中国电信") }
        if key.hasPrefix("2408:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "中国联通") }
        if key.hasPrefix("2409:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "中国移动") }
        if key.hasPrefix("240a:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "中国广电") }

        // 国内常见域名后缀与互联网服务离线直判
        if key.hasSuffix(".cn")
            || key.contains("qq.com") || key.contains("weixin") || key.contains("wechat")
            || key.contains("baidu") || key.contains("aliyun") || key.contains("alicdn") || key.contains("taobao")
            || key.contains("feishu") || key.contains("bytedance") || key.contains("douyin")
            || key.contains("bilibili") || key.contains("hdslb") || key.contains("163.com") || key.contains("126.net")
            || key.contains("jd.com") || key.contains("xiaomi") || key.contains("huawei") || key.contains("ipw.cn") {
            return GeoIPBadge(flag: "🇨🇳", shortLabel: "中国大陆")
        }
        if key.hasSuffix(".hk") { return GeoIPBadge(flag: "🇭🇰", shortLabel: "中国香港") }
        if key.hasSuffix(".jp") { return GeoIPBadge(flag: "🇯🇵", shortLabel: "日本") }
        if key.hasSuffix(".sg") { return GeoIPBadge(flag: "🇸🇬", shortLabel: "新加坡") }
        if key.hasSuffix(".uk") { return GeoIPBadge(flag: "🇬🇧", shortLabel: "英国") }
        if key.hasSuffix(".de") { return GeoIPBadge(flag: "🇩🇪", shortLabel: "德国") }

        // 常见全球云/AI/开发域名离线地理归属直判（仅返回地区名称，避免与右侧服务品牌徽标同列重复）
        if key.contains("icloud") || key.contains("apple.com") || key.contains("mzstatic") || key.contains("cdn-apple") {
            return GeoIPBadge(flag: "🇺🇸", shortLabel: "美国")
        }
        if key.contains("github") || key.contains("githubusercontent") {
            return GeoIPBadge(flag: "🇺🇸", shortLabel: "美国")
        }
        if key.contains("google") || key.contains("1e100.net") || key.contains("gstatic") || key.contains("youtube") {
            return GeoIPBadge(flag: "🇺🇸", shortLabel: "美国")
        }
        if key.contains("openai") || key.contains("chatgpt") || key.contains("anthropic") || key.contains("claude") {
            return GeoIPBadge(flag: "🇺🇸", shortLabel: "美国")
        }
        if key.contains("microsoft") || key.contains("onedrive") || key.contains("azure") || key.contains("live.com") || key.contains("office") {
            return GeoIPBadge(flag: "🇺🇸", shortLabel: "美国")
        }
        if key.contains("cloudflare") {
            return GeoIPBadge(flag: "🌐", shortLabel: "全球节点")
        }
        if key.contains("akamai") || key.contains("fastly") || key.contains("cloudfront") {
            return GeoIPBadge(flag: "🌐", shortLabel: "全球节点")
        }
        if key.contains("telegram") {
            return GeoIPBadge(flag: "🇸🇬", shortLabel: "新加坡")
        }
        return nil
    }

    // MARK: - One-Click Markdown Network Diagnostic Snapshot

    @MainActor
    static func copyDiagnosticSnapshotToClipboard(appState: AppState) -> String {
        let diag = appState.diagnostics
        let masked = appState.settings.maskPublicIPs
        let d = diag.detail(for: diag.primaryInterfaceKind)
        let h = diag.linkHealth
        let nowStr = Fmt.fullDateTimeFormatter.string(from: Date())

        var lines: [String] = []
        lines.append("## NetMeter 网络诊断报告 (\(nowStr))")
        lines.append("")
        lines.append("### 1. 网络质量评估")
        lines.append("- **网络评分**: \(h.score)/100 (\(h.overallLevel.rawValue)) — \(h.summaryLabel)")
        lines.append("- **\(h.physicalHop.title)**: \(h.physicalHop.detail)")
        lines.append("- **\(h.gatewayHop.title)**: \(Fmt.maskIP(h.gatewayHop.detail, masked: masked))")
        lines.append("- **\(h.internetHop.title)**: \(Fmt.maskIP(h.internetHop.detail, masked: masked))")
        lines.append("- **\(h.dnsHop.title)**: \(Fmt.maskIP(h.dnsHop.detail, masked: masked))")
        if let ping = diag.latestPingMs {
            let jit = diag.jitterMs != nil ? String(format: "%.1f ms", diag.jitterMs!) : "—"
            lines.append(String(format: "- **实时延迟 / 抖动 / 丢包**: %.1f ms / 抖动 %@ / 丢包 %.0f%%", ping, jit, diag.packetLossPercent))
        }
        if let st = appState.speedTest.latestResult {
            lines.append(String(format: "- **最近测速 & 负载响应**: ↓ %.1f Mbps / ↑ %.1f Mbps · %d RPM (%@)", st.downloadMbps, st.uploadMbps, st.responsivenessRPM, st.bufferbloatGrade))
        }

        lines.append("")
        lines.append("### 2. 网络接口与出口地址")
        let rawNetName = appState.activeLocation?.name ?? appState.networkSummary.networkTitle
        let displayNetName: String = {
            guard masked else { return rawNetName }
            var s = Fmt.maskMAC(Fmt.maskIP(rawNetName, masked: true), masked: true)
            if let ssid = d.wifiDetail?.ssid, !ssid.isEmpty, s.contains(ssid) {
                s = s.replacingOccurrences(of: ssid, with: Fmt.maskSSID(ssid, masked: true))
            } else if d.kind == .wifi || appState.networkSummary.isWiFi {
                s = Fmt.maskSSID(s, masked: true)
            }
            return s
        }()
        let macPart = d.macAddress.isEmpty ? "" : " · MAC `\(Fmt.maskMAC(d.macAddress, masked: masked))`"
        lines.append("- **当前网络**: \(displayNetName) (`\(d.bsdName)`\(macPart) · MTU \(d.mtu))")
        if let w = d.wifiDetail, d.kind == .wifi {
            let ssidPart = w.ssid.isEmpty ? "" : "SSID `\(Fmt.maskSSID(w.ssid, masked: masked))` · "
            lines.append("- **Wi‑Fi 连接**: \(ssidPart)\(w.phyModeText) · 速率 \(w.txRateText) · 频段 \(w.channelText) · \(w.securityText)")
        }
        let routerStr = d.routerIP.isEmpty ? diag.hardwareStatus.gatewayIP : d.routerIP
        lines.append("- **本机内网 IP**: `\(Fmt.maskIP(d.ipv4Address, masked: masked))` (掩码 `\(d.subnetMask)` · 网关 `\(Fmt.maskIP(routerStr, masked: masked))`)")
        let maskedDNS = d.dnsServers.isEmpty ? "—" : d.dnsServers.map { Fmt.maskIP($0, masked: masked) }.joined(separator: ", ")
        lines.append("- **DNS 服务器**: `\(maskedDNS)`")
        lines.append("- **宽带直连公网**: `\(Fmt.maskIP(diag.directPublicIP, masked: masked))` \(diag.directGeoBadge?.displayText ?? "")")
        lines.append("- **代理出口地址**: `\(Fmt.maskIP(diag.proxyPublicIP, masked: masked))` \(diag.proxyGeoBadge?.displayText ?? "")")

        lines.append("")
        lines.append("### 3. 今日流量统计")
        let t = appState.todayBucket
        lines.append("- **公网流量**: ↑ \(Fmt.bytes(t.wanUp)) / ↓ \(Fmt.bytes(t.wanDown))（空闲时段上传 \(Fmt.bytes(t.idleWanUp))）")
        lines.append("- **局域网流量**: ↑ \(Fmt.bytes(t.lanUp)) / ↓ \(Fmt.bytes(t.lanDown))")
        lines.append("- **系统与未归类**: ↑ \(Fmt.bytes(t.unclassifiedUp))")
        lines.append("- **今日流量洞察**: [\(appState.dailyInsight.level.rawValue)] \(appState.dailyInsight.headline)")

        if !appState.topWanUploadApps.isEmpty {
            lines.append("")
            lines.append("### 4. 今日公网上传 Top 应用")
            for (idx, app) in appState.topWanUploadApps.prefix(5).enumerated() {
                let tag = app.isProxiedEstimate ? " (经代理)" : ""
                lines.append("\(idx + 1). **\(app.displayName)**\(tag): ↑ \(Fmt.bytes(app.wanUp)) / ↓ \(Fmt.bytes(app.wanDown))")
            }
        }

        let markdown = lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        return markdown
    }

    // MARK: - Quick System Launchers

    static func openSystemNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/PreferencePanes/Network.prefPane"))
        }
    }

    static func openTerminalApp() {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            let fallback = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            NSWorkspace.shared.openApplication(at: fallback, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

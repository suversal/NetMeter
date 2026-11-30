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
    var displayName: String            // 如 "Tailscale" / "TUN 代理隧道"
    var ipv4: String = ""
    var ipv6: String = ""
    var mtu: Int = 0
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

struct LocalInterfaceAddress: Identifiable, Equatable, Sendable {
    var id: String { "\(bsdName)|\(address)" }
    let bsdName: String             // 如 "en0", "en1"
    let interfaceLabel: String      // 如 "有线 en0", "Wi‑Fi en1"
    let address: String             // 完整 IPv4 或 IPv6
    let isIPv6: Bool
    let kindBadge: String           // 如 "内网 IPv4", "电信公网 IPv6", "内网 ULA"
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
        cache[ip] = badge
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

    private let workerQueue = DispatchQueue(label: "com.local.netmeter.diagnostics", qos: .utility)
    private var pingTimer: DispatchSourceTimer? = nil
    private var isPopoverOpen: Bool = false
    private var isPinging: Bool = false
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
        if changed && isPopoverOpen {
            pingHistoryMs = Array(repeating: nil, count: 12)
            latestPingMs = nil
            pingTimedOut = false
            triggerSinglePing()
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

    func refreshNetworkAndIPs(force: Bool) {
        if isRefreshingIPs && !force { return }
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
                if snap.status.ethernetConnected && !snap.status.ethernetInterface.isEmpty {
                    return snap.status.ethernetInterface
                }
                if snap.status.wifiConnected && !snap.status.wifiInterface.isEmpty {
                    return snap.status.wifiInterface
                }
                return snap.addresses.first?.bsdName ?? "en0"
            }()
            let localGlobalV6 = snap.addresses.first(where: { $0.isIPv6 && $0.isPublic })?.address ?? ""
            let hasUTun = Self.hasActiveTunnelInterfaceSync()

            DispatchQueue.main.async {
                self?.applyHardwareSnapshot(snap)
            }

            Task.detached(priority: .utility) {
                async let dV4Task = Self.fetchDirectBoundIP(interfaceBSD: primaryBSD, ipv6: false)
                async let dV6Task = Self.fetchDirectBoundIP(interfaceBSD: primaryBSD, ipv6: true, fallbackInterfaceV6: localGlobalV6)
                async let proxyTask = Self.fetchProxyOrTunnelExitIPs(hintPorts: hintPorts, hasUTun: hasUTun)

                let (dV4, dV6, pRes) = await (dV4Task, dV6Task, proxyTask)

                // 若 TUN 未改变出口（无代理端口且默认路由 IP 与物理网卡直连 IP 完全一致），归类为未开启代理
                let isUnproxiedSameExit = (pRes.modeLabel == "TUN")
                    && (pRes.v4 == dV4)
                    && (pRes.v6.isEmpty || pRes.v6 == dV6)
                let finalProxyV4 = isUnproxiedSameExit ? "未开启代理" : pRes.v4
                let finalProxyV6 = isUnproxiedSameExit ? "" : pRes.v6
                let finalModeLabel: String? = isUnproxiedSameExit ? nil : pRes.modeLabel

                // 并发解析唯一公网 IP 的 GeoIP 国旗与运营商/国家短标签（带内存缓存）
                async let gDV4 = Self.resolveGeoIPBadge(for: dV4, interfaceBSD: primaryBSD)
                async let gDV6 = Self.resolveGeoIPBadge(for: dV6, interfaceBSD: primaryBSD)
                async let gPV4 = Self.resolveGeoIPBadge(for: finalProxyV4, proxyPort: pRes.usedPort)
                async let gPV6 = Self.resolveGeoIPBadge(for: finalProxyV6, proxyPort: pRes.usedPort)

                let (bDV4, bDV6, bPV4, bPV6) = await (gDV4, gDV6, gPV4, gPV6)

                await MainActor.run { [weak self] in
                    guard let self else { return }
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
        triggerSinglePing()
        let timer = DispatchSource.makeTimerSource(queue: workerQueue)
        timer.schedule(deadline: .now() + .milliseconds(2500), repeating: .milliseconds(2500), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isPopoverOpen else { return }
                self.refreshHardwareStatusAsync()
                self.triggerSinglePing()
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
            }
        }
    }

    private nonisolated static func runSinglePingSync(host: String) -> Double? {
        guard let out = SafeProcessRunner.run(
            executable: "/sbin/ping",
            arguments: ["-n", "-c", "1", "-W", "1000", host],
            timeout: 1.6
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
                portNameByBSD[bsd] = disp
                if let mac = SCNetworkInterfaceGetHardwareAddressString(iface) as String?, !mac.isEmpty {
                    scMACByBSD[bsd] = mac.uppercased()
                }
                if type == (kSCNetworkInterfaceTypeIEEE80211 as String) || disp.localizedCaseInsensitiveContains("Wi-Fi") {
                    wifiBSDSet.insert(bsd)
                } else {
                    ethBSDList.append((bsd, disp))
                }
            }
        }

        // 若某块 en* 是 CoreWLAN 接口但未在上面命中，补充标记为 Wi‑Fi
        for candidate in ["en0", "en1"] where CWWiFiClient.shared().interface(withName: candidate) != nil {
            wifiBSDSet.insert(candidate)
            if portNameByBSD[candidate] == nil {
                portNameByBSD[candidate] = "Wi‑Fi"
            }
            ethBSDList.removeAll { $0.bsd == candidate }
        }

        var ipv4ByBSD: [String: String] = [:]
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
                                    let dedup = "\(name)|\(lower)"
                                    if !seenKey.contains(dedup) {
                                        seenKey.insert(dedup)
                                        let v6Meta = classifyIPv6Address(lower)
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

        // 1. Wi-Fi 状态与完整射频详情
        let sortedWifiBSDs = Array(wifiBSDSet).sorted()
        let selectedWifiBSD = sortedWifiBSDs.first(where: { ipv4ByBSD[$0] != nil }) ?? sortedWifiBSDs.first ?? "en0"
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
            let powerOn = cw?.powerOn() ?? false
            let rssi = cw?.rssiValue() ?? 0
            let noise = cw?.noiseMeasurement() ?? 0
            let tx = cw?.transmitRate() ?? 0
            let isConn = ipv4ByBSD[selectedWifiBSD] != nil || (powerOn && rssi != 0)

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
        let selectedEth = ethBSDList.first(where: { ipv4ByBSD[$0.bsd] != nil }) ?? ethBSDList.first
        let ethBSD = selectedEth?.bsd ?? ""
        let ethRateStr = ethBSD.isEmpty ? "" : formatLinkBaudrate(baudByBSD[ethBSD] ?? 0)
        var ethernetDetail = NetworkInterfaceDetail(
            kind: .ethernet,
            bsdName: ethBSD,
            hardwarePortName: selectedEth?.name ?? "以太网",
            macAddress: ethBSD.isEmpty ? "" : (liveMACByBSD[ethBSD] ?? scMACByBSD[ethBSD] ?? ""),
            mtu: ethBSD.isEmpty ? 0 : (mtuByBSD[ethBSD] ?? 0),
            isConnected: !ethBSD.isEmpty && ipv4ByBSD[ethBSD] != nil,
            linkSpeedText: ethRateStr
        )

        if let activeEth = selectedEth, ipv4ByBSD[activeEth.bsd] != nil {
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
        if ipv4.hasPrefix("100.") || ipv6.hasPrefix("fd7a:115c:") {
            return "Tailscale"
        }
        if ipv4.hasPrefix("198.18.") || ipv4.hasPrefix("198.19.") || ipv4.hasPrefix("172.19.") || ipv6.hasPrefix("fdfe:dcba:") {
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
                        if !ip.hasPrefix("169.254.") && !ip.hasPrefix("100.64.") {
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
            for u in ["https://6.ipw.cn", "https://api6.ipify.org"] {
                if let ip = runCurlForPlainIP(args: [
                    "-s", "--interface", interfaceBSD, "--noproxy", "*",
                    "--max-time", "4", "-6", u
                ], expectIPv6: true) {
                    return ip
                }
            }
            return fallbackInterfaceV6
        }

        // IPv4：先通过绑定物理网卡 (IP_BOUND_IF) 的原生 UDP Socket 直连 223.5.5.5:53 / 119.29.29.29:53 解析真实 A 记录，
        // 彻底绕过 Clash TUN (utun1024) 与 mDNSResponder Fake-IP (198.18.0.0/15)，再用 curl --resolve + --interface 直连！
        let candidates: [DirectEchoCandidate] = [
            DirectEchoCandidate(host: "4.ipw.cn", port: 443, url: "https://4.ipw.cn"),
            DirectEchoCandidate(host: "4.ipw.cn", port: 80, url: "http://4.ipw.cn"),
            DirectEchoCandidate(host: "members.3322.org", port: 80, url: "http://members.3322.org/dyndns/getip"),
            DirectEchoCandidate(host: "myip.ipip.net", port: 443, url: "https://myip.ipip.net"),
            DirectEchoCandidate(host: "checkip.amazonaws.com", port: 443, url: "https://checkip.amazonaws.com"),
        ]

        var resolvedHostCache: [String: String] = [:]
        for c in candidates {
            let realA: String? = {
                if let hit = resolvedHostCache[c.host] { return hit }
                if let queried = resolveIPv4ViaBoundUDPDNS(domain: c.host, interfaceBSD: interfaceBSD) {
                    resolvedHostCache[c.host] = queried
                    return queried
                }
                return nil
            }()

            if let realA {
                if let ip = runCurlForPlainIP(args: [
                    "-s", "--interface", interfaceBSD, "--noproxy", "*",
                    "--resolve", "\(c.host):\(c.port):\(realA)",
                    "--max-time", "4", "-4", c.url
                ], expectIPv6: false, allowExtractFromText: true) {
                    return ip
                }
            }
        }

        // 兜底：若局域网防火墙拦截外部 UDP 53（此时通常未开 Fake-IP），尝试直接绑定物理网卡请求
        for c in candidates {
            if let ip = runCurlForPlainIP(args: [
                "-s", "--interface", interfaceBSD, "--noproxy", "*",
                "--max-time", "3.5", "-4", c.url
            ], expectIPv6: false, allowExtractFromText: true) {
                return ip
            }
        }

        return "获取失败"
    }

    /// 绑定指定物理网卡 (IP_BOUND_IF) 直接向公共 DNS (223.5.5.5 / 119.29.29.29 / 114.114.114.114) 发送 RFC 1035 A 记录查询，100% 绕过 TUN 与 Fake-IP
    private nonisolated static func resolveIPv4ViaBoundUDPDNS(domain: String, interfaceBSD: String) -> String? {
        let ifIndex = if_nametoindex(interfaceBSD)
        guard ifIndex > 0 else { return nil }

        let labels = domain.split(separator: ".").map(String.init)
        guard !labels.isEmpty, labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 }) else { return nil }

        let txIDHi: UInt8 = 0x4E
        let txIDLo: UInt8 = 0x4D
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
        packet.append(contentsOf: [0x00, 0x01, 0x00, 0x01]) // QTYPE = A (1), QCLASS = IN (1)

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

            var resp = [UInt8](repeating: 0, count: 512)
            let n = recv(fd, &resp, resp.count, 0)
            guard n >= 12,
                  resp[0] == txIDHi, resp[1] == txIDLo,
                  (resp[2] & 0x80) != 0,
                  (resp[3] & 0x0F) == 0 else {
                continue
            }

            let qdCount = (Int(resp[4]) << 8) | Int(resp[5])
            let anCount = (Int(resp[6]) << 8) | Int(resp[7])
            guard anCount > 0 else { continue }

            var offset = 12
            var validParse = true
            for _ in 0..<qdCount {
                guard let nextOff = skipDNSName(resp, limit: n, from: offset), nextOff + 4 <= n else {
                    validParse = false
                    break
                }
                offset = nextOff + 4
            }
            guard validParse else { continue }

            for _ in 0..<anCount {
                guard let nameEnd = skipDNSName(resp, limit: n, from: offset), nameEnd + 10 <= n else {
                    break
                }
                let rtype = (Int(resp[nameEnd]) << 8) | Int(resp[nameEnd + 1])
                let rdlen = (Int(resp[nameEnd + 8]) << 8) | Int(resp[nameEnd + 9])
                let rdataStart = nameEnd + 10
                guard rdataStart + rdlen <= n else { break }

                if rtype == 1 && rdlen == 4 {
                    let ip = "\(resp[rdataStart]).\(resp[rdataStart + 1]).\(resp[rdataStart + 2]).\(resp[rdataStart + 3])"
                    if !ip.hasPrefix("198.18.") && !ip.hasPrefix("198.19.") && !ip.hasPrefix("127.") && !ip.hasPrefix("0.") {
                        return ip
                    }
                }
                offset = rdataStart + rdlen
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

    private nonisolated static func fetchProxyOrTunnelExitIPs(
        hintPorts: [Int],
        hasUTun: Bool
    ) async -> (v4: String, v6: String, modeLabel: String?, usedPort: Int?) {
        let port = detectActiveLocalProxyPort(hintPorts: hintPorts)

        if let port {
            let proxyArg = "http://127.0.0.1:\(port)"
            var v4 = ""
            for u in ["https://api.ip.sb/ip", "https://api.ipify.org", "https://checkip.amazonaws.com", "https://4.ipw.cn"] {
                if let hit = runCurlForPlainIP(args: ["-s", "-x", proxyArg, "--max-time", "4", "-4", u], expectIPv6: false) {
                    v4 = hit
                    break
                }
            }
            var v6 = ""
            for u in ["https://api.ip.sb/ip", "https://api6.ipify.org", "https://6.ipw.cn"] {
                if let hit = runCurlForPlainIP(args: ["-s", "-x", proxyArg, "--max-time", "3", "-6", u], expectIPv6: true) {
                    v6 = hit
                    break
                }
            }
            if !v4.isEmpty {
                return (v4, v6, ":\(port)", port)
            }
        }

        // 若运行在纯 TUN 模式（utun1024 接管默认路由但未暴露已知 HTTP 端口）
        if hasUTun {
            var v4 = ""
            for u in ["https://api.ip.sb/ip", "https://api.ipify.org", "https://checkip.amazonaws.com"] {
                if let hit = runCurlForPlainIP(args: ["-s", "--max-time", "4", "-4", u], expectIPv6: false) {
                    v4 = hit
                    break
                }
            }
            var v6 = ""
            for u in ["https://api.ip.sb/ip", "https://api6.ipify.org"] {
                if let hit = runCurlForPlainIP(args: ["-s", "--max-time", "3", "-6", u], expectIPv6: true) {
                    v6 = hit
                    break
                }
            }
            if !v4.isEmpty {
                return (v4, v6, "TUN", nil)
            }
        }

        return ("未开启代理", "", nil, nil)
    }

    private nonisolated static func runCurlForPlainIP(
        args: [String],
        expectIPv6: Bool,
        allowExtractFromText: Bool = false
    ) -> String? {
        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: args,
            timeout: 5.0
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

    // MARK: - GeoIP Country Flag Emoji + Region/ISP Resolver (Cached Per Unique IP)

    private nonisolated static func resolveGeoIPBadge(
        for ip: String,
        interfaceBSD: String? = nil,
        proxyPort: Int? = nil
    ) async -> GeoIPBadge? {
        guard isValidIPLiteral(ip) else { return nil }
        let lower = ip.lowercased()

        // 1. 国内三大运营商公网 IPv6 前缀零延迟离线直判
        if lower.hasPrefix("240e:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "电信") }
        if lower.hasPrefix("2408:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "联通") }
        if lower.hasPrefix("2409:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "移动") }
        if lower.hasPrefix("240a:") { return GeoIPBadge(flag: "🇨🇳", shortLabel: "广电") }

        if let cached = await GeoIPMemoryCache.shared.get(lower) {
            return cached
        }

        // 2. 在线轻量 GeoIP 解析：目标 IP 已包含在 URL 路径中，先尝试代理/默认路由快速查询，若需要再绑定物理网卡通过原生 UDP DNS 解析 ip-api.com
        let encodedIP = lower.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? lower
        let ipApiURL = "http://ip-api.com/json/\(encodedIP)?fields=status,countryCode,country,regionName,isp,org&lang=zh-CN"

        var primaryArgs: [String] = ["-s", "--max-time", "3.5"]
        if let p = proxyPort {
            primaryArgs += ["-x", "http://127.0.0.1:\(p)"]
        }

        if let badge = queryIPApiCom(baseArgs: primaryArgs, url: ipApiURL)
            ?? queryIPSbGeo(baseArgs: primaryArgs, ip: encodedIP) {
            await GeoIPMemoryCache.shared.set(lower, badge: badge)
            return badge
        }

        if let bsd = interfaceBSD, !bsd.isEmpty,
           let apiA = resolveIPv4ViaBoundUDPDNS(domain: "ip-api.com", interfaceBSD: bsd),
           let badge = queryIPApiCom(
               baseArgs: ["-s", "--interface", bsd, "--noproxy", "*", "--resolve", "ip-api.com:80:\(apiA)", "--max-time", "3.5"],
               url: ipApiURL
           ) {
            await GeoIPMemoryCache.shared.set(lower, badge: badge)
            return badge
        }
        return nil
    }

    private nonisolated static func queryIPApiCom(baseArgs: [String], url: String) -> GeoIPBadge? {
        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: baseArgs + [url],
            timeout: 4.2
        ), !out.timedOut, out.status == 0,
        let dict = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any],
        (dict["status"] as? String) == "success" else {
            return nil
        }

        let code = ((dict["countryCode"] as? String) ?? "").uppercased()
        let country = (dict["country"] as? String) ?? ""
        let region = (dict["regionName"] as? String) ?? ""
        let isp = ((dict["isp"] as? String) ?? "") + " " + ((dict["org"] as? String) ?? "")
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

import AppKit
import CoreLocation
import CoreWLAN
import Darwin
import Foundation
import Network
import Security

// MARK: - 1. Visual MTR / Traceroute Models

struct MTRHopRow: Identifiable, Equatable, Sendable {
    var id: Int { hopNumber }
    let hopNumber: Int
    var ipAddress: String           // "*" 表示该跳不响应 ICMP 超时
    var hostname: String
    var stageHint: String           // 如 "本机网关" / "城域接入" / "骨干节点" / "目标主机"
    var sentCount: Int
    var receivedCount: Int
    var minMs: Double?
    var avgMs: Double?
    var maxMs: Double?
    var jitterMs: Double?

    var lossPercent: Double {
        guard sentCount > 0 else { return 0 }
        return Double(max(0, sentCount - receivedCount)) / Double(sentCount) * 100.0
    }
}

// MARK: - 2. DNS Multi-Resolver Diff Models

enum DNSQueryRecordType: String, CaseIterable, Identifiable, Sendable {
    case A = "A"
    case AAAA = "AAAA"
    case CNAME = "CNAME"
    case MX = "MX"
    case TXT = "TXT"
    case NS = "NS"

    var id: String { rawValue }

    var qtypeCode: UInt16 {
        switch self {
        case .A: return 1
        case .NS: return 2
        case .CNAME: return 5
        case .MX: return 15
        case .TXT: return 16
        case .AAAA: return 28
        }
    }
}

struct DNSResolverComparisonItem: Identifiable, Equatable, Sendable {
    var id: String { resolverIP }
    let resolverName: String
    let resolverIP: String
    let latencyMs: Double?
    let rcodeText: String
    let records: [String]
    let noteTag: String?            // 如 "Fake-IP 代理接管" / "无记录" / "超时"
}

// MARK: - 3. HTTP Waterfall & SSL Certificate Models

struct HTTPTimingResult: Equatable, Sendable {
    let finalURL: String
    let statusCode: Int
    let protocolName: String        // 如 "h2" / "http/1.1"
    let remoteAddress: String
    let dnsMs: Double
    let tcpMs: Double
    let tlsMs: Double
    let requestSendMs: Double
    let ttfbMs: Double
    let transferMs: Double
    let totalMs: Double
    let responseBytes: Int
    let certSummary: String
    let certIssuer: String
    let certValidUntil: String
    let certDaysRemaining: Int?
    let tlsVersion: String
    let errorMessage: String?
}

// MARK: - 4. TCP Port Scanner & Local Port Forward Models

struct PortProbeItem: Identifiable, Equatable, Sendable {
    var id: Int { port }
    let port: Int
    let serviceName: String
    let isOpen: Bool
    let connectMs: Double?
}

struct LocalPortForwardRule: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var isEnabled: Bool
    var listenPort: Int
    var targetHost: String
    var targetPort: Int
    var exposeToLAN: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, title, isEnabled, listenPort, targetHost, targetPort, exposeToLAN
    }

    init(
        id: String,
        title: String,
        isEnabled: Bool,
        listenPort: Int,
        targetHost: String,
        targetPort: Int,
        exposeToLAN: Bool = false
    ) {
        self.id = id
        self.title = title
        self.isEnabled = isEnabled
        self.listenPort = listenPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.exposeToLAN = exposeToLAN
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        listenPort = try c.decode(Int.self, forKey: .listenPort)
        targetHost = try c.decode(String.self, forKey: .targetHost)
        targetPort = try c.decode(Int.self, forKey: .targetPort)
        exposeToLAN = try c.decodeIfPresent(Bool.self, forKey: .exposeToLAN) ?? false
    }
}

// MARK: - 5. Route Lookup & System Routing Table Models

struct RouteDecisionResult: Equatable, Sendable {
    let queryInput: String
    let resolvedIP: String
    let destination: String
    let gateway: String
    let interfaceName: String
    let flags: String
    let verdictHeadline: String     // 如 "经本地 TUN 虚拟网卡 (utun4) 代理分流" / "经物理网卡 Wi‑Fi (en0) 宽带直连"
    let isTunnel: Bool
}

struct SystemRouteEntry: Identifiable, Equatable, Sendable {
    let id: String
    let family: String              // "IPv4" / "IPv6"
    let destination: String
    let gateway: String
    let flags: String
    let interfaceName: String
}

// MARK: - 6. Wi-Fi Channel Congestion Models

struct ScannedWiFiNetwork: Identifiable, Equatable, Sendable {
    let id: String
    let ssid: String
    let bsdOrBSSID: String
    let vendorLabel: String
    let securityLabel: String
    let bandLabel: String           // "2.4 GHz" / "5 GHz" / "6 GHz"
    let channelNumber: Int
    let widthLabel: String          // "20 MHz" / "40 MHz" / "80 MHz" / "160 MHz"
    let rssi: Int
    let noise: Int
    let snr: Int
    let isCurrentConnected: Bool

    var signalBars: Int {
        if rssi >= -58 { return 4 }
        if rssi >= -68 { return 3 }
        if rssi >= -78 { return 2 }
        return 1
    }
}

struct WiFiChannelCongestionBar: Identifiable, Equatable, Sendable {
    var id: String { "\(band)|\(channel)" }
    let band: String
    let channel: Int
    let apCount: Int
    let strongestRSSI: Int
    let congestionScore: Double     // 0...100
    let isRecommended: Bool
}

// MARK: - 7. Saved LAN Favorites & Wake-on-LAN Models

struct SavedLANDevice: Identifiable, Codable, Equatable, Sendable {
    var id: String                  // normalized MAC
    var customName: String
    var macAddress: String
    var lastIP: String
    var note: String
}

private struct PersistedToolboxStore: Codable {
    var portForwardRules: [LocalPortForwardRule] = []
    var savedLANDevices: [SavedLANDevice] = []
}

// MARK: - Main Network Toolbox Service

@MainActor
final class NetworkToolboxService: ObservableObject {
    // 1. MTR
    @Published var mtrHops: [MTRHopRow] = []
    @Published var isRunningMTR: Bool = false
    @Published var mtrStatusText: String = ""
    @Published var mtrBypassProxy: Bool = true

    // 2. DNS Diff
    @Published var dnsDiffResults: [DNSResolverComparisonItem] = []
    @Published var dnsDiffVerdict: String = ""
    @Published var isQueryingDNS: Bool = false

    // 3. HTTP Waterfall & SSL
    @Published var httpResult: HTTPTimingResult? = nil
    @Published var isProbingHTTP: Bool = false

    // 4. Port Probe & Forwarding
    @Published var portProbeResults: [PortProbeItem] = []
    @Published var isProbingPorts: Bool = false
    @Published var portScanBypassProxy: Bool = true
    @Published var portScanResolvedSummary: String = ""
    @Published var portForwardRules: [LocalPortForwardRule] = []

    // 5. Route Lookup & Routing Table
    @Published var routeDecision: RouteDecisionResult? = nil
    @Published var routingTable: [SystemRouteEntry] = []
    @Published var isLoadingRoutes: Bool = false

    // 6. Wi-Fi Scan & Channel Congestion
    @Published var scannedWiFiList: [ScannedWiFiNetwork] = []
    @Published var channelBars24G: [WiFiChannelCongestionBar] = []
    @Published var channelBars5G: [WiFiChannelCongestionBar] = []
    @Published var wifiRecommendation: String = ""
    @Published var wifiSSIDRedactedHint: Bool = false
    @Published var isScanningWiFi: Bool = false
    @Published var wifiLocationAuthorized: Bool = false
    @Published var wifiLocationNotDetermined: Bool = true
    private let wifiAuthCoordinator = WiFiLocationAuthCoordinator()

    // 7. LAN Devices + WoL + Service Probe
    @Published var discoveredLANDevices: [LANDeviceItem] = []
    @Published var savedLANDevices: [SavedLANDevice] = []
    @Published var lanOpenPortsByIP: [String: [Int]] = [:]
    @Published var isScanningLAN: Bool = false

    @Published var toastBanner: (message: String, isError: Bool)? = nil
    @Published var activeUserSpacePorts: Set<Int> = []

    private let workerQueue = DispatchQueue(label: "com.local.netmeter.toolbox", qos: .userInitiated)
    private var mtrTask: Task<Void, Never>? = nil
    private var httpProbeTask: Task<Void, Never>? = nil
    private var toastTask: Task<Void, Never>? = nil
    private var operationGeneration: UInt64 = 0
    private let userSpaceRelayManager = UserSpaceTCPRelayManager()
    private var userSpaceForwardingSessionArmed: Bool = false
    private var didInstallPrivilegedPFRules: Bool = false
    private var didMutateIPForwardingFromZero: Bool = false

    private static var storeURL: URL {
        Database.supportDir.appendingPathComponent("network_toolbox_store.json")
    }

    init() {
        loadStore()
        // 安全与升级兼容（R2-P1-03）：启动时仅读取已保存的转发配置，严禁未经用户当前会话显式点击「应用转发规则」就静默绑定 0.0.0.0 或本机端口
        syncLocationAuthFlags(wifiAuthCoordinator.currentStatus)
        wifiAuthCoordinator.onAuthorizationChanged = { [weak self] newStatus in
            guard let self else { return }
            let wasAuthed = self.wifiLocationAuthorized
            self.syncLocationAuthFlags(newStatus)
            if self.wifiLocationAuthorized && !wasAuthed {
                LocationDetector.clearRedactedSSIDCache()
                self.showToast("已获定位授权，正在刷新真实 Wi‑Fi 名称…")
                self.scanWiFiChannels()
            }
        }
    }

    /// 应用退出或统一回收时停止全部活跃探测任务与本机用户态端口转发监听器
    func stopAllActiveOperations() {
        operationGeneration &+= 1
        mtrTask?.cancel()
        mtrTask = nil
        isRunningMTR = false

        httpProbeTask?.cancel()
        httpProbeTask = nil
        isProbingHTTP = false

        toastTask?.cancel()
        toastTask = nil

        isQueryingDNS = false
        isProbingPorts = false
        isLoadingRoutes = false
        isScanningWiFi = false
        isScanningLAN = false

        userSpaceForwardingSessionArmed = false
        activeUserSpacePorts.removeAll()
        userSpaceRelayManager.stopAll()
    }

    private func syncLocationAuthFlags(_ status: CLAuthorizationStatus) {
        wifiLocationAuthorized = (status == .authorizedAlways || status == .authorized)
        wifiLocationNotDetermined = (status == .notDetermined)
    }

    func requestWiFiSSIDAuthorization(autoPromptOnly: Bool = false) {
        let status = wifiAuthCoordinator.currentStatus
        syncLocationAuthFlags(status)
        if status == .notDetermined {
            wifiAuthCoordinator.requestPermissionPrompt()
        } else if !autoPromptOnly && !wifiLocationAuthorized {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func showToast(_ message: String, isError: Bool = false) {
        toastBanner = (message, isError)
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_400_000_000)
            guard !Task.isCancelled else { return }
            self?.toastBanner = nil
        }
    }

    private func loadStore() {
        guard let data = try? Data(contentsOf: Self.storeURL),
              let decoded = try? JSONDecoder().decode(PersistedToolboxStore.self, from: data) else {
            return
        }
        portForwardRules = decoded.portForwardRules
        savedLANDevices = decoded.savedLANDevices
    }

    private func saveStore() {
        let store = PersistedToolboxStore(
            portForwardRules: portForwardRules,
            savedLANDevices: savedLANDevices
        )
        let url = Self.storeURL
        workerQueue.async {
            if let data = try? JSONEncoder().encode(store) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - 1. Visual MTR / Traceroute Implementation

    func startVisualMTR(target: String, diagnostics: NetworkDiagnosticsService) {
        let host = Self.sanitizeHostInput(target)
        guard !host.isEmpty else {
            showToast("请输入有效的目标域名或 IP 地址", isError: true)
            return
        }
        mtrTask?.cancel()
        isRunningMTR = true
        mtrHops = []
        let primaryBSD = diagnostics.detail(for: diagnostics.primaryInterfaceKind).bsdName
        let physBSD = primaryBSD.isEmpty ? (NetworkInfoReader.primaryPhysicalInterface() ?? "en0") : primaryBSD
        let useBypass = mtrBypassProxy && host != "127.0.0.1" && host.lowercased() != "localhost"
        mtrStatusText = useBypass
            ? "正在通过物理网卡 \(physBSD) 解析并探测前往 \(host) 的真实路由跳点…"
            : "正在探测前往 \(host) 的路由跳点…"

        mtrTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let bindBSD = useBypass ? physBSD : ""
            let (resolvedIP, initialHops) = await Task.detached(priority: .userInitiated) { () -> (String, [MTRHopRow]) in
                let realTarget = Self.resolveRealTargetIPv4(host: host, physBSD: physBSD, bypassProxy: useBypass) ?? host
                let hops = Self.discoverTracerouteHopsSync(host: realTarget, bindInterfaceBSD: bindBSD)
                return (realTarget, hops)
            }.value

            guard !Task.isCancelled else { return }
            let validHopIPs = initialHops.map(\.ipAddress).filter { $0 != "*" }
            if initialHops.isEmpty || validHopIPs.isEmpty {
                self.mtrHops = []
                self.isRunningMTR = false
                self.mtrStatusText = useBypass
                    ? "未能获取前往 \(host) (\(resolvedIP)) 的逐跳路由响应（上游网关或运营商屏蔽了 ICMP 超时回显）。"
                    : "当前代理虚拟网卡不返回逐跳路由节点，请开启右上角「绕过代理直连追踪」探测真实物理骨干路径。"
                return
            }

            self.mtrHops = initialHops
            diagnostics.prefetchGeoBadges(for: validHopIPs)

            // 连续执行 4 轮并发逐跳直接 ICMP Ping 采样（绑定同一物理网卡避免被 TUN 劫持）
            var samplesByHop: [Int: [Double?]] = [:]
            for h in initialHops {
                samplesByHop[h.hopNumber] = []
            }

            for round in 1...4 {
                guard !Task.isCancelled else { break }
                self.mtrStatusText = "目标 \(resolvedIP) · 正在采样各跳延迟与丢包率（第 \(round)/4 轮）…"
                let currentHops = self.mtrHops
                let roundResults = await Task.detached(priority: .userInitiated) {
                    Self.pingAllHopsOnceSync(hops: currentHops, bindInterfaceBSD: bindBSD)
                }.value
                guard !Task.isCancelled else { break }

                var updated = self.mtrHops
                for i in updated.indices {
                    let hopNo = updated[i].hopNumber
                    guard updated[i].ipAddress != "*" else { continue }
                    let rtt = roundResults[hopNo] ?? nil
                    samplesByHop[hopNo, default: []].append(rtt)

                    let all = samplesByHop[hopNo] ?? []
                    let valid = all.compactMap { $0 }
                    updated[i].sentCount = all.count
                    updated[i].receivedCount = valid.count
                    if !valid.isEmpty {
                        updated[i].minMs = valid.min()
                        updated[i].maxMs = valid.max()
                        updated[i].avgMs = valid.reduce(0, +) / Double(valid.count)
                        if valid.count >= 2 {
                            var diffSum = 0.0
                            for k in 1..<valid.count {
                                diffSum += abs(valid[k] - valid[k - 1])
                            }
                            updated[i].jitterMs = diffSum / Double(valid.count - 1)
                        }
                    }
                    if updated[i].hostname.isEmpty,
                       let rdns = ReverseDNSResolver.shared.cachedHostname(for: updated[i].ipAddress, enabled: true) {
                        updated[i].hostname = rdns
                    }
                }
                self.mtrHops = updated
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            if !Task.isCancelled {
                self.isRunningMTR = false
                let respondedCount = self.mtrHops.filter { $0.ipAddress != "*" }.count
                self.mtrStatusText = "已完成 \(self.mtrHops.count) 跳路由质量追踪（共识别 \(respondedCount) 个响应节点 · 目标 \(resolvedIP)）"
            }
        }
    }

    func stopVisualMTR() {
        mtrTask?.cancel()
        mtrTask = nil
        isRunningMTR = false
        mtrStatusText = "已停止追踪"
    }

    private nonisolated static func discoverTracerouteHopsSync(host: String, bindInterfaceBSD: String = "") -> [MTRHopRow] {
        let udpRows = runSingleTracerouteAttempt(host: host, bindInterfaceBSD: bindInterfaceBSD, useICMP: false)
        let udpValidCount = udpRows.filter { $0.ipAddress != "*" }.count
        if udpValidCount >= 2 {
            return udpRows
        }
        // 当高端口 UDP 探测被防火墙静默过滤仅剩首跳或全 * 时，自动切换 ICMP Echo 探测重试
        let icmpRows = runSingleTracerouteAttempt(host: host, bindInterfaceBSD: bindInterfaceBSD, useICMP: true)
        let icmpValidCount = icmpRows.filter { $0.ipAddress != "*" }.count
        return icmpValidCount > udpValidCount ? icmpRows : udpRows
    }

    private nonisolated static func runSingleTracerouteAttempt(
        host: String,
        bindInterfaceBSD: String,
        useICMP: Bool
    ) -> [MTRHopRow] {
        var args = ["-n"]
        if useICMP {
            args += ["-P", "icmp"]
        }
        if !bindInterfaceBSD.isEmpty && bindInterfaceBSD != "—" {
            args += ["-i", bindInterfaceBSD]
        }
        args += ["-q", "1", "-w", "1", "-m", "22", host]

        guard let out = SafeProcessRunner.run(
            executable: "/usr/sbin/traceroute",
            arguments: args,
            timeout: 20.0
        ) else {
            return []
        }
        let text = String(decoding: out.stdout, as: UTF8.self)

        var rows: [MTRHopRow] = []
        let lines = text.split(whereSeparator: \.isNewline)
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("traceroute to") { continue }
            let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let first = tokens.first, let hopNo = Int(first), tokens.count >= 2 else { continue }

            let ipTok = tokens[1]
            if ipTok == "*" {
                rows.append(MTRHopRow(
                    hopNumber: hopNo,
                    ipAddress: "*",
                    hostname: "",
                    stageHint: "节点隐藏 (ICMP 静默)",
                    sentCount: 1,
                    receivedCount: 0,
                    minMs: nil,
                    avgMs: nil,
                    maxMs: nil,
                    jitterMs: nil
                ))
            } else {
                var rttMs: Double? = nil
                if let msIdx = tokens.firstIndex(of: "ms"), msIdx > 1, let v = Double(tokens[msIdx - 1]) {
                    rttMs = v
                }
                let stage = classifyHopStage(hopNo: hopNo, ip: ipTok)
                rows.append(MTRHopRow(
                    hopNumber: hopNo,
                    ipAddress: ipTok,
                    hostname: "",
                    stageHint: stage,
                    sentCount: 1,
                    receivedCount: rttMs != nil ? 1 : 0,
                    minMs: rttMs,
                    avgMs: rttMs,
                    maxMs: rttMs,
                    jitterMs: nil
                ))
            }
        }
        // 若所有跳均为 * 无任何真实路由器响应，返回空数组交由上层给出明确引导，杜绝展示两条无意义的 *
        guard rows.contains(where: { $0.ipAddress != "*" }) else {
            return []
        }
        while rows.count > 1, rows.last?.ipAddress == "*" {
            rows.removeLast()
        }
        if let lastIdx = rows.indices.last, rows[lastIdx].ipAddress != "*" {
            rows[lastIdx].stageHint = "目标可达最远节点"
        }
        return rows
    }

    private nonisolated static func classifyHopStage(hopNo: Int, ip: String) -> String {
        let isV6 = ip.contains(":")
        if hopNo == 1 && (LANClassifier.isPrivateV4(ip) || LANClassifier.isFakeIP(ip, isV6: isV6)) {
            return LANClassifier.isFakeIP(ip, isV6: isV6) ? "本地 TUN 虚拟网关" : "本机路由器网关"
        }
        if LANClassifier.isOverlayOrCGNAT(ip, isV6: isV6) || LANClassifier.isPrivateV4(ip) {
            return "运营商内网 / CGNAT"
        }
        if hopNo <= 4 {
            return "城域网接入层"
        }
        return "骨干传输节点"
    }

    private nonisolated static func pingAllHopsOnceSync(hops: [MTRHopRow], bindInterfaceBSD: String = "") -> [Int: Double?] {
        let group = DispatchGroup()
        let lock = NSLock()
        var out: [Int: Double?] = [:]

        for h in hops where h.ipAddress != "*" {
            group.enter()
            let ip = h.ipAddress
            let hopNo = h.hopNumber
            DispatchQueue.global(qos: .userInitiated).async {
                var rtt: Double? = nil
                var pingArgs = ["-n"]
                if !bindInterfaceBSD.isEmpty && bindInterfaceBSD != "—" {
                    pingArgs += ["-b", bindInterfaceBSD]
                }
                pingArgs += ["-c", "1", "-W", "850", ip]
                if let res = SafeProcessRunner.run(
                    executable: "/sbin/ping",
                    arguments: pingArgs,
                    timeout: 1.5
                ), !res.timedOut, res.status == 0,
                   let timeRange = String(decoding: res.stdout, as: UTF8.self).range(of: "time=") {
                    let str = String(decoding: res.stdout, as: UTF8.self)
                    let after = str[timeRange.upperBound...]
                    let numStr = after.prefix { $0.isNumber || $0 == "." }
                    rtt = Double(numStr)
                }
                lock.lock()
                out[hopNo] = rtt
                lock.unlock()
                group.leave()
            }
        }
        group.wait()
        return out
    }

    // MARK: - 2. Pure-Swift Multi-Resolver DNS Lookup & Anti-Pollution Diff

    func runDNSComparison(domain: String, recordType: DNSQueryRecordType) {
        let clean = Self.sanitizeHostInput(domain)
        guard !clean.isEmpty else {
            showToast("请输入要查询的域名", isError: true)
            return
        }
        let gen = operationGeneration
        isQueryingDNS = true
        dnsDiffResults = []
        dnsDiffVerdict = ""

        workerQueue.async { [weak self] in
            var resolvers: [(name: String, ip: String)] = [
                ("阿里 DNS", "223.5.5.5"),
                ("腾讯 DNSPod", "119.29.29.29"),
                ("Cloudflare", "1.1.1.1"),
                ("Google DNS", "8.8.8.8"),
            ]
            let sysDNS = Self.currentPrimarySystemDNS()
            if !sysDNS.isEmpty && !resolvers.contains(where: { $0.ip == sysDNS }) {
                resolvers.insert(("当前系统默认", sysDNS), at: 0)
            }

            let group = DispatchGroup()
            let lock = NSLock()
            var items: [DNSResolverComparisonItem] = []

            for r in resolvers {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let ans = Self.queryUDPDNSRecords(
                        serverIP: r.ip,
                        domain: clean,
                        qtype: recordType.qtypeCode,
                        timeoutMs: 1400
                    )
                    var note: String? = nil
                    if ans.latencyMs == nil {
                        note = "请求超时"
                    } else if ans.records.contains(where: { LANClassifier.isFakeIP($0, isV6: $0.contains(":")) }) {
                        note = "本地 TUN Fake-IP 接管"
                    } else if ans.records.contains(where: { $0 == "0.0.0.0" || $0 == "127.0.0.1" || $0 == "::" }) {
                        note = "疑似屏蔽或本地回环劫持"
                    }

                    let item = DNSResolverComparisonItem(
                        resolverName: r.name,
                        resolverIP: r.ip,
                        latencyMs: ans.latencyMs,
                        rcodeText: ans.rcodeText,
                        records: ans.records,
                        noteTag: note
                    )
                    lock.lock()
                    items.append(item)
                    lock.unlock()
                    group.leave()
                }
            }
            group.wait()

            let orderMap = Dictionary(uniqueKeysWithValues: resolvers.enumerated().map { ($0.element.ip, $0.offset) })
            items.sort { (orderMap[$0.resolverIP] ?? 99) < (orderMap[$1.resolverIP] ?? 99) }

            let verdict = Self.evaluateDNSVerdict(items: items, recordType: recordType)
            DispatchQueue.main.async {
                guard let self, self.operationGeneration == gen else { return }
                self.dnsDiffResults = items
                self.dnsDiffVerdict = verdict
                self.isQueryingDNS = false
            }
        }
    }

    private nonisolated static func evaluateDNSVerdict(items: [DNSResolverComparisonItem], recordType: DNSQueryRecordType) -> String {
        let responded = items.filter { $0.latencyMs != nil }
        guard !responded.isEmpty else {
            return "所有上游 DNS 均未返回结果（可能当前网络拦截了 UDP 53 端口直连查询）。"
        }
        if items.contains(where: { $0.noteTag?.contains("Fake-IP") == true }) {
            return "检测到当前系统默认 DNS 返回 198.18.x.x，说明流量正由 Clash / Surge / sing-box 的 TUN 虚拟网卡通过 Fake-IP 模式正常接管。"
        }
        if items.contains(where: { $0.noteTag?.contains("劫持") == true }) {
            return "部分 DNS 返回了 127.0.0.1 / 0.0.0.0 空地址，存在广告拦截规则或域名污染，建议切换至纯净加密 DNS 或代理分流。"
        }
        let allAnswers = responded.flatMap(\.records)
        if allAnswers.isEmpty {
            return "各组 DNS 正常响应，但该域名当前无 \(recordType.rawValue) 类型记录。"
        }
        return "已完成 \(responded.count) 路公共与系统 DNS 同屏比对（国际/国内 CDN 节点因智能就近调度返回不同边缘 IP 属正常现象）。"
    }

    // MARK: - 3. HTTP/HTTPS Handshake Waterfall & SSL Certificate Inspector

    func runHTTPInspection(rawURL: String) {
        var trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("请输入要检测的网址或域名", isError: true)
            return
        }
        if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        guard let url = URL(string: trimmed) else {
            showToast("URL 格式无效", isError: true)
            return
        }

        httpProbeTask?.cancel()
        let gen = operationGeneration
        isProbingHTTP = true
        httpResult = nil

        httpProbeTask = Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .userInitiated) { () -> HTTPTimingResult in
                let collector = HTTPProbeMetricsDelegate()
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 10
                config.timeoutIntervalForResource = 12
                config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                let session = URLSession(configuration: config, delegate: collector, delegateQueue: nil)
                defer { session.finishTasksAndInvalidate() }

            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("NetMeter/3.0 NetworkInspector", forHTTPHeaderField: "User-Agent")

            let wallStart = Date()
            var dataLen = 0
            var statusCode = 0
            var finalURLStr = url.absoluteString
            var errText: String? = nil

            do {
                let (data, resp) = try await session.data(for: req)
                dataLen = data.count
                if let http = resp as? HTTPURLResponse {
                    statusCode = http.statusCode
                    finalURLStr = http.url?.absoluteString ?? finalURLStr
                }
            } catch {
                errText = error.localizedDescription
            }
            let wallTotalMs = Date().timeIntervalSince(wallStart) * 1000.0

            // HTTPS 证书到期日与颁发机构由 HTTPProbeMetricsDelegate 原生从 TLS 握手 SecCertificate 提取，零 openssl 外部管道开销
            let certValidUntil = collector.certValidUntil.isEmpty ? (collector.certSummary.isEmpty ? "—" : "有效期内") : collector.certValidUntil
            let certDaysLeft = collector.certDaysRemaining
            let certIssuer = collector.certIssuer

            let m = collector.capturedMetrics?.transactionMetrics.last
            func spanMs(_ a: Date?, _ b: Date?) -> Double {
                guard let a, let b else { return 0 }
                return max(0, b.timeIntervalSince(a) * 1000.0)
            }

            let dnsMs = spanMs(m?.domainLookupStartDate, m?.domainLookupEndDate)
            let tcpEnd = m?.secureConnectionStartDate ?? m?.connectEndDate
            let tcpMs = spanMs(m?.connectStartDate, tcpEnd)
            let tlsMs = spanMs(m?.secureConnectionStartDate, m?.secureConnectionEndDate)
            let sendMs = spanMs(m?.requestStartDate, m?.requestEndDate)
            let ttfbMs = spanMs(m?.requestEndDate ?? m?.requestStartDate, m?.responseStartDate)
            let transferMs = spanMs(m?.responseStartDate, m?.responseEndDate)
            let sumStages = dnsMs + tcpMs + tlsMs + sendMs + ttfbMs + transferMs
            let totalMs = sumStages > 0.1 ? sumStages : wallTotalMs

            let tlsVer: String = {
                guard let ver = m?.negotiatedTLSProtocolVersion else { return url.scheme == "https" ? "TLS" : "明文 HTTP" }
                switch ver {
                case .TLSv13: return "TLS 1.3"
                case .TLSv12: return "TLS 1.2"
                case .TLSv11: return "TLS 1.1"
                case .TLSv10: return "TLS 1.0"
                default: return "TLS"
                }
            }()

                return HTTPTimingResult(
                    finalURL: finalURLStr,
                    statusCode: statusCode,
                    protocolName: m?.networkProtocolName ?? "http",
                    remoteAddress: m?.remoteAddress ?? "—",
                    dnsMs: dnsMs,
                    tcpMs: tcpMs,
                    tlsMs: tlsMs,
                    requestSendMs: sendMs,
                    ttfbMs: ttfbMs,
                    transferMs: transferMs,
                    totalMs: totalMs,
                    responseBytes: dataLen,
                    certSummary: collector.certSummary.isEmpty ? (url.host ?? "—") : collector.certSummary,
                    certIssuer: certIssuer.isEmpty ? "—" : certIssuer,
                    certValidUntil: certValidUntil,
                    certDaysRemaining: certDaysLeft,
                    tlsVersion: tlsVer,
                    errorMessage: errText
                )
            }.value

            guard let self, !Task.isCancelled, self.operationGeneration == gen else { return }
            self.httpResult = res
            self.isProbingHTTP = false
        }
    }

    // MARK: - 4. TCP Port Scanner & Local Port Forwarding

    func runPortScan(host: String, portsInput: String, preferredPhysicalBSD: String = "") {
        let target = Self.sanitizeHostInput(host)
        let ports = Self.parsePortList(portsInput)
        guard !target.isEmpty, !ports.isEmpty else {
            showToast("请输入目标主机与有效端口（如 22, 80, 443, 8080）", isError: true)
            return
        }
        let gen = operationGeneration
        isProbingPorts = true
        portProbeResults = []
        portScanResolvedSummary = ""

        let physBSD = preferredPhysicalBSD.isEmpty ? (NetworkInfoReader.primaryPhysicalInterface() ?? "en0") : preferredPhysicalBSD
        let isLoopback = target == "127.0.0.1" || target.lowercased() == "localhost" || target == "::1"
        let useBypass = !isLoopback && portScanBypassProxy

        workerQueue.async { [weak self] in
            guard let resolvedIP = Self.resolveRealTargetIPv4(host: target, physBSD: physBSD, bypassProxy: useBypass) else {
                DispatchQueue.main.async {
                    guard let self, self.operationGeneration == gen else { return }
                    self.isProbingPorts = false
                    self.showToast("无法解析目标主机地址：\(target)", isError: true)
                }
                return
            }

            let bindBSD = useBypass ? physBSD : ""
            let timeoutMs: Int32 = isLoopback ? 550 : 1800

            let group = DispatchGroup()
            let lock = NSLock()
            var items: [PortProbeItem] = []

            for p in ports {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let rtt = Self.measureTCPConnectMs(
                        ipv4: resolvedIP,
                        port: p,
                        timeoutMs: timeoutMs,
                        bindInterfaceBSD: bindBSD
                    )
                    let item = PortProbeItem(
                        port: p,
                        serviceName: Self.commonPortServiceName(p),
                        isOpen: rtt != nil,
                        connectMs: rtt
                    )
                    lock.lock()
                    items.append(item)
                    lock.unlock()
                    group.leave()
                }
            }
            group.wait()
            items.sort { a, b in
                if a.isOpen != b.isOpen { return a.isOpen && !b.isOpen }
                return a.port < b.port
            }

            let openCount = items.filter(\.isOpen).count
            let routeNote = isLoopback
                ? "本机回环探测"
                : (useBypass ? "已绑定物理网卡 \(physBSD) 绕过代理直测" : "经系统当前路由探测")
            let summary = "目标 \(resolvedIP) · \(routeNote) · 开放 \(openCount)/\(items.count) 个端口"

            DispatchQueue.main.async {
                guard let self, self.operationGeneration == gen else { return }
                self.portProbeResults = items
                self.portScanResolvedSummary = summary
                self.isProbingPorts = false
            }
        }
    }

    func addPortForwardRule(title: String, listenPort: Int, targetHost: String, targetPort: Int, exposeToLAN: Bool = false) {
        guard listenPort > 0 && listenPort <= 65535 && targetPort > 0 && targetPort <= 65535 else {
            showToast("端口号需在 1 ~ 65535 之间", isError: true)
            return
        }
        if listenPort == targetPort && (targetHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || targetHost.trimmingCharacters(in: .whitespacesAndNewlines) == "127.0.0.1") {
            showToast("本机监听端口与本机目标端口不能相同（会导致自环连接）", isError: true)
            return
        }
        if portForwardRules.contains(where: { $0.listenPort == listenPort }) {
            showToast("监听端口 \(listenPort) 已存在规则，请先删除或修改原规则", isError: true)
            return
        }
        let cleanHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        var checkV4 = in_addr()
        guard inet_pton(AF_INET, cleanHost, &checkV4) == 1 else {
            showToast("转发目标地址必须为合法的 IPv4 地址（如 127.0.0.1）", isError: true)
            return
        }
        let cleanTitle = title
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
        let rule = LocalPortForwardRule(
            id: "pf_\(Int(Date().timeIntervalSince1970 * 1000))",
            title: cleanTitle.isEmpty ? "端口映射 \(listenPort) → \(targetPort)" : cleanTitle,
            isEnabled: true,
            listenPort: listenPort,
            targetHost: cleanHost,
            targetPort: targetPort,
            exposeToLAN: exposeToLAN
        )
        portForwardRules.append(rule)
        saveStore()
        if userSpaceForwardingSessionArmed {
            syncUserSpacePortForwarders(notifyErrors: true, announceReady: true)
        } else if listenPort >= 1024 {
            showToast("规则已保存，请点击「应用规则生效」启动监听（未点击前不会自动开放端口）")
        } else {
            showToast("特权端口 (\(listenPort) < 1024) 规则已保存，请点击「应用规则生效」授权启动")
        }
    }

    func togglePortForwardRule(id: String) {
        guard let idx = portForwardRules.firstIndex(where: { $0.id == id }) else { return }
        portForwardRules[idx].isEnabled.toggle()
        let rule = portForwardRules[idx]
        saveStore()
        if userSpaceForwardingSessionArmed {
            syncUserSpacePortForwarders(notifyErrors: rule.isEnabled, announceReady: rule.isEnabled)
            if !rule.isEnabled && rule.listenPort >= 1024 {
                showToast("已停止端口 :\(rule.listenPort) 转发监听")
            }
        } else {
            showToast(rule.isEnabled ? "规则已勾选启用，请点击「应用规则生效」激活监听" : "规则已设为禁用")
        }
    }

    func removePortForwardRule(id: String) {
        let removed = portForwardRules.first(where: { $0.id == id })
        portForwardRules.removeAll { $0.id == id }
        saveStore()
        if userSpaceForwardingSessionArmed {
            syncUserSpacePortForwarders(notifyErrors: false, announceReady: false)
        }
        if let r = removed {
            activeUserSpacePorts.remove(r.listenPort)
            showToast("已移除端口 :\(r.listenPort) 规则")
        }
    }

    private func syncUserSpacePortForwarders(notifyErrors: Bool, announceReady: Bool) {
        let userSpaceEnabled = userSpaceForwardingSessionArmed
            ? portForwardRules.filter { $0.isEnabled && $0.listenPort >= 1024 && $0.listenPort <= 65535 }
            : []
        userSpaceRelayManager.reconcile(
            rules: userSpaceEnabled,
            onListenerReady: { [weak self] readyPort, exposeToLAN in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeUserSpacePorts.insert(readyPort)
                    if announceReady {
                        let scope = exposeToLAN ? "0.0.0.0 (含局域网)" : "127.0.0.1 (仅本机)"
                        self.showToast("端口转发监听已就绪：\(scope):\(readyPort)")
                    }
                }
            },
            onListenerTerminated: { [weak self] stoppedPort in
                Task { @MainActor [weak self] in
                    self?.activeUserSpacePorts.remove(stoppedPort)
                }
            },
            onListenerError: { [weak self] failedPort, errDesc in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeUserSpacePorts.remove(failedPort)
                    if notifyErrors {
                        self.showToast("端口 :\(failedPort) 监听启动失败：\(errDesc)", isError: true)
                    }
                }
            }
        )
    }

    func applyPortForwardRulesToPF() {
        let enabled = portForwardRules.filter(\.isEnabled)
        for r in enabled {
            var checkV4 = in_addr()
            guard r.listenPort > 0 && r.listenPort <= 65535,
                  r.targetPort > 0 && r.targetPort <= 65535,
                  inet_pton(AF_INET, r.targetHost, &checkV4) == 1 else {
                showToast("存在格式非法的端口转发规则（\(r.targetHost)），已拒绝执行", isError: true)
                return
            }
        }

        // 1. 所有 >= 1024 的规则在用户显式点击应用后，通过进程内 NWListener + NWConnection 纯用户态转发（零 root 弹窗、零全局 ip.forwarding 修改）
        let userSpaceRules = enabled.filter { $0.listenPort >= 1024 }
        let privilegedRules = enabled.filter { $0.listenPort < 1024 }
        userSpaceForwardingSessionArmed = !userSpaceRules.isEmpty
        syncUserSpacePortForwarders(notifyErrors: true, announceReady: true)

        // 2. 若无 < 1024 的特权端口规则，且此前也未安装过 PF 内核锚点，无需触发任何管理员密码弹窗！
        if privilegedRules.isEmpty {
            if !didInstallPrivilegedPFRules {
                if userSpaceRules.isEmpty {
                    showToast("已停止全部本机端口转发监听")
                }
                return
            }

            let restoreZero = didMutateIPForwardingFromZero
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var clearCmd = "/sbin/pfctl -a com.apple/netmeter_pf -F all"
                if restoreZero {
                    clearCmd += " && /usr/sbin/sysctl -w net.inet.ip.forwarding=0 >/dev/null"
                }
                let res = PrivilegedShellExecutor.runElevatedShellScript(clearCmd)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if res.succeeded {
                        self.didInstallPrivilegedPFRules = false
                        self.didMutateIPForwardingFromZero = false
                        if userSpaceRules.isEmpty {
                            self.showToast("已清空特权 PF 规则并停止全部端口转发")
                        } else {
                            self.showToast("已清空特权 PF 规则，并保留 \(userSpaceRules.count) 条用户态转发运行")
                        }
                    } else if let e = res.errorMessage {
                        self.showToast(e, isError: true)
                    }
                }
            }
            return
        }

        // 3. 仅当用户显式启用了 < 1024 的特权监听端口时，才在并发后台队列通过 PF 锚点下发，且提前读取原 ip.forwarding 防覆盖 Docker/共享
        let previousMutatedZero = didMutateIPForwardingFromZero
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var lines: [String] = []
            var needsLANForwarding = false
            let activeLANBSD = NetworkInfoReader.primaryPhysicalInterface() ?? "en0"
            let safeLANBSD = activeLANBSD.filter { $0.isLetter || $0.isNumber || $0 == "_" }

            for r in privilegedRules {
                lines.append("rdr pass on lo0 inet proto tcp from 127.0.0.0/8 to 127.0.0.0/8 port \(r.listenPort) -> \(r.targetHost) port \(r.targetPort)")
                if r.exposeToLAN && !safeLANBSD.isEmpty {
                    needsLANForwarding = true
                    lines.append("rdr pass on \(safeLANBSD) inet proto tcp from any to any port \(r.listenPort) -> \(r.targetHost) port \(r.targetPort)")
                }
            }

            let preForwardingWasZero: Bool = {
                guard let out = SafeProcessRunner.run(executable: "/usr/sbin/sysctl", arguments: ["-n", "net.inet.ip.forwarding"], timeout: 1.5),
                      !out.timedOut,
                      let txt = String(data: out.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    return false
                }
                return txt == "0"
            }()

            let confText = lines.joined(separator: "\n") + "\n"
            let b64 = Data(confText.utf8).base64EncodedString()
            var scriptParts: [String] = [
                "printf '%s' '\(b64)' | /usr/bin/base64 -D | /sbin/pfctl -nf -",
                "(/sbin/pfctl -s info 2>/dev/null | /usr/bin/grep -q 'Status: Enabled' || /sbin/pfctl -E >/dev/null 2>&1 || true)",
                "printf '%s' '\(b64)' | /usr/bin/base64 -D | /sbin/pfctl -a com.apple/netmeter_pf -f -"
            ]
            let willMutateFromZero = needsLANForwarding && (preForwardingWasZero || previousMutatedZero)
            if needsLANForwarding && preForwardingWasZero {
                scriptParts.insert("/usr/sbin/sysctl -w net.inet.ip.forwarding=1 >/dev/null", at: 1)
            } else if !needsLANForwarding && previousMutatedZero {
                scriptParts.append("/usr/sbin/sysctl -w net.inet.ip.forwarding=0 >/dev/null")
            }

            let res = PrivilegedShellExecutor.runElevatedShellScript(scriptParts.joined(separator: " && "))
            DispatchQueue.main.async {
                guard let self else { return }
                if res.succeeded {
                    self.didInstallPrivilegedPFRules = true
                    self.didMutateIPForwardingFromZero = willMutateFromZero
                    let totalCount = userSpaceRules.count + privilegedRules.count
                    self.showToast("已激活 \(totalCount) 条端口转发规则（含 \(privilegedRules.count) 条特权端口 PF 规则）")
                } else if let e = res.errorMessage {
                    self.showToast(e, isError: true)
                }
            }
        }
    }

    // MARK: - 5. Route Lookup (`route get`) & System Routing Table

    func lookupRouteDecision(target: String) {
        let clean = Self.sanitizeHostInput(target)
        guard !clean.isEmpty else {
            showToast("请输入目标域名或 IP", isError: true)
            return
        }
        workerQueue.async { [weak self] in
            let resolvedIP = Self.resolveIPv4String(host: clean) ?? clean
            let out = SafeProcessRunner.run(executable: "/sbin/route", arguments: ["-n", "get", resolvedIP], timeout: 3.0)
            let text = out.flatMap { String(data: $0.stdout, encoding: .utf8) } ?? ""

            var dest = resolvedIP
            var gateway = "直连子网"
            var iface = "—"
            var flags = ""
            for line in text.split(whereSeparator: \.isNewline) {
                let s = line.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("destination:") {
                    dest = s.dropFirst("destination:".count).trimmingCharacters(in: .whitespaces)
                } else if s.hasPrefix("gateway:") {
                    gateway = s.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces)
                } else if s.hasPrefix("interface:") {
                    iface = s.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
                } else if s.hasPrefix("flags:") {
                    flags = s.dropFirst("flags:".count).trimmingCharacters(in: .whitespaces)
                }
            }

            let isTunnel = iface.hasPrefix("utun") || iface.hasPrefix("ppp") || iface.hasPrefix("ipsec")
            let verdict: String
            if iface == "lo0" {
                verdict = "走本机回环接口 (lo0)，不经过任何外网网卡"
            } else if isTunnel {
                verdict = "经虚拟隧道网卡 (\(iface)) 路由分流（如 Clash TUN / Tailscale / 企业 VPN）"
            } else if iface.hasPrefix("en") {
                if LANClassifier.isPrivateV4(resolvedIP) {
                    verdict = "经物理网卡 (\(iface)) 局域网内网直达"
                } else {
                    verdict = "经物理网卡 (\(iface)) 路由器网关 (\(gateway)) 宽带直连出网"
                }
            } else {
                verdict = iface == "—" ? "未匹配到有效路由，请检查地址或网络连接" : "经接口 \(iface)（网关 \(gateway)）转发"
            }

            let result = RouteDecisionResult(
                queryInput: clean,
                resolvedIP: resolvedIP,
                destination: dest,
                gateway: gateway,
                interfaceName: iface,
                flags: flags,
                verdictHeadline: verdict,
                isTunnel: isTunnel
            )
            DispatchQueue.main.async {
                self?.routeDecision = result
            }
        }
    }

    func refreshSystemRoutingTable() {
        isLoadingRoutes = true
        workerQueue.async { [weak self] in
            var entries: [SystemRouteEntry] = []
            for (famFlag, famLabel) in [("inet", "IPv4"), ("inet6", "IPv6")] {
                if let out = SafeProcessRunner.run(executable: "/usr/sbin/netstat", arguments: ["-rn", "-f", famFlag], timeout: 3.0),
                   !out.timedOut,
                   let text = String(data: out.stdout, encoding: .utf8) {
                    var idx = 0
                    for raw in text.split(whereSeparator: \.isNewline) {
                        let s = raw.trimmingCharacters(in: .whitespaces)
                        if s.isEmpty || s.hasPrefix("Routing") || s.hasPrefix("Internet") || s.hasPrefix("Destination") {
                            continue
                        }
                        let cols = s.split(whereSeparator: \.isWhitespace).map(String.init)
                        guard cols.count >= 4 else { continue }
                        idx += 1
                        entries.append(SystemRouteEntry(
                            id: "\(famLabel)_\(idx)_\(cols[0])_\(cols[3])",
                            family: famLabel,
                            destination: cols[0],
                            gateway: cols[1],
                            flags: cols[2],
                            interfaceName: cols[3]
                        ))
                    }
                }
            }
            DispatchQueue.main.async {
                self?.routingTable = entries
                self?.isLoadingRoutes = false
            }
        }
    }

    // MARK: - 6. Wi-Fi Airspace Scan & Channel Congestion Analyzer

    func scanWiFiChannels() {
        guard !isScanningWiFi else { return }
        isScanningWiFi = true
        let isAuthed = wifiLocationAuthorized
        workerQueue.async { [weak self] in
            guard let iface = CWWiFiClient.shared().interface() else {
                DispatchQueue.main.async {
                    self?.isScanningWiFi = false
                    self?.showToast("未检测到可用的 Wi‑Fi 无线网卡", isError: true)
                }
                return
            }

            let curChannel = iface.wlanChannel()?.channelNumber ?? -1
            let curBSSID = iface.bssid() ?? ""
            let curSSID = iface.ssid() ?? ""
            let networks = (try? iface.scanForNetworks(withName: nil, includeHidden: true)) ?? []

            var list: [ScannedWiFiNetwork] = []
            var redactedCount = 0
            for (idx, net) in networks.enumerated() {
                let chNum = net.wlanChannel?.channelNumber ?? 0
                let bandStr: String = {
                    switch net.wlanChannel?.channelBand {
                    case .band2GHz: return "2.4 GHz"
                    case .band5GHz: return "5 GHz"
                    case .band6GHz: return "6 GHz"
                    default: return chNum <= 14 ? "2.4 GHz" : "5 GHz"
                    }
                }()
                let widthStr: String = {
                    switch net.wlanChannel?.channelWidth {
                    case .width20MHz: return "20 MHz"
                    case .width40MHz: return "40 MHz"
                    case .width80MHz: return "80 MHz"
                    case .width160MHz: return "160 MHz"
                    default: return "20 MHz"
                    }
                }()
                let secStr: String = {
                    if net.supportsSecurity(.wpa3Personal) && net.supportsSecurity(.wpa2Personal) { return "WPA2/WPA3" }
                    if net.supportsSecurity(.wpa3Personal) || net.supportsSecurity(.wpa3Enterprise) { return "WPA3" }
                    if net.supportsSecurity(.wpa2Enterprise) || net.supportsSecurity(.enterprise) { return "企业级 802.1X" }
                    if net.supportsSecurity(.wpa2Personal) || net.supportsSecurity(.personal) { return "WPA2" }
                    if net.supportsSecurity(.none) { return "开放无密码" }
                    return "加密"
                }()

                let rawSSID = net.ssid ?? ""
                if rawSSID.isEmpty { redactedCount += 1 }
                let rawBSSID = net.bssid ?? ""
                let vendor = rawBSSID.isEmpty ? "" : OUIVendorLookup.identify(mac: rawBSSID)
                let bssidDisplay = rawBSSID.isEmpty ? "Ch\(chNum)#\(idx + 1)" : rawBSSID
                let isCurrent = (!curBSSID.isEmpty && rawBSSID == curBSSID)
                    || (!curSSID.isEmpty && rawSSID == curSSID && chNum == curChannel)
                    || (curBSSID.isEmpty && chNum == curChannel && net.rssiValue > -68 && idx == 0)

                let displaySSID: String = {
                    if !rawSSID.isEmpty { return rawSSID }
                    if isAuthed { return "[隐藏 SSID 网络]" }
                    if isCurrent { return "当前连接网络（点击上方授权显示名称）" }
                    return "周边无线路由器 #\(idx + 1)"
                }()

                let rssiVal = net.rssiValue
                let noiseVal = net.noiseMeasurement != 0 ? net.noiseMeasurement : -92
                list.append(ScannedWiFiNetwork(
                    id: "\(bssidDisplay)_\(chNum)_\(idx)",
                    ssid: displaySSID,
                    bsdOrBSSID: bssidDisplay,
                    vendorLabel: vendor,
                    securityLabel: secStr,
                    bandLabel: bandStr,
                    channelNumber: chNum,
                    widthLabel: widthStr,
                    rssi: rssiVal,
                    noise: noiseVal,
                    snr: max(0, rssiVal - noiseVal),
                    isCurrentConnected: isCurrent
                ))
            }
            list.sort {
                if $0.isCurrentConnected != $1.isCurrentConnected { return $0.isCurrentConnected }
                return $0.rssi > $1.rssi
            }

            let bars24 = Self.compute24GHzCongestion(networks: list)
            let bars5 = Self.compute5GHzCongestion(networks: list)
            let best24 = bars24.first(where: \.isRecommended)?.channel ?? 1
            let best5 = bars5.first(where: \.isRecommended)?.channel ?? 149
            let rec = "共发现周边 \(list.count) 个无线信号 · 推荐路由器信道：2.4GHz 选信道 \(best24)，5GHz 优先选信道 \(best5)"
            let isRedacted = !isAuthed || (!list.isEmpty && redactedCount == list.count)

            DispatchQueue.main.async {
                guard let self else { return }
                self.syncLocationAuthFlags(self.wifiAuthCoordinator.currentStatus)
                self.scannedWiFiList = list
                self.channelBars24G = bars24
                self.channelBars5G = bars5
                self.wifiRecommendation = rec
                self.wifiSSIDRedactedHint = isRedacted
                self.isScanningWiFi = false
            }
        }
    }

    private nonisolated static func compute24GHzCongestion(networks: [ScannedWiFiNetwork]) -> [WiFiChannelCongestionBar] {
        let candidates = [1, 3, 6, 9, 11]
        let n24 = networks.filter { $0.bandLabel == "2.4 GHz" }
        var rawScores: [(ch: Int, count: Int, maxRSSI: Int, score: Double)] = []
        for ch in candidates {
            var load = 0.0
            var overlapCount = 0
            var strongest = -100
            for ap in n24 {
                let dist = abs(ap.channelNumber - ch)
                if dist <= 4 {
                    overlapCount += 1
                    strongest = max(strongest, ap.rssi)
                    let weight = Double(5 - dist) / 5.0
                    let sigPower = max(4.0, Double(100 + ap.rssi))
                    load += sigPower * weight * 0.55
                }
            }
            rawScores.append((ch, overlapCount, strongest, min(100.0, load)))
        }
        let nonOverlap = [1, 6, 11]
        let bestCh = rawScores.filter { nonOverlap.contains($0.ch) }.min(by: { $0.score < $1.score })?.ch ?? 1
        return rawScores.map {
            WiFiChannelCongestionBar(
                band: "2.4 GHz",
                channel: $0.ch,
                apCount: $0.count,
                strongestRSSI: $0.count > 0 ? $0.maxRSSI : -100,
                congestionScore: $0.score,
                isRecommended: $0.ch == bestCh
            )
        }
    }

    private nonisolated static func compute5GHzCongestion(networks: [ScannedWiFiNetwork]) -> [WiFiChannelCongestionBar] {
        let candidates = [36, 40, 44, 48, 149, 153, 157, 161]
        let n5 = networks.filter { $0.bandLabel == "5 GHz" }
        var rawScores: [(ch: Int, count: Int, maxRSSI: Int, score: Double)] = []
        for ch in candidates {
            var load = 0.0
            var overlapCount = 0
            var strongest = -100
            for ap in n5 {
                let span = ap.widthLabel.contains("160") ? 16 : (ap.widthLabel.contains("80") ? 8 : 4)
                let dist = abs(ap.channelNumber - ch)
                if dist < span {
                    overlapCount += 1
                    strongest = max(strongest, ap.rssi)
                    load += max(5.0, Double(100 + ap.rssi)) * 0.65
                }
            }
            rawScores.append((ch, overlapCount, strongest, min(100.0, load)))
        }
        let bestCh = rawScores.min(by: { $0.score < $1.score })?.ch ?? 149
        return rawScores.map {
            WiFiChannelCongestionBar(
                band: "5 GHz",
                channel: $0.ch,
                apCount: $0.count,
                strongestRSSI: $0.count > 0 ? $0.maxRSSI : -100,
                congestionScore: $0.score,
                isRecommended: $0.ch == bestCh
            )
        }
    }

    // MARK: - 7. LAN Devices Discovery, Favorites, Port Probe & Wake-on-LAN

    func scanLANDevices(localIP: String, gatewayIP: String = "") {
        guard !isScanningLAN else { return }
        isScanningLAN = true
        LANScanner.scanAsync(localIP: localIP, gatewayIP: gatewayIP) { [weak self] list in
            guard let self else { return }
            self.discoveredLANDevices = list
            // 同步更新已收藏设备的最新 IP
            var changed = false
            for dev in list {
                let normMAC = Self.normalizeMAC(dev.macAddress)
                if let idx = self.savedLANDevices.firstIndex(where: { $0.id == normMAC }),
                   self.savedLANDevices[idx].lastIP != dev.ipAddress {
                    self.savedLANDevices[idx].lastIP = dev.ipAddress
                    changed = true
                }
            }
            if changed { self.saveStore() }
            self.isScanningLAN = false
        }
    }

    func saveOrUpdateLANFavorite(mac: String, ip: String, customName: String, note: String = "") {
        let norm = Self.normalizeMAC(mac)
        guard norm.split(separator: ":").count == 6 else {
            showToast("MAC 地址格式需为 AA:BB:CC:DD:EE:FF", isError: true)
            return
        }
        let title = customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ip : customName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = savedLANDevices.firstIndex(where: { $0.id == norm }) {
            savedLANDevices[idx].customName = title
            if !ip.isEmpty { savedLANDevices[idx].lastIP = ip }
            if !note.isEmpty { savedLANDevices[idx].note = note }
        } else {
            savedLANDevices.append(SavedLANDevice(
                id: norm,
                customName: title,
                macAddress: norm,
                lastIP: ip,
                note: note
            ))
        }
        saveStore()
        showToast("已收藏局域网设备「\(title)」")
    }

    func removeLANFavorite(id: String) {
        savedLANDevices.removeAll { $0.id == id }
        saveStore()
    }

    func probeLANDeviceCommonPorts(ip: String) {
        guard !ip.isEmpty else { return }
        let commonPorts = [22, 80, 443, 445, 3389, 5000, 5900, 8080, 9000]
        workerQueue.async { [weak self] in
            var openList: [Int] = []
            let group = DispatchGroup()
            let lock = NSLock()
            for p in commonPorts {
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    if Self.measureTCPConnectMs(ipv4: ip, port: p, timeoutMs: 420) != nil {
                        lock.lock()
                        openList.append(p)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.wait()
            openList.sort()
            DispatchQueue.main.async {
                self?.lanOpenPortsByIP[ip] = openList
                self?.showToast(openList.isEmpty ? "\(ip) 未开放常见服务端口" : "\(ip) 开放端口：\(openList.map(String.init).joined(separator: ", "))")
            }
        }
    }

    /// 原生零依赖 UDP 广播发送 102 字节 Wake-on-LAN 魔术包（在后台并发队列执行 sendto，不阻塞主线程）
    func sendWakeOnLAN(macAddress: String, hintIP: String = "") {
        let hexBytes = Self.parseMACBytes(macAddress)
        guard hexBytes.count == 6 else {
            showToast("无效的 MAC 地址：\(macAddress)", isError: true)
            return
        }

        var packet = [UInt8](repeating: 0xFF, count: 6)
        for _ in 0..<16 {
            packet.append(contentsOf: hexBytes)
        }
        let magicPacket = packet

        var targets = ["255.255.255.255"]
        let parts = hintIP.split(separator: ".")
        if parts.count == 4 {
            let subnetBcast = "\(parts[0]).\(parts[1]).\(parts[2]).255"
            if !targets.contains(subnetBcast) {
                targets.append(subnetBcast)
            }
        }
        let broadcastTargets = targets
        let displayMAC = Self.normalizeMAC(macAddress)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var sentOK = false
            let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            if sock >= 0 {
                defer { close(sock) }
                var yes: Int32 = 1
                setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

                for bcast in broadcastTargets {
                    for port: UInt16 in [9, 7] {
                        var addr = sockaddr_in()
                        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        addr.sin_family = sa_family_t(AF_INET)
                        addr.sin_port = in_port_t(port.bigEndian)
                        if inet_pton(AF_INET, bcast, &addr.sin_addr) == 1 {
                            let n = magicPacket.withUnsafeBytes { rawBuf in
                                withUnsafePointer(to: &addr) {
                                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                        sendto(sock, rawBuf.baseAddress, magicPacket.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                                    }
                                }
                            }
                            if n == magicPacket.count { sentOK = true }
                        }
                    }
                }
            }

            let ok = sentOK
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.showToast("已向 \(displayMAC) 发送远程唤醒 (WoL) 魔术包")
                } else {
                    self.showToast("发送唤醒包失败，请检查局域网连接", isError: true)
                }
            }
        }
    }

    // MARK: - Shared Pure-Swift Protocol Parsers & Helpers

    private nonisolated static func sanitizeHostInput(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: "://") {
            s = String(s[range.upperBound...])
        }
        if let slash = s.firstIndex(of: "/") {
            s = String(s[..<slash])
        }
        if s.hasPrefix("[") && s.contains("]") {
            if let endBracket = s.firstIndex(of: "]") {
                s = String(s[s.index(after: s.startIndex)..<endBracket])
            }
        } else if let colon = s.firstIndex(of: ":"), s.filter({ $0 == ":" }).count == 1 {
            let maybePort = s[s.index(after: colon)...]
            if Int(maybePort) != nil {
                s = String(s[..<colon])
            }
        }
        // 严禁以 '-' 开头（防止作为命令行参数注入 traceroute / route / whois），且仅保留合法主机名/IPv4/IPv6 字符
        guard !s.hasPrefix("-"), s.count <= 253 else { return "" }
        let allowed = s.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-" || ch == ":")
        }
        return allowed ? s : ""
    }

    private nonisolated static func normalizeMAC(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "-", with: ":").lowercased()
        return cleaned.split(separator: ":").map { seg in
            seg.count == 1 ? "0\(seg)" : String(seg)
        }.joined(separator: ":")
    }

    private nonisolated static func parseMACBytes(_ mac: String) -> [UInt8] {
        let parts = mac.replacingOccurrences(of: "-", with: ":").split(separator: ":")
        guard parts.count == 6 else { return [] }
        var out: [UInt8] = []
        for p in parts {
            guard let b = UInt8(p, radix: 16) else { return [] }
            out.append(b)
        }
        return out
    }

    private nonisolated static func parsePortList(_ raw: String) -> [Int] {
        var result: [Int] = []
        var seen = Set<Int>()
        for token in raw.components(separatedBy: CharacterSet(charactersIn: ",; \t\n")) {
            let t = token.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            if t.contains("-") {
                let bounds = t.split(separator: "-").compactMap { Int($0) }
                if bounds.count == 2, bounds[0] <= bounds[1], bounds[0] > 0, bounds[1] <= 65535 {
                    for p in bounds[0]...min(bounds[1], bounds[0] + 64) where !seen.contains(p) {
                        seen.insert(p)
                        result.append(p)
                    }
                }
            } else if let p = Int(t), p > 0 && p <= 65535 && !seen.contains(p) {
                seen.insert(p)
                result.append(p)
            }
        }
        return result
    }

    private nonisolated static func commonPortServiceName(_ port: Int) -> String {
        switch port {
        case 21: return "FTP"
        case 22: return "SSH"
        case 53: return "DNS"
        case 80: return "HTTP"
        case 443: return "HTTPS"
        case 445: return "SMB 文件共享"
        case 3000: return "Web Dev"
        case 3306: return "MySQL"
        case 3389: return "RDP 远程桌面"
        case 5000, 5001: return "NAS / Synology"
        case 5432: return "PostgreSQL"
        case 5900: return "VNC 屏幕共享"
        case 6379: return "Redis"
        case 7890, 7897: return "本地代理"
        case 8080, 8443: return "HTTP 备选"
        case 9000: return "Web 控制台"
        case 27017: return "MongoDB"
        default: return "TCP \(port)"
        }
    }

    /// 优先通过绑定物理网卡的原生 UDP DNS 解析真实 IPv4，彻底规避 Clash TUN / Surge 返回 198.18.0.0/15 Fake-IP 导致端口探测与 MTR 落入本地虚拟网卡
    private nonisolated static func resolveRealTargetIPv4(host: String, physBSD: String, bypassProxy: Bool) -> String? {
        if host.lowercased() == "localhost" { return "127.0.0.1" }
        var checkAddr = in_addr()
        if inet_pton(AF_INET, host, &checkAddr) == 1 {
            return host
        }
        if bypassProxy && !physBSD.isEmpty && physBSD != "—" {
            if let realIP = NetworkDiagnosticsService.resolveHostViaBoundUDPDNS(host, interfaceBSD: physBSD, ipv6: false),
               !LANClassifier.isFakeIP(realIP, isV6: false) {
                return realIP
            }
        }
        if let sysIP = resolveIPv4String(host: host) {
            if !bypassProxy || !LANClassifier.isFakeIP(sysIP, isV6: false) {
                return sysIP
            }
            // 系统 getaddrinfo 被劫持返回了 Fake-IP：向公共权威 DNS (223.5.5.5 / 1.1.1.1) 直查真实 A 记录
            for server in ["223.5.5.5", "1.1.1.1", "8.8.8.8"] {
                let res = queryUDPDNSRecords(serverIP: server, domain: host, qtype: 1, timeoutMs: 1200)
                if let valid = res.records.first(where: { ip in
                    var a = in_addr()
                    return inet_pton(AF_INET, ip, &a) == 1 && !LANClassifier.isFakeIP(ip, isV6: false)
                }) {
                    return valid
                }
            }
        }
        return nil
    }

    private nonisolated static func resolveIPv4String(host: String) -> String? {
        var checkAddr = in_addr()
        if inet_pton(AF_INET, host, &checkAddr) == 1 {
            return host
        }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &resPtr) == 0, let first = resPtr else { return nil }
        defer { freeaddrinfo(first) }
        let sin = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        var addr = sin.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buf)
    }

    private nonisolated static func measureTCPConnectMs(
        ipv4: String,
        port: Int,
        timeoutMs: Int32,
        bindInterfaceBSD: String = ""
    ) -> Double? {
        let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { return nil }
        defer { close(sock) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        if !bindInterfaceBSD.isEmpty && bindInterfaceBSD != "—" && !ipv4.hasPrefix("127.") {
            let ifIdx = if_nametoindex(bindInterfaceBSD)
            if ifIdx > 0 {
                var idx = ifIdx
                _ = setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
            }
        }

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, ipv4, &addr.sin_addr) == 1 else { return nil }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        var handshakeMs: Double? = nil
        if rc == 0 {
            handshakeMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        } else if errno == EINPROGRESS {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, timeoutMs)
            let t1 = DispatchTime.now().uptimeNanoseconds
            if pr > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                var soErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                    handshakeMs = Double(t1 - t0) / 1_000_000.0
                }
            }
        }

        guard let ms = handshakeMs else { return nil }

        // 当用户主动关闭「绕过代理直连」且探测外网公网 IP 时，若握手耗时 < 2.2 ms 说明被本地 TUN 虚拟协议栈代答了 SYN-ACK；
        // 此时观察对端代理拨号是否立即发回 RST / EOF 断开，杜绝将远端未开放端口误判为 0.6ms 假开放！
        if bindInterfaceBSD.isEmpty && !ipv4.hasPrefix("127.") && !LANClassifier.isPrivateV4(ipv4) && ms < 2.2 {
            var checkPfd = pollfd(fd: sock, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let pr2 = poll(&checkPfd, 1, 450)
            if pr2 > 0 {
                if (checkPfd.revents & Int16(POLLERR | POLLHUP)) != 0 {
                    return nil
                }
                if (checkPfd.revents & Int16(POLLIN)) != 0 {
                    var peekByte: UInt8 = 0
                    let n = recv(sock, &peekByte, 1, MSG_PEEK)
                    if n <= 0 {
                        return nil
                    }
                }
            }
        }

        return ms
    }

    private nonisolated static func currentPrimarySystemDNS() -> String {
        guard let out = SafeProcessRunner.run(executable: "/usr/sbin/scutil", arguments: ["--dns"], timeout: 2.0),
              !out.timedOut,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return ""
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("nameserver[0] :") {
                let ip = s.dropFirst("nameserver[0] :".count).trimmingCharacters(in: .whitespaces)
                if !ip.isEmpty && !ip.contains(":") { return ip }
            }
        }
        return ""
    }

// MARK: - Native RFC-1035 UDP DNS Response Parser (A / AAAA / CNAME / MX / TXT / NS)

    private nonisolated static func queryUDPDNSRecords(
        serverIP: String,
        domain: String,
        qtype: UInt16,
        timeoutMs: Int
    ) -> (latencyMs: Double?, rcodeText: String, records: [String]) {
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return (nil, "SOCKET_ERR", []) }
        defer { close(sock) }

        var tv = timeval(
            tv_sec: timeoutMs / 1000,
            tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000)
        )
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(53).bigEndian)
        guard inet_pton(AF_INET, serverIP, &addr.sin_addr) == 1 else { return (nil, "BAD_IP", []) }

        let txId = UInt16.random(in: 1...65534)
        var pkt: [UInt8] = [
            UInt8(txId >> 8), UInt8(txId & 0xFF),
            0x01, 0x00,
            0x00, 0x01,
            0x00, 0x00,
            0x00, 0x00,
            0x00, 0x00
        ]
        for label in domain.split(separator: ".") {
            let b = Array(label.utf8)
            guard !b.isEmpty && b.count < 64 else { return (nil, "BAD_NAME", []) }
            pkt.append(UInt8(b.count))
            pkt.append(contentsOf: b)
        }
        pkt.append(0x00)
        pkt.append(UInt8(qtype >> 8))
        pkt.append(UInt8(qtype & 0xFF))
        pkt.append(contentsOf: [0x00, 0x01])

        let t0 = DispatchTime.now().uptimeNanoseconds
        let sent = pkt.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    sendto(sock, rawBuf.baseAddress, pkt.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == pkt.count else { return (nil, "SEND_ERR", []) }

        var buf = [UInt8](repeating: 0, count: 1472)
        let n = recv(sock, &buf, buf.count, 0)
        let t1 = DispatchTime.now().uptimeNanoseconds
        guard n >= 12, buf[0] == UInt8(txId >> 8), buf[1] == UInt8(txId & 0xFF) else {
            return (nil, "TIMEOUT", [])
        }

        let latency = Double(t1 - t0) / 1_000_000.0
        let rcode = buf[3] & 0x0F
        let rcodeStr: String = {
            switch rcode {
            case 0: return "NOERROR"
            case 2: return "SERVFAIL"
            case 3: return "NXDOMAIN"
            case 5: return "REFUSED"
            default: return "RCODE \(rcode)"
            }
        }()

        let qdCount = Int(UInt16(buf[4]) << 8 | UInt16(buf[5]))
        let anCount = Int(UInt16(buf[6]) << 8 | UInt16(buf[7]))
        let bytes = Array(buf.prefix(n))
        var offset = 12

        for _ in 0..<qdCount {
            guard let nextOff = skipDNSName(in: bytes, from: offset), nextOff + 4 <= bytes.count else {
                return (latency, rcodeStr, [])
            }
            offset = nextOff + 4
        }

        var answers: [String] = []
        for _ in 0..<anCount {
            guard let afterName = skipDNSName(in: bytes, from: offset), afterName + 10 <= bytes.count else { break }
            let rtype = UInt16(bytes[afterName]) << 8 | UInt16(bytes[afterName + 1])
            let rdLength = Int(UInt16(bytes[afterName + 8]) << 8 | UInt16(bytes[afterName + 9]))
            let rdataStart = afterName + 10
            guard rdataStart + rdLength <= bytes.count else { break }

            if rtype == 1 && rdLength == 4 {
                let ip = "\(bytes[rdataStart]).\(bytes[rdataStart + 1]).\(bytes[rdataStart + 2]).\(bytes[rdataStart + 3])"
                answers.append(ip)
            } else if rtype == 28 && rdLength == 16 {
                var raw6 = Array(bytes[rdataStart..<(rdataStart + 16)])
                var cbuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &raw6, &cbuf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    answers.append(String(cString: cbuf))
                }
            } else if rtype == 5 || rtype == 2 {
                if let (name, _) = decodeDNSName(in: bytes, from: rdataStart) {
                    answers.append(rtype == 5 ? "CNAME → \(name)" : name)
                }
            } else if rtype == 15 && rdLength >= 3 {
                let pref = UInt16(bytes[rdataStart]) << 8 | UInt16(bytes[rdataStart + 1])
                if let (mxHost, _) = decodeDNSName(in: bytes, from: rdataStart + 2) {
                    answers.append("\(pref) \(mxHost)")
                }
            } else if rtype == 16 && rdLength >= 1 {
                var txtPos = rdataStart
                var chunks: [String] = []
                while txtPos < rdataStart + rdLength {
                    let slen = Int(bytes[txtPos])
                    txtPos += 1
                    guard txtPos + slen <= rdataStart + rdLength else { break }
                    if let s = String(bytes: bytes[txtPos..<(txtPos + slen)], encoding: .utf8) {
                        chunks.append(s)
                    }
                    txtPos += slen
                }
                if !chunks.isEmpty { answers.append(chunks.joined()) }
            }
            offset = rdataStart + rdLength
        }
        return (latency, rcodeStr, answers)
    }

    private nonisolated static func skipDNSName(in bytes: [UInt8], from start: Int) -> Int? {
        var pos = start
        var jumps = 0
        while pos < bytes.count && jumps < 32 {
            let len = bytes[pos]
            if len == 0 {
                return pos + 1
            }
            if (len & 0xC0) == 0xC0 {
                return pos + 2 <= bytes.count ? pos + 2 : nil
            }
            pos += 1 + Int(len)
            jumps += 1
        }
        return nil
    }

    private nonisolated static func decodeDNSName(in bytes: [UInt8], from start: Int) -> (String, Int)? {
        var pos = start
        var endAfterFirstJump: Int? = nil
        var labels: [String] = []
        var jumps = 0

        while pos < bytes.count && jumps < 32 {
            let len = bytes[pos]
            if len == 0 {
                let finalEnd = endAfterFirstJump ?? (pos + 1)
                return (labels.joined(separator: "."), finalEnd)
            }
            if (len & 0xC0) == 0xC0 {
                guard pos + 1 < bytes.count else { return nil }
                if endAfterFirstJump == nil {
                    endAfterFirstJump = pos + 2
                }
                let ptr = Int(UInt16(len & 0x3F) << 8 | UInt16(bytes[pos + 1]))
                pos = ptr
                jumps += 1
                continue
            }
            let l = Int(len)
            guard pos + 1 + l <= bytes.count else { return nil }
            if let s = String(bytes: bytes[(pos + 1)..<(pos + 1 + l)], encoding: .utf8) {
                labels.append(s)
            }
            pos += 1 + l
            jumps += 1
        }
        return nil
    }
}

// MARK: - URLSession Metrics & TLS Trust Delegate

private final class HTTPProbeMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    var capturedMetrics: URLSessionTaskMetrics?
    var certSummary: String = ""
    var certIssuer: String = ""
    var certValidUntil: String = ""
    var certDaysRemaining: Int? = nil

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        capturedMetrics = metrics
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
               let leaf = chain.first {
                certSummary = (SecCertificateCopySubjectSummary(leaf) as String?) ?? ""
                if chain.count > 1 {
                    certIssuer = (SecCertificateCopySubjectSummary(chain[1]) as String?) ?? ""
                }
                let keys = [kSecOIDX509V1ValidityNotAfter, kSecOIDX509V1IssuerName] as CFArray
                if let values = SecCertificateCopyValues(leaf, keys, nil) as? [CFString: [CFString: Any]] {
                    if let expEntry = values[kSecOIDX509V1ValidityNotAfter],
                       let refNum = expEntry[kSecPropertyKeyValue] as? NSNumber {
                        let expDate = Date(timeIntervalSinceReferenceDate: refNum.doubleValue)
                        let outFmt = DateFormatter()
                        outFmt.locale = Locale(identifier: "en_US_POSIX")
                        outFmt.dateFormat = "yyyy-MM-dd"
                        certValidUntil = outFmt.string(from: expDate)
                        certDaysRemaining = Int(floor(expDate.timeIntervalSinceNow / 86400.0))
                    }
                    if certIssuer.isEmpty,
                       let issEntry = values[kSecOIDX509V1IssuerName],
                       let arr = issEntry[kSecPropertyKeyValue] as? [[CFString: Any]] {
                        for item in arr {
                            let label = (item[kSecPropertyKeyLabel] as? String) ?? ""
                            if label == (kSecOIDOrganizationName as String) || label == "2.5.4.10" || label == (kSecOIDCommonName as String),
                               let val = item[kSecPropertyKeyValue] as? String, !val.isEmpty {
                                certIssuer = val
                                break
                            }
                        }
                    }
                }
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

// MARK: - CoreLocation Coordinator for Unlocking macOS 14+ CoreWLAN Real SSID & BSSID

@MainActor
final class WiFiLocationAuthCoordinator: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    var onAuthorizationChanged: ((CLAuthorizationStatus) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
    }

    var currentStatus: CLAuthorizationStatus {
        manager.authorizationStatus
    }

    func requestPermissionPrompt() {
        NSApp.activate(ignoringOtherApps: true)
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let st = manager.authorizationStatus
        if st == .authorizedAlways || st == .authorized {
            LocationDetector.clearRedactedSSIDCache()
        }
        Task { @MainActor [weak self] in
            if st == .authorizedAlways || st == .authorized || st == .denied || st == .restricted {
                self?.manager.stopUpdatingLocation()
            }
            self?.onAuthorizationChanged?(st)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            self?.manager.stopUpdatingLocation()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.manager.stopUpdatingLocation()
        }
    }
}

// MARK: - In-Process User-Space TCP Relay Engine (NWListener + NWConnection for Ports >= 1024)

private final class UserSpaceTCPRelayManager: @unchecked Sendable {
    private let relayQueue = DispatchQueue(label: "com.local.netmeter.tcprelay", qos: .userInitiated)
    private var activeRelays: [String: UserSpaceSinglePortRelay] = [:]

    private static func specKey(for rule: LocalPortForwardRule) -> String {
        "\(rule.id)|\(rule.listenPort)|\(rule.targetHost):\(rule.targetPort)|\(rule.exposeToLAN ? 1 : 0)"
    }

    func reconcile(
        rules: [LocalPortForwardRule],
        onListenerReady: (@Sendable (Int, Bool) -> Void)? = nil,
        onListenerTerminated: (@Sendable (Int) -> Void)? = nil,
        onListenerError: (@Sendable (Int, String) -> Void)? = nil
    ) {
        relayQueue.async { [weak self] in
            guard let self else { return }
            let desiredByKey = Dictionary(
                rules.map { (Self.specKey(for: $0), $0) },
                uniquingKeysWith: { first, _ in first }
            )

            // 1. 先停掉已删除、禁用或配置变更的旧监听器，立即释放端口并通知主线程移除活跃标记
            let existingEntries = Array(self.activeRelays)
            for (existingKey, relay) in existingEntries where desiredByKey[existingKey] == nil {
                let port = relay.listenPort
                relay.stop()
                self.activeRelays.removeValue(forKey: existingKey)
                onListenerTerminated?(port)
            }

            // 2. 启动新增规则（若前次实例已异步失败则自动剔除并允许立即同配置重试）
            for (key, rule) in desiredByKey {
                if let existing = self.activeRelays[key], existing.hasStopped {
                    self.activeRelays.removeValue(forKey: key)
                }
                guard self.activeRelays[key] == nil else { continue }
                let relay = UserSpaceSinglePortRelay(
                    specKey: key,
                    rule: rule,
                    queue: self.relayQueue,
                    onReady: onListenerReady,
                    onAsyncFailure: { [weak self] failedKey, relayInstance, port, desc in
                        if let self, self.activeRelays[failedKey] === relayInstance {
                            self.activeRelays.removeValue(forKey: failedKey)
                        }
                        onListenerError?(port, desc)
                    }
                )
                if relay.start() {
                    self.activeRelays[key] = relay
                }
            }
        }
    }

    func stopAll() {
        relayQueue.async { [weak self] in
            guard let self else { return }
            for (_, relay) in self.activeRelays {
                relay.stop()
            }
            self.activeRelays.removeAll()
        }
    }
}

private final class UserSpaceSinglePortRelay: @unchecked Sendable {
    private final class RelaySession {
        let inbound: NWConnection
        let outbound: NWConnection
        var pumpingStarted: Bool = false
        var inboundEOF: Bool = false
        var outboundEOF: Bool = false

        init(inbound: NWConnection, outbound: NWConnection) {
            self.inbound = inbound
            self.outbound = outbound
        }
    }

    private let specKey: String
    private let rule: LocalPortForwardRule
    private let queue: DispatchQueue
    private let onReady: (@Sendable (Int, Bool) -> Void)?
    private let onAsyncFailure: (@Sendable (String, UserSpaceSinglePortRelay, Int, String) -> Void)?
    private var listener: NWListener?
    private var sessions: [UUID: RelaySession] = [:]
    private var isStopped = false
    private let maxConcurrentSessions = 128

    var listenPort: Int { rule.listenPort }
    var hasStopped: Bool { isStopped }

    init(
        specKey: String,
        rule: LocalPortForwardRule,
        queue: DispatchQueue,
        onReady: (@Sendable (Int, Bool) -> Void)?,
        onAsyncFailure: (@Sendable (String, UserSpaceSinglePortRelay, Int, String) -> Void)?
    ) {
        self.specKey = specKey
        self.rule = rule
        self.queue = queue
        self.onReady = onReady
        self.onAsyncFailure = onAsyncFailure
    }

    func start() -> Bool {
        guard let listenNWPort = NWEndpoint.Port(rawValue: UInt16(rule.listenPort)),
              let targetNWPort = NWEndpoint.Port(rawValue: UInt16(rule.targetPort)) else {
            onAsyncFailure?(specKey, self, rule.listenPort, "端口号超出有效范围")
            return false
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let bindHost: NWEndpoint.Host = rule.exposeToLAN ? .ipv4(.any) : .ipv4(.loopback)
        params.requiredLocalEndpoint = .hostPort(host: bindHost, port: listenNWPort)

        do {
            let nwListener = try NWListener(using: params)
            let listenPortVal = rule.listenPort
            let exposeLANVal = rule.exposeToLAN
            let targetHostStr = rule.targetHost
            let keyCopy = specKey

            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.isStopped else { return }
                switch state {
                case .ready:
                    self.onReady?(listenPortVal, exposeLANVal)
                case .failed(let err):
                    let cb = self.onAsyncFailure
                    self.stop()
                    cb?(keyCopy, self, listenPortVal, err.localizedDescription)
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] inbound in
                guard let self, !self.isStopped else {
                    inbound.cancel()
                    return
                }
                if self.sessions.count >= self.maxConcurrentSessions {
                    inbound.cancel()
                    return
                }
                self.bridgeConnection(
                    inbound: inbound,
                    targetHost: NWEndpoint.Host(targetHostStr),
                    targetPort: targetNWPort
                )
            }

            self.listener = nwListener
            nwListener.start(queue: queue)
            return true
        } catch {
            onAsyncFailure?(specKey, self, rule.listenPort, error.localizedDescription)
            return false
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        let openSessions = Array(sessions.values)
        sessions.removeAll()
        for sess in openSessions {
            sess.inbound.stateUpdateHandler = nil
            sess.outbound.stateUpdateHandler = nil
            sess.inbound.cancel()
            sess.outbound.cancel()
        }
    }

    private func bridgeConnection(
        inbound: NWConnection,
        targetHost: NWEndpoint.Host,
        targetPort: NWEndpoint.Port
    ) {
        let sessionID = UUID()
        let outbound = NWConnection(host: targetHost, port: targetPort, using: .tcp)
        let session = RelaySession(inbound: inbound, outbound: outbound)
        sessions[sessionID] = session

        let tryStartPumping: () -> Void = { [weak self] in
            guard let self, !self.isStopped, let sess = self.sessions[sessionID], !sess.pumpingStarted else { return }
            if case .ready = sess.inbound.state, case .ready = sess.outbound.state {
                sess.pumpingStarted = true
                self.pump(from: sess.inbound, to: sess.outbound, isInboundToOutbound: true, sessionID: sessionID)
                self.pump(from: sess.outbound, to: sess.inbound, isInboundToOutbound: false, sessionID: sessionID)
            }
        }

        inbound.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready:
                tryStartPumping()
            case .failed, .cancelled:
                self?.closeSession(sessionID)
            default:
                break
            }
        }

        outbound.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready:
                tryStartPumping()
            case .failed, .cancelled:
                self?.closeSession(sessionID)
            default:
                break
            }
        }

        inbound.start(queue: queue)
        outbound.start(queue: queue)
    }

    private func markHalfClosedAndCleanupIfBothDone(isInboundToOutbound: Bool, sessionID: UUID) {
        guard let sess = sessions[sessionID] else { return }
        if isInboundToOutbound {
            sess.inboundEOF = true
        } else {
            sess.outboundEOF = true
        }
        // 严格遵循 TCP 半关闭语义：仅当双向均已发送 FIN 完毕时才销毁会话，防止客户端先发 FIN 截断服务端完整响应
        if sess.inboundEOF && sess.outboundEOF {
            closeSession(sessionID)
        }
    }

    private func pump(
        from source: NWConnection,
        to destination: NWConnection,
        isInboundToOutbound: Bool,
        sessionID: UUID
    ) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isStopped, self.sessions[sessionID] != nil else { return }
            if error != nil {
                self.closeSession(sessionID)
                return
            }
            if let data, !data.isEmpty {
                let ctx: NWConnection.ContentContext = isComplete ? .finalMessage : .defaultMessage
                destination.send(content: data, contentContext: ctx, isComplete: isComplete, completion: .contentProcessed { [weak self] sendErr in
                    guard let self, !self.isStopped, self.sessions[sessionID] != nil else { return }
                    if sendErr != nil {
                        self.closeSession(sessionID)
                    } else if isComplete {
                        self.markHalfClosedAndCleanupIfBothDone(isInboundToOutbound: isInboundToOutbound, sessionID: sessionID)
                    } else {
                        self.pump(from: source, to: destination, isInboundToOutbound: isInboundToOutbound, sessionID: sessionID)
                    }
                })
            } else if isComplete {
                destination.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] sendErr in
                    guard let self, !self.isStopped, self.sessions[sessionID] != nil else { return }
                    if sendErr != nil {
                        self.closeSession(sessionID)
                    } else {
                        self.markHalfClosedAndCleanupIfBothDone(isInboundToOutbound: isInboundToOutbound, sessionID: sessionID)
                    }
                })
            } else {
                self.pump(from: source, to: destination, isInboundToOutbound: isInboundToOutbound, sessionID: sessionID)
            }
        }
    }

    private func closeSession(_ id: UUID) {
        guard let sess = sessions.removeValue(forKey: id) else { return }
        sess.inbound.stateUpdateHandler = nil
        sess.outbound.stateUpdateHandler = nil
        sess.inbound.cancel()
        sess.outbound.cancel()
    }
}

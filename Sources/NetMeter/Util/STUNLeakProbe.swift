import Darwin
import Foundation

// MARK: - Pure RFC 5389 / RFC 8489 STUN 20-Byte Codec (Strict Bounds, Zero-WebKit, Unit-Testable)

enum STUNCodec {
    static let magicCookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]

    /// 构建标准 20 字节 STUN Binding Request (0x0001)
    nonisolated static func buildBindingRequest(transactionID: [UInt8]? = nil) -> (packet: [UInt8], transactionID: [UInt8]) {
        let txID: [UInt8]
        if let provided = transactionID, provided.count == 12 {
            txID = provided
        } else {
            txID = (0..<12).map { _ in UInt8.random(in: 0...255) }
        }
        var packet: [UInt8] = [
            0x00, 0x01,             // Message Type: Binding Request (0x0001)
            0x00, 0x00,             // Message Length: 0 bytes body
            0x21, 0x12, 0xA4, 0x42  // Magic Cookie: 0x2112A442
        ]
        packet.append(contentsOf: txID)
        return (packet, txID)
    }

    /// 严格校验帧长、4 字节对齐与属性边界的 STUN Binding Success Response (0x0101) 解析器
    nonisolated static func parseBindingResponse(_ bytes: [UInt8], expectedTransactionID: [UInt8]) -> String? {
        guard expectedTransactionID.count == 12,
              bytes.count >= 20,
              bytes[0] == 0x01, bytes[1] == 0x01,
              Array(bytes[4..<8]) == magicCookie,
              Array(bytes[8..<20]) == expectedTransactionID else {
            return nil
        }

        let declaredLen = Int(UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
        // RFC 8489: STUN 消息体长度必须为 4 字节整数倍，且实际收到的缓冲区不得短于声明长度（拒绝截断报文）
        guard declaredLen >= 0,
              declaredLen % 4 == 0,
              20 + declaredLen <= bytes.count else {
            return nil
        }
        let endIdx = 20 + declaredLen

        var pos = 20
        var xorMappedIP: String? = nil
        var fallbackMappedIP: String? = nil

        while pos < endIdx {
            guard pos + 4 <= endIdx else { return nil }
            let attrType = UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1])
            let attrLen = Int(UInt16(bytes[pos + 2]) << 8 | UInt16(bytes[pos + 3]))
            let valStart = pos + 4
            let paddedLen = (attrLen + 3) & ~3
            guard valStart + attrLen <= endIdx,
                  valStart + paddedLen <= endIdx else {
                return nil
            }

            if (attrType == 0x0020 || attrType == 0x0022), xorMappedIP == nil {
                guard attrLen >= 8 else { return nil }
                let family = bytes[valStart + 1]
                if family == 0x01, attrLen == 8 {
                    let b0 = bytes[valStart + 4] ^ magicCookie[0]
                    let b1 = bytes[valStart + 5] ^ magicCookie[1]
                    let b2 = bytes[valStart + 6] ^ magicCookie[2]
                    let b3 = bytes[valStart + 7] ^ magicCookie[3]
                    let candidate = "\(b0).\(b1).\(b2).\(b3)"
                    if isValidNumericIP(candidate) {
                        xorMappedIP = candidate
                    }
                } else if family == 0x02, attrLen == 20 {
                    let xorPad = magicCookie + expectedTransactionID
                    var v6Bytes = [UInt8](repeating: 0, count: 16)
                    for i in 0..<16 {
                        v6Bytes[i] = bytes[valStart + 4 + i] ^ xorPad[i]
                    }
                    if let formatted = formatIPv6(v6Bytes) {
                        xorMappedIP = formatted
                    }
                }
            } else if attrType == 0x0001, fallbackMappedIP == nil {
                guard attrLen >= 8 else { return nil }
                let family = bytes[valStart + 1]
                if family == 0x01, attrLen == 8 {
                    let candidate = "\(bytes[valStart + 4]).\(bytes[valStart + 5]).\(bytes[valStart + 6]).\(bytes[valStart + 7])"
                    if isValidNumericIP(candidate) {
                        fallbackMappedIP = candidate
                    }
                } else if family == 0x02, attrLen == 20 {
                    let v6Bytes = Array(bytes[(valStart + 4)..<(valStart + 20)])
                    if let formatted = formatIPv6(v6Bytes) {
                        fallbackMappedIP = formatted
                    }
                }
            }

            pos = valStart + paddedLen
        }

        return xorMappedIP ?? fallbackMappedIP
    }

    nonisolated static func isValidNumericIP(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var v4 = in_addr()
        if trimmed.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            return true
        }
        var v6 = in6_addr()
        if trimmed.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            return true
        }
        return false
    }

    nonisolated static func isPublicRoutableIP(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidNumericIP(trimmed) else { return false }
        let isV6 = trimmed.contains(":")
        if trimmed.hasPrefix("127.") || trimmed == "::1" || trimmed == "0.0.0.0" || trimmed == "::" {
            return false
        }
        if LANClassifier.isLANAddress(trimmed, isV6: isV6)
            || LANClassifier.isFakeIP(trimmed, isV6: isV6)
            || LANClassifier.isOverlayOrCGNAT(trimmed, isV6: isV6) {
            return false
        }
        return true
    }

    private nonisolated static func formatIPv6(_ raw16: [UInt8]) -> String? {
        guard raw16.count == 16 else { return nil }
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { dst in
            for i in 0..<16 {
                dst[i] = raw16[i]
            }
        }
        var cBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = withUnsafePointer(to: &addr) { ptr in
            inet_ntop(AF_INET6, ptr, &cBuf, socklen_t(INET6_ADDRSTRLEN))
        }
        guard ok != nil else { return nil }
        return String(cString: cBuf)
    }
}

// MARK: - Native POSIX UDP STUN Probe (Connected Peer Verification + Honest Timeout State)

enum STUNObservationOutcome: String, Equatable, Sendable {
    case untested
    case staleAfterNetworkChange
    case noLeakObserved
    case leakDetected
    case inconclusiveTimeout     // 全部超时：可能是代理拦截，也可能是网络离线/DNS失败，绝不盲标绿色「已拦截」
    case inconclusiveNoBaseline  // 缺少直连参考基线或处于纯宽带直连环境
}

struct STUNDualTrackSummary: Equatable, Sendable {
    var outcome: STUNObservationOutcome = .untested
    var isCompleted: Bool = false
    var hasLeak: Bool = false
    var domesticReflexiveIP: String = ""
    var globalReflexiveIP: String = ""
    var leakedRealIPs: [String] = []
    var fastestRTTMs: Double? = nil
    var level: InsightLevel = .notice
    var badgeText: String = "尚未检测"
    var detailText: String = "点击右上角「检查当前出口」可测试本机原生 UDP (IPv4) 是否暴露宽带公网地址"
    var nodes: [STUNProbeNodeResult] = []
    var generation: UInt64 = 0

    mutating func markStale() {
        guard isCompleted else { return }
        outcome = .staleAfterNetworkChange
        hasLeak = false
        level = .notice
        badgeText = "网络已变动 · 待复检"
        detailText = "网络或代理状态发生变化，上次 UDP 检测结果已过期，请点击「检查当前出口」重新核验。"
    }
}

enum STUNLeakProbe {
    /// 已连接 UDP Socket + 单调时钟截止时间循环接收（校验对端 IP:Port 与 Transaction ID，过滤串包与迟到包）
    nonisolated static func queryServer(
        host: String,
        port: UInt16,
        timeoutMs: Int = 1400,
        allowIPv6: Bool = false
    ) -> (reflexiveIP: String?, rttMs: Double?) {
        var hints = addrinfo()
        hints.ai_family = allowIPv6 ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &resPtr) == 0, let first = resPtr else {
            return (nil, nil)
        }
        defer { freeaddrinfo(first) }

        let family = first.pointee.ai_family
        let sock = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return (nil, nil) }
        defer { close(sock) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        // 绑定远端对端地址，由内核自动过滤非目标服务器发来的无关 UDP 报文
        guard Darwin.connect(sock, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0 else {
            return (nil, nil)
        }

        let perAttemptNs = UInt64(max(350, timeoutMs / 2)) * 1_000_000
        for _ in 0..<2 {
            let (packet, txID) = STUNCodec.buildBindingRequest()
            let t0 = DispatchTime.now().uptimeNanoseconds
            let deadlineNs = t0 &+ perAttemptNs

            let sent = packet.withUnsafeBytes { rawBuf in
                Darwin.send(sock, rawBuf.baseAddress, packet.count, 0)
            }
            guard sent == packet.count else { continue }

            while true {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= deadlineNs { break }
                let remainMs = max(1, Int32((deadlineNs - nowNs) / 1_000_000))

                var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, remainMs)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0, (pfd.revents & Int16(POLLIN)) != 0 else {
                    break
                }

                var recvBuf = [UInt8](repeating: 0, count: 576)
                let n = Darwin.recv(sock, &recvBuf, recvBuf.count, 0)
                if n < 20 { continue }

                let t1 = DispatchTime.now().uptimeNanoseconds
                if let ip = STUNCodec.parseBindingResponse(Array(recvBuf.prefix(n)), expectedTransactionID: txID),
                   STUNCodec.isPublicRoutableIP(ip) {
                    let rtt = Double(t1 - t0) / 1_000_000.0
                    return (ip, rtt)
                }
                // 若收到非当前 txID 的迟到重传包，在剩余超时窗口内继续等待真实响应
            }
        }
        return (nil, nil)
    }

    /// 评估多节点 STUN 汇总结论（纯函数，可直接离线单元测试，严格区分「真实泄露」「全部超时未知」与「已确认经代理解析」）
    nonisolated static func evaluateSummary(
        collected: [(index: Int, isDomestic: Bool, node: STUNProbeNodeResult)],
        knownDirectIPv4: String,
        knownDirectIPv6: String,
        proxyExitIP: String,
        proxyCountryCode: String,
        hasProxyOrTUN: Bool,
        generation: UInt64 = 0
    ) -> STUNDualTrackSummary {
        let sorted = collected.sorted { $0.index < $1.index }
        let nodes = sorted.map(\.node)
        let domesticIP = sorted.first(where: { $0.isDomestic && $0.node.reflexiveIP != nil })?.node.reflexiveIP ?? ""
        let globalIP = sorted.first(where: { !$0.isDomestic && $0.node.reflexiveIP != nil })?.node.reflexiveIP ?? ""
        let leakedIPs = Array(Set(nodes.filter(\.isRealISPLeak).compactMap(\.reflexiveIP))).sorted()
        let fastest = nodes.compactMap(\.latencyMs).min()
        let anyResponded = nodes.contains { $0.reflexiveIP != nil }

        if !leakedIPs.isEmpty {
            let globalAlsoLeaked = sorted.contains { !$0.isDomestic && $0.node.isRealISPLeak }
            return STUNDualTrackSummary(
                outcome: .leakDetected,
                isCompleted: true,
                hasLeak: true,
                domesticReflexiveIP: domesticIP,
                globalReflexiveIP: globalIP,
                leakedRealIPs: leakedIPs,
                fastestRTTMs: fastest,
                level: .anomaly,
                badgeText: globalAlsoLeaked ? "观测到宽带 IP 暴露" : "国内分流 UDP 暴露",
                detailText: globalAlsoLeaked
                    ? "本机原生 IPv4 UDP 请求直接返回了宽带公网 IP (\(leakedIPs.joined(separator: ", ")))，说明当前 UDP 流量未受代理接管。"
                    : "海外 UDP 未暴露，但国内 STUN 节点命中直连规则返回了本机宽带 IP (\(leakedIPs.joined(separator: ", ")))；网页 WebRTC 若混合配置国内 STUN 仍可借此读取真实地址。",
                nodes: nodes,
                generation: generation
            )
        }

        if !anyResponded {
            // 关键修正（Codex P0）：4 组节点全部无响应可能是代理规则拦截，也可能是断网、DNS 失败或防火墙丢包，绝不能盲判为绿色「已拦截」！
            return STUNDualTrackSummary(
                outcome: .inconclusiveTimeout,
                isCompleted: true,
                hasLeak: false,
                domesticReflexiveIP: "",
                globalReflexiveIP: "",
                leakedRealIPs: [],
                fastestRTTMs: nil,
                level: .notice,
                badgeText: "未收到响应（拦截或超时）",
                detailText: "4 组国内外 STUN (IPv4 UDP) 均未返回映射地址：若外网网页可正常打开，通常说明代理规则或防火墙已阻断 STUN 端口；若当前断网则属于超时未知。（注：浏览器 WebRTC ICE/IPv6 请结合「IP 体检」页核对）",
                nodes: nodes,
                generation: generation
            )
        }

        if !hasProxyOrTUN {
            return STUNDualTrackSummary(
                outcome: .inconclusiveNoBaseline,
                isCompleted: true,
                hasLeak: false,
                domesticReflexiveIP: domesticIP,
                globalReflexiveIP: globalIP,
                leakedRealIPs: [],
                fastestRTTMs: fastest,
                level: .notice,
                badgeText: "当前未开启代理",
                detailText: "当前处于直连环境，原生 IPv4 UDP 正常返回运营商出口地址。",
                nodes: nodes,
                generation: generation
            )
        }

        let hasDirectBaseline = STUNCodec.isPublicRoutableIP(knownDirectIPv4) || STUNCodec.isPublicRoutableIP(knownDirectIPv6)
        let matchedKnownProxy = !proxyExitIP.isEmpty && nodes.contains { $0.reflexiveIP == proxyExitIP }
        if !hasDirectBaseline && !matchedKnownProxy {
            return STUNDualTrackSummary(
                outcome: .inconclusiveNoBaseline,
                isCompleted: true,
                hasLeak: false,
                domesticReflexiveIP: domesticIP,
                globalReflexiveIP: globalIP,
                leakedRealIPs: [],
                fastestRTTMs: fastest,
                level: .notice,
                badgeText: "缺少直连基线待核对",
                detailText: "已收到 UDP 反射地址 (\(globalIP.isEmpty ? domesticIP : globalIP))，但尚未取得本机宽带直连基线且与当前 HTTP 代理出口不一致，暂不自动判定为无泄漏。",
                nodes: nodes,
                generation: generation
            )
        }

        let respondedCount = nodes.filter { $0.reflexiveIP != nil }.count
        let totalCount = nodes.count
        let partialTimeout = respondedCount < totalCount
        let detail = partialTimeout
            ? "NetMeter 发起的 IPv4 UDP STUN 探测共有 \(respondedCount)/\(totalCount) 个节点响应且均未返回宽带直连地址（其余 \(totalCount - respondedCount) 个节点超时未确认；浏览器内核 ICE/IPv6 可在「IP 体检」页交叉验证）。"
            : "NetMeter 进程发起的 \(totalCount)/\(totalCount) 个国内外 IPv4 UDP STUN 探测均未返回本机宽带直连地址（浏览器内核 ICE/IPv6 可在「IP 体检」页进一步交叉验证）。"
        return STUNDualTrackSummary(
            outcome: .noLeakObserved,
            isCompleted: true,
            hasLeak: false,
            domesticReflexiveIP: domesticIP,
            globalReflexiveIP: globalIP,
            leakedRealIPs: [],
            fastestRTTMs: fastest,
            level: (partialTimeout && respondedCount < 2) ? .notice : .normal,
            badgeText: partialTimeout ? "已响应节点未见暴露 (\(respondedCount)/\(totalCount))" : "未发现宽带 IP 暴露",
            detailText: detail,
            nodes: nodes,
            generation: generation
        )
    }

    nonisolated static func probeDualTrackAsync(
        knownDirectIPv4: String,
        knownDirectIPv6: String = "",
        proxyExitIP: String,
        proxyCountryCode: String,
        hasProxyOrTUN: Bool,
        generation: UInt64 = 0
    ) async -> STUNDualTrackSummary {
        let servers: [(name: String, host: String, port: UInt16, isDomestic: Bool)] = [
            ("Cloudflare STUN (海外 IP)", "162.159.207.0", 3478, false),
            ("Google STUN (海外域名)", "stun.l.google.com", 19302, false),
            ("小米 STUN (国内分流测试)", "stun.miwifi.com", 3478, true),
            ("哔哩哔哩 STUN (国内分流测试)", "stun.chat.bilibili.com", 3478, true),
        ]

        let cleanDirectV4 = STUNCodec.isPublicRoutableIP(knownDirectIPv4) ? knownDirectIPv4 : ""
        let cleanDirectV6 = STUNCodec.isPublicRoutableIP(knownDirectIPv6) ? knownDirectIPv6 : ""
        let upperProxyCC = proxyCountryCode.uppercased()

        let isRealLeak: @Sendable (String) -> Bool = { ip in
            guard hasProxyOrTUN, !ip.isEmpty else { return false }
            if !cleanDirectV4.isEmpty && ip == cleanDirectV4 { return true }
            if !cleanDirectV6.isEmpty && ip.lowercased() == cleanDirectV6.lowercased() { return true }
            if !proxyExitIP.isEmpty && ip != proxyExitIP && upperProxyCC != "CN" {
                if OfflineGeoIPDatabase.lookup(ipOrKey: ip)?.flag == "🇨🇳" {
                    return true
                }
            }
            return false
        }

        var collected: [(Int, Bool, STUNProbeNodeResult)] = []
        await withTaskGroup(of: (Int, Bool, STUNProbeNodeResult).self) { group in
            for (idx, srv) in servers.enumerated() {
                group.addTask {
                    if Task.isCancelled {
                        return (idx, srv.isDomestic, STUNProbeNodeResult(stunName: srv.name, stunServer: "\(srv.host):\(srv.port)", reflexiveIP: nil, latencyMs: nil, isRealISPLeak: false))
                    }
                    // 始终对 STUN 列表执行 IPv4 UDP 探测，避免双栈环境下将全部节点（含 IPv4 字面量）切到 IPv6 导致 IPv4 漏测
                    let probe = await withCheckedContinuation { (cont: CheckedContinuation<(reflexiveIP: String?, rttMs: Double?), Never>) in
                        DispatchQueue.global(qos: .utility).async {
                            cont.resume(returning: Self.queryServer(host: srv.host, port: srv.port, timeoutMs: 1450, allowIPv6: false))
                        }
                    }
                    let leaked = probe.reflexiveIP.map(isRealLeak) ?? false
                    let node = STUNProbeNodeResult(
                        stunName: srv.name,
                        stunServer: "\(srv.host):\(srv.port)",
                        reflexiveIP: probe.reflexiveIP,
                        latencyMs: probe.rttMs,
                        isRealISPLeak: leaked
                    )
                    return (idx, srv.isDomestic, node)
                }
            }
            for await row in group {
                collected.append(row)
            }
        }

        return evaluateSummary(
            collected: collected,
            knownDirectIPv4: cleanDirectV4,
            knownDirectIPv6: cleanDirectV6,
            proxyExitIP: proxyExitIP,
            proxyCountryCode: proxyCountryCode,
            hasProxyOrTUN: hasProxyOrTUN,
            generation: generation
        )
    }
}

// MARK: - Four-Target Independent System Route Observation Engine (Zero Port-Fallback Contamination)

enum ExitObservationState: String, Equatable, Sendable {
    case untested
    case checking
    case staleAfterNetworkChange
    case observedOverseas
    case observedDomesticDirect
    case observedDomesticProxied
    case directExposureRisk
    case restrictedRegionRisk
    case evidenceInsufficient
    case unreachable
}

struct AISplitExitLaneResult: Equatable, Sendable {
    var state: ExitObservationState = .untested
    var ip: String = ""
    var countryCode: String = ""
    var locationLabel: String = "尚未检测"
    var coloOrISP: String = ""
    var pathModeLabel: String = ""
    var sourceLabel: String = ""
    var rttMs: Double? = nil
    var level: InsightLevel = .notice
    var statusTag: String = "尚未检测"
    var isReady: Bool = false

    mutating func markChecking() {
        state = .checking
        statusTag = "检测中…"
        level = .notice
    }

    mutating func markStale() {
        guard isReady else { return }
        state = .staleAfterNetworkChange
        statusTag = "网络已变 · 待复测"
        level = .notice
    }
}

struct AISplitExitComparisonSnapshot: Equatable, Sendable {
    var chinaDirect = AISplitExitLaneResult(locationLabel: "点击「检查当前出口」获取")
    var cloudflareGlobal = AISplitExitLaneResult(locationLabel: "点击「检查当前出口」获取")
    var claudeWeb = AISplitExitLaneResult(locationLabel: "点击「检查当前出口」获取")
    var openAIChatGPT = AISplitExitLaneResult(locationLabel: "点击「检查当前出口」获取")
    var standbyLocalProxyHint: String = ""   // 仅作旁注提示「检测到本地端口 :7897 监听，但系统默认路由未启用」，绝不混入实际出口！
    var updatedAt: Date? = nil
    var generation: UInt64 = 0

    /// 兼容读取主 AI 出口（仅当 Claude 与 ChatGPT 均无风险时才视作无异常）
    var claudeAIHandshake: AISplitExitLaneResult {
        if claudeWeb.level == .anomaly { return claudeWeb }
        if openAIChatGPT.level == .anomaly { return openAIChatGPT }
        return claudeWeb.isReady ? claudeWeb : openAIChatGPT
    }

    mutating func markAllChecking() {
        chinaDirect.markChecking()
        cloudflareGlobal.markChecking()
        claudeWeb.markChecking()
        openAIChatGPT.markChecking()
    }

    mutating func markAllStale() {
        chinaDirect.markStale()
        cloudflareGlobal.markStale()
        claudeWeb.markStale()
        openAIChatGPT.markStale()
        updatedAt = nil
    }
}

enum AISplitExitProbeEngine {
    /// 统一的高风险不支持区域集合（Anthropic / OpenAI 明确限制区域）
    static let restrictedRegions: Set<String> = ["CN", "HK", "MO", "RU", "BY", "IR", "KP", "CU", "SY"]

    /// 四路独立并发观测：仅测试当前系统真实生效路由（系统路由表/TUN + 系统已启用代理），严禁使用未启用的备用本地端口冒充系统出口！
    nonisolated static func probeFourWaySystemRouteAsync(
        discoveredLocalPorts: [Int],
        hasSystemProxyOrTUN: Bool,
        generation: UInt64
    ) async -> AISplitExitComparisonSnapshot {
        let sysProxyArgs = CurlHTTPProbe.activeSystemProxyArg()
        let pathMode = !sysProxyArgs.isEmpty ? "系统代理" : (hasSystemProxyOrTUN ? "系统路由 / TUN" : "系统默认路由")

        async let cnTask = probeDomesticReferenceAsync(sysProxyArgs: sysProxyArgs, pathMode: pathMode)
        async let cfTask = probeSingleTraceTargetAsync(
            url: "https://1.1.1.1/cdn-cgi/trace",
            sourceTag: "1.1.1.1",
            sysProxyArgs: sysProxyArgs,
            pathMode: pathMode,
            isAITarget: false
        )
        async let claudeTask = probeSingleTraceTargetAsync(
            url: "https://claude.ai/cdn-cgi/trace",
            sourceTag: "claude.ai",
            sysProxyArgs: sysProxyArgs,
            pathMode: pathMode,
            isAITarget: true
        )
        async let openAITask = probeSingleTraceTargetAsync(
            url: "https://chatgpt.com/cdn-cgi/trace",
            sourceTag: "chatgpt.com",
            sysProxyArgs: sysProxyArgs,
            pathMode: pathMode,
            isAITarget: true
        )

        let (cn, cf, claude, openai) = await (cnTask, cfTask, claudeTask, openAITask)

        var snap = AISplitExitComparisonSnapshot()
        snap.chinaDirect = cn
        snap.cloudflareGlobal = cf
        snap.claudeWeb = claude
        snap.openAIChatGPT = openai
        snap.generation = generation
        snap.updatedAt = Date()

        // 仅使用本次同代次实测到的国内出口（且确认为 CN）作交叉核对，绝不拿旧缓存硬标 CN
        let freshCNIP = (cn.isReady && cn.countryCode == "CN" && STUNCodec.isPublicRoutableIP(cn.ip)) ? cn.ip : ""

        if !freshCNIP.isEmpty {
            if snap.claudeWeb.isReady, snap.claudeWeb.ip == freshCNIP {
                snap.claudeWeb.state = .directExposureRisk
                snap.claudeWeb.level = .anomaly
                snap.claudeWeb.statusTag = "直连暴露风险"
            }
            if snap.openAIChatGPT.isReady, snap.openAIChatGPT.ip == freshCNIP {
                snap.openAIChatGPT.state = .directExposureRisk
                snap.openAIChatGPT.level = .anomaly
                snap.openAIChatGPT.statusTag = "直连暴露风险"
            }
        }

        // 若国内参考站返回的 IP 与海外 AI 节点一致且非 CN，说明开启了全局代理导致国内流量绕行海外
        let refOverseasIP = !claude.ip.isEmpty && claude.countryCode != "CN" ? claude.ip : (!openai.ip.isEmpty && openai.countryCode != "CN" ? openai.ip : "")
        if snap.chinaDirect.isReady, !refOverseasIP.isEmpty, snap.chinaDirect.ip == refOverseasIP {
            snap.chinaDirect.state = .observedDomesticProxied
            snap.chinaDirect.level = .notice
            snap.chinaDirect.statusTag = "全局绕行代理"
        }

        // 旁注提示：若系统路径未走代理（不可达或直连暴露），但本地恰好存在监听中的代理端口，仅做文字提示，绝不篡改卡片状态！
        let aiUnprotected = (snap.claudeWeb.level == .anomaly || snap.openAIChatGPT.level == .anomaly)
        if aiUnprotected && !hasSystemProxyOrTUN, let firstPort = discoveredLocalPorts.first(where: { $0 > 0 }) {
            snap.standbyLocalProxyHint = "检测到本机端口 127.0.0.1:\(firstPort) 有代理程序监听，但系统代理与 TUN 均未启用，默认应用流量不会经过该端口。"
        }

        return snap
    }

    private nonisolated static func probeDomesticReferenceAsync(
        sysProxyArgs: [String],
        pathMode: String
    ) async -> AISplitExitLaneResult {
        if let res = await runCleanCurlAsync(
            url: "https://api.bilibili.com/x/web-interface/zone",
            extraArgs: sysProxyArgs,
            timeoutSec: 6.0,
            maxBytes: 4096
        ), res.statusCode == 200,
           let json = try? JSONSerialization.jsonObject(with: res.body) as? [String: Any],
           let dataObj = json["data"] as? [String: Any],
           let ip = dataObj["addr"] as? String,
           STUNCodec.isPublicRoutableIP(ip) {
            let country = (dataObj["country"] as? String) ?? ""
            let prov = (dataObj["province"] as? String) ?? ""
            let isp = (dataObj["isp"] as? String) ?? ""
            let isHKTWMO = prov.contains("香港") || prov.contains("澳门") || prov.contains("澳門") || prov.contains("台湾") || prov.contains("台灣")
            let isCN = (country.contains("中国") || country.uppercased() == "CN") && !isHKTWMO
            let cc: String = {
                if prov.contains("香港") { return "HK" }
                if prov.contains("澳门") || prov.contains("澳門") { return "MO" }
                if prov.contains("台湾") || prov.contains("台灣") { return "TW" }
                return isCN ? "CN" : ""
            }()
            let locText = isCN
                ? "🇨🇳 \(prov.isEmpty ? "中国内地" : prov)"
                : (isHKTWMO ? "🌐 \(prov)" : (country.isEmpty ? "🌐 未知地区" : "🌐 \(country)"))
            return AISplitExitLaneResult(
                state: isCN ? .observedDomesticDirect : .observedDomesticProxied,
                ip: ip,
                countryCode: cc,
                locationLabel: locText,
                coloOrISP: isp,
                pathModeLabel: pathMode,
                sourceLabel: "api.bilibili.com",
                rttMs: res.rttMs,
                level: isCN ? .normal : .notice,
                statusTag: isCN ? "国内出口" : "非国内出口",
                isReady: true
            )
        }

        if let res = await runCleanCurlAsync(
            url: "https://4.ipw.cn",
            extraArgs: sysProxyArgs,
            timeoutSec: 5.0,
            maxBytes: 256
        ), res.statusCode == 200 {
            let text = String(decoding: res.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if STUNCodec.isPublicRoutableIP(text) {
                let geo = OfflineGeoIPDatabase.lookup(ipOrKey: text)
                let isCN = geo?.flag == "🇨🇳"
                return AISplitExitLaneResult(
                    state: isCN ? .observedDomesticDirect : .evidenceInsufficient,
                    ip: text,
                    countryCode: isCN ? "CN" : "",
                    locationLabel: geo?.displayText ?? "已观测出口",
                    coloOrISP: pathMode,
                    pathModeLabel: pathMode,
                    sourceLabel: "4.ipw.cn",
                    rttMs: res.rttMs,
                    level: isCN ? .normal : .notice,
                    statusTag: isCN ? "国内出口" : "需核对归属",
                    isReady: true
                )
            }
        }

        return AISplitExitLaneResult(
            state: .unreachable,
            ip: "",
            countryCode: "",
            locationLabel: "国内参考站未响应",
            coloOrISP: "",
            pathModeLabel: pathMode,
            sourceLabel: "timeout",
            rttMs: nil,
            level: .notice,
            statusTag: "超时未知",
            isReady: true
        )
    }

    /// 评估单条 trace 原始结果（纯函数，可直接离线单元测试）
    nonisolated static func buildTraceLaneResult(
        parsed: (ip: String, loc: String, colo: String)?,
        httpStatus: Int,
        sourceTag: String,
        pathMode: String,
        rttMs: Double?,
        isAITarget: Bool
    ) -> AISplitExitLaneResult {
        guard httpStatus == 200, let parsed, STUNCodec.isPublicRoutableIP(parsed.ip) else {
            return AISplitExitLaneResult(
                state: .unreachable,
                ip: "",
                countryCode: "",
                locationLabel: "目标未响应或被阻断",
                coloOrISP: pathMode,
                pathModeLabel: pathMode,
                sourceLabel: sourceTag,
                rttMs: nil,
                level: isAITarget ? .anomaly : .notice,
                statusTag: "不可达 / 超时",
                isReady: true
            )
        }

        let cc = parsed.loc.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        // 缺少合法两位国家码时绝不判绿（Codex P0）
        guard cc.count == 2, cc.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }), cc != "XX", cc != "T1" else {
            return AISplitExitLaneResult(
                state: .evidenceInsufficient,
                ip: parsed.ip,
                countryCode: cc,
                locationLabel: "地区信息缺失",
                coloOrISP: parsed.colo.isEmpty ? pathMode : "边缘接入 \(parsed.colo)",
                pathModeLabel: pathMode,
                sourceLabel: sourceTag,
                rttMs: rttMs,
                level: .notice,
                statusTag: "地区未知",
                isReady: true
            )
        }

        let flag = NetworkDiagnosticsService.isoCountryFlag(cc)
        let locLabel = "\(flag) \(cc)"
        let coloText = parsed.colo.isEmpty ? pathMode : "边缘接入 \(parsed.colo)"

        if cc == "CN" {
            return AISplitExitLaneResult(
                state: .directExposureRisk,
                ip: parsed.ip,
                countryCode: cc,
                locationLabel: locLabel,
                coloOrISP: coloText,
                pathModeLabel: pathMode,
                sourceLabel: sourceTag,
                rttMs: rttMs,
                level: isAITarget ? .anomaly : .notice,
                statusTag: isAITarget ? "直连暴露风险" : "未走海外代理",
                isReady: true
            )
        }

        if restrictedRegions.contains(cc) {
            return AISplitExitLaneResult(
                state: .restrictedRegionRisk,
                ip: parsed.ip,
                countryCode: cc,
                locationLabel: locLabel,
                coloOrISP: coloText,
                pathModeLabel: pathMode,
                sourceLabel: sourceTag,
                rttMs: rttMs,
                level: isAITarget ? .anomaly : .notice,
                statusTag: "受限地区 (\(cc))",
                isReady: true
            )
        }

        return AISplitExitLaneResult(
            state: .observedOverseas,
            ip: parsed.ip,
            countryCode: cc,
            locationLabel: locLabel,
            coloOrISP: coloText,
            pathModeLabel: pathMode,
            sourceLabel: sourceTag,
            rttMs: rttMs,
            level: .normal,
            statusTag: isAITarget ? "已走海外出口" : "海外出口",
            isReady: true
        )
    }

    private nonisolated static func probeSingleTraceTargetAsync(
        url: String,
        sourceTag: String,
        sysProxyArgs: [String],
        pathMode: String,
        isAITarget: Bool
    ) async -> AISplitExitLaneResult {
        guard let res = await runCleanCurlAsync(
            url: url,
            extraArgs: sysProxyArgs,
            timeoutSec: 15.0,
            maxBytes: 2048
        ) else {
            return buildTraceLaneResult(
                parsed: nil,
                httpStatus: 0,
                sourceTag: sourceTag,
                pathMode: pathMode,
                rttMs: nil,
                isAITarget: isAITarget
            )
        }
        let parsed = parseCFTrace(res.body)
        return buildTraceLaneResult(
            parsed: parsed,
            httpStatus: res.statusCode,
            sourceTag: sourceTag,
            pathMode: pathMode,
            rttMs: res.rttMs,
            isAITarget: isAITarget
        )
    }

    nonisolated static func parseCFTrace(_ data: Data) -> (ip: String, loc: String, colo: String)? {
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("ip=") else { return nil }
        var ip = ""
        var loc = ""
        var colo = ""
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("ip=") {
                ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if line.hasPrefix("loc=") {
                loc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            } else if line.hasPrefix("colo=") {
                colo = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            }
        }
        guard STUNCodec.isPublicRoutableIP(ip) else {
            return nil
        }
        return (ip, loc, colo)
    }

    /// 洁净环境 curl 执行器：传 `-q` 禁用 `~/.curlrc`，清空进程继承的 `*_PROXY` 环境变量，不跟随跨域重定向，严格限制响应体积上限
    private nonisolated static func runCleanCurlAsync(
        url: String,
        extraArgs: [String],
        timeoutSec: Double,
        maxBytes: Int
    ) async -> (statusCode: Int, body: Data, rttMs: Double)? {
        if Task.isCancelled { return nil }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let marker = "\n__NM_CLEAN_TRACE__\n"
                var args: [String] = [
                    "-q", "-s", "-4",
                    "--max-redirs", "0",
                    "--max-filesize", "\(maxBytes)",
                    "--max-time", String(format: "%.1f", timeoutSec),
                    "-A", "Mozilla/5.0",
                    "-w", "\(marker)%{http_code}\t%{time_appconnect}\t%{time_starttransfer}\t%{time_total}",
                ]
                if extraArgs.isEmpty {
                    // 显式清空所有代理解析环境变量影响，确保 100% 反映内核路由表（如 utun 或物理默认网关）
                    args.append(contentsOf: ["--noproxy", "*"])
                } else {
                    args.append(contentsOf: extraArgs)
                }
                args.append(url)

                let cleanEnv: [String: String] = [
                    "PATH": "/usr/bin:/bin",
                    "LC_ALL": "C",
                ]
                guard let out = SafeProcessRunner.run(
                    executable: "/usr/bin/curl",
                    arguments: args,
                    environment: cleanEnv,
                    timeout: timeoutSec + 1.5,
                    maxStdoutBytes: maxBytes + 1024
                ), !out.timedOut else {
                    cont.resume(returning: nil)
                    return
                }

                let markerData = Data(marker.utf8)
                guard let r = out.stdout.range(of: markerData, options: .backwards) else {
                    cont.resume(returning: nil)
                    return
                }
                let body = out.stdout.subdata(in: 0..<r.lowerBound)
                let meta = String(decoding: out.stdout.subdata(in: r.upperBound..<out.stdout.count), as: UTF8.self)
                let parts = meta.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t").map(String.init)
                guard parts.count >= 4, let code = Int(parts[0]), code > 0 else {
                    cont.resume(returning: nil)
                    return
                }
                let appSec = Double(parts[1]) ?? 0
                let startSec = Double(parts[2]) ?? 0
                let totalSec = Double(parts[3]) ?? 0
                let rtt = (appSec > 0 && startSec > appSec + 0.002) ? (startSec - appSec) * 1000.0 : max(1.0, totalSec * 1000.0)
                cont.resume(returning: (code, body.prefix(maxBytes), rtt))
            }
        }
    }
}

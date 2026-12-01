import Darwin
import Foundation
import SystemConfiguration

// MARK: - Strict IPv4 / IPv6 / Proxy-Aware Native Curl Probe (Prevents Dual-Stack IPv6 Bypassing IPv4 TUN)

struct CurlProbeResult: Sendable {
    let data: Data
    let statusCode: Int
    let effectiveURL: URL?
    let remoteIP: String
    let localIP: String
    let handshakeMs: Double
    let totalMs: Double
}

enum CurlIPMode: Sendable {
    case v4Only
    case v6Only
    case dualStack
}

enum CurlHTTPProbe {
    static let chromeUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    /// 读取 macOS 当前启用的系统 HTTP / SOCKS5 代理（若用户处于系统代理模式而非 TUN 模式，自动附加给 curl）
    static func activeSystemProxyArg() -> [String] {
        guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return [] }
        if let httpsOn = dict[kCFNetworkProxiesHTTPSEnable as String] as? Int, httpsOn == 1,
           let host = dict[kCFNetworkProxiesHTTPSProxy as String] as? String, !host.isEmpty,
           let port = dict[kCFNetworkProxiesHTTPSPort as String] as? Int, port > 0 {
            return ["-x", "http://\(host):\(port)"]
        }
        if let httpOn = dict[kCFNetworkProxiesHTTPEnable as String] as? Int, httpOn == 1,
           let host = dict[kCFNetworkProxiesHTTPProxy as String] as? String, !host.isEmpty,
           let port = dict[kCFNetworkProxiesHTTPPort as String] as? Int, port > 0 {
            return ["-x", "http://\(host):\(port)"]
        }
        if let socksOn = dict[kCFNetworkProxiesSOCKSEnable as String] as? Int, socksOn == 1,
           let host = dict[kCFNetworkProxiesSOCKSProxy as String] as? String, !host.isEmpty,
           let port = dict[kCFNetworkProxiesSOCKSPort as String] as? Int, port > 0 {
            return ["--socks5-hostname", "\(host):\(port)"]
        }
        return []
    }

    private static let concurrencyLimiter = DispatchSemaphore(value: 20)

    static func fetch(
        _ urlStr: String,
        timeout: TimeInterval = 13.0,
        mode: CurlIPMode = .v4Only,
        cookie: String? = nil,
        maxBytes: Int = 180_000
    ) async -> CurlProbeResult? {
        // 使用受控并发信号量（上限 8 个并发 curl）防止全量体检瞬时派生数十个子进程与 GCD 线程膨胀
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                concurrencyLimiter.wait()
                defer { concurrencyLimiter.signal() }
                let res = fetchSync(urlStr, timeout: timeout, mode: mode, cookie: cookie, maxBytes: maxBytes)
                cont.resume(returning: res)
            }
        }
    }

    static func fetchSync(
        _ urlStr: String,
        timeout: TimeInterval = 13.0,
        mode: CurlIPMode = .v4Only,
        cookie: String? = nil,
        maxBytes: Int = 180_000
    ) -> CurlProbeResult? {
        let marker = "\n__NM_META_9F3A__\n"
        var args: [String] = [
            "-s", "-L", "--max-redirs", "5", "--compressed",
            "--max-time", String(format: "%.1f", timeout),
            "-A", chromeUA,
            "-H", "Accept-Language: en-US,en;q=0.9",
            "-H", "Accept: text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
            "-w", "\(marker)%{http_code}\t%{url_effective}\t%{remote_ip}\t%{local_ip}\t%{time_appconnect}\t%{time_connect}\t%{time_starttransfer}\t%{time_total}",
        ]
        switch mode {
        case .v4Only:
            args.append("-4")
            args.append(contentsOf: activeSystemProxyArg())
        case .v6Only:
            args.append("-6")
            args.append(contentsOf: activeSystemProxyArg())
        case .dualStack:
            args.append(contentsOf: activeSystemProxyArg())
        }
        if let cookie, !cookie.isEmpty {
            args.append(contentsOf: ["-b", cookie])
        }
        args.append(urlStr)

        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: args,
            timeout: timeout + 2.0
        ), !out.timedOut else {
            return nil
        }

        let markerData = Data(marker.utf8)
        guard let markerRange = out.stdout.range(of: markerData, options: .backwards) else {
            return nil
        }
        let rawBody = out.stdout.subdata(in: 0..<markerRange.lowerBound)
        let clippedBody = rawBody.count > maxBytes ? rawBody.prefix(maxBytes) : rawBody
        let metaData = out.stdout.subdata(in: markerRange.upperBound..<out.stdout.count)
        let metaStr = String(decoding: metaData, as: UTF8.self)

        let fields = metaStr.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t", omittingEmptySubsequences: false)
            .map(String.init)
        guard fields.count >= 8 else { return nil }

        let status = Int(fields[0]) ?? 0
        guard status > 0 else { return nil }
        let finalURL = URL(string: fields[1]) ?? URL(string: urlStr)
        let remoteIP = fields[2]
        let localIP = fields[3]
        let appConnectSec = Double(fields[4]) ?? 0
        let tcpConnectSec = Double(fields[5]) ?? 0
        let startTransferSec = Double(fields[6]) ?? 0
        let totalSec = Double(fields[7]) ?? 0

        // 剔除 TUN 客户端内部首次 Fake-IP DNS 5s 兜底等待：优先取 TLS 建立后首字节响应往返 RTT (startTransfer - appConnect)
        let rttSec: Double = {
            if appConnectSec > 0 && startTransferSec > appConnectSec + 0.003 {
                return startTransferSec - appConnectSec
            }
            if appConnectSec > 0 && appConnectSec < 3.5 {
                return appConnectSec
            }
            if totalSec > appConnectSec + 0.005 && appConnectSec > 3.5 {
                return totalSec - appConnectSec
            }
            return appConnectSec > 0 ? appConnectSec : (tcpConnectSec > 0 ? tcpConnectSec : totalSec)
        }()

        return CurlProbeResult(
            data: Data(clippedBody),
            statusCode: status,
            effectiveURL: finalURL,
            remoteIP: remoteIP,
            localIP: localIP,
            handshakeMs: max(1, rttSec * 1000.0),
            totalMs: max(1, totalSec * 1000.0)
        )
    }
}

// MARK: - 1. Native/Broadcast IP & DNSBL Blacklist Models (ping0.cc / IP.Check.Place)

struct IPNativenessInfo: Equatable, Sendable {
    var whoisCountryCode: String = ""       // RIR / RDAP 注册国代码（如 US / SG）
    var geoCountryCode: String = ""         // 实际落地国代码（如 US / HK）
    var netName: String = ""                // RDAP 网段名称（如 CLOUDFLARENET / CHINANET-SH）
    var isEvaluated: Bool = false

    var isNativeIP: Bool {
        guard !whoisCountryCode.isEmpty, !geoCountryCode.isEmpty else { return true }
        return whoisCountryCode.uppercased() == geoCountryCode.uppercased()
    }

    var badgeText: String {
        guard isEvaluated, !whoisCountryCode.isEmpty else { return "待核验" }
        if isNativeIP {
            return "原生 IP (\(whoisCountryCode))"
        } else {
            return "广播 IP (注册 \(whoisCountryCode) → 落地 \(geoCountryCode))"
        }
    }
}

struct DNSBLNodeItem: Identifiable, Equatable, Sendable {
    var id: String { provider }
    let provider: String
    let zone: String
    let category: String
    let isListed: Bool
    let returnCode: String
}

struct IPBlacklistAuditReport: Equatable, Sendable {
    var isCompleted: Bool = false
    var targetIP: String = ""
    var nativeness: IPNativenessInfo = IPNativenessInfo()
    var nodes: [DNSBLNodeItem] = []
    var hitCount: Int = 0
    var riskScore: Int = 0                  // 0...100 风控风险值（越低越干净，对齐 ping0 / Scamalytics 直觉）
    var riskLabel: String = "待检测"
    var level: InsightLevel = .notice
    var summaryText: String = "尚未执行全球 RBL 黑名单与原生性核验"
}

// MARK: - 2. Multi-Source IP & CDN Edge Waterfall Models (ip.skk.moe / ipcheck.ing)

struct MultiSourceIPItem: Identifiable, Equatable, Sendable {
    let id: String
    let sourceName: String
    let scopeLabel: String                  // "国内视角" / "海外视角" / "CDN 边缘"
    var isChecking: Bool = false
    var ip: String = "—"
    var locationAndISP: String = "待查询"
    var edgeMeta: String = ""               // 如 "POP: LAX · h2 · TLSv1.3"
    var latencyMs: Double? = nil
    var reachable: Bool = false
}

// MARK: - 3. Streaming & Regional Service Unlock Models (RegionRestrictionCheck)

enum UnlockState: String, Equatable, Sendable {
    case pending = "待检测"
    case unlocked = "完整解锁"
    case partial = "部分可用"
    case restricted = "区域受限"
    case blocked = "机房拦截"
    case failed = "不可达"

    var level: InsightLevel {
        switch self {
        case .unlocked: return .normal
        case .partial, .pending: return .notice
        case .restricted, .blocked, .failed: return .anomaly
        }
    }
}

struct StreamingUnlockItem: Identifiable, Equatable, Sendable {
    let id: String
    let serviceName: String
    let categoryLabel: String               // "国际流媒体" / "AI 平台" / "社媒与区域"
    let iconSymbol: String
    var isChecking: Bool = false
    var state: UnlockState = .pending
    var regionCode: String = ""             // 如 "US" / "JP" / "CN (送中)"
    var detailNote: String = "点击检测解锁状态"
    var latencyMs: Double? = nil
}

// MARK: - 4. Native UDP NAT Type & P2P Gaming Audit (RFC 3489 / RFC 5780)

struct NATTypeAuditReport: Equatable, Sendable {
    var isCompleted: Bool = false
    var natTypeTitle: String = "待检测"     // 如 "NAT 3 · 端口受限锥形 (Port-Restricted Cone)"
    var mappingBehavior: String = "—"       // Endpoint-Independent / Address-Dependent (Symmetric)
    var filteringBehavior: String = "—"     // Endpoint-Independent / Port-Restricted
    var localBoundPort: UInt16 = 0
    var mappedEndpoints: [String] = []      // 各 STUN 观测到的公网 IP:Port
    var consoleGrade: String = "—"          // "Switch: NAT B · PS5: Type 2"
    var p2pVerdict: String = "点击检测 UDP 映射行为与联机打洞友好度"
    var level: InsightLevel = .notice
}

// MARK: - 5. IPv6 Dual-Stack Readiness 10/10 (test-ipv6.com)

struct IPv6CheckCheckItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let passed: Bool
    let detail: String
}

struct IPv6ReadinessReport: Equatable, Sendable {
    var isCompleted: Bool = false
    var scoreOutOfTen: Int = 0              // 0...10
    var preferredProtocol: String = "—"     // "IPv6 优先 (Happy Eyeballs)" / "仅 IPv4"
    var ipv4RttMs: Double? = nil
    var ipv6RttMs: Double? = nil
    var publicIPv6: String = ""
    var checks: [IPv6CheckCheckItem] = []
    var headline: String = "待检测 IPv6 双栈就绪度"
    var level: InsightLevel = .notice
}

// MARK: - 6. Bandwidth & Bufferbloat Latency Under Load Grade (Waveform / Cloudflare)

struct BufferbloatSpeedReport: Equatable, Sendable {
    var isRunning: Bool = false
    var phaseText: String = "待测速（按需启动，约消耗 15~25 MB 流量）"
    var isCompleted: Bool = false

    var unloadedMedianMs: Double = 0
    var unloadedJitterMs: Double = 0
    var loadedDownloadMs: Double = 0
    var loadedUploadMs: Double = 0

    var downloadMbps: Double = 0
    var uploadMbps: Double = 0

    var grade: String = "—"                 // A+ / A / B / C / D / F
    var level: InsightLevel = .notice
    var gamingReady: Bool = false
    var videoCallReady: Bool = false
    var streaming4KReady: Bool = false
    var adviceText: String = "通过对比空载延迟与满载下载/上传时的排队延迟飙升幅度，诊断路由器是否存在 Bufferbloat 缓冲膨胀（打游戏突然跳 Ping 的元凶）。"

    var downloadDeltaMs: Double {
        max(0, loadedDownloadMs - unloadedMedianMs)
    }

    var uploadDeltaMs: Double {
        max(0, loadedUploadMs - unloadedMedianMs)
    }
}

// MARK: - Native All-in-One Probe Engines

enum IPAllInOneProbesEngine {
    static let defaultMultiSources: [MultiSourceIPItem] = [
        MultiSourceIPItem(id: "src_bili", sourceName: "哔哩哔哩 Zone", scopeLabel: "国内视角"),
        MultiSourceIPItem(id: "src_pconline", sourceName: "太平洋 IP 库", scopeLabel: "国内视角"),
        MultiSourceIPItem(id: "src_cf_v4", sourceName: "Cloudflare Edge", scopeLabel: "海外 CDN"),
        MultiSourceIPItem(id: "src_ipsb", sourceName: "IP.sb 全球库", scopeLabel: "海外视角"),
        MultiSourceIPItem(id: "src_ipinfo", sourceName: "IPInfo.io", scopeLabel: "海外视角"),
        MultiSourceIPItem(id: "src_chatgpt_pop", sourceName: "OpenAI 边缘 POP", scopeLabel: "AI 边缘"),
    ]

    static let defaultStreamingItems: [StreamingUnlockItem] = [
        StreamingUnlockItem(id: "ul_netflix", serviceName: "Netflix", categoryLabel: "国际流媒体", iconSymbol: "play.tv.fill"),
        StreamingUnlockItem(id: "ul_disney", serviceName: "Disney+", categoryLabel: "国际流媒体", iconSymbol: "sparkles.tv.fill"),
        StreamingUnlockItem(id: "ul_youtube", serviceName: "YouTube Premium", categoryLabel: "国际流媒体", iconSymbol: "play.rectangle.fill"),
        StreamingUnlockItem(id: "ul_prime", serviceName: "Prime Video", categoryLabel: "国际流媒体", iconSymbol: "film.stack.fill"),
        StreamingUnlockItem(id: "ul_tiktok", serviceName: "TikTok", categoryLabel: "国际流媒体", iconSymbol: "music.note.tv.fill"),
        StreamingUnlockItem(id: "ul_spotify", serviceName: "Spotify", categoryLabel: "国际流媒体", iconSymbol: "waveform.circle.fill"),
        StreamingUnlockItem(id: "ul_bili_hmt", serviceName: "Bilibili 港澳台", categoryLabel: "区域番剧", iconSymbol: "tv.badge.wifi"),
        StreamingUnlockItem(id: "ul_bahamut", serviceName: "动画疯 Bahamut", categoryLabel: "区域番剧", iconSymbol: "play.square.stack.fill"),
        StreamingUnlockItem(id: "ul_apple_ai", serviceName: "Apple Intelligence", categoryLabel: "Mac 与 AI", iconSymbol: "apple.logo"),
        StreamingUnlockItem(id: "ul_chatgpt", serviceName: "ChatGPT (Web+App)", categoryLabel: "AI 平台", iconSymbol: "brain.head.profile"),
        StreamingUnlockItem(id: "ul_claude", serviceName: "Claude AI", categoryLabel: "AI 平台", iconSymbol: "sparkles"),
        StreamingUnlockItem(id: "ul_gemini", serviceName: "Google Gemini", categoryLabel: "AI 平台", iconSymbol: "wand.and.stars"),
        StreamingUnlockItem(id: "ul_grok", serviceName: "Grok (xAI)", categoryLabel: "AI 平台", iconSymbol: "bolt.circle.fill"),
        StreamingUnlockItem(id: "ul_copilot", serviceName: "Copilot / Cursor", categoryLabel: "AI 编程", iconSymbol: "chevron.left.forwardslash.chevron.right"),
        StreamingUnlockItem(id: "ul_steam", serviceName: "Steam 商店区服", categoryLabel: "游戏与社媒", iconSymbol: "gamecontroller.fill"),
        StreamingUnlockItem(id: "ul_reddit", serviceName: "Reddit 风控", categoryLabel: "游戏与社媒", iconSymbol: "bubble.left.and.bubble.right.fill"),
    ]

    private static let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    // MARK: 1. Native/Broadcast RDAP + DNSBL Reverse Lookup

    static func evaluateBlacklistAndNativeness(
        targetIP: String,
        geoCountryCode: String,
        isHosting: Bool,
        isProxyFlagged: Bool
    ) async -> IPBlacklistAuditReport {
        guard targetIP.contains(".") else {
            return IPBlacklistAuditReport(
                isCompleted: true,
                targetIP: targetIP,
                summaryText: "未获取到有效公网 IPv4 地址，无法执行 RBL 黑名单反查"
            )
        }

        async let rdapTask = fetchRDAPCountryAndNetName(ip: targetIP)
        async let rblTask = checkDNSBLZones(ipv4: targetIP)

        let (rdapCountry, rdapNetName) = await rdapTask
        let nodes = await rblTask

        let nativeness = IPNativenessInfo(
            whoisCountryCode: rdapCountry,
            geoCountryCode: geoCountryCode,
            netName: rdapNetName,
            isEvaluated: !rdapCountry.isEmpty
        )

        let hits = nodes.filter(\.isListed)
        var risk = 8
        if isHosting { risk += 26 }
        if isProxyFlagged { risk += 22 }
        if nativeness.isEvaluated && !nativeness.isNativeIP { risk += 14 }
        risk += hits.count * 20
        risk = min(100, max(3, risk))

        let (label, lvl): (String, InsightLevel) = {
            if risk <= 20 && hits.isEmpty {
                return ("极度纯净 (\(risk)/100) · 零黑名单", .normal)
            } else if risk <= 52 && hits.isEmpty {
                return ("常规机房/轻度共享 (\(risk)/100) · 零黑名单", .normal)
            } else if hits.isEmpty {
                return ("中度风控 (\(risk)/100) · 共享出口痕迹明显", .notice)
            } else {
                return ("高危拉黑 (\(risk)/100) · 命中 \(hits.count) 个安全黑名单", .anomaly)
            }
        }()

        let summary: String = {
            if hits.isEmpty {
                let natDesc = nativeness.isEvaluated
                    ? (nativeness.isNativeIP ? "WHOIS 注册地与落地一致（原生 IP）" : "WHOIS 注册在 \(nativeness.whoisCountryCode) 而落地在 \(geoCountryCode)（BGP 广播 IP）")
                    : "已完成 6 大反滥用组织实时核验"
                return "当前出口未出现在 Spamhaus / SpamCop / Barracuda / SORBS / DroneBL / Tor 黑名单库中；\(natDesc)。"
            } else {
                let names = hits.map(\.provider).joined(separator: "、")
                return "当前出口 IP 被 \(names) 标记为垃圾邮件/扫描或恶意代理源，极易遭遇 Cloudflare 五秒盾验证码或服务封号，建议切换节点。"
            }
        }()

        return IPBlacklistAuditReport(
            isCompleted: true,
            targetIP: targetIP,
            nativeness: nativeness,
            nodes: nodes,
            hitCount: hits.count,
            riskScore: risk,
            riskLabel: label,
            level: lvl,
            summaryText: summary
        )
    }

    private static func fetchRDAPCountryAndNetName(ip: String) async -> (country: String, netName: String) {
        let endpoints = [
            "https://rdap.org/ip/\(ip)",
            "https://rdap.apnic.net/ip/\(ip)",
            "https://rdap.arin.net/registry/ip/\(ip)",
        ]
        for ep in endpoints {
            guard let res = await CurlHTTPProbe.fetch(ep, timeout: 12.0, mode: .v4Only, maxBytes: 32_768),
                  (200...299).contains(res.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any] else {
                continue
            }
            var country = ((json["country"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let name = ((json["name"] as? String) ?? (json["handle"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if country.isEmpty, let port43 = json["port43"] as? String {
                if port43.contains("arin") { country = "US" }
            }
            if !country.isEmpty || !name.isEmpty {
                return (country, name)
            }
        }
        return ("", "")
    }

    private static func checkDNSBLZones(ipv4: String) async -> [DNSBLNodeItem] {
        let octets = ipv4.split(separator: ".")
        guard octets.count == 4 else { return [] }
        let reversedIP = octets.reversed().joined(separator: ".")

        let zones: [(provider: String, zone: String, category: String)] = [
            ("Spamhaus ZEN", "zen.spamhaus.org", "反垃圾与僵尸网络"),
            ("SpamCop BL", "bl.spamcop.net", "恶意发信与滥用源"),
            ("Barracuda RBL", "b.barracudacentral.org", "梭子鱼全球信誉库"),
            ("SORBS DNSBL", "dnsbl.sorbs.net", "开放代理与肉鸡库"),
            ("DroneBL", "dnsbl.dronebl.org", "CC 攻击与扫描源"),
            ("Tor Exit List", "tor.dan.me.uk", "洋葱路由出口节点"),
        ]

        var results: [DNSBLNodeItem] = []
        await withTaskGroup(of: (Int, DNSBLNodeItem).self) { group in
            for (idx, z) in zones.enumerated() {
                group.addTask {
                    let qname = "\(reversedIP).\(z.zone)"
                    let resolved = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                        DispatchQueue.global(qos: .utility).async {
                            cont.resume(returning: resolveIPv4A(hostname: qname))
                        }
                    }
                    // 注意：127.255.255.x 代表上游公共 DNS 被限流拒绝查询，并非命中黑名单；真实命中码为 127.0.0.x / 127.0.1.x
                    let isRealHit: Bool = {
                        guard let code = resolved, code.hasPrefix("127.") else { return false }
                        if code.hasPrefix("127.255.") { return false }
                        return true
                    }()
                    let item = DNSBLNodeItem(
                        provider: z.provider,
                        zone: z.zone,
                        category: z.category,
                        isListed: isRealHit,
                        returnCode: isRealHit ? (resolved ?? "") : "Clean"
                    )
                    return (idx, item)
                }
            }
            var indexed: [(Int, DNSBLNodeItem)] = []
            for await pair in group { indexed.append(pair) }
            indexed.sort { $0.0 < $1.0 }
            results = indexed.map(\.1)
        }
        return results
    }

    private static func resolveIPv4A(hostname: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &res) == 0, let first = res else {
            return nil
        }
        defer { freeaddrinfo(first) }
        var addr = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buf)
    }

    // MARK: 2. Multi-Source IP & CDN Edge Waterfall (ip.skk.moe)

    static func probeSingleMultiSource(_ base: MultiSourceIPItem) async -> MultiSourceIPItem {
        var item = base
        item.isChecking = false

        switch base.id {
        case "src_bili":
            guard let res = await CurlHTTPProbe.fetch("https://api.bilibili.com/x/web-interface/zone", timeout: 8.0, mode: .v4Only, maxBytes: 8192),
                  res.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
                  let d = json["data"] as? [String: Any] else {
                item.locationAndISP = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            item.reachable = true
            item.ip = (d["addr"] as? String) ?? "—"
            let country = (d["country"] as? String) ?? ""
            let prov = (d["province"] as? String) ?? ""
            let city = (d["city"] as? String) ?? ""
            let isp = (d["isp"] as? String) ?? ""
            item.locationAndISP = [country, prov, city, isp].filter { !$0.isEmpty }.joined(separator: " · ")
            item.edgeMeta = "国内直连校准源"
            return item

        case "src_pconline":
            guard let res = await CurlHTTPProbe.fetch("https://whois.pconline.com.cn/ipJson.jsp?json=true", timeout: 8.0, mode: .v4Only, maxBytes: 8192),
                  res.statusCode == 200 else {
                item.locationAndISP = "连接超时"
                return item
            }
            let gbkEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            let str = String(data: res.data, encoding: String.Encoding(rawValue: gbkEnc)) ?? String(decoding: res.data, as: UTF8.self)
            if let start = str.firstIndex(of: "{"), let end = str.lastIndex(of: "}"),
               let subData = String(str[start...end]).data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: subData) as? [String: Any] {
                item.latencyMs = res.handshakeMs
                item.reachable = true
                item.ip = (json["ip"] as? String) ?? "—"
                item.locationAndISP = ((json["addr"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                item.edgeMeta = "电信/联通/移动分省库"
            } else {
                item.locationAndISP = "解析失败"
            }
            return item

        case "src_cf_v4":
            guard let res = await CurlHTTPProbe.fetch("https://1.1.1.1/cdn-cgi/trace", timeout: 12.0, mode: .v4Only, maxBytes: 4096) else {
                item.locationAndISP = "连接超时"
                return item
            }
            let kv = parseKV(String(decoding: res.data, as: UTF8.self))
            item.latencyMs = res.handshakeMs
            item.reachable = !kv.isEmpty
            item.ip = kv["ip"] ?? "—"
            let loc = kv["loc"] ?? ""
            let colo = kv["colo"] ?? "—"
            let httpVer = kv["http"] ?? ""
            let tlsVer = kv["tls"] ?? ""
            item.locationAndISP = "\(flag(loc)) \(loc) · Cloudflare Anycast"
            item.edgeMeta = "POP: \(colo) · \(httpVer) · \(tlsVer)"
            return item

        case "src_ipsb":
            guard let res = await CurlHTTPProbe.fetch("https://api.ip.sb/geoip", timeout: 12.0, mode: .v4Only, maxBytes: 8192),
                  let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any] else {
                item.locationAndISP = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            item.reachable = true
            item.ip = (json["ip"] as? String) ?? "—"
            let cc = (json["country_code"] as? String) ?? ""
            let country = (json["country"] as? String) ?? ""
            let isp = (json["isp"] as? String) ?? (json["organization"] as? String) ?? ""
            let asn = json["asn"].map { "AS\($0)" } ?? ""
            item.locationAndISP = "\(flag(cc)) \(country) · \(isp)"
            item.edgeMeta = asn
            return item

        case "src_ipinfo":
            guard let res = await CurlHTTPProbe.fetch("https://ipinfo.io/json", timeout: 12.0, mode: .v4Only, maxBytes: 8192),
                  let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any] else {
                item.locationAndISP = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            item.reachable = true
            item.ip = (json["ip"] as? String) ?? "—"
            let cc = (json["country"] as? String) ?? ""
            let city = (json["city"] as? String) ?? ""
            let org = (json["org"] as? String) ?? ""
            item.locationAndISP = "\(flag(cc)) \(cc) \(city) · \(org)"
            item.edgeMeta = (json["timezone"] as? String) ?? ""
            return item

        case "src_chatgpt_pop":
            guard let res = await CurlHTTPProbe.fetch("https://chatgpt.com/cdn-cgi/trace", timeout: 13.0, mode: .v4Only, maxBytes: 4096) else {
                item.locationAndISP = "连接超时"
                return item
            }
            let kv = parseKV(String(decoding: res.data, as: UTF8.self))
            item.latencyMs = res.handshakeMs
            item.reachable = !kv.isEmpty
            item.ip = kv["ip"] ?? "—"
            let loc = kv["loc"] ?? ""
            let colo = kv["colo"] ?? "—"
            let sni = kv["sni"] ?? "—"
            item.locationAndISP = "\(flag(loc)) \(loc) · OpenAI Edge"
            item.edgeMeta = "POP: \(colo) · SNI: \(sni)"
            return item

        default:
            return item
        }
    }

    // MARK: 3. Streaming & Regional Service Unlock Check (RegionRestrictionCheck)

    static func probeSingleStreamingUnlock(_ base: StreamingUnlockItem) async -> StreamingUnlockItem {
        var item = base
        item.isChecking = false

        switch base.id {
        case "ul_netflix":
            // 对标 RegionRestrictionCheck：并发检测第三方版权剧 (70143836 绝命毒师) 与 Netflix 自制剧 (80018499)
            // 注意：Netflix SSR 页面达 1.97MB 且底部字典自带多语言错误翻译词条，因此使用 UTF8.self 解码前 32KB <head> 校验真实状态码与 <title>
            async let nonOrig = CurlHTTPProbe.fetch("https://www.netflix.com/title/70143836", timeout: 16.0, mode: .v4Only, maxBytes: 32_768)
            async let orig = CurlHTTPProbe.fetch("https://www.netflix.com/title/80018499", timeout: 16.0, mode: .v4Only, maxBytes: 32_768)
            let (rNon, rOrig) = await (nonOrig, orig)

            guard let primaryResp = rNon ?? rOrig else {
                item.state = .failed
                item.detailNote = "连接超时，未配置 Netflix 代理分流"
                return item
            }
            item.latencyMs = primaryResp.handshakeMs

            let isPlayablePage: (CurlProbeResult?) -> Bool = { res in
                guard let res, res.statusCode == 200 else { return false }
                let headHTML = String(decoding: res.data.prefix(8192), as: UTF8.self)
                if headHTML.contains("NSES-404") || headHTML.contains("Not Available</title>") || headHTML.contains("Page Not Found") {
                    return false
                }
                return true
            }

            let bestHit = isPlayablePage(rNon) ? rNon : rOrig
            let headHTML = bestHit.map { String(decoding: $0.data.prefix(16_384), as: UTF8.self) } ?? ""
            let region = extractNetflixRegion(from: bestHit?.effectiveURL, html: headHTML)

            if isPlayablePage(rNon) {
                item.state = .unlocked
                item.regionCode = region.isEmpty ? "US" : region
                item.detailNote = "支持非自制第三方版权片库与自制剧 (\(flag(item.regionCode)) \(item.regionCode))"
            } else if isPlayablePage(rOrig) {
                item.state = .partial
                item.regionCode = region
                item.detailNote = "仅解锁 Netflix 自制剧 (Originals Only)"
            } else if primaryResp.statusCode == 403 {
                item.state = .blocked
                item.detailNote = "当前出口被识别为代理/IDC 机房受限 (HTTP 403)"
            } else {
                item.state = .restricted
                item.detailNote = "当前区域不支持服务 (HTTP \(primaryResp.statusCode))"
            }
            return item

        case "ul_disney":
            guard let res = await CurlHTTPProbe.fetch("https://www.disneyplus.com/", timeout: 14.0, mode: .v4Only, maxBytes: 32_768) else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            let finalURL = res.effectiveURL?.absoluteString.lowercased() ?? ""
            let body = String(decoding: res.data.prefix(24_000), as: UTF8.self).lowercased()
            if finalURL.contains("unavailable") || finalURL.contains("preview") || body.contains("not available in your region") {
                item.state = .restricted
                item.detailNote = "出口所在地区未开通或机房 IP 受限"
            } else if (200...399).contains(res.statusCode) {
                item.state = .unlocked
                let reg = extractURLPathRegion(res.effectiveURL)
                item.regionCode = reg.isEmpty ? "Available" : reg
                item.detailNote = "Disney+ 流媒体区正常解锁"
            } else {
                item.state = .blocked
                item.detailNote = "访问被拦截 (HTTP \(res.statusCode))"
            }
            return item

        case "ul_youtube":
            guard let res = await CurlHTTPProbe.fetch(
                "https://www.youtube.com/premium",
                timeout: 14.0,
                mode: .v4Only,
                cookie: "CONSENT=YES+cb.20210720-07-p0.en+FX+410",
                maxBytes: 120_000
            ) else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            let html = String(decoding: res.data, as: UTF8.self)
            let gl = extractRegexGroup(in: html, pattern: #""INNERTUBE_CONTEXT_GL":"([A-Z]{2})""#)
                ?? extractRegexGroup(in: html, pattern: #""countryCode":"([A-Z]{2})""#) ?? ""

            if html.contains("YouTube Premium is not available in your country") || html.contains("在您所在的国家/地区无法使用") {
                if gl == "CN" {
                    item.state = .restricted
                    item.regionCode = "CN (送中)"
                    item.detailNote = "该出口 IP 被 Google 定位为中国大陆（送中 IP）"
                } else {
                    item.state = .restricted
                    item.regionCode = gl
                    item.detailNote = "出口所在地区未开通 YouTube Premium"
                }
            } else if res.statusCode == 200 {
                if gl == "CN" {
                    item.state = .restricted
                    item.regionCode = "CN (送中)"
                    item.detailNote = "Google 将该代理节点识别为 CN（送中）"
                } else {
                    item.state = .unlocked
                    item.regionCode = gl.isEmpty ? "Available" : gl
                    item.detailNote = "YouTube Premium 会员与后台播放完整可用 (\(flag(gl)) \(gl))"
                }
            } else {
                item.state = .failed
                item.detailNote = "HTTP \(res.statusCode)"
            }
            return item

        case "ul_tiktok":
            guard let res = await CurlHTTPProbe.fetch("https://www.tiktok.com/", timeout: 14.0, mode: .v4Only, maxBytes: 120_000) else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            let html = String(decoding: res.data, as: UTF8.self)
            let reg = (extractRegexGroup(in: html, pattern: #""region":"([A-Z]{2})""#)
                ?? extractRegexGroup(in: html, pattern: #""priority_region":"([A-Z]{2})""#) ?? "").uppercased()
            if ["CN", "HK", "IN", "RU"].contains(reg) {
                item.state = .restricted
                item.regionCode = reg
                item.detailNote = "当前落地 (\(reg)) 处于 TikTok 停服或锁区范围"
            } else if (200...399).contains(res.statusCode) {
                item.state = .unlocked
                item.regionCode = reg.isEmpty ? "Available" : reg
                item.detailNote = reg.isEmpty ? "网页与推荐流正常访问" : "区域正常解锁 (\(flag(reg)) \(reg))"
            } else {
                item.state = .blocked
                item.detailNote = "HTTP \(res.statusCode)"
            }
            return item

        case "ul_spotify":
            // 直接探测 open.spotify.com 避免 www.spotify.com 跨域名 301 触发两次冷启动 DNS 解析耗时翻倍
            guard let res = await CurlHTTPProbe.fetch("https://open.spotify.com/robots.txt", timeout: 14.0, mode: .v4Only, maxBytes: 8192) else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            if (200...399).contains(res.statusCode) {
                item.state = .unlocked
                item.regionCode = "Available"
                item.detailNote = "Spotify 流媒体服务区完整解锁"
            } else {
                item.state = .restricted
                item.detailNote = "当前区域受限 (HTTP \(res.statusCode))"
            }
            return item

        case "ul_bili_hmt":
            let testURL = "https://api.bilibili.com/pgc/player/web/playurl?avid=18281381&cid=29892777&qn=0&type=&otype=json&ep_id=183799&fourk=1&fnver=0&fnval=16"
            guard let res = await CurlHTTPProbe.fetch(testURL, timeout: 8.0, mode: .v4Only, maxBytes: 8192),
                  let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
                  let code = json["code"] as? Int else {
                item.state = .failed
                item.detailNote = "接口超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            if code == 0 {
                item.state = .unlocked
                item.regionCode = "HK/MO/TW"
                item.detailNote = "可直看哔哩哔哩港澳台限定番剧"
            } else {
                item.state = .restricted
                item.regionCode = "大陆直连"
                item.detailNote = "默认走大陆直连（仅专门配置港澳台番剧分流时解锁）"
            }
            return item

        case "ul_chatgpt":
            async let webTrace = CurlHTTPProbe.fetch("https://chatgpt.com/cdn-cgi/trace", timeout: 14.0, mode: .v4Only, maxBytes: 4096)
            async let iosRoot = CurlHTTPProbe.fetch("https://ios.chat.openai.com/", timeout: 14.0, mode: .v4Only, maxBytes: 16_384)
            let (wRes, iRes) = await (webTrace, iosRoot)

            guard let wRes else {
                item.state = .failed
                item.detailNote = "无法连接 chatgpt.com"
                return item
            }
            item.latencyMs = wRes.handshakeMs
            let kv = parseKV(String(decoding: wRes.data, as: UTF8.self))
            let loc = (kv["loc"] ?? "").uppercased()
            let blockedLocs: Set<String> = ["CN", "HK", "MO", "RU", "BY", "IR", "KP", "CU", "SY"]
            if blockedLocs.contains(loc) {
                item.state = .restricted
                item.regionCode = loc
                item.detailNote = "出口位于受限地区 (\(loc))，需配置美/日/新等分流"
                return item
            }

            if let iRes {
                let iBody = String(decoding: iRes.data, as: UTF8.self).lowercased()
                let explicitlyDisallowed = iBody.contains("disallowed isp")
                    || iBody.contains("unsupported_country")
                    || iBody.contains("unable to load site")
                    || iBody.contains("something went wrong. you may be connected to a disallowed isp")
                if explicitlyDisallowed {
                    item.state = .partial
                    item.regionCode = loc
                    item.detailNote = "网页可用，但原生 App 接口提示 Disallowed ISP"
                } else {
                    item.state = .unlocked
                    item.regionCode = loc
                    item.detailNote = "Web 网页端与客户端双端完整解锁 (\(flag(loc)) \(loc))"
                }
            } else {
                item.state = .unlocked
                item.regionCode = loc
                item.detailNote = "ChatGPT 区域正常解锁 (\(flag(loc)) \(loc))"
            }
            return item

        case "ul_claude":
            guard let res = await CurlHTTPProbe.fetch("https://claude.ai/cdn-cgi/trace", timeout: 14.0, mode: .v4Only, maxBytes: 4096) else {
                item.state = .failed
                item.detailNote = "无法连接 claude.ai"
                return item
            }
            item.latencyMs = res.handshakeMs
            let kv = parseKV(String(decoding: res.data, as: UTF8.self))
            let loc = (kv["loc"] ?? "").uppercased()
            let blockedLocs: Set<String> = ["CN", "HK", "MO", "RU", "BY", "IR", "KP"]
            if blockedLocs.contains(loc) {
                item.state = .restricted
                item.regionCode = loc
                item.detailNote = "出口落在了受限地区 (\(loc))，易被拒或封号"
            } else {
                item.state = .unlocked
                item.regionCode = loc
                item.detailNote = "Claude 区域完整解锁 (\(flag(loc)) \(loc))"
            }
            return item

        case "ul_gemini":
            guard let res = await CurlHTTPProbe.fetch("https://gemini.google.com/", timeout: 14.0, mode: .v4Only, maxBytes: 120_000) else {
                item.state = .failed
                item.detailNote = "无法连接 gemini.google.com"
                return item
            }
            item.latencyMs = res.handshakeMs
            let finalURL = res.effectiveURL?.absoluteString.lowercased() ?? ""
            let html = String(decoding: res.data, as: UTF8.self)
            if finalURL.contains("/faq") || html.contains("isn't currently supported in your country") {
                item.state = .restricted
                item.detailNote = "出口所在地区不支持 Gemini（如 HK/CN）"
            } else if (200...399).contains(res.statusCode) {
                let reg = extractRegexGroup(in: html, pattern: #",2,1,200,"([A-Z]{3})""#) ?? "OK"
                item.state = .unlocked
                item.regionCode = reg == "OK" ? "Available" : reg
                item.detailNote = "Google Gemini 对话服务完整解锁"
            } else {
                item.state = .blocked
                item.detailNote = "HTTP \(res.statusCode)"
            }
            return item

        case "ul_prime":
            guard let res = await CurlHTTPProbe.fetch("https://www.primevideo.com/", timeout: 13.0, mode: .v4Only, maxBytes: 48_000) else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            let html = String(decoding: res.data, as: UTF8.self)
            let terr = (extractRegexGroup(in: html, pattern: #""currentTerritory":"([A-Z]{2})""#) ?? "").uppercased()
            if res.statusCode == 403 || html.lowercased().contains("vpn") && html.lowercased().contains("blocked") {
                item.state = .blocked
                item.detailNote = "出口被识别为代理机房受限"
            } else if (200...399).contains(res.statusCode) {
                if terr == "CN" {
                    item.state = .restricted
                    item.regionCode = "CN"
                    item.detailNote = "当前区域未开通 Prime Video"
                } else {
                    item.state = .unlocked
                    item.regionCode = terr.isEmpty ? "Available" : terr
                    item.detailNote = terr.isEmpty ? "Amazon Prime Video 正常解锁" : "Prime Video 区域解锁 (\(flag(terr)) \(terr))"
                }
            } else {
                item.state = .restricted
                item.detailNote = "HTTP \(res.statusCode)"
            }
            return item

        case "ul_bahamut":
            // 先通过 ani.gamer.com.tw/cdn-cgi/trace 零人机验证读取巴哈姆特边缘判定的真实地区，若为 TW 再复核动画疯接口
            guard let traceRes = await CurlHTTPProbe.fetch("https://ani.gamer.com.tw/cdn-cgi/trace", timeout: 12.0, mode: .v4Only, maxBytes: 4096) else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = traceRes.handshakeMs
            let kv = parseKV(String(decoding: traceRes.data, as: UTF8.self))
            let loc = (kv["loc"] ?? "").uppercased()
            if loc == "TW" {
                if let devRes = await CurlHTTPProbe.fetch("https://ani.gamer.com.tw/ajax/getdeviceid.php", timeout: 10.0, mode: .v4Only, maxBytes: 4096),
                   let devJSON = try? JSONSerialization.jsonObject(with: devRes.data) as? [String: Any],
                   let devID = devJSON["deviceid"] as? String, !devID.isEmpty,
                   let tokRes = await CurlHTTPProbe.fetch("https://ani.gamer.com.tw/ajax/token.php?adID=0&sn=37783&device=\(devID)", timeout: 10.0, mode: .v4Only, maxBytes: 4096) {
                    let tokText = String(decoding: tokRes.data, as: UTF8.self)
                    if tokText.contains("animeSn") {
                        item.state = .unlocked
                        item.regionCode = "TW"
                        item.detailNote = "巴哈姆特动画疯台湾正版番剧完整解锁 (🇹🇼 TW)"
                        return item
                    } else if tokText.contains("error") {
                        item.state = .blocked
                        item.regionCode = "TW (机房受限)"
                        item.detailNote = "虽为台湾出口，但该机房 IP 被动画疯风控拦截"
                        return item
                    }
                }
                item.state = .unlocked
                item.regionCode = "TW"
                item.detailNote = "巴哈姆特台湾区边缘可达 (🇹🇼 TW)"
            } else {
                item.state = .restricted
                item.regionCode = loc.isEmpty ? "非台湾" : "\(loc) (非台区)"
                item.detailNote = loc.isEmpty
                    ? "需配置台湾原生/解锁节点方可观看动画疯"
                    : "当前出口位于 \(flag(loc)) \(loc)，动画疯仅限台湾 IP 播放"
            }
            return item

        case "ul_apple_ai":
            guard let res = await CurlHTTPProbe.fetch("https://gspe1-ssl.ls.apple.com/pep/gcc", timeout: 9.0, mode: .v4Only, maxBytes: 512) else {
                item.state = .failed
                item.detailNote = "Apple 地理服务连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            let gcc = String(decoding: res.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let cleanCC = (gcc.count == 2 && gcc.allSatisfy(\.isLetter)) ? gcc : ""
            if cleanCC == "CN" || cleanCC == "HK" {
                item.state = .restricted
                item.regionCode = cleanCC
                item.detailNote = "Apple 地理服务判定为 \(cleanCC)，外版 Apple Intelligence 云端协同受限"
            } else if !cleanCC.isEmpty && res.statusCode == 200 {
                item.state = .unlocked
                item.regionCode = cleanCC
                item.detailNote = "Apple 地理判定为 \(flag(cleanCC)) \(cleanCC)，支持 Apple Intelligence 网络条件"
            } else {
                item.state = .partial
                item.detailNote = "HTTP \(res.statusCode)"
            }
            return item

        case "ul_grok":
            guard let res = await CurlHTTPProbe.fetch("https://grok.com/cdn-cgi/trace", timeout: 12.0, mode: .v4Only, maxBytes: 4096) else {
                item.state = .failed
                item.detailNote = "无法连接 grok.com"
                return item
            }
            item.latencyMs = res.handshakeMs
            let kv = parseKV(String(decoding: res.data, as: UTF8.self))
            let loc = (kv["loc"] ?? "").uppercased()
            let blocked: Set<String> = ["CN", "RU", "BY", "IR", "KP"]
            if blocked.contains(loc) {
                item.state = .restricted
                item.regionCode = loc
                item.detailNote = "Grok 在当前出口区域 (\(loc)) 受限"
            } else if !loc.isEmpty {
                item.state = .unlocked
                item.regionCode = loc
                item.detailNote = "xAI Grok 对话服务区域正常 (\(flag(loc)) \(loc))"
            } else {
                item.state = .partial
                item.detailNote = "边缘可达 (HTTP \(res.statusCode))"
            }
            return item

        case "ul_copilot":
            guard let res = await CurlHTTPProbe.fetch("https://api.githubcopilot.com/_ping", timeout: 10.0, mode: .v4Only, maxBytes: 2048) else {
                item.state = .failed
                item.detailNote = "无法连接 GitHub Copilot API"
                return item
            }
            item.latencyMs = res.handshakeMs
            if res.statusCode == 200 {
                item.state = .unlocked
                item.regionCode = "API OK"
                item.detailNote = String(format: "AI 编程补全流式网关直通 (%.0f ms)", res.handshakeMs)
            } else if res.statusCode == 403 || res.statusCode == 451 {
                item.state = .blocked
                item.detailNote = "出口被 GitHub Copilot API 策略拦截 (HTTP \(res.statusCode))"
            } else {
                item.state = .partial
                item.detailNote = "HTTP \(res.statusCode)"
            }
            return item

        case "ul_steam":
            let steamProbe = await probeSteamStoreRegion()
            guard steamProbe.reachable else {
                item.state = .failed
                item.detailNote = "无法连接 Steam 商店"
                return item
            }
            item.latencyMs = steamProbe.ms
            let cc = steamProbe.countryCode
            item.state = .unlocked
            item.regionCode = cc.isEmpty ? "Global" : cc
            item.detailNote = cc.isEmpty ? "Steam 商店正常访问" : "Steam 默认定价/货币区识别为 \(flag(cc)) \(cc)"
            return item

        case "ul_reddit":
            // 使用轻量 robots.txt (538B)：机房若被 Reddit 拉黑同样返回 403 Blocked by network security，且免去下载 600KB HTML
            guard let res = await CurlHTTPProbe.fetch("https://www.reddit.com/robots.txt", timeout: 14.0, mode: .v4Only, maxBytes: 8192) else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = res.handshakeMs
            let html = String(decoding: res.data, as: UTF8.self).lowercased()
            if res.statusCode == 200 && !html.contains("blocked by network security") && !html.contains("whoa there, pardner") {
                item.state = .unlocked
                item.regionCode = "Clean"
                item.detailNote = "未被 Reddit 安全策略拦截（出口纯净度良好）"
            } else if res.statusCode == 403 || res.statusCode == 429 || html.contains("blocked by network security") {
                item.state = .blocked
                item.regionCode = "Blocked"
                item.detailNote = "该机房 IP 段被 Reddit 标记为代理安全拦截"
            } else {
                item.state = .partial
                item.detailNote = "响应状态码 HTTP \(res.statusCode)"
            }
            return item

        default:
            return item
        }
    }

    // MARK: 4. Native UDP NAT Type & P2P Gaming Audit (RFC 3489 / RFC 5780)

    static func runNATTypeAudit(localInterfaceIPs: [String]) async -> NATTypeAuditReport {
        await Task.detached(priority: .userInitiated) {
            performRFC5780UDPBehaviorProbe(localInterfaceIPs: localInterfaceIPs)
        }.value
    }

    private static func performRFC5780UDPBehaviorProbe(localInterfaceIPs: [String]) -> NATTypeAuditReport {
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else {
            return NATTypeAuditReport(isCompleted: true, natTypeTitle: "创建 UDP 套接字失败", level: .anomaly)
        }
        defer { close(sock) }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr.s_addr = INADDR_ANY

        let bindOK = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0 else {
            return NATTypeAuditReport(isCompleted: true, natTypeTitle: "绑定本地随机 UDP 端口失败", level: .notice)
        }

        var localName = sockaddr_in()
        var nameLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &localName) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(sock, sa, &nameLen)
            }
        }
        let localPort = UInt16(bigEndian: localName.sin_port)

        var tv = timeval(tv_sec: 1, tv_usec: 600_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // 使用同一本地 Socket 向多个不同公网 STUN 节点发送请求（含 IP 直连 Anycast STUN 绕过 Fake-IP 丢包 + 活跃双国内 STUN），观察公网映射 IP:Port 是否恒定（RFC 5780）
        let stunTargets: [(String, UInt16)] = [
            ("stun.miwifi.com", 3478),
            ("stun.chat.bilibili.com", 3478),
            ("162.159.207.0", 3478),
            ("stun.syncthing.net", 3478),
        ]

        struct MappedObs {
            let serverHost: String
            let serverIP: String
            let mappedIP: String
            let mappedPort: UInt16
            let hasOtherAddr: Bool
        }

        var observations: [MappedObs] = []
        var fullConePassed = false
        var portRestrictedTested = false

        for (host, port) in stunTargets {
            guard let targetSA = resolveSockAddr(host: host, port: port) else { continue }
            let srvIP = ipv4FromSockAddr(targetSA)
            if observations.contains(where: { $0.serverIP == srvIP }) { continue }

            if let resp = sendSTUNAndParse(sock: sock, dest: targetSA, changeFlags: 0) {
                observations.append(MappedObs(
                    serverHost: host,
                    serverIP: srvIP,
                    mappedIP: resp.mappedIP,
                    mappedPort: resp.mappedPort,
                    hasOtherAddr: resp.hasOtherAddr
                ))

                // 若该 STUN 支持 RFC 3489/5780 OTHER-ADDRESS，在同一套接字测 CHANGE-REQUEST (Change IP + Port = 0x06)
                if resp.hasOtherAddr && !portRestrictedTested {
                    portRestrictedTested = true
                    if sendSTUNAndParse(sock: sock, dest: targetSA, changeFlags: 0x06) != nil {
                        fullConePassed = true
                    }
                }
            }
            if observations.count >= 3 { break }
        }

        guard let first = observations.first else {
            return NATTypeAuditReport(
                isCompleted: true,
                natTypeTitle: "UDP STUN 被阻断 (UDP Blocked)",
                mappingBehavior: "UDP 3478 不可达",
                filteringBehavior: "严格防火墙或代理丢弃 UDP",
                localBoundPort: localPort,
                mappedEndpoints: [],
                consoleGrade: "Switch: NAT F · PS5: 失败",
                p2pVerdict: "所有公共 STUN 节点均未响应 UDP 探测包，可能是校园网/企业防火墙封禁 UDP，或当前 TUN 代理未启用 UDP 转发。",
                level: .anomaly
            )
        }

        let endpointStrings = observations.map { "\($0.mappedIP):\($0.mappedPort) (经 \($0.serverHost))" }

        // 1. 是否为无 NAT 公网直连
        if localInterfaceIPs.contains(first.mappedIP) && first.mappedPort == localPort {
            return NATTypeAuditReport(
                isCompleted: true,
                natTypeTitle: "开放公网直通 (Open Internet)",
                mappingBehavior: "无地址转换 (Direct Public IP)",
                filteringBehavior: "无 NAT 阻隔",
                localBoundPort: localPort,
                mappedEndpoints: endpointStrings,
                consoleGrade: "Switch: NAT A · PS5: Type 1",
                p2pVerdict: "本机直接持有公网 IPv4 地址，任何联机游戏、PT 下载与 WireGuard/Tailscale 直连均具备满分连通性。",
                level: .normal
            )
        }

        // 2. 对比多个不同公网 STUN 节点的映射端口是否一致
        let distinctPorts = Set(observations.map(\.mappedPort))
        let distinctIPs = Set(observations.map(\.mappedIP))

        if observations.count >= 2 && distinctPorts.count == 1 && distinctIPs.count == 1 {
            if fullConePassed {
                return NATTypeAuditReport(
                    isCompleted: true,
                    natTypeTitle: "NAT 1 · 全锥形 (Full Cone NAT)",
                    mappingBehavior: "Endpoint-Independent (端口恒定 :\(first.mappedPort))",
                    filteringBehavior: "Endpoint-Independent (全开放接收)",
                    localBoundPort: localPort,
                    mappedEndpoints: endpointStrings,
                    consoleGrade: "Switch: NAT A · PS5: Type 2 (最优)",
                    p2pVerdict: "极佳的家宽 NAT 环境（通常已开启光猫桥接 + 路由 UPnP/FullCone），联机游戏做主机、P2P 与异地组网直连成功率接近 100%。",
                    level: .normal
                )
            } else {
                return NATTypeAuditReport(
                    isCompleted: true,
                    natTypeTitle: "NAT 2/3 · 受限锥形 (Restricted Cone NAT)",
                    mappingBehavior: "Endpoint-Independent (端口恒定 :\(first.mappedPort))",
                    filteringBehavior: "Address/Port-Restricted (回包放行)",
                    localBoundPort: localPort,
                    mappedEndpoints: endpointStrings,
                    consoleGrade: "Switch: NAT B · PS5: Type 2 (良好)",
                    p2pVerdict: "同一本地端口访问不同服务器时公网映射端口保持恒定 (:\(first.mappedPort))！支持绝大多数联机游戏匹配、Tailscale/ZeroTier UDP 直连打洞。",
                    level: .normal
                )
            }
        } else if observations.count >= 2 && (distinctPorts.count > 1 || distinctIPs.count > 1) {
            let reason = distinctIPs.count > 1
                ? "不同 STUN 走了不同出口 IP（存在 UDP 分流或多线负载均衡）"
                : "同一本地端口发往不同目标时被网关分配了不同公网端口"
            return NATTypeAuditReport(
                isCompleted: true,
                natTypeTitle: "NAT 4 · 对称型 (Symmetric NAT)",
                mappingBehavior: "Address & Port-Dependent (端口随目标变化)",
                filteringBehavior: "严格受限 (Symmetric)",
                localBoundPort: localPort,
                mappedEndpoints: endpointStrings,
                consoleGrade: "Switch: NAT D · PS5: Type 3 (受限)",
                p2pVerdict: "\(reason)。对称型 NAT 会导致联机游戏难以 P2P 建连、异地组网退化为高延迟 DERP 中继，建议检查光猫多层大内网 (CGNAT) 或路由器开启 FullCone/UPnP。",
                level: .notice
            )
        } else {
            return NATTypeAuditReport(
                isCompleted: true,
                natTypeTitle: "单节点可达 · 锥形/常规 NAT",
                mappingBehavior: "公网映射 :\(first.mappedPort)",
                filteringBehavior: "常规状态防火墙",
                localBoundPort: localPort,
                mappedEndpoints: endpointStrings,
                consoleGrade: "Switch: NAT B · PS5: Type 2",
                p2pVerdict: "基础 UDP STUN 穿透正常，仅单个公共 STUN 节点在时限内响应。",
                level: .normal
            )
        }
    }

    private static func resolveSockAddr(host: String, port: UInt16) -> sockaddr_in? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }
        return first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
    }

    private static func ipv4FromSockAddr(_ sa: sockaddr_in) -> String {
        var addr = sa.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return "" }
        return String(cString: buf)
    }

    private static func sendSTUNAndParse(
        sock: Int32,
        dest: sockaddr_in,
        changeFlags: UInt8
    ) -> (mappedIP: String, mappedPort: UInt16, hasOtherAddr: Bool)? {
        let txID = (0..<12).map { _ in UInt8.random(in: 0...255) }
        var body: [UInt8] = []
        if changeFlags != 0 {
            // CHANGE-REQUEST Attribute: Type 0x0003, Length 0x0004, Value 0x0000000X
            body.append(contentsOf: [0x00, 0x03, 0x00, 0x04, 0x00, 0x00, 0x00, changeFlags])
        }
        let lenHi = UInt8((body.count >> 8) & 0xFF)
        let lenLo = UInt8(body.count & 0xFF)
        var pkt: [UInt8] = [0x00, 0x01, lenHi, lenLo, 0x21, 0x12, 0xA4, 0x42]
        pkt.append(contentsOf: txID)
        pkt.append(contentsOf: body)

        var target = dest
        let sent = pkt.withUnsafeBytes { raw in
            withUnsafePointer(to: &target) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sock, raw.baseAddress, pkt.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == pkt.count else { return nil }

        var buf = [UInt8](repeating: 0, count: 548)
        let n = recv(sock, &buf, buf.count, 0)
        guard n >= 20, buf[0] == 0x01, buf[1] == 0x01 else { return nil }
        // 核验 Transaction ID 匹配当次请求
        guard Array(buf[8..<20]) == txID else { return nil }

        let msgLen = (Int(buf[2]) << 8) | Int(buf[3])
        let endIdx = min(n, 20 + msgLen)
        let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]

        var idx = 20
        var mappedIP: String?
        var mappedPort: UInt16?
        var hasOther = false

        while idx + 4 <= endIdx {
            let attrType = (UInt16(buf[idx]) << 8) | UInt16(buf[idx + 1])
            let attrLen = (Int(buf[idx + 2]) << 8) | Int(buf[idx + 3])
            let valStart = idx + 4
            guard valStart + attrLen <= endIdx else { break }

            if attrType == 0x0020 && attrLen >= 8 && buf[valStart + 1] == 0x01 {
                let pHi = buf[valStart + 2] ^ cookie[0]
                let pLo = buf[valStart + 3] ^ cookie[1]
                mappedPort = (UInt16(pHi) << 8) | UInt16(pLo)
                mappedIP = "\(buf[valStart + 4] ^ cookie[0]).\(buf[valStart + 5] ^ cookie[1]).\(buf[valStart + 6] ^ cookie[2]).\(buf[valStart + 7] ^ cookie[3])"
            } else if attrType == 0x0001 && attrLen >= 8 && buf[valStart + 1] == 0x01 && mappedIP == nil {
                mappedPort = (UInt16(buf[valStart + 2]) << 8) | UInt16(buf[valStart + 3])
                mappedIP = "\(buf[valStart + 4]).\(buf[valStart + 5]).\(buf[valStart + 6]).\(buf[valStart + 7])"
            } else if attrType == 0x802C || attrType == 0x0005 {
                hasOther = true
            }

            let padded = (attrLen + 3) & ~3
            idx = valStart + padded
        }

        if let ip = mappedIP, let p = mappedPort {
            return (ip, p, hasOther)
        }
        return nil
    }

    // MARK: 5. IPv6 Dual-Stack Readiness 10/10 (test-ipv6.com)

    static func runIPv6ReadinessAudit(hasLocalGlobalIPv6: Bool, localIPv6Sample: String) async -> IPv6ReadinessReport {
        let t4Start = DispatchTime.now().uptimeNanoseconds
        async let v4Probe = fetchRaw("https://1.1.1.1/cdn-cgi/trace", timeout: 4.5, mode: .v4Only)
        let t6Start = DispatchTime.now().uptimeNanoseconds
        async let v6Probe = fetchRaw("https://[2606:4700:4700::1111]/cdn-cgi/trace", timeout: 4.5, mode: .v6Only)
        async let dualProbe = fetchURLSessionDualStack("https://www.cloudflare.com/cdn-cgi/trace", timeout: 4.5)
        async let aaaaResolved = Task.detached { resolveIPv6AAAA(hostname: "ipv6.google.com") != nil || resolveIPv6AAAA(hostname: "www.qq.com") != nil }.value

        let r4 = await v4Probe
        let v4Ms = r4 != nil ? elapsedMs(since: t4Start) : nil
        let r6 = await v6Probe
        let v6Ms = r6 != nil ? elapsedMs(since: t6Start) : nil
        let rDual = await dualProbe
        let hasAAAA = await aaaaResolved

        let v4TraceKV = r4.flatMap { String(data: $0.0, encoding: .utf8) }.map(parseKV) ?? [:]
        let v4Loc = (v4TraceKV["loc"] ?? "").uppercased()
        let v6TraceKV = r6.flatMap { String(data: $0.0, encoding: .utf8) }.map(parseKV) ?? [:]
        let pubV6 = (v6TraceKV["ip"]?.contains(":") == true) ? (v6TraceKV["ip"] ?? "") : ""
        let v6Reachable = !pubV6.isEmpty

        let dualKV = rDual.flatMap { String(data: $0.0, encoding: .utf8) }.map(parseKV) ?? [:]
        let dualChoseV6 = dualKV["ip"]?.contains(":") == true
        let dualLoc = (dualKV["loc"] ?? "").uppercased()
        let ipv6BypassesIPv4Proxy = dualChoseV6 && dualLoc == "CN" && !v4Loc.isEmpty && v4Loc != "CN"

        var score = 0
        var checks: [IPv6CheckCheckItem] = []

        // 1. 本机公网单播 IPv6 地址 (2分)
        let c1Pass = hasLocalGlobalIPv6 || v6Reachable
        if c1Pass { score += 2 }
        checks.append(IPv6CheckCheckItem(
            id: "v6_local",
            title: "本机全局单播 IPv6 地址分配",
            passed: c1Pass,
            detail: !localIPv6Sample.isEmpty ? localIPv6Sample : (v6Reachable ? "由上游/代理解析承载" : "当前网卡未分配 2000::/3 公网 IPv6")
        ))

        // 2. 纯 IPv6 外网连通性 (4分)
        if v6Reachable { score += 4 }
        checks.append(IPv6CheckCheckItem(
            id: "v6_wan",
            title: "纯 IPv6 公网直连握手",
            passed: v6Reachable,
            detail: v6Reachable ? "出口 \(pubV6)" : "无法访问纯 IPv6 目标，光猫/路由器或代理未开启 IPv6"
        ))

        // 3. AAAA DNS 解析能力 (2分)
        if hasAAAA { score += 2 }
        checks.append(IPv6CheckCheckItem(
            id: "v6_dns",
            title: "IPv6 AAAA 域名递归解析",
            passed: hasAAAA,
            detail: hasAAAA ? "递归 DNS 正常返回 AAAA 记录" : "DNS 未返回有效 AAAA 地址"
        ))

        // 4. Happy Eyeballs 双栈优先权 (2分)
        if v6Reachable && dualChoseV6 {
            score += 2
        } else if v6Reachable {
            score += 1
        }
        let prefDesc: String = {
            if ipv6BypassesIPv4Proxy { return "注意：IPv6 直出国内绕过 IPv4 代理" }
            if dualChoseV6 { return "IPv6 优先 (Happy Eyeballs 胜出)" }
            if v6Reachable { return "双栈就绪，当前优先 IPv4" }
            return "仅 IPv4 单栈"
        }()
        checks.append(IPv6CheckCheckItem(
            id: "v6_happy",
            title: "双栈域名 Happy Eyeballs 协议优选",
            passed: v6Reachable && !ipv6BypassesIPv4Proxy,
            detail: prefDesc
        ))

        let headline: String = {
            if ipv6BypassesIPv4Proxy {
                return "双栈活跃 (\(score)/10) · 提示：TUN 仅接管 IPv4，原生应用双栈会走国内 IPv6"
            }
            if score >= 9 { return "满分双栈 (\(score)/10) · 原生支持 IPv4 + IPv6 高速并发" }
            if score >= 6 { return "双栈可用 (\(score)/10) · 支持访问纯 IPv6 站点" }
            return "当前处于纯 IPv4 单栈环境 (\(score)/10) · 不影响常规上网"
        }()
        let lvl: InsightLevel = ipv6BypassesIPv4Proxy ? .notice : (score >= 6 ? .normal : .notice)

        return IPv6ReadinessReport(
            isCompleted: true,
            scoreOutOfTen: score,
            preferredProtocol: prefDesc,
            ipv4RttMs: v4Ms,
            ipv6RttMs: v6Ms,
            publicIPv6: pubV6,
            checks: checks,
            headline: headline,
            level: lvl
        )
    }

    private static func resolveIPv6AAAA(hostname: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET6
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }
        var addr = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buf)
    }

    // MARK: 6. Cloudflare Bandwidth & Bufferbloat Latency Under Load (Waveform Grade)

    static func runBufferbloatTest(
        onProgress: @escaping @Sendable (String) -> Void
    ) async -> BufferbloatSpeedReport {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8.0
        cfg.timeoutIntervalForResource = 12.0
        cfg.httpMaximumConnectionsPerHost = 6
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        // Phase 1: 空载基准延迟采样 (6 次轻量 0-byte 请求，先热身 1 次复用 TLS)
        onProgress("第 1/3 步：正在测量空载基准延迟与抖动 (Unloaded Latency)…")
        _ = await pingCloudflareZeroByte(session: session)
        var idleSamples: [Double] = []
        for _ in 0..<6 {
            if let ms = await pingCloudflareZeroByte(session: session) {
                idleSamples.append(ms)
            }
            try? await Task.sleep(nanoseconds: 70_000_000)
        }
        guard !idleSamples.isEmpty else {
            var failed = BufferbloatSpeedReport()
            failed.isCompleted = true
            failed.phaseText = "无法连接 Cloudflare 测速边缘节点，请检查网络或代理状态"
            failed.level = .anomaly
            return failed
        }

        let unloadedMed = median(idleSamples)
        let unloadedJitter = averageDiff(idleSamples)

        // Phase 2: 并发下载满载 + 实时排队延迟采样 (3 路 x 6MB)
        onProgress("第 2/3 步：正在满载下载并实时采样排队延迟 (Loaded Download)…")
        let dlStart = DispatchTime.now().uptimeNanoseconds
        async let loadedDLTask = sampleLatencyDuringLoad(session: session, count: 7, intervalMs: 260)
        let totalDLBytes = await withTaskGroup(of: Int.self) { group -> Int in
            for i in 0..<3 {
                group.addTask {
                    guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=6000000&r=\(i)_\(UInt32.random(in: 1...999999))") else { return 0 }
                    var req = URLRequest(url: url)
                    req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                    if let (data, _) = try? await session.data(for: req) {
                        return data.count
                    }
                    return 0
                }
            }
            var sum = 0
            for await n in group { sum += n }
            return sum
        }
        let dlElapsedSec = max(0.15, Double(DispatchTime.now().uptimeNanoseconds - dlStart) / 1_000_000_000.0)
        let dlSamples = await loadedDLTask
        let dlMbps = (Double(totalDLBytes) * 8.0) / (dlElapsedSec * 1_000_000.0)
        let loadedDLMs = dlSamples.isEmpty ? unloadedMed : percentile75(dlSamples)

        // Phase 3: 并发上传满载 + 实时排队延迟采样 (2 路 x 1.5MB)
        onProgress("第 3/3 步：正在满载上传并实时采样上行排队延迟 (Loaded Upload)…")
        let payload = Data(repeating: 0x5A, count: 1_500_000)
        let ulStart = DispatchTime.now().uptimeNanoseconds
        async let loadedULTask = sampleLatencyDuringLoad(session: session, count: 5, intervalMs: 240)
        let totalULBytes = await withTaskGroup(of: Int.self) { group -> Int in
            for _ in 0..<2 {
                group.addTask {
                    guard let url = URL(string: "https://speed.cloudflare.com/__up") else { return 0 }
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                    if let (_, resp) = try? await session.upload(for: req, from: payload),
                       let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                        return payload.count
                    }
                    return 0
                }
            }
            var sum = 0
            for await n in group { sum += n }
            return sum
        }
        let ulElapsedSec = max(0.15, Double(DispatchTime.now().uptimeNanoseconds - ulStart) / 1_000_000_000.0)
        let ulSamples = await loadedULTask
        let ulMbps = (Double(totalULBytes) * 8.0) / (ulElapsedSec * 1_000_000.0)
        let loadedULMs = ulSamples.isEmpty ? unloadedMed : percentile75(ulSamples)

        let worstBloat = max(max(0, loadedDLMs - unloadedMed), max(0, loadedULMs - unloadedMed))
        let (grade, lvl, advice): (String, InsightLevel, String) = {
            if worstBloat < 5 {
                return ("A+", .normal, "殿堂级队列表现！满载传输时延迟增幅低于 +5 ms，游戏团战与大文件上传互不干扰。")
            } else if worstBloat < 30 {
                return ("A", .normal, "极佳低延迟！高负载下排队膨胀小于 +30 ms，可稳定兼顾 4K 会议、后台同步与实时竞技。")
            } else if worstBloat < 60 {
                return ("B", .normal, "表现良好，满载下载/上传时延迟轻度上升 (+\(Int(round(worstBloat))) ms)，日常会议与流媒体流畅。")
            } else if worstBloat < 180 {
                return ("C", .notice, "检测到中度缓冲膨胀 (+\(Int(round(worstBloat))) ms)，家里有人满速下载或网盘上传时，游戏和语音通话会出现跳 Ping。")
            } else if worstBloat < 380 {
                return ("D", .anomaly, "缓冲膨胀明显 (+\(Int(round(worstBloat))) ms)！建议在主路由开启 SQM (Cake / FQ_CoDel) 智能队列流控。")
            } else {
                return ("F", .anomaly, "严重缓冲膨胀 (+\(Int(round(worstBloat))) ms)！满载传输会塞满光猫/路由器队列导致断流卡顿，强烈建议限制单机上传速率或开启 SQM。")
            }
        }()

        return BufferbloatSpeedReport(
            isRunning: false,
            phaseText: "测速与缓冲膨胀评估已完成",
            isCompleted: true,
            unloadedMedianMs: unloadedMed,
            unloadedJitterMs: unloadedJitter,
            loadedDownloadMs: loadedDLMs,
            loadedUploadMs: loadedULMs,
            downloadMbps: dlMbps,
            uploadMbps: ulMbps,
            grade: grade,
            level: lvl,
            gamingReady: unloadedMed < 85 && worstBloat < 65,
            videoCallReady: dlMbps >= 8 && ulMbps >= 3 && worstBloat < 160,
            streaming4KReady: dlMbps >= 25,
            adviceText: advice
        )
    }

    private static func pingCloudflareZeroByte(session: URLSession) async -> Double? {
        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=0&t=\(UInt64.random(in: 1...9_999_999))") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let t0 = DispatchTime.now().uptimeNanoseconds
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
    }

    private static func sampleLatencyDuringLoad(session: URLSession, count: Int, intervalMs: UInt64) async -> [Double] {
        var samples: [Double] = []
        for _ in 0..<count {
            try? await Task.sleep(nanoseconds: intervalMs * 1_000_000)
            if let ms = await pingCloudflareZeroByte(session: session) {
                samples.append(ms)
            }
        }
        return samples
    }

    // MARK: Shared Lightweight Helpers

    private static func fetchRaw(_ urlStr: String, timeout: TimeInterval, mode: CurlIPMode = .v4Only) async -> (Data, HTTPURLResponse)? {
        guard let res = await CurlHTTPProbe.fetch(urlStr, timeout: timeout, mode: mode),
              let finalURL = res.effectiveURL ?? URL(string: urlStr),
              let http = HTTPURLResponse(url: finalURL, statusCode: res.statusCode, httpVersion: "HTTP/2", headerFields: nil) else {
            return nil
        }
        return (res.data, http)
    }

    private static func fetchURLSessionDualStack(_ urlStr: String, timeout: TimeInterval) async -> (Data, HTTPURLResponse)? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return nil
        }
        return (data, http)
    }

    private static func elapsedMs(since t0: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
    }

    private static func parseKV(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    private static func extractNetflixRegion(from url: URL?, html: String = "") -> String {
        if let path = url?.path {
            let parts = path.split(separator: "/")
            if let first = parts.first, first.lowercased() != "title" {
                let code = first.split(separator: "-").first.map(String.init) ?? String(first)
                if code.count == 2 && code.allSatisfy(\.isLetter) {
                    return code.uppercased()
                }
            }
        }
        if let hit = extractRegexGroup(in: html, pattern: #""requestCountry":\{"id":"([A-Z]{2})""#)
            ?? extractRegexGroup(in: html, pattern: #""country":"([A-Z]{2})""#) {
            return hit.uppercased()
        }
        return "US"
    }

    private static func extractURLPathRegion(_ url: URL?) -> String {
        guard let path = url?.path else { return "" }
        for seg in path.split(separator: "/") {
            let token = seg.split(separator: "-").last.map(String.init) ?? String(seg)
            if token.count == 2 && token.allSatisfy(\.isLetter) {
                return token.uppercased()
            }
        }
        return ""
    }

    private static func probeSteamStoreRegion() async -> (reachable: Bool, countryCode: String, ms: Double?) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                var args: [String] = [
                    "-s", "-I", "--max-time", "9.0",
                    "-A", browserUA,
                    "-w", "\n__NM_STM__%{http_code}\t%{time_appconnect}",
                    "-4",
                ]
                args.append(contentsOf: CurlHTTPProbe.activeSystemProxyArg())
                args.append("https://store.steampowered.com/")

                guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 10.5),
                      !out.timedOut else {
                    cont.resume(returning: (false, "", nil))
                    return
                }
                let text = String(decoding: out.stdout, as: UTF8.self)
                guard let r = text.range(of: "\n__NM_STM__", options: .backwards) else {
                    cont.resume(returning: (false, "", nil))
                    return
                }
                let headers = String(text[..<r.lowerBound])
                let meta = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t")
                let code = Int(meta.first ?? "0") ?? 0
                let sec = Double(meta.count > 1 ? meta[1] : "0") ?? 0
                let cc = extractRegexGroup(in: headers, pattern: #"steamCountry=([A-Z]{2})"#) ?? ""
                cont.resume(returning: (code > 0 && code < 500, cc, sec > 0 ? max(1, sec * 1000.0) : nil))
            }
        }
    }

    private static func extractRegexGroup(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let m = regex.firstMatch(in: text, range: nsRange), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text) else {
            return nil
        }
        return String(text[r])
    }

    private static func flag(_ code: String) -> String {
        let clean = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard clean.count == 2 else { return "🌐" }
        let base: UInt32 = 127397
        var out = ""
        for scalar in clean.unicodeScalars {
            guard scalar.value >= 65 && scalar.value <= 90,
                  let flagScalar = UnicodeScalar(base + scalar.value) else {
                return "🌐"
            }
            out.unicodeScalars.append(flagScalar)
        }
        return out
    }

    private static func median(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        let mid = s.count / 2
        return s.count % 2 == 0 ? (s[mid - 1] + s[mid]) / 2.0 : s[mid]
    }

    private static func percentile75(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        let idx = min(s.count - 1, Int(Double(s.count - 1) * 0.75))
        return s[idx]
    }

    private static func averageDiff(_ xs: [Double]) -> Double {
        guard xs.count >= 2 else { return 0 }
        var sum = 0.0
        for i in 1..<xs.count { sum += abs(xs[i] - xs[i - 1]) }
        return sum / Double(xs.count - 1)
    }
}

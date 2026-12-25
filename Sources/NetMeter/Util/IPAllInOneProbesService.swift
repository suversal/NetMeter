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

private actor AsyncProbeLimiter {
    private let limit: Int
    private var active: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int = 8) {
        self.limit = max(1, limit)
    }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

enum CurlHTTPProbe {
    static let chromeUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static func formatProxyHost(_ host: String) -> String {
        (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
    }

    /// 读取 macOS 当前启用的系统 HTTP / SOCKS5 代理（若用户处于系统代理模式而非 TUN 模式，自动附加给 curl；自动包裹 IPv6 方括号）
    static func activeSystemProxyArg() -> [String] {
        guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return [] }
        if let httpsOn = dict[kCFNetworkProxiesHTTPSEnable as String] as? Int, httpsOn == 1,
           let host = dict[kCFNetworkProxiesHTTPSProxy as String] as? String, !host.isEmpty,
           let port = dict[kCFNetworkProxiesHTTPSPort as String] as? Int, port > 0 {
            return ["-x", "http://\(formatProxyHost(host)):\(port)"]
        }
        if let httpOn = dict[kCFNetworkProxiesHTTPEnable as String] as? Int, httpOn == 1,
           let host = dict[kCFNetworkProxiesHTTPProxy as String] as? String, !host.isEmpty,
           let port = dict[kCFNetworkProxiesHTTPPort as String] as? Int, port > 0 {
            return ["-x", "http://\(formatProxyHost(host)):\(port)"]
        }
        if let socksOn = dict[kCFNetworkProxiesSOCKSEnable as String] as? Int, socksOn == 1,
           let host = dict[kCFNetworkProxiesSOCKSProxy as String] as? String, !host.isEmpty,
           let port = dict[kCFNetworkProxiesSOCKSPort as String] as? Int, port > 0 {
            return ["--socks5-hostname", "\(formatProxyHost(host)):\(port)"]
        }
        return []
    }

    private static let concurrencyLimiter = AsyncProbeLimiter(limit: 12)

    static func fetch(
        _ urlStr: String,
        timeout: TimeInterval = 16.0,
        mode: CurlIPMode = .v4Only,
        cookie: String? = nil,
        extraHeaders: [String] = [],
        maxBytes: Int = 180_000
    ) async -> CurlProbeResult? {
        // 使用纯协程挂起限流器（上限 12 个并发 curl），等待期间占用 0 个 GCD 线程，彻底消除线程池饥饿
        await concurrencyLimiter.acquire()
        defer {
            Task { await concurrencyLimiter.release() }
        }
        if Task.isCancelled { return nil }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let res = fetchSync(urlStr, timeout: timeout, mode: mode, cookie: cookie, extraHeaders: extraHeaders, maxBytes: maxBytes)
                cont.resume(returning: res)
            }
        }
    }

    static func fetchSync(
        _ urlStr: String,
        timeout: TimeInterval = 16.0,
        mode: CurlIPMode = .v4Only,
        cookie: String? = nil,
        extraHeaders: [String] = [],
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
        for h in extraHeaders {
            args.append(contentsOf: ["-H", h])
        }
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

// MARK: - 2. Multi-Source IP & CDN Edge Waterfall Models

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

// MARK: - Native Network Probe Engines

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
        let verifiedCleanCount = nodes.filter { !$0.isListed && $0.returnCode == "Clean" }.count
        let unverifiedCount = nodes.filter { !$0.isListed && $0.returnCode != "Clean" }.count

        var risk = 8
        if isHosting { risk += 26 }
        if isProxyFlagged { risk += 22 }
        if nativeness.isEvaluated && !nativeness.isNativeIP { risk += 14 }
        risk += hits.count * 20
        risk = min(100, max(3, risk))

        let (label, lvl): (String, InsightLevel) = {
            if !hits.isEmpty {
                return ("高危拉黑 (风险分 \(risk)/100) · 命中 \(hits.count) 个安全黑名单", .anomaly)
            }
            if verifiedCleanCount == 0 && !nodes.isEmpty {
                return ("RBL 待核验 (风险分 \(risk)/100) · 公共递归查询受限/超时", .notice)
            }
            if unverifiedCount > 0 {
                return ("部分核验 (风险分 \(risk)/100) · \(verifiedCleanCount)/\(nodes.count) 库未拉黑（\(unverifiedCount) 项限流待验）", risk <= 52 ? .notice : .notice)
            }
            if risk <= 20 {
                return ("极度纯净 (风险分 \(risk)/100) · 零黑名单", .normal)
            } else if risk <= 52 {
                return ("常规机房/轻度共享 (风险分 \(risk)/100) · 零黑名单", .normal)
            } else {
                return ("中度风控 (风险分 \(risk)/100) · 共享出口痕迹明显", .notice)
            }
        }()

        let summary: String = {
            let natDesc = nativeness.isEvaluated
                ? (nativeness.isNativeIP ? "WHOIS 注册地与落地一致（原生 IP）" : "WHOIS 注册在 \(nativeness.whoisCountryCode) 而落地在 \(geoCountryCode)（BGP 广播 IP）")
                : "原生性待核验"
            if !hits.isEmpty {
                let names = hits.map(\.provider).joined(separator: "、")
                return "当前出口 IP 被 \(names) 标记为垃圾邮件/扫描或恶意代理源，极易遭遇 Cloudflare 五秒盾验证码或服务封号，建议切换节点。"
            }
            if verifiedCleanCount == 0 && !nodes.isEmpty {
                return "公共 DNS 对 RBL 查询返回限流码 (127.255.255.*) 或超时，暂无法确认全部黑名单状态；\(natDesc)。"
            }
            if unverifiedCount > 0 {
                return "已完成 \(verifiedCleanCount)/\(nodes.count) 个反滥用库核验未见拉黑（另有 \(unverifiedCount) 个库对公共 DNS 限流待复核）；\(natDesc)。"
            }
            return "当前出口未出现在 Spamhaus / SpamCop / Barracuda / SORBS / DroneBL / Tor 黑名单库中；\(natDesc)。"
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

    private enum DNSBLZoneProbeOutcome: Sendable {
        case listed(String)
        case clean
        case rateLimited(String)
        case unverified
    }

    private static func checkDNSBLZones(ipv4: String) async -> [DNSBLNodeItem] {
        let octets = ipv4.split(separator: ".")
        guard octets.count == 4 else { return [] }
        let reversedIP = octets.reversed().joined(separator: ".")

        let zones: [(provider: String, zone: String, category: String)] = [
            ("Spamhaus ZEN", "zen.spamhaus.org", "反垃圾与僵尸网络"),
            ("SpamCop BL", "bl.spamcop.net", "恶意发信与滥用源"),
            ("Barracuda RBL", "b.barracudacentral.org", "梭子鱼全球信誉库"),
            ("DroneBL", "dnsbl.dronebl.org", "CC 攻击与扫描源"),
            ("Tor 节点库", "tor.dan.me.uk", "Tor 入口/中继/出口节点"),
        ]

        var results: [DNSBLNodeItem] = []
        await withTaskGroup(of: (Int, DNSBLNodeItem).self) { group in
            for (idx, z) in zones.enumerated() {
                group.addTask {
                    let qname = "\(reversedIP).\(z.zone)"
                    var outcome = await withCheckedContinuation { (cont: CheckedContinuation<DNSBLZoneProbeOutcome, Never>) in
                        DispatchQueue.global(qos: .utility).async {
                            cont.resume(returning: queryRawUDPDNSBL(qname: qname))
                        }
                    }
                    // 当代理 TUN 劫持本机 UDP 53 返回 Fake-IP 导致 Unverified，或单一解析器限流时，自动经加密 DoH JSON 接口复核真实权威 RBL 记录
                    if case .unverified = outcome {
                        if let dohOutcome = await queryDoHDNSBLFallback(qname: qname) {
                            outcome = dohOutcome
                        }
                    } else if case .rateLimited = outcome {
                        if let dohOutcome = await queryDoHDNSBLFallback(qname: qname) {
                            switch dohOutcome {
                            case .clean, .listed:
                                outcome = dohOutcome
                            default:
                                break
                            }
                        }
                    }
                    let item: DNSBLNodeItem
                    switch outcome {
                    case .listed(let code):
                        item = DNSBLNodeItem(provider: z.provider, zone: z.zone, category: z.category, isListed: true, returnCode: code)
                    case .clean:
                        item = DNSBLNodeItem(provider: z.provider, zone: z.zone, category: z.category, isListed: false, returnCode: "Clean")
                    case .rateLimited:
                        item = DNSBLNodeItem(provider: z.provider, zone: z.zone, category: z.category, isListed: false, returnCode: "RateLimited")
                    case .unverified:
                        item = DNSBLNodeItem(provider: z.provider, zone: z.zone, category: z.category, isListed: false, returnCode: "Unverified")
                    }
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

    /// 直接向 1.1.1.1 / 8.8.8.8 / 223.5.5.5 发送原生 UDP DNS A 记录查询，100% 绕过本机 getaddrinfo 的 Fake-IP (198.18.0.0/15) 假阳性污染，并精确区分 NXDOMAIN 干净、127.0.x 命中与 127.255.255.x 限流
    private static func queryRawUDPDNSBL(qname: String) -> DNSBLZoneProbeOutcome {
        let labels = qname.split(separator: ".").map(String.init)
        guard !labels.isEmpty, labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 }) else {
            return .unverified
        }

        var sawRateLimited: String? = nil
        for resolver in ["1.1.1.1", "8.8.8.8", "223.5.5.5"] {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            defer { close(fd) }

            var tv = timeval(tv_sec: 1, tv_usec: 350_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let txHi = UInt8.random(in: 1...254)
            let txLo = UInt8.random(in: 1...254)
            var pkt: [UInt8] = [
                txHi, txLo,
                0x01, 0x00,
                0x00, 0x01,
                0x00, 0x00,
                0x00, 0x00,
                0x00, 0x00,
            ]
            for l in labels {
                pkt.append(UInt8(l.utf8.count))
                pkt.append(contentsOf: l.utf8)
            }
            pkt.append(0x00)
            pkt.append(contentsOf: [0x00, 0x01, 0x00, 0x01]) // QTYPE=A, QCLASS=IN

            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = UInt16(53).bigEndian
            guard inet_pton(AF_INET, resolver, &dst.sin_addr) == 1 else { continue }

            let sent = pkt.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, base, pkt.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sent == pkt.count else { continue }

            var resp = [UInt8](repeating: 0, count: 512)
            let n = recv(fd, &resp, resp.count, 0)
            guard n >= 12, resp[0] == txHi, resp[1] == txLo, (resp[2] & 0x80) != 0 else {
                continue
            }

            let rcode = resp[3] & 0x0F
            // NXDOMAIN (3) 代表该 IP 不在黑名单区域中（真实干净）
            if rcode == 3 {
                return .clean
            }
            if rcode != 0 {
                continue
            }

            let qdCount = (Int(resp[4]) << 8) | Int(resp[5])
            let anCount = (Int(resp[6]) << 8) | Int(resp[7])
            if anCount == 0 {
                return .clean
            }

            var off = 12
            var okQ = true
            for _ in 0..<qdCount {
                guard let next = skipDNSBLName(resp, limit: n, from: off), next + 4 <= n else {
                    okQ = false
                    break
                }
                off = next + 4
            }
            guard okQ else { continue }

            var sawFakeIP = false
            for _ in 0..<anCount {
                guard let nameEnd = skipDNSBLName(resp, limit: n, from: off), nameEnd + 10 <= n else { break }
                let rtype = (UInt16(resp[nameEnd]) << 8) | UInt16(resp[nameEnd + 1])
                let rdlen = (Int(resp[nameEnd + 8]) << 8) | Int(resp[nameEnd + 9])
                let rdataStart = nameEnd + 10
                guard rdataStart + rdlen <= n else { break }

                if rtype == 1 && rdlen == 4 {
                    let ans = "\(resp[rdataStart]).\(resp[rdataStart + 1]).\(resp[rdataStart + 2]).\(resp[rdataStart + 3])"
                    // 严厉剔除代理透明劫持返回的 Fake-IP (198.18.0.0/15)
                    if LANClassifier.isFakeIP(ans, isV6: false) || ans.hasPrefix("198.19.") {
                        sawFakeIP = true
                        break
                    }
                    // 127.255.255.x 代表 RBL 对公共递归 DNS 限流，尝试下一个解析器而非误报干净或拉黑
                    if ans.hasPrefix("127.255.") {
                        sawRateLimited = ans
                        break
                    }
                    // Spamhaus PBL (127.0.0.10 / 127.0.0.11) 仅为正常住宅宽带动态 IP 策略段，不代表恶意拉黑
                    if ans == "127.0.0.10" || ans == "127.0.0.11" {
                        return .clean
                    }
                    if ans.hasPrefix("127.") {
                        return .listed(ans)
                    }
                }
                off = rdataStart + rdlen
            }
            if sawFakeIP {
                continue
            }
        }

        if let rl = sawRateLimited {
            return .rateLimited(rl)
        }
        return .unverified
    }

    private static func queryDoHDNSBLFallback(qname: String) async -> DNSBLZoneProbeOutcome? {
        let encoded = qname.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? qname
        let endpoints = [
            "https://cloudflare-dns.com/dns-query?name=\(encoded)&type=A",
            "https://dns.google/resolve?name=\(encoded)&type=A",
        ]
        var sawRateLimited: String? = nil
        for ep in endpoints {
            guard let res = await CurlHTTPProbe.fetch(
                ep,
                timeout: 9.0,
                mode: .v4Only,
                extraHeaders: ["Accept: application/dns-json"],
                maxBytes: 8192
            ),
            res.statusCode == 200,
            let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
            let status = json["Status"] as? Int else {
                continue
            }
            if status == 3 {
                return .clean
            }
            guard status == 0 else { continue }
            guard let answers = json["Answer"] as? [[String: Any]], !answers.isEmpty else {
                return .clean
            }
            var hasRateLimitInThisResp = false
            var sawFakeIPInThisResp = false
            for ans in answers {
                let rtype = (ans["type"] as? Int) ?? 0
                guard rtype == 1, let dataStr = (ans["data"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    continue
                }
                if LANClassifier.isFakeIP(dataStr, isV6: false) || dataStr.hasPrefix("198.19.") {
                    sawFakeIPInThisResp = true
                    continue
                }
                if dataStr.hasPrefix("127.255.") {
                    sawRateLimited = dataStr
                    hasRateLimitInThisResp = true
                    break
                }
                if dataStr == "127.0.0.10" || dataStr == "127.0.0.11" {
                    return .clean
                }
                if dataStr.hasPrefix("127.") {
                    return .listed(dataStr)
                }
            }
            if !hasRateLimitInThisResp && !sawFakeIPInThisResp {
                return .clean
            }
        }
        if let rl = sawRateLimited {
            return .rateLimited(rl)
        }
        return nil
    }

    private static func skipDNSBLName(_ buf: [UInt8], limit: Int, from start: Int) -> Int? {
        var pos = start
        var steps = 0
        while pos < limit && steps < 64 {
            let len = Int(buf[pos])
            if len == 0 { return pos + 1 }
            if (len & 0xC0) == 0xC0 {
                return (pos + 1 < limit) ? (pos + 2) : nil
            }
            pos += 1 + len
            steps += 1
        }
        return nil
    }

    // MARK: 2. Multi-Source IP & CDN Edge Waterfall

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
            // 并发检测第三方版权剧 (70143836 绝命毒师) 与 Netflix 自制剧 (80018499)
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
                let effPath = res.effectiveURL?.path.lowercased() ?? ""
                if effPath.contains("/login") || effPath.contains("notavailable") || effPath.contains("/error") {
                    return false
                }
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
                item.regionCode = region.isEmpty ? "Available" : region
                item.detailNote = region.isEmpty
                    ? "支持非自制第三方版权片库与自制剧"
                    : "支持非自制第三方版权片库与自制剧 (\(flag(region)) \(region))"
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
            } else if (200...399).contains(res.statusCode) && !reg.isEmpty {
                item.state = .unlocked
                item.regionCode = reg
                item.detailNote = "区域正常解锁 (\(flag(reg)) \(reg))"
            } else if (200...399).contains(res.statusCode) {
                item.state = .partial
                item.regionCode = "待确认"
                item.detailNote = "页面可达但未返回有效区域代码（可能命中风控墙）"
            } else {
                item.state = .blocked
                item.detailNote = "HTTP \(res.statusCode)"
            }
            return item

        case "ul_spotify":
            async let mastheadTask = CurlHTTPProbe.fetch("https://www.spotify.com/api/masthead/v1/masthead?market=us", timeout: 12.0, mode: .v4Only, maxBytes: 16_384)
            async let homeTask = CurlHTTPProbe.fetch("https://www.spotify.com/", timeout: 14.0, mode: .v4Only, maxBytes: 32_768)
            let (apiRes, pageRes) = await (mastheadTask, homeTask)

            guard let primary = pageRes ?? apiRes else {
                item.state = .failed
                item.detailNote = "连接超时"
                return item
            }
            item.latencyMs = primary.handshakeMs

            let finalURL = pageRes?.effectiveURL?.absoluteString.lowercased() ?? ""
            let bodyLower = pageRes.map { String(decoding: $0.data.prefix(24_000), as: UTF8.self).lowercased() } ?? ""
            let pathMarket = extractSpotifyMarketRegion(pageRes?.effectiveURL)

            if finalURL.contains("why-not-available")
                || finalURL.contains("unavailable")
                || bodyLower.contains("spotify is currently not available in your country")
                || bodyLower.contains("目前未在你所在的国家")
                || ["CN", "RU", "BY", "IR", "KP", "CU", "SY"].contains(pathMarket) {
                item.state = .restricted
                item.regionCode = pathMarket
                item.detailNote = "当前出口地区未开通 Spotify 流媒体服务"
            } else if pageRes?.statusCode == 403 || pageRes?.statusCode == 451 || apiRes?.statusCode == 403 || apiRes?.statusCode == 451 {
                item.state = .blocked
                item.detailNote = "当前出口被 Spotify 安全策略拦截 (HTTP \(pageRes?.statusCode ?? apiRes?.statusCode ?? 403))"
            } else if !pathMarket.isEmpty && (200...399).contains(pageRes?.statusCode ?? 0) {
                item.state = .unlocked
                item.regionCode = pathMarket
                item.detailNote = "Spotify 流媒体服务区完整解锁 (\(flag(pathMarket)) \(pathMarket))"
            } else if let apiRes, apiRes.statusCode == 200,
                      String(decoding: apiRes.data.prefix(2048), as: UTF8.self).contains("{") {
                item.state = .unlocked
                item.regionCode = "Available"
                item.detailNote = "Spotify 服务接口正常解锁"
            } else {
                item.state = .restricted
                item.detailNote = "当前区域受限 (HTTP \(primary.statusCode))"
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
                item.regionCode = "非港澳台"
                item.detailNote = "当前出口不可播放港澳台限定番剧 (code=\(code))"
            }
            return item

        case "ul_chatgpt":
            async let webTrace = CurlHTTPProbe.fetch("https://chatgpt.com/cdn-cgi/trace", timeout: 16.0, mode: .v4Only, maxBytes: 4096)
            async let apiModels = CurlHTTPProbe.fetch("https://api.openai.com/v1/models", timeout: 16.0, mode: .v4Only, maxBytes: 8192)
            let (wRes, apiRes) = await (webTrace, apiModels)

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
            guard !loc.isEmpty else {
                item.state = .partial
                item.detailNote = "边缘可达，但未返回区域定位"
                return item
            }

            if let apiRes {
                let aBody = String(decoding: apiRes.data, as: UTF8.self).lowercased()
                if aBody.contains("unsupported_country") || aBody.contains("country, region, or territory not supported") {
                    item.state = .restricted
                    item.regionCode = loc
                    item.detailNote = "出口 (\(loc)) 被 OpenAI 判定为不支持地区"
                    return item
                }
                if aBody.contains("disallowed isp") {
                    item.state = .partial
                    item.regionCode = loc
                    item.detailNote = "网页可用，但客户端接口提示运营商受限"
                    return item
                }
                // 未携带密钥请求官方接口返回 401 invalid_request_error 说明未被地区或机房防火墙阻断，源站完全放行该出口 IP
                if apiRes.statusCode == 401 || apiRes.statusCode == 200 || aBody.contains("invalid_request_error") || aBody.contains("api key") {
                    item.state = .unlocked
                    item.regionCode = loc
                    item.detailNote = "ChatGPT 网页端与官方接口完整解锁 (\(flag(loc)) \(loc))"
                    return item
                }
                if apiRes.statusCode == 403 {
                    let isCliChallenge = aBody.contains("just a moment") || aBody.contains("cf-chl") || aBody.contains("challenge-platform")
                    if isCliChallenge {
                        item.state = .unlocked
                        item.regionCode = loc
                        item.detailNote = "ChatGPT 区域可用 (\(flag(loc)) \(loc)，命令行非浏览器指纹触发常规保护)"
                    } else {
                        item.state = .blocked
                        item.regionCode = loc
                        item.detailNote = "出口 (\(loc)) 访问官方接口被拦截 (HTTP 403)"
                    }
                    return item
                }
            }

            item.state = .unlocked
            item.regionCode = loc
            item.detailNote = "ChatGPT 区域节点正常可达 (\(flag(loc)) \(loc))"
            return item

        case "ul_claude":
            async let traceTask = CurlHTTPProbe.fetch("https://claude.ai/cdn-cgi/trace", timeout: 16.0, mode: .v4Only, maxBytes: 4096)
            async let apiTask = CurlHTTPProbe.fetch("https://api.anthropic.com/v1/messages", timeout: 16.0, mode: .v4Only, maxBytes: 8192)
            let (res, apiRes) = await (traceTask, apiTask)

            if res == nil && apiRes == nil {
                item.state = .failed
                item.detailNote = "无法连接 claude.ai"
                return item
            }
            item.latencyMs = res?.handshakeMs ?? apiRes?.handshakeMs
            let kv = res.map { parseKV(String(decoding: $0.data, as: UTF8.self)) } ?? [:]
            let loc = (kv["loc"] ?? "").uppercased()
            let blockedLocs: Set<String> = ["CN", "HK", "MO", "RU", "BY", "IR", "KP"]
            if blockedLocs.contains(loc) {
                item.state = .restricted
                item.regionCode = loc
                item.detailNote = "出口落在了受限地区 (\(loc))，易被拒或封号"
                return item
            }

            if let apiRes {
                let aBody = String(decoding: apiRes.data, as: UTF8.self).lowercased()
                if aBody.contains("unavailable in your region") || aBody.contains("app unavailable") || apiRes.statusCode == 451 {
                    item.state = .restricted
                    item.regionCode = loc
                    item.detailNote = "Claude 拒绝该区域服务 (HTTP \(apiRes.statusCode))"
                    return item
                }
                // Anthropic 官方接口对无密钥 GET 返回 405/401/400 JSON 错误体，证明源站已放行该出口 IP 与区域
                if apiRes.statusCode == 405 || apiRes.statusCode == 401 || apiRes.statusCode == 400 || aBody.contains("invalid_request_error") || aBody.contains("authentication_error") {
                    item.state = .unlocked
                    item.regionCode = loc.isEmpty ? "Available" : loc
                    item.detailNote = loc.isEmpty
                        ? "Claude 官方服务接口正常解锁"
                        : "Claude 区域与官方服务完整解锁 (\(flag(loc)) \(loc))"
                    return item
                }
                if apiRes.statusCode == 403 {
                    let isCliChallenge = aBody.contains("just a moment") || aBody.contains("cf-chl") || aBody.contains("challenge-platform")
                    if isCliChallenge && !loc.isEmpty {
                        item.state = .partial
                        item.regionCode = loc
                        item.detailNote = "出口地区 (\(flag(loc)) \(loc)) 触发 Cloudflare 质询 (HTTP 403)，命令行探针无法确认完整解锁"
                    } else {
                        item.state = .blocked
                        item.regionCode = loc
                        item.detailNote = "出口 (\(loc)) 访问 Claude 接口返回 HTTP 403 拦截"
                    }
                    return item
                }
            }

            if !loc.isEmpty {
                item.state = .partial
                item.regionCode = loc
                item.detailNote = "仅边缘 trace 可达 (\(flag(loc)) \(loc))，官方接口超时未确认完整解锁"
            } else {
                item.state = .partial
                item.detailNote = "边缘可达，接口未确认"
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
        } else if observations.count >= 2 && distinctIPs.count > 1 {
            return NATTypeAuditReport(
                isCompleted: true,
                natTypeTitle: "多出口分流 · NAT 类型未确认",
                mappingBehavior: "不同 STUN 走了不同出口 IP",
                filteringBehavior: "存在代理分流或多线出口",
                localBoundPort: localPort,
                mappedEndpoints: endpointStrings,
                consoleGrade: "需关闭分流/单出口下重测",
                p2pVerdict: "国内外 STUN 请求落在了不同公网出口 IP 上（通常由代理 UDP 分流或多线负载均衡引起），无法据此判定单一宽带 NAT 类型。",
                level: .notice
            )
        } else if observations.count >= 2 && distinctPorts.count > 1 {
            return NATTypeAuditReport(
                isCompleted: true,
                natTypeTitle: "NAT 4 · 对称型 (Symmetric NAT)",
                mappingBehavior: "Address & Port-Dependent (端口随目标变化)",
                filteringBehavior: "严格受限 (Symmetric)",
                localBoundPort: localPort,
                mappedEndpoints: endpointStrings,
                consoleGrade: "Switch: NAT D · PS5: Type 3 (受限)",
                p2pVerdict: "同一本地端口发往不同目标时被网关分配了不同公网端口。对称型 NAT 会导致联机游戏难以 P2P 建连、异地组网退化为高延迟 DERP 中继，建议检查光猫多层大内网 (CGNAT) 或路由器开启 FullCone/UPnP。",
                level: .notice
            )
        } else {
            return NATTypeAuditReport(
                isCompleted: true,
                natTypeTitle: "样本不足 · 仅单 STUN 节点响应",
                mappingBehavior: "公网映射 :\(first.mappedPort)（缺少第二节点对照）",
                filteringBehavior: "未确认",
                localBoundPort: localPort,
                mappedEndpoints: endpointStrings,
                consoleGrade: "待确认（至少需 2 个同出口节点）",
                p2pVerdict: "仅 1 个 STUN 节点在时限内响应，无法区分锥形 NAT 与对称型 NAT，请稍后重试或检查 UDP 防火墙策略。",
                level: .notice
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
        bypassPhysicalBSD: String = "",
        onProgress: @escaping @Sendable (String) -> Void
    ) async -> BufferbloatSpeedReport {
        if !bypassPhysicalBSD.isEmpty {
            onProgress("正在通过物理网卡 (\(bypassPhysicalBSD)) 直连测量本地路由器与宽带缓冲膨胀 (约 10s)…")
            if let directRep = await runNativeNetworkQualityBufferbloat(boundBSD: bypassPhysicalBSD) {
                return directRep
            }
        }

        let bulkCfg = URLSessionConfiguration.ephemeral
        bulkCfg.timeoutIntervalForRequest = 9.0
        bulkCfg.timeoutIntervalForResource = 14.0
        bulkCfg.httpMaximumConnectionsPerHost = 6
        let bulkSession = URLSession(configuration: bulkCfg)
        defer { bulkSession.invalidateAndCancel() }

        // 使用独立主机 (1.1.1.1 纯数字 IP，零 DNS 延迟且不与 speed.cloudflare.com 共享单条 HTTP/2 流控窗口) 测量真实网络排队延迟
        let pingCfg = URLSessionConfiguration.ephemeral
        pingCfg.timeoutIntervalForRequest = 4.5
        pingCfg.timeoutIntervalForResource = 6.0
        pingCfg.httpMaximumConnectionsPerHost = 2
        let pingSession = URLSession(configuration: pingCfg)
        defer { pingSession.invalidateAndCancel() }

        func cancelledReport() -> BufferbloatSpeedReport {
            var rep = BufferbloatSpeedReport()
            rep.isRunning = false
            rep.isCompleted = false
            rep.grade = "—"
            rep.level = .notice
            rep.phaseText = "已取消缓冲膨胀测速"
            return rep
        }

        // Phase 1: 空载基准延迟采样 (6 次轻量请求，先热身 1 次复用 TLS)
        onProgress("第 1/3 步：正在测量空载基准延迟与抖动…")
        if Task.isCancelled { return cancelledReport() }
        _ = await pingIndependentEdge(session: pingSession)
        var idleSamples: [Double] = []
        for _ in 0..<6 {
            if Task.isCancelled { return cancelledReport() }
            if let ms = await pingIndependentEdge(session: pingSession) {
                idleSamples.append(ms)
            }
            try? await Task.sleep(nanoseconds: 65_000_000)
        }
        if Task.isCancelled { return cancelledReport() }
        guard !idleSamples.isEmpty else {
            onProgress("Cloudflare 节点连接受限，正在切换系统边缘测速节点重试…")
            if let fallbackRep = await runNativeNetworkQualityBufferbloat(boundBSD: "") {
                return fallbackRep
            }
            var failed = BufferbloatSpeedReport()
            failed.isCompleted = true
            failed.grade = "—"
            failed.phaseText = "无法连接测速边缘节点，请检查网络或切换「绕过代理测宽带」重试"
            failed.adviceText = failed.phaseText
            failed.level = .anomaly
            return failed
        }

        let unloadedMed = median(idleSamples)
        let unloadedJitter = averageDiff(idleSamples)

        // 预先热身 speed.cloudflare.com 的 DNS (含 Clash Fake-IP 首次解析) 与 TLS 连接池，避免将握手时间算进带宽计时窗
        if let warmURL = URL(string: "https://speed.cloudflare.com/__down?bytes=4096&warmup=\(UInt32.random(in: 1...999999))") {
            var warmReq = URLRequest(url: warmURL)
            warmReq.timeoutInterval = 14.0
            warmReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            _ = try? await bulkSession.data(for: warmReq)
        }
        if Task.isCancelled { return cancelledReport() }

        // Phase 2: 持续约 3.8s 的 1MB 分块多路并发下载 + 独立通道实时排队延迟采样（兼容代理节点与千兆宽带）
        onProgress("第 2/3 步：正在持续满载下载并采样排队延迟 (约 4 秒)…")
        let dlWindowNs: UInt64 = 3_800_000_000
        let dlStart = DispatchTime.now().uptimeNanoseconds
        let dlDeadline = dlStart &+ dlWindowNs
        async let loadedDLTask = sampleLatencyUntilDeadline(session: pingSession, deadlineNs: dlDeadline, initialDelayMs: 140, intervalMs: 210)
        let totalDLBytes = await withTaskGroup(of: Int.self) { group -> Int in
            for i in 0..<4 {
                group.addTask {
                    var workerBytes = 0
                    var seq = 0
                    while !Task.isCancelled && DispatchTime.now().uptimeNanoseconds < dlDeadline {
                        seq += 1
                        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=1000000&r=\(i)_\(seq)_\(UInt32.random(in: 1...999999))") else { break }
                        var req = URLRequest(url: url)
                        req.timeoutInterval = 11.0
                        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                        if let (data, resp) = try? await bulkSession.data(for: req),
                           let http = resp as? HTTPURLResponse,
                           http.statusCode == 200,
                           !data.isEmpty {
                            workerBytes += data.count
                        } else {
                            break
                        }
                    }
                    return workerBytes
                }
            }
            var sum = 0
            for await n in group { sum += n }
            return sum
        }
        let dlElapsedSec = max(0.25, Double(DispatchTime.now().uptimeNanoseconds - dlStart) / 1_000_000_000.0)
        let dlSamples = await loadedDLTask
        if Task.isCancelled { return cancelledReport() }
        let dlMbps = (Double(totalDLBytes) * 8.0) / (dlElapsedSec * 1_000_000.0)

        // Phase 3: 持续约 3.6s 的 512KB 分块并发上传 + 独立通道实时排队延迟采样
        onProgress("第 3/3 步：正在持续满载上传并采样上行排队延迟 (约 4 秒)…")
        let payload = Data(repeating: 0x5A, count: 512_000)
        let ulWindowNs: UInt64 = 3_600_000_000
        let ulStart = DispatchTime.now().uptimeNanoseconds
        let ulDeadline = ulStart &+ ulWindowNs
        async let loadedULTask = sampleLatencyUntilDeadline(session: pingSession, deadlineNs: ulDeadline, initialDelayMs: 140, intervalMs: 210)
        let totalULBytes = await withTaskGroup(of: Int.self) { group -> Int in
            for _ in 0..<3 {
                group.addTask {
                    var workerBytes = 0
                    while !Task.isCancelled && DispatchTime.now().uptimeNanoseconds < ulDeadline {
                        guard let url = URL(string: "https://speed.cloudflare.com/__up") else { break }
                        var req = URLRequest(url: url)
                        req.httpMethod = "POST"
                        req.timeoutInterval = 11.0
                        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                        if let (_, resp) = try? await bulkSession.upload(for: req, from: payload),
                           let http = resp as? HTTPURLResponse,
                           (200...299).contains(http.statusCode) {
                            workerBytes += payload.count
                        } else {
                            break
                        }
                    }
                    return workerBytes
                }
            }
            var sum = 0
            for await n in group { sum += n }
            return sum
        }
        let ulElapsedSec = max(0.25, Double(DispatchTime.now().uptimeNanoseconds - ulStart) / 1_000_000_000.0)
        let ulSamples = await loadedULTask
        if Task.isCancelled { return cancelledReport() }
        let ulMbps = (Double(totalULBytes) * 8.0) / (ulElapsedSec * 1_000_000.0)

        // 若当前代理阻断了 speed.cloudflare.com 大包上传/下载，自动回退 macOS 原生边缘测速引擎完成真实吞吐与 RPM 换算
        guard totalDLBytes > 0, totalULBytes > 0, !dlSamples.isEmpty, !ulSamples.isEmpty else {
            onProgress("当前链路限制了单站大包上传，正在通过系统边缘节点完成满载校准…")
            if let fallbackRep = await runNativeNetworkQualityBufferbloat(boundBSD: "") {
                return fallbackRep
            }
            var incomplete = BufferbloatSpeedReport()
            incomplete.isRunning = false
            incomplete.isCompleted = true
            incomplete.unloadedMedianMs = unloadedMed
            incomplete.unloadedJitterMs = unloadedJitter
            incomplete.downloadMbps = dlMbps
            incomplete.uploadMbps = ulMbps
            incomplete.grade = "—"
            incomplete.level = .anomaly
            incomplete.phaseText = "测速未完成有效满载采样（下载/上传被阻断或排队探针超时）"
            incomplete.adviceText = "未能完成双向满载采样，可开启右上角「绕过代理直连」直接测量本机宽带与路由器队列表现。"
            return incomplete
        }

        let loadedDLMs = percentile75(dlSamples)
        let loadedULMs = percentile75(ulSamples)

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

    private static func runNativeNetworkQualityBufferbloat(boundBSD: String) async -> BufferbloatSpeedReport? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var args = ["-c", "-M", "10"]
                if !boundBSD.isEmpty && boundBSD != "—" {
                    args += ["-I", boundBSD]
                }
                guard let out = SafeProcessRunner.run(
                    executable: "/usr/bin/networkQuality",
                    arguments: args,
                    timeout: 22.0,
                    maxStdoutBytes: 65_536
                ), !out.timedOut, out.status == 0,
                let dict = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any] else {
                    cont.resume(returning: nil)
                    return
                }
                func num(_ k: String) -> Double? {
                    if let d = dict[k] as? Double { return d }
                    if let i = dict[k] as? Int { return Double(i) }
                    if let n = dict[k] as? NSNumber { return n.doubleValue }
                    return nil
                }
                let dlBps = num("dl_throughput") ?? 0
                let ulBps = num("ul_throughput") ?? 0
                guard dlBps > 0 && ulBps > 0 else {
                    cont.resume(returning: nil)
                    return
                }
                let dlMbps = dlBps / 1_000_000.0
                let ulMbps = ulBps / 1_000_000.0
                // 严禁在缺失字段时硬填 18ms / 400 RPM 或按 8% 编造抖动值
                let baseRTT = num("base_rtt") ?? 0
                let overallRPM = num("responsiveness") ?? 0
                let dlRPM = num("dl_responsiveness") ?? overallRPM
                let ulRPM = num("ul_responsiveness") ?? overallRPM
                let loadedDL = dlRPM > 0 ? max(baseRTT, 60_000.0 / dlRPM) : 0
                let loadedUL = ulRPM > 0 ? max(baseRTT, 60_000.0 / ulRPM) : 0
                let hasBloatMetrics = baseRTT > 0 && (loadedDL > 0 || loadedUL > 0)
                let worstBloat = hasBloatMetrics ? max(loadedDL - baseRTT, loadedUL - baseRTT) : 0

                let (grade, lvl, advice): (String, InsightLevel, String) = {
                    guard hasBloatMetrics else {
                        return ("—", .notice, "已完成吞吐量测速，但系统未返回完整 RPM 负载延迟指标，暂不评定缓冲膨胀等级。")
                    }
                    if worstBloat < 15 || overallRPM >= 1200 {
                        return ("A+", .normal, "极低缓冲膨胀！满载上下行传输时延迟依旧平稳，实时语音会议与竞技游戏互不干扰。")
                    } else if worstBloat < 35 || overallRPM >= 750 {
                        return ("A", .normal, "优秀的队列表现！高负载下延迟增幅极小，日常 4K 视频会议与大文件传输兼顾顺畅。")
                    } else if worstBloat < 75 || overallRPM >= 400 {
                        return ("B", .normal, "表现良好，满载下载/上传时延迟轻度上升 (+\(Int(round(worstBloat))) ms)，常规办公与娱乐稳定。")
                    } else if worstBloat < 180 || overallRPM >= 200 {
                        return ("C", .notice, "检测到中度缓冲膨胀 (+\(Int(round(worstBloat))) ms)，满速下载或上传时实时通话可能偶发跳 Ping。")
                    } else if worstBloat < 360 {
                        return ("D", .anomaly, "缓冲膨胀明显 (+\(Int(round(worstBloat))) ms)！建议在路由器开启智能队列流控 (SQM / QoS)。")
                    } else {
                        return ("F", .anomaly, "严重缓冲膨胀 (+\(Int(round(worstBloat))) ms)！高速上传或下载会塞满网关队列导致明显卡顿。")
                    }
                }()

                let rep = BufferbloatSpeedReport(
                    isRunning: false,
                    phaseText: "测速与缓冲膨胀评估已完成",
                    isCompleted: true,
                    unloadedMedianMs: baseRTT,
                    unloadedJitterMs: 0,
                    loadedDownloadMs: loadedDL,
                    loadedUploadMs: loadedUL,
                    downloadMbps: dlMbps,
                    uploadMbps: ulMbps,
                    grade: grade,
                    level: lvl,
                    gamingReady: baseRTT < 85 && worstBloat < 75,
                    videoCallReady: dlMbps >= 8 && ulMbps >= 3 && worstBloat < 180,
                    streaming4KReady: dlMbps >= 25,
                    adviceText: advice
                )
                cont.resume(returning: rep)
            }
        }
    }

    private static func pingIndependentEdge(session: URLSession) async -> Double? {
        guard let url = URL(string: "https://1.1.1.1/cdn-cgi/trace?t=\(UInt64.random(in: 1...9_999_999))") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.8
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let t0 = DispatchTime.now().uptimeNanoseconds
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
    }

    private static func sampleLatencyUntilDeadline(
        session: URLSession,
        deadlineNs: UInt64,
        initialDelayMs: UInt64,
        intervalMs: UInt64
    ) async -> [Double] {
        var samples: [Double] = []
        try? await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
        while !Task.isCancelled && DispatchTime.now().uptimeNanoseconds < deadlineNs && samples.count < 24 {
            if let ms = await pingIndependentEdge(session: session) {
                samples.append(ms)
            }
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs { break }
            try? await Task.sleep(nanoseconds: intervalMs * 1_000_000)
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
            if let first = parts.first {
                let lowerFirst = first.lowercased()
                let ignored: Set<String> = ["title", "login", "browse", "watch", "error", "notavailable"]
                if !ignored.contains(lowerFirst) {
                    let code = first.split(separator: "-").first.map(String.init) ?? String(first)
                    if code.count == 2 && code.allSatisfy(\.isLetter) {
                        return code.uppercased()
                    }
                }
            }
        }
        if let hit = extractRegexGroup(in: html, pattern: #""requestCountry":\{"id":"([A-Z]{2})""#)
            ?? extractRegexGroup(in: html, pattern: #""country":"([A-Z]{2})""#) {
            return hit.uppercased()
        }
        return ""
    }

    private static func extractSpotifyMarketRegion(_ url: URL?) -> String {
        guard let path = url?.path else { return "" }
        for seg in path.split(separator: "/") {
            let lowerSeg = seg.lowercased()
            if lowerSeg == "int" || lowerSeg == "api" || lowerSeg == "why-not-available" { continue }
            let token = seg.split(separator: "-").first.map(String.init) ?? String(seg)
            if token.count == 2 && token.allSatisfy(\.isLetter) {
                return token.uppercased()
            }
        }
        return ""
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

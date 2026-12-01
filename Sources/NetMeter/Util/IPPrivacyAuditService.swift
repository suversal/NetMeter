import AppKit
import Darwin
import Foundation
import WebKit

// MARK: - Data Models for IP, Split-Routing, Connectivity, DNS Leak & WebRTC Audit

struct ExitIPProfile: Equatable, Sendable {
    var ip: String = ""
    var country: String = ""
    var countryCode: String = ""
    var region: String = ""
    var city: String = ""
    var isp: String = ""
    var org: String = ""
    var asn: String = ""
    var timezone: String = ""
    var isMobile: Bool = false
    var isProxyFlagged: Bool = false
    var isHostingDatacenter: Bool = false

    var flagEmoji: String {
        guard countryCode.count == 2 else { return "🌐" }
        let base: UInt32 = 127397
        var s = ""
        for scalar in countryCode.uppercased().unicodeScalars {
            if let flagScalar = UnicodeScalar(base + scalar.value) {
                s.unicodeScalars.append(flagScalar)
            }
        }
        return s.isEmpty ? "🌐" : s
    }

    var ipTypeBadge: String {
        if isHostingDatacenter { return "机房 / 数据中心 (Hosting)" }
        if isMobile { return "移动蜂窝网络 (Mobile)" }
        return "原生住宅 / 家庭宽带 (ISP)"
    }

    var locationDisplay: String {
        let parts = [country, region, city].filter { !$0.isEmpty }
        var seen = Set<String>()
        let dedup = parts.filter { seen.insert($0).inserted }
        return dedup.isEmpty ? "未知地区" : dedup.joined(separator: " · ")
    }
}

struct AIRiskEvaluation: Equatable, Sendable {
    var isEvaluated: Bool = false
    var trustScore: Int = 100               // 0...100
    var gradeLabel: String = "待检测"
    var level: InsightLevel = .notice
    var chatgptExitLoc: String = "—"        // 如 "US (LAX)"
    var claudeExitLoc: String = "—"         // 如 "US (SJC)"
    var timezoneConsistent: Bool = true
    var systemTimezone: String = TimeZone.current.identifier
    var exitTimezone: String = "—"
    var findings: [String] = []
}

enum SplitTargetCategory: String, CaseIterable, Identifiable, Sendable {
    case domestic = "国内直连核验"
    case globalTech = "国际与开发平台"
    case aiServices = "AI 平台分流核验"

    var id: String { rawValue }
}

enum SplitRouteActualPath: String, Equatable, Sendable {
    case directCN = "国内直连"
    case proxied = "代理分流"
    case unreachable = "连接失败"
}

struct SplitConnectivityItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let category: SplitTargetCategory
    let urlString: String
    let expectedProxied: Bool
    var isChecking: Bool = false
    var reachable: Bool = false
    var statusCode: Int = 0
    var latencyMs: Double? = nil
    var actualPath: SplitRouteActualPath = .unreachable
    var exitBadge: String = "—"             // 如 "🇺🇸 154.21.x.x · LAX" 或 "🇨🇳 直连"
    var ruleWarning: String? = nil          // 如 "国内站点走了代理，建议加直连规则" / "AI 节点落在了受限地区"
}

struct DNSLeakServerItem: Identifiable, Equatable, Sendable {
    var id: String { "\(dnsIP)|\(ednsSubnet)" }
    let dnsIP: String
    let dnsGeo: String
    let ednsSubnet: String
    let ednsGeo: String
    let isDomesticISP: Bool
}

struct DNSLeakAuditReport: Equatable, Sendable {
    var isCompleted: Bool = false
    var level: InsightLevel = .normal
    var headline: String = "尚未检测"
    var detail: String = ""
    var observedServers: [DNSLeakServerItem] = []
    var hasECSExposure: Bool = false
}

struct STUNProbeNodeResult: Identifiable, Equatable, Sendable {
    var id: String { stunServer }
    let stunName: String
    let stunServer: String
    let reflexiveIP: String?
    let latencyMs: Double?
    let isRealISPLeak: Bool
}

struct WebRTCAuditReport: Equatable, Sendable {
    var isCompleted: Bool = false
    var level: InsightLevel = .normal
    var headline: String = "尚未检测"
    var detail: String = ""
    var stunResults: [STUNProbeNodeResult] = []
    var webKitHostCandidates: [String] = []     // 如 "xxxx.local (mDNS 已隐藏内网 IP)" 或 "192.168.x.x"
    var webKitPublicCandidates: [String] = []   // 浏览器 RTCPeerConnection 实测拿到的 srflx 外网 IP
    var leakedRealIPs: [String] = []
}

// MARK: - Main IP & Privacy Audit Service (ip.net.coffee Native Equivalent)

@MainActor
final class IPPrivacyAuditService: ObservableObject {
    @Published var isRunningFullAudit: Bool = false

    // 1. 双出口 IP 画像与 AI 风控评估
    @Published var directProfile: ExitIPProfile? = nil
    @Published var globalExitProfile: ExitIPProfile? = nil
    @Published var globalIPv6Exit: String = ""
    @Published var aiEvaluation: AIRiskEvaluation = AIRiskEvaluation()
    @Published var isCheckingIPProfile: Bool = false

    // 2. 分流测试与全球连通性矩阵
    @Published var splitItems: [SplitConnectivityItem] = IPPrivacyAuditService.defaultSplitTargets
    @Published var isCheckingSplitMatrix: Bool = false

    // 3. 权威 DNS 泄露 & EDNS 子网检测
    @Published var dnsLeakReport: DNSLeakAuditReport = DNSLeakAuditReport()
    @Published var isCheckingDNSLeak: Bool = false

    // 4. 原生多节点 STUN + WebKit WebRTC 泄露检测
    @Published var webrtcReport: WebRTCAuditReport = WebRTCAuditReport()
    @Published var isCheckingWebRTC: Bool = false

    // 5. 原生/广播 IP 鉴别 & 全球 6 大 DNSBL 黑名单反查 (ping0.cc / IP.Check.Place)
    @Published var blacklistReport: IPBlacklistAuditReport = IPBlacklistAuditReport()
    @Published var isCheckingBlacklist: Bool = false

    // 6. 多源国内外 IP 与 CDN POP 瀑布流对照 (ip.skk.moe / ipcheck.ing)
    @Published var multiSources: [MultiSourceIPItem] = IPAllInOneProbesEngine.defaultMultiSources
    @Published var isCheckingMultiSources: Bool = false

    // 7. 全球流媒体与 AI 区域限制解锁矩阵 (RegionRestrictionCheck)
    @Published var streamingItems: [StreamingUnlockItem] = IPAllInOneProbesEngine.defaultStreamingItems
    @Published var isCheckingStreaming: Bool = false

    // 8. 原生 UDP NAT 类型与联机打洞行为检测 (RFC 3489 / RFC 5780)
    @Published var natReport: NATTypeAuditReport = NATTypeAuditReport()
    @Published var isCheckingNAT: Bool = false

    // 9. IPv6 双栈就绪度 10/10 评分 (test-ipv6.com)
    @Published var ipv6Report: IPv6ReadinessReport = IPv6ReadinessReport()
    @Published var isCheckingIPv6: Bool = false

    // 10. 带宽吞吐与 Bufferbloat 缓冲膨胀评级 (Waveform / speed.cloudflare.com，按需手动触发)
    @Published var bufferbloatReport: BufferbloatSpeedReport = BufferbloatSpeedReport()

    // 11. 深度出口血统情报：PTR 真伪家宽、防送中、Google 风控态度、WARP 套娃与 BGP 上游精品线
    @Published var deepIntelReport: ExitDeepIntelligenceReport = ExitDeepIntelligenceReport()
    @Published var isCheckingDeepIntel: Bool = false

    // 12. 现代加密协议栈 (HTTP/3 QUIC · TLS ECH · DoH)、隧道阶差、Path MTU 与常用出站端口雷达
    @Published var protocolStackReport: ProtocolAndPortStackReport = ProtocolAndPortStackReport()
    @Published var isCheckingProtocolStack: Bool = false

    // 13. 任意 IP / 域名手动情报查询台 (对标 ping0.cc/<IP>)
    @Published var customTargetReport: CustomTargetIPReport = CustomTargetIPReport()

    // 14. 节点 A vs 节点 B 横向对比基准快照
    @Published var pinnedBaselineNode: AuditNodeSnapshot? = nil

    private var activeWebRTCCollector: WebKitICECollector? = nil

    static let defaultSplitTargets: [SplitConnectivityItem] = [
        // 国内直连组（预期走直连）
        SplitConnectivityItem(id: "cn_bilibili", name: "哔哩哔哩", category: .domestic, urlString: "https://api.bilibili.com/x/web-interface/zone", expectedProxied: false),
        SplitConnectivityItem(id: "cn_baidu", name: "百度搜索", category: .domestic, urlString: "https://www.baidu.com/favicon.ico", expectedProxied: false),
        SplitConnectivityItem(id: "cn_taobao", name: "淘宝 / 阿里", category: .domestic, urlString: "https://www.taobao.com/favicon.ico", expectedProxied: false),
        SplitConnectivityItem(id: "cn_wechat", name: "微信公众平台", category: .domestic, urlString: "https://mp.weixin.qq.com/favicon.ico", expectedProxied: false),
        SplitConnectivityItem(id: "cn_ipecho", name: "国内出口回显", category: .domestic, urlString: "https://myip.ipip.net", expectedProxied: false),

        // 国际与开发组（预期走代理或高速国际链路）
        SplitConnectivityItem(id: "gl_github", name: "GitHub", category: .globalTech, urlString: "https://github.com/favicon.ico", expectedProxied: true),
        SplitConnectivityItem(id: "gl_cloudflare", name: "Cloudflare 边缘", category: .globalTech, urlString: "https://www.cloudflare.com/cdn-cgi/trace", expectedProxied: true),
        SplitConnectivityItem(id: "gl_google", name: "Google 搜索", category: .globalTech, urlString: "https://www.google.com/generate_204", expectedProxied: true),
        SplitConnectivityItem(id: "gl_youtube", name: "YouTube 视频", category: .globalTech, urlString: "https://www.youtube.com/generate_204", expectedProxied: true),
        SplitConnectivityItem(id: "gl_telegram", name: "Telegram", category: .globalTech, urlString: "https://core.telegram.org/favicon.ico", expectedProxied: true),
        SplitConnectivityItem(id: "gl_discord", name: "Discord", category: .globalTech, urlString: "https://discord.com/cdn-cgi/trace", expectedProxied: true),

        // AI 平台分流核验组（预期走非受限地区纯净代理出口）
        SplitConnectivityItem(id: "ai_chatgpt", name: "OpenAI / ChatGPT", category: .aiServices, urlString: "https://chatgpt.com/cdn-cgi/trace", expectedProxied: true),
        SplitConnectivityItem(id: "ai_claude", name: "Anthropic Claude", category: .aiServices, urlString: "https://claude.ai/cdn-cgi/trace", expectedProxied: true),
        SplitConnectivityItem(id: "ai_gemini", name: "Google Gemini", category: .aiServices, urlString: "https://gemini.google.com/favicon.ico", expectedProxied: true),
        SplitConnectivityItem(id: "ai_perplexity", name: "Perplexity AI", category: .aiServices, urlString: "https://www.perplexity.ai/cdn-cgi/trace", expectedProxied: true),
    ]

    /// 综合安全与分流健康度总分（0...100）
    var overallHealthScore: Int {
        var score = 100
        if dnsLeakReport.isCompleted {
            if dnsLeakReport.level == .anomaly { score -= 24 }
            else if dnsLeakReport.level == .notice { score -= 8 }
        }
        if webrtcReport.isCompleted {
            if webrtcReport.level == .anomaly { score -= 24 }
            else if webrtcReport.level == .notice { score -= 6 }
        }
        if globalExitProfile != nil {
            if aiEvaluation.trustScore < 65 { score -= 14 }
            else if aiEvaluation.trustScore < 85 { score -= 5 }
        }
        if blacklistReport.isCompleted && blacklistReport.hitCount > 0 {
            score -= min(24, blacklistReport.hitCount * 10)
        }
        if deepIntelReport.isCompleted {
            if deepIntelReport.isSentToCN { score -= 12 }
            if !deepIntelReport.googleSearchClean { score -= 6 }
        }
        let misroutedCount = splitItems.filter { $0.ruleWarning != nil }.count
        score -= min(16, misroutedCount * 4)
        return max(15, min(100, score))
    }

    func runFullAudit(diagnostics: NetworkDiagnosticsService) {
        guard !isRunningFullAudit else { return }
        isRunningFullAudit = true

        // 立即将各子模块置为检测中状态，让 UI 顶栏与卡片第一时间呈现实时动态反馈而非静态「待检测」
        isCheckingIPProfile = true
        isCheckingBlacklist = true
        isCheckingDeepIntel = true
        isCheckingMultiSources = true
        isCheckingSplitMatrix = true
        isCheckingStreaming = true
        isCheckingProtocolStack = true
        isCheckingDNSLeak = true
        isCheckingWebRTC = true
        isCheckingNAT = true
        isCheckingIPv6 = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            // 先并发启动不依赖直连 IP 预热的探针，同时预热本机物理网卡直连公网 IP
            async let pMulti: Void = self.runMultiSourceWaterfallCheck()
            async let pStream: Void = self.runStreamingUnlockCheck()
            async let pProto: Void = self.runProtocolAndPortStackCheck()
            await diagnostics.ensurePublicIPsReady()

            async let p1: Void = self.runIPAndAIRiskCheck(diagnostics: diagnostics)
            async let p3: Void = self.runSplitAndConnectivityCheck(diagnostics: diagnostics)
            async let p5: Void = self.runDNSLeakCheck(diagnostics: diagnostics)
            async let p6: Void = self.runWebRTCLeakCheck(diagnostics: diagnostics)
            async let p7: Void = self.runNATAndIPv6Check(diagnostics: diagnostics)
            _ = await (pMulti, pStream, pProto, p1, p3, p5, p6, p7)
            self.isRunningFullAudit = false
        }
    }

    // MARK: - 1. IP Purity & AI Environment Risk Check

    func runIPAndAIRiskCheck(diagnostics: NetworkDiagnosticsService) async {
        isCheckingIPProfile = true
        isCheckingBlacklist = true
        isCheckingDeepIntel = true
        if !diagnostics.directPublicIP.contains(".") {
            await diagnostics.ensurePublicIPsReady()
        }
        let hintDirectIP = diagnostics.directPublicIP
        let hintProxyIP = diagnostics.proxyPublicIP

        let outcome = await Task.detached(priority: .userInitiated) { () -> (direct: ExitIPProfile?, global: ExitIPProfile?, v6: String, ai: AIRiskEvaluation, cfTrace: [String: String]?) in
            // 1. 并发探测全局出口、国内直连兜底回显、IPv6、ChatGPT 与 Claude 边缘（IPv4 走 utun / 系统代理，避免被本机直连 IPv6 抢占）
            async let cf1Task = Self.fetchCloudflareTraceAsync(urlString: "https://1.1.1.1/cdn-cgi/trace", ipv6: false)
            async let cf2Task = Self.fetchCloudflareTraceAsync(urlString: "https://www.cloudflare.com/cdn-cgi/trace", ipv6: false)
            async let ipsbTask = Self.fetchPlainIPAsync(urlString: "https://api.ip.sb/ip")
            async let biliTask = Self.fetchBiliZoneProfileAsync()
            async let v6Task = Self.fetchCloudflareTraceAsync(urlString: "https://[2606:4700:4700::1111]/cdn-cgi/trace", ipv6: true)
            async let gptTask = Self.fetchCloudflareTraceAsync(urlString: "https://chatgpt.com/cdn-cgi/trace", ipv6: false)
            async let claudeTask = Self.fetchCloudflareTraceAsync(urlString: "https://claude.ai/cdn-cgi/trace", ipv6: false)

            let (cf1, cf2, ipsbIP, biliProf, v6Trace, gptTrace, claudeTrace) = await (
                cf1Task, cf2Task, ipsbTask, biliTask, v6Task, gptTask, claudeTask
            )
            let globalTrace = cf1 ?? cf2

            let directCandidate: String = {
                if hintDirectIP.contains(".") { return hintDirectIP }
                if let bIP = biliProf?.ip, bIP.contains(".") { return bIP }
                return ""
            }()

            let globalIP: String = {
                if let ip = globalTrace?["ip"], ip.contains(".") { return ip }
                if let ip = ipsbIP, ip.contains(".") { return ip }
                if hintProxyIP.contains(".") { return hintProxyIP }
                if !directCandidate.isEmpty { return directCandidate }
                return ""
            }()

            let v6IP = (v6Trace?["ip"]?.contains(":") == true) ? (v6Trace?["ip"] ?? "") : ""

            // 2. 多源 HTTPS 容灾拉取双出口完整画像（ipwho.is -> api.ip.sb -> ip-api.com -> Bilibili Zone）
            async let directProfTask: ExitIPProfile? = {
                guard !directCandidate.isEmpty else { return biliProf }
                if let b = biliProf, b.ip == directCandidate,
                   let enriched = await Self.fetchResilientIPProfileAsync(for: directCandidate, fallbackBili: b) {
                    return enriched
                }
                return await Self.fetchResilientIPProfileAsync(for: directCandidate, fallbackBili: biliProf)
            }()

            async let globalProfTask: ExitIPProfile? = {
                guard !globalIP.isEmpty else { return nil }
                return await Self.fetchResilientIPProfileAsync(for: globalIP, fallbackBili: globalIP == biliProf?.ip ? biliProf : nil)
            }()

            let (directProf, rawGlobalProf) = await (directProfTask, globalProfTask)
            let globalProf = rawGlobalProf ?? directProf

            let gptLoc: String = {
                guard let loc = gptTrace?["loc"] else { return "不可达" }
                let colo = gptTrace?["colo"] ?? ""
                return colo.isEmpty ? loc : "\(loc) · \(colo)"
            }()
            let claudeLoc: String = {
                guard let loc = claudeTrace?["loc"] else { return "不可达" }
                let colo = claudeTrace?["colo"] ?? ""
                return colo.isEmpty ? loc : "\(loc) · \(colo)"
            }()

            // 3. 综合计算 AI 平台友好度与 IP 纯净度评分
            let eval = Self.evaluateAIRisk(
                profile: globalProf,
                gptTrace: gptTrace,
                claudeTrace: claudeTrace,
                gptLoc: gptLoc,
                claudeLoc: claudeLoc
            )
            return (directProf, globalProf, v6IP, eval, globalTrace)
        }.value

        directProfile = outcome.direct
        globalExitProfile = outcome.global
        globalIPv6Exit = outcome.v6
        aiEvaluation = outcome.ai
        isCheckingIPProfile = false

        // 紧随全局出口识别后并发核验 RDAP 原生/广播、6 大全球 DNSBL、PTR 真伪家宽、防送中、WARP 与 BGP 线路
        let targetProf = globalExitProfile ?? directProfile
        let traceSnapshot = outcome.cfTrace
        async let blTask: Void = runBlacklistAndNativenessCheck()
        async let deepTask = IPDeepIntelligenceEngine.evaluateExitDeepIntelligence(
            profile: targetProf,
            cfTrace: traceSnapshot,
            isLocalExitMode: true
        )
        let (_, deepRep) = await (blTask, deepTask)
        deepIntelReport = deepRep
        isCheckingDeepIntel = false
    }

    func runBlacklistAndNativenessCheck() async {
        let targetProf = globalExitProfile ?? directProfile
        let ip = targetProf?.ip ?? ""
        isCheckingBlacklist = true
        let rep = await IPAllInOneProbesEngine.evaluateBlacklistAndNativeness(
            targetIP: ip,
            geoCountryCode: targetProf?.countryCode ?? "",
            isHosting: targetProf?.isHostingDatacenter ?? false,
            isProxyFlagged: targetProf?.isProxyFlagged ?? false
        )
        blacklistReport = rep
        isCheckingBlacklist = false
    }

    func runMultiSourceWaterfallCheck() async {
        isCheckingMultiSources = true
        let initial = IPAllInOneProbesEngine.defaultMultiSources.map {
            var c = $0; c.isChecking = true; return c
        }
        multiSources = initial

        await withTaskGroup(of: (Int, MultiSourceIPItem).self) { group in
            for (idx, item) in initial.enumerated() {
                group.addTask {
                    let res = await IPAllInOneProbesEngine.probeSingleMultiSource(item)
                    return (idx, res)
                }
            }
            for await (idx, updated) in group {
                if multiSources.indices.contains(idx) {
                    multiSources[idx] = updated
                }
            }
        }
        isCheckingMultiSources = false
    }

    func runStreamingUnlockCheck() async {
        isCheckingStreaming = true
        let initial = IPAllInOneProbesEngine.defaultStreamingItems.map {
            var c = $0; c.isChecking = true; return c
        }
        streamingItems = initial

        await withTaskGroup(of: (Int, StreamingUnlockItem).self) { group in
            for (idx, item) in initial.enumerated() {
                group.addTask {
                    let res = await IPAllInOneProbesEngine.probeSingleStreamingUnlock(item)
                    return (idx, res)
                }
            }
            for await (idx, updated) in group {
                if streamingItems.indices.contains(idx) {
                    streamingItems[idx] = updated
                }
            }
        }
        isCheckingStreaming = false
    }

    func runNATAndIPv6Check(diagnostics: NetworkDiagnosticsService) async {
        isCheckingNAT = true
        isCheckingIPv6 = true
        let localIPv4s = diagnostics.localAddresses.filter { !$0.isIPv6 }.map(\.address)
        let publicV6Addrs = diagnostics.localAddresses.filter { $0.isIPv6 && $0.isPublic }
        let hasLocalPubV6 = !publicV6Addrs.isEmpty
        let sampleV6 = publicV6Addrs.first?.address ?? ""

        async let natRes = IPAllInOneProbesEngine.runNATTypeAudit(localInterfaceIPs: localIPv4s)
        async let v6Res = IPAllInOneProbesEngine.runIPv6ReadinessAudit(hasLocalGlobalIPv6: hasLocalPubV6, localIPv6Sample: sampleV6)
        let (nReport, vReport) = await (natRes, v6Res)

        natReport = nReport
        ipv6Report = vReport
        isCheckingNAT = false
        isCheckingIPv6 = false
    }

    func runBufferbloatSpeedTest() {
        guard !bufferbloatReport.isRunning else { return }
        bufferbloatReport.isRunning = true
        bufferbloatReport.phaseText = "正在连接 Cloudflare 测速边缘…"

        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await IPAllInOneProbesEngine.runBufferbloatTest { [weak self] phase in
                Task { @MainActor in
                    self?.bufferbloatReport.phaseText = phase
                }
            }
            self.bufferbloatReport = result
        }
    }

    func runProtocolAndPortStackCheck() async {
        isCheckingProtocolStack = true
        var pending = protocolStackReport
        pending.portItems = IPDeepIntelligenceEngine.defaultPortItems.map {
            var c = $0; c.isChecking = true; return c
        }
        protocolStackReport = pending

        let rep = await IPDeepIntelligenceEngine.runProtocolAndPortStackAudit()
        protocolStackReport = rep
        isCheckingProtocolStack = false
    }

    func queryCustomTargetIP(_ rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        var initial = CustomTargetIPReport()
        initial.queryInput = trimmed
        initial.isQuerying = true
        customTargetReport = initial

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let resolvedIP = await IPDeepIntelligenceEngine.resolveInputToIP(trimmed) else {
                self.customTargetReport.isQuerying = false
                self.customTargetReport.isCompleted = true
                self.customTargetReport.errorMessage = "无法将「\(trimmed)」解析为合法 IPv4/IPv6 地址，请检查输入格式。"
                return
            }
            self.customTargetReport.resolvedIP = resolvedIP

            let prof = await Self.fetchResilientIPProfileAsync(for: resolvedIP, fallbackBili: nil)
            async let blTask = IPAllInOneProbesEngine.evaluateBlacklistAndNativeness(
                targetIP: resolvedIP,
                geoCountryCode: prof?.countryCode ?? "",
                isHosting: prof?.isHostingDatacenter ?? false,
                isProxyFlagged: prof?.isProxyFlagged ?? false
            )
            async let deepTask = IPDeepIntelligenceEngine.evaluateExitDeepIntelligence(
                profile: prof,
                cfTrace: nil,
                isLocalExitMode: false
            )
            let (blRep, deepRep) = await (blTask, deepTask)

            var done = CustomTargetIPReport()
            done.queryInput = trimmed
            done.resolvedIP = resolvedIP
            done.isQuerying = false
            done.isCompleted = true
            done.profile = prof
            done.blacklist = blRep
            done.deepIntel = deepRep
            self.customTargetReport = done
        }
    }

    func clearCustomTargetReport() {
        customTargetReport = CustomTargetIPReport()
    }

    func buildCurrentNodeSnapshot() -> AuditNodeSnapshot? {
        guard let prof = globalExitProfile ?? directProfile, !prof.ip.isEmpty else {
            return nil
        }
        let unlocked = streamingItems.filter { $0.state == .unlocked || $0.state == .partial }.count
        let gptOK = streamingItems.first(where: { $0.id == "ul_chatgpt" })?.state == .unlocked
            || (!aiEvaluation.chatgptExitLoc.contains("不可达") && !["CN", "HK", "MO", "RU"].contains(String(aiEvaluation.chatgptExitLoc.prefix(2))))
        let claudeOK = streamingItems.first(where: { $0.id == "ul_claude" })?.state == .unlocked
            || (!aiEvaluation.claudeExitLoc.contains("不可达") && !["CN", "HK", "MO", "RU"].contains(String(aiEvaluation.claudeExitLoc.prefix(2))))

        let latencies = splitItems.compactMap(\.latencyMs)
        let avgMs: Double? = latencies.isEmpty ? nil : (latencies.reduce(0, +) / Double(latencies.count))
        let ccTitle = prof.countryCode.isEmpty ? prof.country : prof.countryCode
        let shortOrg = prof.asn.isEmpty ? (prof.isp.isEmpty ? prof.org : prof.isp) : prof.asn

        return AuditNodeSnapshot(
            capturedAt: Date(),
            label: "\(prof.flagEmoji) \(ccTitle) · \(shortOrg)",
            exitIP: prof.ip,
            countryFlagAndCode: "\(prof.flagEmoji) \(ccTitle)",
            healthScore: overallHealthScore,
            riskScore: blacklistReport.isCompleted ? blacklistReport.riskScore : max(5, 100 - aiEvaluation.trustScore),
            lineageText: deepIntelReport.isCompleted ? deepIntelReport.lineageClass.rawValue : prof.ipTypeBadge,
            isNativeIP: blacklistReport.nativeness.isNativeIP,
            isSentToCN: deepIntelReport.isSentToCN,
            unlockedCount: unlocked,
            totalStreamingCount: streamingItems.count,
            chatgptOK: gptOK,
            claudeOK: claudeOK,
            quicOK: protocolStackReport.http3QuicSupported,
            pathMTU: protocolStackReport.pathMTU,
            avgSplitLatencyMs: avgMs
        )
    }

    func pinCurrentNodeAsBaseline() {
        if let snap = buildCurrentNodeSnapshot() {
            pinnedBaselineNode = snap
        }
    }

    func clearPinnedBaseline() {
        pinnedBaselineNode = nil
    }

    func exportMarkdownSummary(masked: Bool = false) -> String {
        let fmtIP: (String) -> String = { raw in
            guard !raw.isEmpty else { return "—" }
            return masked ? Fmt.maskIP(raw, masked: true) : raw
        }
        var lines: [String] = []
        lines.append("# NetMeter 网络出口、解锁与隐私全景体检报告")
        lines.append("- 生成时间：\(Fmt.fullDateTimeFormatter.string(from: Date()))")
        lines.append("- 综合健康分：**\(overallHealthScore) / 100**")
        if let d = directProfile {
            lines.append("- 国内宽带直连：`\(fmtIP(d.ip))` (\(d.locationDisplay) · \(d.org.isEmpty ? d.isp : d.org))")
        }
        if let g = globalExitProfile {
            lines.append("- 全局/代理出口：`\(fmtIP(g.ip))` (\(g.locationDisplay) · \(g.ipTypeBadge) · \(blacklistReport.nativeness.badgeText))")
        }
        if deepIntelReport.isCompleted {
            lines.append("- 血统与防送中：\(deepIntelReport.lineageClass.rawValue) | Google定位：\(deepIntelReport.googleDriftLabel) | 搜索风控：\(deepIntelReport.googleRiskBadge) | WARP：\(deepIntelReport.warpMode.uppercased())")
            lines.append("- BGP 路由与上游：\(deepIntelReport.bgpRouteSummary)")
        }
        lines.append("- AI 风控评估：\(aiEvaluation.gradeLabel) | ChatGPT: `\(aiEvaluation.chatgptExitLoc)` | Claude: `\(aiEvaluation.claudeExitLoc)`")
        if blacklistReport.isCompleted {
            lines.append("- 黑名单与风控值：\(blacklistReport.riskLabel)（命中 \(blacklistReport.hitCount)/\(blacklistReport.nodes.count) 个 DNSBL）")
        }
        let unlockedList = streamingItems.filter { $0.state == .unlocked || $0.state == .partial }
            .map { "\($0.serviceName)(\($0.regionCode.isEmpty ? $0.state.rawValue : $0.regionCode))" }
        if !unlockedList.isEmpty {
            lines.append("- 流媒体与服务解锁 (\(unlockedList.count)/\(streamingItems.count))：\(unlockedList.joined(separator: "、"))")
        }
        if protocolStackReport.isCompleted {
            let openPorts = protocolStackReport.portItems.filter(\.isOpen).map(\.protoAndPort).joined(separator: ", ")
            lines.append("- 协议栈与通透性：HTTP/3(QUIC) \(protocolStackReport.http3QuicSupported ? "支持" : "受阻") | TLS \(protocolStackReport.tlsVersionLabel) | ECH \(protocolStackReport.echSupported ? "支持" : "未开启") | Path MTU \(protocolStackReport.mtuGradeLabel) | 开放端口: \(openPorts)")
        }
        if dnsLeakReport.isCompleted {
            lines.append("- DNS 泄露检测：\(dnsLeakReport.headline)")
        }
        if webrtcReport.isCompleted {
            lines.append("- WebRTC 泄露检测：\(webrtcReport.headline)")
        }
        if natReport.isCompleted {
            lines.append("- UDP NAT 类型：\(natReport.natTypeTitle) (\(natReport.consoleGrade))")
        }
        if ipv6Report.isCompleted {
            lines.append("- IPv6 双栈评分：\(ipv6Report.scoreOutOfTen)/10 (\(ipv6Report.preferredProtocol))")
        }
        if bufferbloatReport.isCompleted {
            lines.append(String(format: "- 带宽与缓冲膨胀：Bufferbloat %@ | 下行 %.1f Mbps / 上行 %.1f Mbps | 空载 %.0f ms -> 下载负载 %.0f ms / 上传负载 %.0f ms",
                                bufferbloatReport.grade,
                                bufferbloatReport.downloadMbps,
                                bufferbloatReport.uploadMbps,
                                bufferbloatReport.unloadedMedianMs,
                                bufferbloatReport.loadedDownloadMs,
                                bufferbloatReport.loadedUploadMs))
        }
        return lines.joined(separator: "\n")
    }

    private nonisolated static func evaluateAIRisk(
        profile: ExitIPProfile?,
        gptTrace: [String: String]?,
        claudeTrace: [String: String]?,
        gptLoc: String,
        claudeLoc: String
    ) -> AIRiskEvaluation {
        let sysTZ = TimeZone.current.identifier
        guard let p = profile, !p.ip.isEmpty else {
            return AIRiskEvaluation(
                trustScore: 50,
                gradeLabel: "待核验 · 未获取到公网出口",
                level: .notice,
                chatgptExitLoc: gptLoc,
                claudeExitLoc: claudeLoc,
                timezoneConsistent: false,
                systemTimezone: sysTZ,
                exitTimezone: "—",
                findings: ["未能获取到全局出口 IP 画像，请检查当前网络连接。"]
            )
        }

        var score = 100
        var findings: [String] = []
        let restrictedRegions: Set<String> = ["CN", "HK", "MO", "RU", "BY", "IR", "KP"]

        if p.isHostingDatacenter {
            score -= 18
            findings.append("当前出口属于云服务商 / 数据中心机房 IP (\(p.org.isEmpty ? p.isp : p.org))，相比住宅家宽更容易触发 Cloudflare 人机验证。")
        } else {
            findings.append("当前出口识别为原生宽带 / 非机房属性 (\(p.isp))，IP 纯净度优秀。")
        }

        if p.isProxyFlagged {
            score -= 16
            findings.append("该 IP 被公共情报库标记有共享代理 / VPN 特征，高风控平台（如 Claude）对共享节点较敏感。")
        }

        let cc = p.countryCode.uppercased()
        if restrictedRegions.contains(cc) {
            score -= 30
            findings.append("当前全局出口位于 \(p.country) (\(cc))，属于 OpenAI / Claude 官方服务受限地区，需为 AI 域名单独配置美/日/新等分流节点。")
        }

        if let cLoc = claudeTrace?["loc"]?.uppercased(), restrictedRegions.contains(cLoc) {
            score -= 15
            findings.append("实测访问 claude.ai 的出口落在了受限地区 (\(cLoc))，请检查分流规则是否遗漏 `claude.ai` / `anthropic.com`。")
        } else if claudeTrace == nil {
            score -= 10
            findings.append("当前网络无法连接 claude.ai 边缘节点。")
        }

        let tzMatch = !p.timezone.isEmpty && p.timezone == sysTZ
        if !tzMatch && !p.timezone.isEmpty && cc != "CN" {
            score -= 6
            findings.append("本机系统时区 (\(sysTZ)) 与出口 IP 所在地时区 (\(p.timezone)) 不一致，部分严格风控站点会参考浏览器时区指纹。")
        }

        let clamped = max(15, min(100, score))
        let (grade, lvl): (String, InsightLevel) = {
            if clamped >= 85 { return ("优秀 (\(clamped)分) · 纯净度高", .normal) }
            if clamped >= 65 { return ("良好 (\(clamped)分) · 常规可用", .normal) }
            if clamped >= 45 { return ("留意 (\(clamped)分) · 易触发验证", .notice) }
            return ("高风险 (\(clamped)分) · 地区受限或高危节点", .anomaly)
        }()

        return AIRiskEvaluation(
            isEvaluated: true,
            trustScore: clamped,
            gradeLabel: grade,
            level: lvl,
            chatgptExitLoc: gptLoc,
            claudeExitLoc: claudeLoc,
            timezoneConsistent: tzMatch,
            systemTimezone: sysTZ,
            exitTimezone: p.timezone.isEmpty ? "—" : p.timezone,
            findings: findings
        )
    }

    // MARK: - 2. Multi-Site Split-Routing & Connectivity Matrix

    func runSplitAndConnectivityCheck(diagnostics: NetworkDiagnosticsService) async {
        isCheckingSplitMatrix = true
        for i in splitItems.indices {
            splitItems[i].isChecking = true
        }
        let targets = splitItems
        let realDirectIP = diagnostics.directPublicIP
        let hasActiveProxyOrTUN = !diagnostics.activeTunnels.isEmpty
            || (diagnostics.detectedProxyModeLabel != nil)

        await withTaskGroup(of: (Int, SplitConnectivityItem).self) { group in
            for (idx, item) in targets.enumerated() {
                group.addTask {
                    let updated = await Self.probeSingleSplitTarget(
                        item: item,
                        realDirectIP: realDirectIP,
                        hasActiveProxyOrTUN: hasActiveProxyOrTUN
                    )
                    return (idx, updated)
                }
            }
            for await (idx, updated) in group {
                if idx < self.splitItems.count {
                    self.splitItems[idx] = updated
                }
            }
        }
        isCheckingSplitMatrix = false
    }

    private nonisolated static func probeSingleSplitTarget(
        item: SplitConnectivityItem,
        realDirectIP: String,
        hasActiveProxyOrTUN: Bool
    ) async -> SplitConnectivityItem {
        var out = item
        out.isChecking = false
        guard let url = URL(string: item.urlString), let host = url.host else {
            return out
        }

        // 检查内核路由接口（是否走 utun）并使用严格 IPv4 / 系统代理探针，避免双栈域名被物理网卡国内 IPv6 旁路抢占
        let routeIface = routeInterfaceForHost(host)
        let isTUNRoute = routeIface.hasPrefix("utun")

        if let res = await CurlHTTPProbe.fetch(item.urlString, timeout: 13.0, mode: .v4Only, maxBytes: 4096) {
            let code = res.statusCode
            out.reachable = (200..<500).contains(code)
            out.statusCode = code
            out.latencyMs = res.handshakeMs

            let usedHTTPProxy = res.remoteIP == "127.0.0.1" || !CurlHTTPProbe.activeSystemProxyArg().isEmpty
            let localAddr = res.localIP
            let remoteAddr = res.remoteIP
            let usedTUNByAddr = localAddr.hasPrefix("198.18.") || localAddr.hasPrefix("198.19.")
                || remoteAddr.hasPrefix("198.18.") || remoteAddr.hasPrefix("198.19.")

            let bodyText = String(decoding: res.data.prefix(2048), as: UTF8.self)
            var parsedExitIP = ""
            var parsedLoc = ""

            if item.urlString.contains("/cdn-cgi/trace") {
                let kv = parseKeyValueTrace(bodyText)
                parsedExitIP = kv["ip"] ?? ""
                parsedLoc = kv["loc"] ?? ""
                if let colo = kv["colo"], !colo.isEmpty {
                    parsedLoc = parsedLoc.isEmpty ? colo : "\(parsedLoc) · \(colo)"
                }
            } else if item.id == "cn_ipecho" {
                if let ipMatch = extractFirstIPv4(from: bodyText) {
                    parsedExitIP = ipMatch
                }
                parsedLoc = bodyText.contains("中国") ? "CN" : ""
            } else if item.id == "cn_bilibili",
                      let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
                      let dataObj = json["data"] as? [String: Any] {
                parsedExitIP = (dataObj["addr"] as? String) ?? ""
                let country = (dataObj["country"] as? String) ?? ""
                let prov = (dataObj["province"] as? String) ?? ""
                parsedLoc = (country == "中国" || !prov.isEmpty) ? "CN · \(prov)" : country
            }

            // 判断真实走直连还是代理分流
            let isDirectExit: Bool = {
                if !parsedExitIP.isEmpty && !realDirectIP.isEmpty && parsedExitIP == realDirectIP {
                    return true
                }
                if parsedLoc.hasPrefix("CN") {
                    return true
                }
                if !parsedLoc.isEmpty && !parsedLoc.hasPrefix("CN") {
                    return false
                }
                if usedHTTPProxy {
                    return false
                }
                if (isTUNRoute || usedTUNByAddr) && hasActiveProxyOrTUN {
                    return item.category == .domestic
                }
                return true
            }()

            out.actualPath = isDirectExit ? .directCN : .proxied
            if !parsedExitIP.isEmpty {
                let flag = flagForCountryCode(String(parsedLoc.prefix(2)))
                out.exitBadge = "\(flag) \(parsedExitIP)" + (parsedLoc.isEmpty ? "" : " (\(parsedLoc))")
            } else {
                out.exitBadge = isDirectExit ? "🇨🇳 本地宽带直连" : (usedHTTPProxy ? "🛡️ 系统代理转发" : "🛡️ TUN 隧道分流")
            }

            if !item.expectedProxied && out.actualPath == .proxied && !parsedLoc.hasPrefix("CN") && !parsedExitIP.isEmpty {
                out.ruleWarning = "国内服务绕行了海外代理，建议在分流规则中设为 DIRECT 直连"
            } else if item.category == .aiServices {
                let loc2 = String(parsedLoc.prefix(2)).uppercased()
                if ["CN", "HK", "MO", "RU"].contains(loc2) {
                    out.ruleWarning = "出口位于受限地区 (\(loc2))，可能触发 AI 平台地区限制"
                } else if out.actualPath == .directCN && hasActiveProxyOrTUN {
                    out.ruleWarning = "未命中代理规则，当前走国内直连"
                }
            }
        } else {
            out.reachable = false
            out.actualPath = .unreachable
            out.exitBadge = "连接超时 / 阻断"
            if item.expectedProxied && !hasActiveProxyOrTUN {
                out.ruleWarning = "当前未开启代理或国际链路受阻"
            }
        }
        return out
    }

    // MARK: - 3. Authoritative DNS Leak & EDNS Client Subnet Test

    func runDNSLeakCheck(diagnostics: NetworkDiagnosticsService) async {
        isCheckingDNSLeak = true
        let hasActiveTUN = !diagnostics.activeTunnels.isEmpty || diagnostics.detectedProxyModeLabel == "TUN"
        let hasProxyOrTUN = hasActiveTUN
            || (diagnostics.detectedProxyModeLabel != nil)
            || (diagnostics.proxyPublicIP.contains(".") && diagnostics.proxyPublicIP != diagnostics.directPublicIP)
        let localDNSServers = (diagnostics.ethernetDetail.isConnected ? diagnostics.ethernetDetail.dnsServers : diagnostics.wifiDetail.dnsServers)

        let report = await Task.detached(priority: .userInitiated) { () -> DNSLeakAuditReport in
            var observed: [String: DNSLeakServerItem] = [:]

            await withTaskGroup(of: DNSLeakServerItem?.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        let randHex = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
                        let urlStr = "https://\(randHex).edns.ip-api.com/json"
                        guard let res = await CurlHTTPProbe.fetch(urlStr, timeout: 15.5, mode: .v4Only, maxBytes: 4096),
                              res.statusCode == 200,
                              let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
                              let dnsObj = json["dns"] as? [String: Any] else {
                            return nil
                        }
                        let dnsIP = (dnsObj["ip"] as? String) ?? ""
                        let dnsGeo = (dnsObj["geo"] as? String) ?? ""
                        guard !dnsIP.isEmpty else { return nil }

                        let ednsObj = json["edns"] as? [String: Any]
                        let ednsIP = (ednsObj?["ip"] as? String) ?? ""
                        let ednsGeo = (ednsObj?["geo"] as? String) ?? ""
                        let isCN = dnsGeo.localizedCaseInsensitiveContains("China")
                            || ednsGeo.localizedCaseInsensitiveContains("China")
                            || OfflineGeoIPDatabase.lookup(ipOrKey: dnsIP)?.flag == "🇨🇳"

                        return DNSLeakServerItem(
                            dnsIP: dnsIP,
                            dnsGeo: dnsGeo,
                            ednsSubnet: ednsIP,
                            ednsGeo: ednsGeo,
                            isDomesticISP: isCN
                        )
                    }
                }
                for await item in group {
                    if let item {
                        observed[item.dnsIP] = item
                    }
                }
            }

            let list = observed.values.sorted { $0.dnsIP < $1.dnsIP }
            guard !list.isEmpty else {
                return DNSLeakAuditReport(
                    isCompleted: true,
                    level: .notice,
                    headline: "未能完成权威 DNS 探针握手",
                    detail: "可能是当前网络 DNS 响应超时或阻断了随机子域名 HTTPS 请求，建议点击右上角「检测 DNS 泄露」复测。",
                    observedServers: [],
                    hasECSExposure: false
                )
            }

            let hasCNResolver = list.contains(where: \.isDomesticISP)
            let hasECS = list.contains { !$0.ednsSubnet.isEmpty && $0.ednsGeo.localizedCaseInsensitiveContains("China") }
            let hasLocalDomesticDNS = localDNSServers.contains { ip in
                ip == "114.114.114.114" || ip == "223.5.5.5" || ip == "119.29.29.29"
                    || OfflineGeoIPDatabase.lookup(ipOrKey: ip)?.flag == "🇨🇳"
                    || ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.")
            }

            if hasProxyOrTUN && hasCNResolver {
                return DNSLeakAuditReport(
                    isCompleted: true,
                    level: .anomaly,
                    headline: "检测到 DNS 国内出口泄露",
                    detail: "代理运行期间，海外权威域名服务器收到了来自中国境内运营商 DNS（或携带国内真实网段 EDNS）的解析请求，建议在代理客户端开启 TUN 劫持 / Fake-IP 或关闭浏览器直连 DoH。",
                    observedServers: list,
                    hasECSExposure: hasECS
                )
            } else if hasProxyOrTUN && !hasActiveTUN && hasLocalDomesticDNS {
                return DNSLeakAuditReport(
                    isCompleted: true,
                    level: .notice,
                    headline: "HTTP 代理通道未泄露，但系统级 UDP 53 仍直连本地 DNS",
                    detail: "当前仅开启了系统 HTTP/SOCKS 代理而未启用 TUN 虚拟网卡：浏览器代理流量由远端解析，但终端与原生 App 直接发起的 DNS 仍会发往本地网关/国内 DNS（\(localDNSServers.joined(separator: ", "))）。",
                    observedServers: list,
                    hasECSExposure: false
                )
            } else if hasProxyOrTUN && !hasCNResolver {
                return DNSLeakAuditReport(
                    isCompleted: true,
                    level: .normal,
                    headline: "海外域名未发现 DNS 泄露（远端解析隔离正常）",
                    detail: "海外随机权威子域名观测到的递归 DNS 均位于海外代理侧节点（注：若代理采用分流模式，命中 GEOIP-CN 判定的未收录域名仍可能按客户端配置先询问本地 DNS）。",
                    observedServers: list,
                    hasECSExposure: false
                )
            } else {
                return DNSLeakAuditReport(
                    isCompleted: true,
                    level: .normal,
                    headline: "当前处于宽带直连模式（观测到 \(list.count) 组递归出口 DNS）",
                    detail: hasECS ? "当前上游公共 DNS 启用了 EDNS 客户端子网 (ECS) 就近调度，会向权威服务器传递所在城市网段前缀。" : "未开启代理时使用运营商或国内公共 DNS 解析属于正常状态。",
                    observedServers: list,
                    hasECSExposure: hasECS
                )
            }
        }.value

        dnsLeakReport = report
        isCheckingDNSLeak = false
    }

    // MARK: - 4. Dual-Engine WebRTC & UDP STUN Leak Test (RFC-5389 UDP + Real WKWebView ICE)

    func runWebRTCLeakCheck(diagnostics: NetworkDiagnosticsService) async {
        isCheckingWebRTC = true
        if !diagnostics.directPublicIP.contains(".") {
            await diagnostics.ensurePublicIPsReady()
        }
        let knownDirectV4: String = {
            if diagnostics.directPublicIP.contains(".") { return diagnostics.directPublicIP }
            if let dp = directProfile?.ip, dp.contains(".") { return dp }
            return ""
        }()
        let realDirectIPv6 = diagnostics.directPublicIPv6
        let proxyIP: String = {
            if diagnostics.proxyPublicIP.contains(".") { return diagnostics.proxyPublicIP }
            if let gp = globalExitProfile?.ip, gp.contains(".") { return gp }
            return ""
        }()
        let globalExitCC = (globalExitProfile?.countryCode ?? "").uppercased()
        let hasProxyOrTUN = !diagnostics.activeTunnels.isEmpty
            || (diagnostics.detectedProxyModeLabel != nil)
            || (proxyIP.contains(".") && !knownDirectV4.isEmpty && proxyIP != knownDirectV4)

        let isIPRealDomesticLeak: @Sendable (String) -> Bool = { ip in
            guard hasProxyOrTUN, !ip.isEmpty else { return false }
            if !knownDirectV4.isEmpty && ip == knownDirectV4 { return true }
            if !realDirectIPv6.isEmpty && ip.lowercased() == realDirectIPv6.lowercased() { return true }
            // 若已知全局代理出口位于海外且该 STUN 反射 IP 既不等于代理出口，又命中中国境内运营商网段（如 124.79.x.x / 240e::），铁定为真实宽带泄露
            if !proxyIP.isEmpty && ip != proxyIP && globalExitCC != "CN" {
                if OfflineGeoIPDatabase.lookup(ipOrKey: ip)?.flag == "🇨🇳" {
                    return true
                }
            }
            return false
        }

        // Engine 1: 原生 RFC-5389 UDP STUN 多节点并发探测（覆盖 IP 直连海外 Anycast、海外域名与活跃国内分流 STUN，自带双次重试防 Fake-IP 首包冷解析丢包）
        let stunTask = Task.detached(priority: .userInitiated) { () -> [STUNProbeNodeResult] in
            let servers: [(name: String, host: String, port: UInt16)] = [
                ("Cloudflare Anycast (IP直测)", "162.159.207.0", 3478),
                ("Google STUN (海外域名)", "stun.l.google.com", 19302),
                ("小米 STUN (国内分流检测)", "stun.miwifi.com", 3478),
                ("哔哩哔哩 STUN (国内分流检测)", "stun.chat.bilibili.com", 3478),
            ]
            var results: [STUNProbeNodeResult] = []
            await withTaskGroup(of: STUNProbeNodeResult.self) { group in
                for srv in servers {
                    group.addTask {
                        let probe = await withCheckedContinuation { (cont: CheckedContinuation<(reflexiveIP: String?, rttMs: Double?), Never>) in
                            DispatchQueue.global(qos: .userInitiated).async {
                                cont.resume(returning: IPPrivacyAuditService.performRFC5389STUNBinding(host: srv.host, port: srv.port, timeoutMs: 1350))
                            }
                        }
                        let isLeak = probe.reflexiveIP.map(isIPRealDomesticLeak) ?? false
                        return STUNProbeNodeResult(
                            stunName: srv.name,
                            stunServer: "\(srv.host):\(srv.port)",
                            reflexiveIP: probe.reflexiveIP,
                            latencyMs: probe.rttMs,
                            isRealISPLeak: isLeak
                        )
                    }
                }
                for await item in group {
                    results.append(item)
                }
            }
            let order = Dictionary(uniqueKeysWithValues: servers.enumerated().map { ("\($0.element.host):\($0.element.port)", $0.offset) })
            results.sort { (order[$0.stunServer] ?? 99) < (order[$1.stunServer] ?? 99) }
            return results
        }

        // Engine 2: 真实浏览器内核 WKWebView RTCPeerConnection ICE Candidate 提取（同步覆盖海外与国内分流 STUN）
        let collector = WebKitICECollector()
        self.activeWebRTCCollector = collector
        let iceResult = await collector.gatherCandidates(timeoutSeconds: 3.2)
        self.activeWebRTCCollector = nil

        let stunList = await stunTask.value

        var leakedSet = Set<String>()
        for s in stunList where s.isRealISPLeak {
            if let ip = s.reflexiveIP { leakedSet.insert(ip) }
        }
        if hasProxyOrTUN {
            for pub in iceResult.publicIPs where isIPRealDomesticLeak(pub) {
                leakedSet.insert(pub)
            }
        }
        let leakedArray = leakedSet.sorted()

        let report: WebRTCAuditReport
        if !leakedArray.isEmpty {
            let overseasLeaked = stunList.filter { $0.stunServer.contains("162.159.") || $0.stunServer.contains("google") }.contains(where: \.isRealISPLeak)
            let headlineText = overseasLeaked
                ? "检测到 WebRTC 全局真实公网 IP 泄露"
                : "检测到 WebRTC 分流穿透暴露真实宽带 IP"
            let detailText = overseasLeaked
                ? "尽管开启了代理，但海外与国内 STUN UDP 请求均直接绕过代理暴露了你的真实宽带公网 IP（\(leakedArray.joined(separator: ", "))）。建议启用 TUN 虚拟网卡 + UDP 转发，或在浏览器禁用非代理 WebRTC UDP。"
                : "海外 STUN 已走代理或受控，但国内分流规则（DIRECT）放行了 STUN UDP 穿透，使网页只需配置混合/国内 STUN 节点即可在零权限下获取你的真实家庭宽带 IP（\(leakedArray.joined(separator: ", "))）。高风控防关联场景建议在代理规则中拦截 UDP 3478/19302 或启用浏览器 WebRTC 防护。"
            report = WebRTCAuditReport(
                isCompleted: true,
                level: .anomaly,
                headline: headlineText,
                detail: detailText,
                stunResults: stunList,
                webKitHostCandidates: iceResult.hostCandidates,
                webKitPublicCandidates: iceResult.publicIPs,
                leakedRealIPs: leakedArray
            )
        } else if hasProxyOrTUN {
            let anyProxyMatched = stunList.contains { $0.reflexiveIP == proxyIP && !proxyIP.isEmpty }
            report = WebRTCAuditReport(
                isCompleted: true,
                level: .normal,
                headline: anyProxyMatched ? "未发现 WebRTC 泄露（全部 STUN 均走代理或已阻断）" : "未发现真实宽带 IP 泄露（UDP STUN 已隔离）",
                detail: "多节点海外/国内 STUN 与 WebKit RTCPeerConnection 浏览器实测均未暴露你的真实运营商公网地址，内网地址亦由 mDNS 机制保护。",
                stunResults: stunList,
                webKitHostCandidates: iceResult.hostCandidates,
                webKitPublicCandidates: iceResult.publicIPs,
                leakedRealIPs: []
            )
        } else {
            report = WebRTCAuditReport(
                isCompleted: true,
                level: .notice,
                headline: "当前未开启代理（STUN 正常返回本机宽带公网 IP）",
                detail: "直连模式下网页可通过 WebRTC STUN 获取你的运营商公网地址；开启代理/TUN 后可再次点击复测防泄露效果。",
                stunResults: stunList,
                webKitHostCandidates: iceResult.hostCandidates,
                webKitPublicCandidates: iceResult.publicIPs,
                leakedRealIPs: []
            )
        }

        webrtcReport = report
        isCheckingWebRTC = false
    }

    // MARK: - Low-Level Protocol Implementations (Cloudflare Trace, ip-api, RFC-5389 STUN)

    private nonisolated static func fetchCloudflareTraceAsync(urlString: String, ipv6: Bool = false) async -> [String: String]? {
        guard let res = await CurlHTTPProbe.fetch(urlString, timeout: 13.0, mode: ipv6 ? .v6Only : .v4Only, maxBytes: 4096) else {
            return nil
        }
        let text = String(decoding: res.data, as: UTF8.self)
        let parsed = parseKeyValueTrace(text)
        return parsed.isEmpty ? nil : parsed
    }

    private nonisolated static func fetchPlainIPAsync(urlString: String) async -> String? {
        guard let res = await CurlHTTPProbe.fetch(urlString, timeout: 12.0, mode: .v4Only, maxBytes: 2048) else {
            return nil
        }
        let text = String(decoding: res.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(".") else { return nil }
        return extractFirstIPv4(from: text) ?? text
    }

    private nonisolated static func fetchBiliZoneProfileAsync() async -> ExitIPProfile? {
        guard let res = await CurlHTTPProbe.fetch("https://api.bilibili.com/x/web-interface/zone", timeout: 8.0, mode: .v4Only, maxBytes: 4096),
              let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
              let d = json["data"] as? [String: Any],
              let ip = d["addr"] as? String, ip.contains(".") else {
            return nil
        }
        let country = (d["country"] as? String) ?? "中国"
        let prov = (d["province"] as? String) ?? ""
        let city = (d["city"] as? String) ?? ""
        let isp = (d["isp"] as? String) ?? ""
        let isCN = country.contains("中国") || country.uppercased() == "CN"
        let isMobileISP = isp.contains("移动") || isp.localizedCaseInsensitiveContains("mobile")
        let isHosting = isLikelyDatacenterOrg(isp)
        return ExitIPProfile(
            ip: ip,
            country: country,
            countryCode: isCN ? "CN" : "",
            region: prov,
            city: city,
            isp: isp,
            org: isp,
            asn: "",
            timezone: isCN ? "Asia/Shanghai" : "",
            isMobile: isMobileISP,
            isProxyFlagged: false,
            isHostingDatacenter: isHosting
        )
    }

    /// 四级 HTTPS/HTTP 容灾 GeoIP 画像获取（彻底告别单一 ip-api 限流/阻断导致的「待检测」）
    nonisolated static func fetchResilientIPProfileAsync(for ip: String, fallbackBili: ExitIPProfile?) async -> ExitIPProfile? {
        // Stage 1: ip-api.com（含原生 hosting / proxy / mobile 布尔标记）
        if let p = await fetchIPAPIProfileAsync(for: ip) {
            return p
        }
        // Stage 2: ipwho.is（纯 HTTPS、严格 IPv4 路由、支持中文与 ASN/时区）
        if let res = await CurlHTTPProbe.fetch("https://ipwho.is/\(ip)?lang=zh-CN", timeout: 12.0, mode: .v4Only, maxBytes: 8192),
           let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
           (json["success"] as? Bool) != false {
            let conn = json["connection"] as? [String: Any]
            let tz = json["timezone"] as? [String: Any]
            let isp = (conn?["isp"] as? String) ?? ""
            let org = (conn?["org"] as? String) ?? isp
            let asnNum = conn?["asn"].map { "AS\($0)" } ?? ""
            let hosting = isLikelyDatacenterOrg("\(org) \(isp) \(asnNum)")
            return ExitIPProfile(
                ip: (json["ip"] as? String) ?? ip,
                country: (json["country"] as? String) ?? "",
                countryCode: (json["country_code"] as? String) ?? "",
                region: (json["region"] as? String) ?? "",
                city: (json["city"] as? String) ?? "",
                isp: isp,
                org: org,
                asn: asnNum,
                timezone: (tz?["id"] as? String) ?? "",
                isMobile: isp.contains("移动") || isp.localizedCaseInsensitiveContains("mobile"),
                isProxyFlagged: false,
                isHostingDatacenter: hosting
            )
        }
        // Stage 3: api.ip.sb（纯 HTTPS Anycast）
        if let res = await CurlHTTPProbe.fetch("https://api.ip.sb/geoip/\(ip)", timeout: 12.0, mode: .v4Only, maxBytes: 8192),
           let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
           let qip = json["ip"] as? String {
            let isp = (json["isp"] as? String) ?? ""
            let org = (json["organization"] as? String) ?? isp
            let asnNum = json["asn"].map { "AS\($0)" } ?? ""
            return ExitIPProfile(
                ip: qip,
                country: (json["country"] as? String) ?? "",
                countryCode: (json["country_code"] as? String) ?? "",
                region: (json["region"] as? String) ?? "",
                city: (json["city"] as? String) ?? "",
                isp: isp,
                org: org,
                asn: asnNum,
                timezone: (json["timezone"] as? String) ?? "",
                isMobile: isp.localizedCaseInsensitiveContains("mobile"),
                isProxyFlagged: false,
                isHostingDatacenter: isLikelyDatacenterOrg("\(org) \(isp) \(asnNum)")
            )
        }
        // Stage 4: 国内直连 Bilibili 兜底或最小有效画像
        if let fallbackBili, fallbackBili.ip == ip {
            return fallbackBili
        }
        guard !ip.isEmpty else { return nil }
        return ExitIPProfile(
            ip: ip,
            country: "公网出口",
            countryCode: "",
            region: "",
            city: "",
            isp: "基础连通正常",
            org: "",
            asn: "",
            timezone: TimeZone.current.identifier,
            isMobile: false,
            isProxyFlagged: false,
            isHostingDatacenter: false
        )
    }

    private nonisolated static func fetchIPAPIProfileAsync(for ip: String) async -> ExitIPProfile? {
        // 全量采用加密 HTTPS 接口（ipwho.is），杜绝明文 HTTP 暴露被测公网 IP
        let targetPath = ip.isEmpty ? "" : (ip.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ip)
        let urlStr = "https://ipwho.is/\(targetPath)"
        guard let res = await CurlHTTPProbe.fetch(urlStr, timeout: 10.0, mode: .v4Only, maxBytes: 8192),
              let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
              (json["success"] as? Bool) != false else {
            return nil
        }
        let conn = json["connection"] as? [String: Any]
        let tz = json["timezone"] as? [String: Any]
        let sec = json["security"] as? [String: Any]
        let orgStr = (conn?["org"] as? String) ?? ""
        let ispStr = (conn?["isp"] as? String) ?? ""
        let asnNum = conn?["asn"]
        let asnText: String = {
            if let i = asnNum as? Int, i > 0 { return "AS\(i)" }
            if let s = asnNum as? String, !s.isEmpty { return s.hasPrefix("AS") ? s : "AS\(s)" }
            return ""
        }()
        let hosting = (sec?["hosting"] as? Bool) ?? isLikelyDatacenterOrg(orgStr + " " + ispStr)
        let proxyFlag = (sec?["proxy"] as? Bool) ?? (sec?["vpn"] as? Bool) ?? false

        return ExitIPProfile(
            ip: (json["ip"] as? String) ?? ip,
            country: (json["country"] as? String) ?? "",
            countryCode: (json["country_code"] as? String) ?? "",
            region: (json["region"] as? String) ?? "",
            city: (json["city"] as? String) ?? "",
            isp: ispStr,
            org: orgStr,
            asn: asnText,
            timezone: (tz?["id"] as? String) ?? "",
            isMobile: false,
            isProxyFlagged: proxyFlag,
            isHostingDatacenter: hosting
        )
    }

    private nonisolated static func isLikelyDatacenterOrg(_ text: String) -> Bool {
        let lower = text.lowercased()
        let keywords = [
            "cloudflare", "amazon", "aws", "google cloud", "microsoft", "azure", "oracle",
            "digitalocean", "vultr", "linode", "akamai", "choopa", "hetzner", "ovh",
            "contabo", "dmit", "it7", "bandwagon", "racknerd", "multacom", "sharktech",
            "psychz", "zenlayer", "leaseweb", "cogent", "datacamp", "m247", "tzulo",
            "alibaba", "aliyun", "tencent cloud", "aceville", "huawei cloud", "ucloud", "hosting", "datacenter", "vps"
        ]
        return keywords.contains { lower.contains($0) }
    }

    private nonisolated static func parseKeyValueTrace(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    private nonisolated static func routeInterfaceForHost(_ host: String) -> String {
        guard let out = SafeProcessRunner.run(executable: "/sbin/route", arguments: ["-n", "get", host], timeout: 1.5),
              !out.timedOut,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return ""
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("interface:") {
                return s.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }

    private nonisolated static func extractFirstIPv4(from text: String) -> String? {
        let pattern = #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return String(text[range])
    }

    private nonisolated static func flagForCountryCode(_ code: String) -> String {
        let clean = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard clean.count == 2, clean.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else {
            return "🌐"
        }
        var out = ""
        for sc in clean.unicodeScalars {
            if let f = UnicodeScalar(127397 + sc.value) {
                out.unicodeScalars.append(f)
            }
        }
        return out
    }

    /// 纯 Swift 实现 RFC-5389 STUN Binding Request (0x0001) 与 XOR-MAPPED-ADDRESS (0x0020) / MAPPED-ADDRESS (0x0001) 解码
    private nonisolated static func performRFC5389STUNBinding(host: String, port: UInt16, timeoutMs: Int) -> (reflexiveIP: String?, rttMs: Double?) {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &resPtr) == 0, let first = resPtr else {
            return (nil, nil)
        }
        defer { freeaddrinfo(first) }

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return (nil, nil) }
        defer { close(sock) }

        var tv = timeval(
            tv_sec: timeoutMs / 1000,
            tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000)
        )
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
        // 双次探测防 Fake-IP 首次后台 DNS 解析尚未就绪导致的单包丢弃
        for _ in 0..<2 {
            var req: [UInt8] = [
                0x00, 0x01,
                0x00, 0x00,
                0x21, 0x12, 0xA4, 0x42
            ]
            let txID = (0..<12).map { _ in UInt8.random(in: 0...255) }
            req.append(contentsOf: txID)

            let t0 = DispatchTime.now().uptimeNanoseconds
            let sent = req.withUnsafeBytes { rawBuf in
                sendto(sock, rawBuf.baseAddress, req.count, 0, first.pointee.ai_addr, first.pointee.ai_addrlen)
            }
            guard sent == req.count else { continue }

            var buf = [UInt8](repeating: 0, count: 548)
            let n = recv(sock, &buf, buf.count, 0)
            let t1 = DispatchTime.now().uptimeNanoseconds
            guard n >= 20, buf[0] == 0x01, buf[1] == 0x01, Array(buf[8..<20]) == txID else {
                continue
            }

            let rtt = Double(t1 - t0) / 1_000_000.0
            let msgLen = Int(UInt16(buf[2]) << 8 | UInt16(buf[3]))
            let endIdx = min(n, 20 + msgLen)

            var pos = 20
            var fallbackMappedIP: String? = nil
            while pos + 4 <= endIdx {
                let attrType = UInt16(buf[pos]) << 8 | UInt16(buf[pos + 1])
                let attrLen = Int(UInt16(buf[pos + 2]) << 8 | UInt16(buf[pos + 3]))
                let valStart = pos + 4
                guard valStart + attrLen <= endIdx else { break }

                if (attrType == 0x0020 || attrType == 0x0022) && attrLen >= 8 && buf[valStart + 1] == 0x01 {
                    let b0 = buf[valStart + 4] ^ cookie[0]
                    let b1 = buf[valStart + 5] ^ cookie[1]
                    let b2 = buf[valStart + 6] ^ cookie[2]
                    let b3 = buf[valStart + 7] ^ cookie[3]
                    return ("\(b0).\(b1).\(b2).\(b3)", rtt)
                } else if attrType == 0x0001 && attrLen >= 8 && buf[valStart + 1] == 0x01 {
                    fallbackMappedIP = "\(buf[valStart + 4]).\(buf[valStart + 5]).\(buf[valStart + 6]).\(buf[valStart + 7])"
                }
                let paddedLen = (attrLen + 3) & ~3
                pos = valStart + paddedLen
            }
            if let hit = fallbackMappedIP {
                return (hit, rtt)
            }
        }
        return (nil, nil)
    }
}

// MARK: - URLSession Metrics Helper for Split Check

private final class SplitMetricsCaptureDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    var metrics: URLSessionTaskMetrics?
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        self.metrics = metrics
    }
}

// MARK: - Ephemeral Offscreen WKWebView RTCPeerConnection ICE Gatherer

@MainActor
private final class WebKitICECollector: NSObject, WKScriptMessageHandler {
    private var webView: WKWebView?
    private var hostCandidates: Set<String> = []
    private var publicIPs: Set<String> = []
    private var continuation: CheckedContinuation<(hostCandidates: [String], publicIPs: [String]), Never>?
    private var finished = false

    func gatherCandidates(timeoutSeconds: Double) async -> (hostCandidates: [String], publicIPs: [String]) {
        await withCheckedContinuation { cont in
            self.continuation = cont
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let uc = WKUserContentController()
            uc.add(self, name: "iceCallback")
            config.userContentController = uc

            let wv = WKWebView(frame: .zero, configuration: config)
            self.webView = wv

            let html = """
            <!doctype html><html><body><script>
            (async function() {
              try {
                const pc = new RTCPeerConnection({
                  iceServers: [
                    { urls: "stun:162.159.207.0:3478" },
                    { urls: "stun:stun.l.google.com:19302" },
                    { urls: "stun:stun.miwifi.com:3478" },
                    { urls: "stun:stun.chat.bilibili.com:3478" }
                  ]
                });
                pc.createDataChannel("nm");
                pc.onicecandidate = (e) => {
                  if (e && e.candidate && e.candidate.candidate) {
                    window.webkit.messageHandlers.iceCallback.postMessage(e.candidate.candidate);
                  } else {
                    window.webkit.messageHandlers.iceCallback.postMessage("__DONE__");
                  }
                };
                const offer = await pc.createOffer();
                await pc.setLocalDescription(offer);
                setTimeout(() => {
                  try { pc.close(); } catch (_) {}
                  window.webkit.messageHandlers.iceCallback.postMessage("__DONE__");
                }, 2800);
              } catch (err) {
                window.webkit.messageHandlers.iceCallback.postMessage("__DONE__");
              }
            })();
            </script></body></html>
            """
            wv.loadHTMLString(html, baseURL: URL(string: "https://netmeter.local"))

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self?.finishIfNeeded()
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let line = message.body as? String else { return }
        if line == "__DONE__" {
            finishIfNeeded()
            return
        }
        // ICE candidate format: "candidate:... 1 udp ... <ip_or_mdns> <port> typ <host|srflx|...>"
        let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count >= 8 else { return }
        let addr = parts[4]
        let typIdx = parts.firstIndex(of: "typ")
        let typ = typIdx.flatMap { $0 + 1 < parts.count ? parts[$0 + 1] : nil } ?? ""

        if typ == "host" {
            if addr.hasSuffix(".local") {
                hostCandidates.insert("\(addr) (mDNS 已隐藏真实内网 IP)")
            } else {
                hostCandidates.insert(addr)
            }
        } else if typ == "srflx" || typ == "prflx" {
            publicIPs.insert(addr)
        }
    }

    private func finishIfNeeded() {
        guard !finished else { return }
        finished = true
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "iceCallback")
        webView?.stopLoading()
        webView = nil
        let out = (hostCandidates.sorted(), publicIPs.sorted())
        continuation?.resume(returning: out)
        continuation = nil
    }
}

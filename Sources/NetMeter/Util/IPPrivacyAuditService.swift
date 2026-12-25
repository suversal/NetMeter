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

    // 10. 带宽吞吐与 Bufferbloat 缓冲膨胀评级（按需手动触发，支持绕过代理直测本地宽带）
    @Published var bufferbloatReport: BufferbloatSpeedReport = BufferbloatSpeedReport()
    @Published var bufferbloatBypassProxy: Bool = false

    // 11. 深度出口血统情报：PTR 真伪家宽、防送中、Google 风控态度、WARP 套娃与 BGP 上游精品线
    @Published var deepIntelReport: ExitDeepIntelligenceReport = ExitDeepIntelligenceReport()
    @Published var isCheckingDeepIntel: Bool = false

    // 12. 现代加密协议栈 (HTTP/3 QUIC · TLS ECH · DoH)、隧道阶差、Path MTU 与常用出站端口雷达
    @Published var protocolStackReport: ProtocolAndPortStackReport = ProtocolAndPortStackReport()
    @Published var isCheckingProtocolStack: Bool = false

    // 13. 任意 IP / 域名手动情报查询台
    @Published var customTargetReport: CustomTargetIPReport = CustomTargetIPReport()

    // 14. 节点 A vs 节点 B 横向对比基准快照
    @Published var pinnedBaselineNode: AuditNodeSnapshot? = nil

    // 15. 增强纯净度档案（5 源国内外地理比对 + 双 ISP 住宅鉴别 + 0-100% 风险光谱）
    @Published var enhancedDossier: IPPurityEnhancedDossier = IPPurityEnhancedDossier()
    @Published var isCheckingEnhancedDossier: Bool = false

    // 16. 批量 IP / 节点并发体检（最多 20 条，按纯净度排序 + CSV 导出）
    @Published var batchItems: [BatchIPAuditItem] = []
    @Published var isRunningBatchAudit: Bool = false
    @Published var batchCompletedCount: Int = 0

    private var activeWebRTCCollector: WebKitICECollector? = nil
    private var bufferbloatTask: Task<Void, Never>? = nil
    private var bufferbloatGeneration: UInt64 = 0
    private var batchAuditTask: Task<Void, Never>? = nil
    private var batchAuditGeneration: UInt64 = 0
    private var customTargetTask: Task<Void, Never>? = nil
    private var customTargetGeneration: UInt64 = 0
    private(set) var auditGeneration: UInt64 = 0

    var hasAnyCompletedDimension: Bool {
        aiEvaluation.isEvaluated
            || dnsLeakReport.isCompleted
            || webrtcReport.isCompleted
            || blacklistReport.isCompleted
            || deepIntelReport.isCompleted
            || protocolStackReport.isCompleted
            || natReport.isCompleted
            || ipv6Report.isCompleted
            || bufferbloatReport.isCompleted
            || splitItems.contains(where: { $0.latencyMs != nil || $0.statusCode > 0 || $0.exitBadge != "—" })
            || streamingItems.contains(where: { $0.state != .pending })
            || multiSources.contains(where: { $0.reachable || $0.latencyMs != nil })
    }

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
        SplitConnectivityItem(id: "gl_discord", name: "Discord", category: .globalTech, urlString: "https://discord.com/api/v10/gateway", expectedProxied: true),

        // AI 平台分流核验组（与 AI 护航主流维度对齐，预期走非受限地区纯净代理出口）
        SplitConnectivityItem(id: "ai_chatgpt", name: "OpenAI / ChatGPT", category: .aiServices, urlString: "https://chatgpt.com/cdn-cgi/trace", expectedProxied: true),
        SplitConnectivityItem(id: "ai_claude", name: "Anthropic Claude", category: .aiServices, urlString: "https://claude.ai/cdn-cgi/trace", expectedProxied: true),
        SplitConnectivityItem(id: "ai_gemini", name: "Google Gemini / Agy", category: .aiServices, urlString: "https://gemini.google.com/", expectedProxied: true),
        SplitConnectivityItem(id: "ai_cursor", name: "Cursor", category: .aiServices, urlString: "https://api2.cursor.sh", expectedProxied: true),
        SplitConnectivityItem(id: "ai_grok", name: "Grok / xAI", category: .aiServices, urlString: "https://api.x.ai/v1/models", expectedProxied: true),
        SplitConnectivityItem(id: "ai_deepseek", name: "DeepSeek", category: .aiServices, urlString: "https://api.deepseek.com", expectedProxied: true),
        SplitConnectivityItem(id: "ai_copilot", name: "GitHub Copilot", category: .aiServices, urlString: "https://api.githubcopilot.com/_ping", expectedProxied: true),
        SplitConnectivityItem(id: "ai_perplexity", name: "Perplexity AI", category: .aiServices, urlString: "https://www.perplexity.ai/cdn-cgi/trace", expectedProxied: true),
    ]

    /// 综合安全与分流健康度总分（0...100；仅当核心安全/出口/分流维度至少完成一项时才评分，避免仅跑测速就给 100 分）
    var overallHealthScore: Int {
        let hasCoreAudit = aiEvaluation.isEvaluated
            || dnsLeakReport.isCompleted
            || webrtcReport.isCompleted
            || blacklistReport.isCompleted
            || deepIntelReport.isCompleted
            || splitItems.contains(where: { $0.latencyMs != nil || $0.statusCode > 0 })
        guard hasCoreAudit else { return 0 }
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
        let unreachableCount = splitItems.filter { $0.actualPath == .unreachable && ($0.statusCode > 0 || $0.exitBadge != "—") }.count
        score -= min(16, misroutedCount * 4)
        score -= min(16, unreachableCount * 4)
        return max(15, min(100, score))
    }

    private var fullAuditTask: Task<Void, Never>? = nil

    func cancelFullAudit() {
        fullAuditTask?.cancel()
        fullAuditTask = nil
        auditGeneration &+= 1
        isRunningFullAudit = false
        isCheckingIPProfile = false
        isCheckingBlacklist = false
        isCheckingDeepIntel = false
        isCheckingMultiSources = false
        isCheckingSplitMatrix = false
        isCheckingStreaming = false
        isCheckingProtocolStack = false
        isCheckingDNSLeak = false
        isCheckingWebRTC = false
        isCheckingNAT = false
        isCheckingIPv6 = false
    }

    func invalidateAuditGeneration() {
        cancelFullAudit()
    }

    func runFullAudit(diagnostics: NetworkDiagnosticsService) {
        guard !isRunningFullAudit else { return }
        fullAuditTask?.cancel()
        auditGeneration &+= 1
        let gen = auditGeneration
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

        fullAuditTask = Task { @MainActor [weak self] in
            guard let self, self.auditGeneration == gen, !Task.isCancelled else { return }
            // 先并发启动不依赖直连 IP 预热的探针，同时预热本机物理网卡直连公网 IP
            async let pMulti: Void = self.runMultiSourceWaterfallCheck(expectedGen: gen)
            async let pStream: Void = self.runStreamingUnlockCheck(expectedGen: gen)
            async let pProto: Void = self.runProtocolAndPortStackCheck(expectedGen: gen)
            await diagnostics.ensurePublicIPsReady()
            guard self.auditGeneration == gen, !Task.isCancelled else { return }

            async let p1: Void = self.runIPAndAIRiskCheck(diagnostics: diagnostics, expectedGen: gen)
            async let p3: Void = self.runSplitAndConnectivityCheck(diagnostics: diagnostics, expectedGen: gen)
            async let p5: Void = self.runDNSLeakCheck(diagnostics: diagnostics, expectedGen: gen)
            async let p6: Void = self.runWebRTCLeakCheck(diagnostics: diagnostics, expectedGen: gen)
            async let p7: Void = self.runNATAndIPv6Check(diagnostics: diagnostics, expectedGen: gen)
            _ = await (pMulti, pStream, pProto, p1, p3, p5, p6, p7)
            if self.auditGeneration == gen {
                self.isRunningFullAudit = false
                self.fullAuditTask = nil
            }
        }
    }

    // MARK: - 1. IP Purity & AI Environment Risk Check

    func runIPAndAIRiskCheck(diagnostics: NetworkDiagnosticsService, expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
        isCheckingIPProfile = true
        isCheckingBlacklist = true
        isCheckingDeepIntel = true
        if !diagnostics.directPublicIP.contains(".") {
            await diagnostics.ensurePublicIPsReady()
        }
        guard auditGeneration == gen else { return }
        let hintDirectIP = diagnostics.directPublicIP
        let hintProxyIP = diagnostics.proxyPublicIP
        let primaryBSD: String = {
            let b = diagnostics.detail(for: diagnostics.primaryInterfaceKind).bsdName
            return b.isEmpty ? (NetworkInfoReader.primaryPhysicalInterface() ?? "en0") : b
        }()
        let hasActiveProxyOrTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel)
            || (diagnostics.detectedProxyModeLabel != nil)
            || !CurlHTTPProbe.activeSystemProxyArg().isEmpty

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
                if !hasActiveProxyOrTUN, let bIP = biliProf?.ip, bIP.contains(".") { return bIP }
                return ""
            }()

            let globalIP: String = {
                if let ip = globalTrace?["ip"], ip.contains(".") { return ip }
                if let ip = ipsbIP, ip.contains(".") { return ip }
                if hintProxyIP.contains(".") { return hintProxyIP }
                if !hasActiveProxyOrTUN && !directCandidate.isEmpty { return directCandidate }
                return ""
            }()

            let v6IP = (v6Trace?["ip"]?.contains(":") == true) ? (v6Trace?["ip"] ?? "") : ""

            // 2. 隐私红线：directCandidate（用户真实国内宽带 ISP 公网 IP）严禁传入 CurlHTTPProbe 经由代理查询！严格走物理网卡绑定/本地缓存获取
            async let directProfTask: ExitIPProfile? = {
                guard !directCandidate.isEmpty else { return hasActiveProxyOrTUN ? nil : biliProf }
                if let b = biliProf, b.ip == directCandidate, !b.isp.isEmpty {
                    return b
                }
                return await NetworkDiagnosticsService.cachedOrFetchBoundDirectProfile(
                    for: directCandidate,
                    interfaceBSD: primaryBSD
                )
            }()

            async let globalProfTask: ExitIPProfile? = {
                guard !globalIP.isEmpty else { return nil }
                if !directCandidate.isEmpty && globalIP == directCandidate {
                    return await NetworkDiagnosticsService.cachedOrFetchBoundDirectProfile(
                        for: globalIP,
                        interfaceBSD: primaryBSD
                    )
                }
                return await Self.fetchResilientIPProfileAsync(for: globalIP, fallbackBili: globalIP == biliProf?.ip ? biliProf : nil)
            }()

            let (directProf, rawGlobalProf) = await (directProfTask, globalProfTask)
            let globalProf = rawGlobalProf ?? (hasActiveProxyOrTUN ? nil : directProf)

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

        guard auditGeneration == gen else { return }
        directProfile = outcome.direct
        globalExitProfile = outcome.global
        globalIPv6Exit = outcome.v6
        aiEvaluation = outcome.ai
        isCheckingIPProfile = false

        // 紧随全局出口识别后并发核验 RDAP 原生/广播、6 大全球 DNSBL、PTR 真伪家宽、防送中、WARP 与 BGP 线路（仅在无代理直连模式下允许回退 directProfile，彻底杜绝开启代理且代理出口探测失败时将真实宽带 IP 发往第三方 RDAP/DNSBL）
        let targetProf = globalExitProfile ?? (hasActiveProxyOrTUN ? nil : directProfile)
        let traceSnapshot = outcome.cfTrace
        async let blTask: Void = runBlacklistAndNativenessCheck(
            expectedGen: gen,
            targetOverride: targetProf,
            allowDirectFallback: !hasActiveProxyOrTUN
        )
        async let deepTask = IPDeepIntelligenceEngine.evaluateExitDeepIntelligence(
            profile: targetProf,
            cfTrace: traceSnapshot,
            isLocalExitMode: true
        )
        let (_, deepRep) = await (blTask, deepTask)
        guard auditGeneration == gen else { return }
        deepIntelReport = deepRep
        isCheckingDeepIntel = false

        // 共享同一次目标选择：开启代理但代理出口未知时绝不回退直连宽带 IP 发给第三方（修复 #1）
        let targetIP = targetProf?.ip ?? ""
        if !targetIP.isEmpty {
            isCheckingEnhancedDossier = true
            let hitCount = blacklistReport.hitCount
            let dossier = await IPBatchAndGeoEngine.evaluateEnhancedDossier(
                targetIP: targetIP,
                includeBilibiliCurrentExit: true,
                dnsblHitCount: hitCount
            )
            guard auditGeneration == gen else { return }
            enhancedDossier = dossier
            isCheckingEnhancedDossier = false
        } else {
            enhancedDossier = IPPurityEnhancedDossier()
            isCheckingEnhancedDossier = false
        }
    }

    func runBlacklistAndNativenessCheck(
        expectedGen: UInt64? = nil,
        targetOverride: ExitIPProfile? = nil,
        allowDirectFallback: Bool = false
    ) async {
        let gen = expectedGen ?? auditGeneration
        let targetProf = targetOverride ?? globalExitProfile ?? (allowDirectFallback ? directProfile : nil)
        let ip = targetProf?.ip ?? ""
        isCheckingBlacklist = true
        let rep = await IPAllInOneProbesEngine.evaluateBlacklistAndNativeness(
            targetIP: ip,
            geoCountryCode: targetProf?.countryCode ?? "",
            isHosting: targetProf?.isHostingDatacenter ?? false,
            isProxyFlagged: targetProf?.isProxyFlagged ?? false
        )
        guard auditGeneration == gen else { return }
        blacklistReport = rep
        isCheckingBlacklist = false
    }

    func runMultiSourceWaterfallCheck(expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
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
                guard self.auditGeneration == gen else { continue }
                if multiSources.indices.contains(idx) {
                    multiSources[idx] = updated
                }
            }
        }
        if auditGeneration == gen {
            isCheckingMultiSources = false
        }
    }

    func runStreamingUnlockCheck(expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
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
                guard self.auditGeneration == gen else { continue }
                if streamingItems.indices.contains(idx) {
                    streamingItems[idx] = updated
                }
            }
        }
        if auditGeneration == gen {
            isCheckingStreaming = false
        }
    }

    func runNATAndIPv6Check(diagnostics: NetworkDiagnosticsService, expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
        isCheckingNAT = true
        isCheckingIPv6 = true
        let localIPv4s = diagnostics.localAddresses.filter { !$0.isIPv6 }.map(\.address)
        let publicV6Addrs = diagnostics.localAddresses.filter { $0.isIPv6 && $0.isPublic }
        let hasLocalPubV6 = !publicV6Addrs.isEmpty
        let sampleV6 = publicV6Addrs.first?.address ?? ""

        async let natRes = IPAllInOneProbesEngine.runNATTypeAudit(localInterfaceIPs: localIPv4s)
        async let v6Res = IPAllInOneProbesEngine.runIPv6ReadinessAudit(hasLocalGlobalIPv6: hasLocalPubV6, localIPv6Sample: sampleV6)
        let (nReport, vReport) = await (natRes, v6Res)

        guard auditGeneration == gen else { return }
        natReport = nReport
        ipv6Report = vReport
        isCheckingNAT = false
        isCheckingIPv6 = false
    }

    func runBufferbloatSpeedTest(preferredPhysicalBSD: String = "") {
        guard !bufferbloatReport.isRunning else { return }
        bufferbloatGeneration &+= 1
        let bGen = bufferbloatGeneration
        bufferbloatTask?.cancel()
        bufferbloatReport.isRunning = true
        let boundBSD: String = {
            guard bufferbloatBypassProxy else { return "" }
            return preferredPhysicalBSD.isEmpty ? (NetworkInfoReader.primaryPhysicalInterface() ?? "en0") : preferredPhysicalBSD
        }()
        bufferbloatReport.phaseText = boundBSD.isEmpty
            ? "正在连接测速边缘节点…"
            : "正在通过物理接口 (\(boundBSD)) 直连测量本地宽带缓冲膨胀…"

        bufferbloatTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await IPAllInOneProbesEngine.runBufferbloatTest(bypassPhysicalBSD: boundBSD) { [weak self] phase in
                Task { @MainActor in
                    guard let self, self.bufferbloatGeneration == bGen, self.bufferbloatReport.isRunning else { return }
                    self.bufferbloatReport.phaseText = phase
                }
            }
            guard self.bufferbloatGeneration == bGen else { return }
            self.bufferbloatTask = nil
            self.bufferbloatReport = result
        }
    }

    func cancelBufferbloatTest() {
        bufferbloatGeneration &+= 1
        bufferbloatTask?.cancel()
        bufferbloatTask = nil
        if bufferbloatReport.isRunning {
            bufferbloatReport.isRunning = false
            bufferbloatReport.phaseText = "已取消缓冲膨胀测速"
        }
    }

    func runProtocolAndPortStackCheck(expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
        isCheckingProtocolStack = true
        var pending = protocolStackReport
        pending.portItems = IPDeepIntelligenceEngine.defaultPortItems.map {
            var c = $0; c.isChecking = true; return c
        }
        protocolStackReport = pending

        let rep = await IPDeepIntelligenceEngine.runProtocolAndPortStackAudit()
        guard auditGeneration == gen else { return }
        protocolStackReport = rep
        isCheckingProtocolStack = false
    }

    func queryCustomTargetIP(_ rawInput: String) {
        // 无论新输入是否合法，先取消旧任务并递增代次，彻底杜绝旧请求异步返回覆盖新提示（修复 #13）
        customTargetTask?.cancel()
        customTargetTask = nil
        customTargetGeneration &+= 1
        let gen = customTargetGeneration

        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            customTargetReport = CustomTargetIPReport()
            return
        }
        // 仅保留清洗后的主机名/IP，彻底剥离代理串中的用户名/密码，避免回显泄露凭据（修复 #5）
        let cleaned = IPTargetParser.extractHost(from: trimmed) ?? ""
        guard !cleaned.isEmpty else {
            var bad = CustomTargetIPReport()
            bad.queryInput = "无效目标"
            bad.isCompleted = true
            bad.errorMessage = "无法从输入中提取合法的 IPv4/IPv6 或域名，请检查格式。"
            customTargetReport = bad
            return
        }

        var initial = CustomTargetIPReport()
        initial.queryInput = cleaned
        initial.isQuerying = true
        customTargetReport = initial

        customTargetTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let resolvedIP = await IPDeepIntelligenceEngine.resolveInputToIP(cleaned) else {
                guard !Task.isCancelled, self.customTargetGeneration == gen else { return }
                self.customTargetReport.isQuerying = false
                self.customTargetReport.isCompleted = true
                self.customTargetReport.errorMessage = "无法将「\(cleaned)」解析为合法 IPv4/IPv6 地址，请检查输入格式。"
                return
            }
            guard !Task.isCancelled, self.customTargetGeneration == gen else { return }
            guard IPTargetParser.isPublicRoutableIP(resolvedIP) else {
                self.customTargetReport.resolvedIP = resolvedIP
                self.customTargetReport.isQuerying = false
                self.customTargetReport.isCompleted = true
                self.customTargetReport.errorMessage = "「\(resolvedIP)」为私网/回环或保留地址，已拒绝发往外部情报库查询。"
                return
            }
            self.customTargetReport.resolvedIP = resolvedIP

            let prof = await Self.fetchResilientIPProfileAsync(for: resolvedIP, fallbackBili: nil)
            guard !Task.isCancelled, self.customTargetGeneration == gen else { return }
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
            guard !Task.isCancelled, self.customTargetGeneration == gen else { return }

            var done = CustomTargetIPReport()
            done.queryInput = cleaned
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
        customTargetTask?.cancel()
        customTargetTask = nil
        customTargetGeneration &+= 1
        customTargetReport = CustomTargetIPReport()
    }

    func runBatchAudit(rawText: String) {
        let targets = IPTargetParser.parseBatchTargets(from: rawText)
        guard !targets.isEmpty else { return }

        batchAuditTask?.cancel()
        batchAuditGeneration &+= 1
        let gen = batchAuditGeneration

        isRunningBatchAudit = true
        batchCompletedCount = 0
        batchItems = targets.map { BatchIPAuditItem(id: $0, rawTarget: $0) }

        batchAuditTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let maxConcurrency = 5
            var nextIdx = 0

            await withTaskGroup(of: (Int, BatchIPAuditItem).self) { group in
                while nextIdx < min(maxConcurrency, targets.count) {
                    let i = nextIdx
                    let target = targets[i]
                    nextIdx += 1
                    group.addTask {
                        let res = await IPBatchAndGeoEngine.probeSingleBatchTarget(target)
                        return (i, res)
                    }
                }

                for await (idx, result) in group {
                    if Task.isCancelled || self.batchAuditGeneration != gen { break }
                    if idx < self.batchItems.count {
                        self.batchItems[idx] = result
                    }
                    self.batchCompletedCount += 1

                    if nextIdx < targets.count {
                        let i = nextIdx
                        let target = targets[i]
                        nextIdx += 1
                        group.addTask {
                            let res = await IPBatchAndGeoEngine.probeSingleBatchTarget(target)
                            return (i, res)
                        }
                    }
                }
            }

            guard !Task.isCancelled, self.batchAuditGeneration == gen else { return }
            // 按风险值从低到高排序（失败/未核实项一律置底，绝不排在已验证节点前面，修复 #2）
            self.batchItems.sort { lhs, rhs in
                let lVerified = lhs.isCompleted && lhs.errorMessage == nil && lhs.riskScore != nil
                let rVerified = rhs.isCompleted && rhs.errorMessage == nil && rhs.riskScore != nil
                if lVerified != rVerified { return lVerified }
                return (lhs.riskScore ?? Int.max) < (rhs.riskScore ?? Int.max)
            }
            self.isRunningBatchAudit = false
        }
    }

    func cancelBatchAudit() {
        batchAuditTask?.cancel()
        batchAuditTask = nil
        batchAuditGeneration &+= 1
        isRunningBatchAudit = false
        for i in batchItems.indices where !batchItems[i].isCompleted {
            batchItems[i].isCompleted = true
            batchItems[i].errorMessage = "已取消"
            batchItems[i].locationText = "已取消"
            batchItems[i].riskScore = nil
        }
    }

    func exportBatchCSV(masked: Bool = false) -> String {
        var lines = ["Rank,Target,ResolvedIP,Country,Location,ASN,Org,DualISP,NativeOrBroadcast,RiskScore,Grade,Error"]
        for (idx, item) in batchItems.enumerated() {
            let ipStr = masked ? Fmt.maskIP(item.resolvedIP, masked: true) : item.resolvedIP
            let targetStr = masked ? Fmt.maskIP(item.rawTarget, masked: true) : item.rawTarget
            let nativeStr: String = {
                guard let n = item.isNativeIP else { return "" }
                return n ? "原生IP" : "广播IP"
            }()
            // 未完成或失败项导出空风险分与空等级，绝不输出 0%（修复 #13）
            let scoreStr: String = {
                guard item.isCompleted, item.errorMessage == nil, let s = item.riskScore else { return "" }
                return "\(s)"
            }()
            let gradeStr: String = (item.isCompleted && item.errorMessage == nil && item.riskScore != nil) ? item.gradeShort : ""
            let errStr = item.errorMessage ?? (item.isCompleted ? "" : "未完成")
            let cols = [
                "\(idx + 1)",
                targetStr,
                ipStr,
                item.countryCode,
                item.locationText,
                item.asnText,
                item.orgName,
                item.isCompleted && item.errorMessage == nil ? item.dualISPClass.rawValue : "",
                nativeStr,
                scoreStr,
                gradeStr,
                errStr
            ].map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }
            lines.append(cols.joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }

    func exportCleanBatchSummary(masked: Bool = false) -> String {
        let valid = batchItems.filter { $0.isCompleted && $0.errorMessage == nil && $0.riskScore != nil }
        guard !valid.isEmpty else { return "暂无已核实的批量体检结果" }
        var lines: [String] = ["【NetMeter 批量节点纯净度体检（按风险从低到高）】"]
        for (i, item) in valid.enumerated() {
            let ipShown = masked ? Fmt.maskIP(item.resolvedIP, masked: true) : item.resolvedIP
            let nat = item.isNativeIP == true ? "原生" : (item.isNativeIP == false ? "广播" : "未知")
            let score = item.riskScore ?? 0
            lines.append("\(i + 1). [\(item.gradeShort) 级 · 风险 \(score)] \(item.flagEmoji) \(ipShown) | \(item.dualISPClass.rawValue) · \(nat) | \(item.locationText) (\(item.asnText))")
        }
        return lines.joined(separator: "\n")
    }

    func buildCurrentNodeSnapshot() -> AuditNodeSnapshot? {
        guard let prof = globalExitProfile ?? directProfile, !prof.ip.isEmpty else {
            return nil
        }
        let unlocked = streamingItems.filter { $0.state == .unlocked || $0.state == .partial }.count
        let gptUnlock = streamingItems.first(where: { $0.id == "ul_chatgpt" })?.state
        let gptLoc = aiEvaluation.chatgptExitLoc
        let gptOK: Bool = {
            if let st = gptUnlock, st != .pending {
                return st == .unlocked
            }
            return aiEvaluation.isEvaluated && gptLoc != "—" && !gptLoc.isEmpty && !gptLoc.contains("不可达") && !["CN", "HK", "MO", "RU"].contains(String(gptLoc.prefix(2)))
        }()
        let claudeUnlock = streamingItems.first(where: { $0.id == "ul_claude" })?.state
        let claudeLoc = aiEvaluation.claudeExitLoc
        let claudeOK: Bool = {
            if let st = claudeUnlock, st != .pending {
                return st == .unlocked
            }
            return aiEvaluation.isEvaluated && claudeLoc != "—" && !claudeLoc.isEmpty && !claudeLoc.contains("不可达") && !["CN", "HK", "MO", "RU"].contains(String(claudeLoc.prefix(2)))
        }()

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
        if hasAnyCompletedDimension {
            lines.append("- 综合健康分：**\(overallHealthScore) / 100**")
        } else {
            lines.append("- 综合健康分：**待体检**")
        }
        if let d = directProfile {
            lines.append("- 国内宽带直连：`\(fmtIP(d.ip))` (\(d.locationDisplay) · \(d.org.isEmpty ? d.isp : d.org))")
        }
        if let g = globalExitProfile {
            lines.append("- 全局/代理出口：`\(fmtIP(g.ip))` (\(g.locationDisplay) · \(g.ipTypeBadge) · \(blacklistReport.nativeness.badgeText))")
        }
        if deepIntelReport.isCompleted {
            lines.append("- 血统与防送中：\(deepIntelReport.lineageClass.rawValue) | Google定位：\(deepIntelReport.googleDriftLabel) | 搜索风控：\(deepIntelReport.googleRiskBadge) | WARP：\(deepIntelReport.warpMode.uppercased())")
            lines.append("- BGP 路由与上游：\(Fmt.maskIP(deepIntelReport.bgpRouteSummary, masked: masked))")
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
            lines.append("- DNS 泄露检测：\(Fmt.maskIP(dnsLeakReport.headline, masked: masked))")
        }
        if webrtcReport.isCompleted {
            lines.append("- WebRTC 泄露检测：\(Fmt.maskIP(webrtcReport.headline, masked: masked))")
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

        // GeoIP 全部失败仅拿到兜底占位画像时，严禁按原生住宅打 100 分满分！
        let isSyntheticFallback = p.countryCode.isEmpty && (p.isp == "基础连通正常" || p.country == "公网出口")
        if isSyntheticFallback {
            return AIRiskEvaluation(
                trustScore: 50,
                gradeLabel: "GeoIP 未核实 · 暂不评分",
                level: .notice,
                chatgptExitLoc: gptLoc,
                claudeExitLoc: claudeLoc,
                timezoneConsistent: false,
                systemTimezone: sysTZ,
                exitTimezone: "未知",
                findings: ["外部 GeoIP 情报源全部超时或受限，无法核实当前出口的机房/代理属性，暂不评定高纯净度，请稍后复测。"]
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

    func runSplitAndConnectivityCheck(diagnostics: NetworkDiagnosticsService, expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
        isCheckingSplitMatrix = true
        for i in splitItems.indices {
            splitItems[i].isChecking = true
        }
        let targets = splitItems
        let realDirectIP = diagnostics.directPublicIP
        let physBSD: String = {
            let b = diagnostics.detail(for: diagnostics.primaryInterfaceKind).bsdName
            return b.isEmpty ? (NetworkInfoReader.primaryPhysicalInterface() ?? "en0") : b
        }()
        let hasActiveProxyOrTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel)
            || (diagnostics.detectedProxyModeLabel != nil)
            || !CurlHTTPProbe.activeSystemProxyArg().isEmpty

        // 第一阶段：先并发执行带公网出口回显的哨兵节点（cn_bilibili / cn_ipecho / gl_cloudflare），实锤识别当前 TUN/代理是否处于 GLOBAL 全局代理模式或 DIRECT 直连模式
        let sentinelIDs: Set<String> = ["cn_bilibili", "cn_ipecho", "gl_cloudflare"]
        var sentinelResults: [Int: SplitConnectivityItem] = [:]
        await withTaskGroup(of: (Int, SplitConnectivityItem).self) { group in
            for (idx, item) in targets.enumerated() where sentinelIDs.contains(item.id) {
                group.addTask {
                    let updated = await Self.probeSingleSplitTarget(
                        item: item,
                        realDirectIP: realDirectIP,
                        physBSD: physBSD,
                        hasActiveProxyOrTUN: hasActiveProxyOrTUN,
                        domesticRoutedOverseas: nil,
                        overseasRoutedDirect: nil
                    )
                    return (idx, updated)
                }
            }
            for await (idx, updated) in group {
                sentinelResults[idx] = updated
                if self.auditGeneration == gen && idx < self.splitItems.count {
                    self.splitItems[idx] = updated
                }
            }
        }

        guard auditGeneration == gen else { return }

        let domSentinels = sentinelResults.values.filter { $0.category == .domestic && $0.reachable }
        let domesticRoutedOverseas: Bool? = domSentinels.isEmpty ? nil : domSentinels.contains(where: { $0.actualPath == .proxied })
        let glSentinels = sentinelResults.values.filter { $0.id == "gl_cloudflare" && $0.reachable }
        let overseasRoutedDirect: Bool? = glSentinels.isEmpty ? nil : glSentinels.allSatisfy({ $0.actualPath == .directCN })

        // 第二阶段：结合真实哨兵路由基准并发探测其余站点（非回显国内站点支持与物理网卡直连比对，彻底告别盲目按 category 猜测）
        await withTaskGroup(of: (Int, SplitConnectivityItem).self) { group in
            for (idx, item) in targets.enumerated() where !sentinelIDs.contains(item.id) {
                group.addTask {
                    let updated = await Self.probeSingleSplitTarget(
                        item: item,
                        realDirectIP: realDirectIP,
                        physBSD: physBSD,
                        hasActiveProxyOrTUN: hasActiveProxyOrTUN,
                        domesticRoutedOverseas: domesticRoutedOverseas,
                        overseasRoutedDirect: overseasRoutedDirect
                    )
                    return (idx, updated)
                }
            }
            for await (idx, updated) in group {
                guard self.auditGeneration == gen else { continue }
                if idx < self.splitItems.count {
                    self.splitItems[idx] = updated
                }
            }
        }
        if auditGeneration == gen {
            isCheckingSplitMatrix = false
        }
    }

    private nonisolated static func probeSingleSplitTarget(
        item: SplitConnectivityItem,
        realDirectIP: String,
        physBSD: String,
        hasActiveProxyOrTUN: Bool,
        domesticRoutedOverseas: Bool?,
        overseasRoutedDirect: Bool?
    ) async -> SplitConnectivityItem {
        var out = item
        out.isChecking = false
        guard let url = URL(string: item.urlString), let host = url.host else {
            return out
        }

        let routeIface = routeInterfaceForHost(host)
        let isTUNRoute = routeIface.hasPrefix("utun")

        if let res = await CurlHTTPProbe.fetch(item.urlString, timeout: 13.0, mode: .v4Only, maxBytes: 4096) {
            let code = res.statusCode
            let lowerHost = host.lowercased()
            let isAPIEndpoint = lowerHost.hasPrefix("api.") || lowerHost.hasPrefix("api2.")
            // 仅将 200...399（及纯 API 网关的 401/404/405 无凭据连通响应）标为可达，绝不将 403/451/429/5xx 误判为可达
            out.reachable = (200...399).contains(code) || (isAPIEndpoint && (code == 401 || code == 404 || code == 405))
            out.statusCode = code
            out.latencyMs = res.handshakeMs

            let usedHTTPProxy = res.remoteIP == "127.0.0.1" || res.remoteIP == "::1" || !CurlHTTPProbe.activeSystemProxyArg().isEmpty
            let localAddr = res.localIP
            let remoteAddr = res.remoteIP
            let usedTUNByAddr = LANClassifier.isFakeIP(localAddr)
                || LANClassifier.isFakeIP(remoteAddr)
                || localAddr.hasPrefix("198.19.") || remoteAddr.hasPrefix("198.19.")
                || localAddr.hasPrefix("172.19.")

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
                if bodyText.contains("中国") {
                    parsedLoc = "CN"
                } else if !parsedExitIP.isEmpty, OfflineGeoIPDatabase.lookup(ipOrKey: parsedExitIP)?.flag == "🇨🇳" {
                    parsedLoc = "CN"
                } else if !parsedExitIP.isEmpty && !realDirectIP.isEmpty && parsedExitIP != realDirectIP {
                    parsedLoc = "Overseas"
                }
            } else if item.id == "cn_bilibili",
                      let json = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
                      let dataObj = json["data"] as? [String: Any] {
                parsedExitIP = (dataObj["addr"] as? String) ?? ""
                let country = (dataObj["country"] as? String) ?? ""
                let prov = (dataObj["province"] as? String) ?? ""
                let isHKTWMO = prov.contains("香港") || prov.contains("澳门") || prov.contains("澳門") || prov.contains("台湾") || prov.contains("台灣")
                if country == "中国" && !isHKTWMO {
                    parsedLoc = prov.isEmpty ? "CN" : "CN · \(prov)"
                } else if isHKTWMO {
                    parsedLoc = prov
                } else {
                    parsedLoc = country
                }
            }

            // 实锤判定真实走国内直连还是代理分流（不盲猜 item.category == .domestic）
            var isDirectExit = true
            if !parsedExitIP.isEmpty && realDirectIP.contains(".") && parsedExitIP == realDirectIP {
                isDirectExit = true
            } else if parsedLoc.hasPrefix("CN") {
                isDirectExit = true
            } else if !parsedLoc.isEmpty && !parsedLoc.hasPrefix("CN") {
                isDirectExit = false
            } else if !parsedExitIP.isEmpty && realDirectIP.contains(".") && parsedExitIP != realDirectIP {
                isDirectExit = (OfflineGeoIPDatabase.lookup(ipOrKey: parsedExitIP)?.flag == "🇨🇳")
            } else if (usedHTTPProxy || isTUNRoute || usedTUNByAddr) && hasActiveProxyOrTUN {
                if item.category == .domestic {
                    if let domOverseas = domesticRoutedOverseas {
                        isDirectExit = !domOverseas
                    } else if !LANClassifier.isFakeIP(remoteAddr) && remoteAddr != "127.0.0.1" && remoteAddr != "::1" && !remoteAddr.isEmpty {
                        isDirectExit = (OfflineGeoIPDatabase.lookup(ipOrKey: remoteAddr)?.flag == "🇨🇳")
                    } else {
                        isDirectExit = !usedHTTPProxy
                    }
                } else {
                    if overseasRoutedDirect == true {
                        isDirectExit = true
                    } else {
                        isDirectExit = false
                    }
                }
            } else {
                isDirectExit = true
            }

            out.actualPath = out.reachable ? (isDirectExit ? .directCN : .proxied) : (code > 0 ? (isDirectExit ? .directCN : .proxied) : .unreachable)
            if !parsedExitIP.isEmpty {
                let flag = flagForCountryCode(String(parsedLoc.prefix(2)))
                out.exitBadge = "\(flag) \(parsedExitIP)" + (parsedLoc.isEmpty ? "" : " (\(parsedLoc))")
            } else if !out.reachable && code > 0 {
                out.exitBadge = "HTTP \(code) 受限/拦截"
            } else {
                out.exitBadge = isDirectExit ? "🇨🇳 本地宽带直连" : (usedHTTPProxy ? "🛡️ 系统代理转发" : "🛡️ TUN 隧道分流")
            }

            if !out.reachable && (code == 403 || code == 451 || code == 429) {
                out.ruleWarning = "目标站点返回 HTTP \(code) 风控/地区拦截，建议切换纯净代理出口"
            } else if !item.expectedProxied && out.actualPath == .proxied {
                out.ruleWarning = "国内服务绕行了海外代理（如全局代理模式），建议切换为 Rule 分流或设为 DIRECT"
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

    private nonisolated static func probeBoundDirectRemoteAndRTT(
        urlString: String,
        host: String,
        physBSD: String
    ) -> (remoteIP: String, rttMs: Double)? {
        guard let realA = NetworkDiagnosticsService.resolveHostViaBoundUDPDNS(host, interfaceBSD: physBSD, ipv6: false) else {
            return nil
        }
        let args = [
            "-s", "-I", "-o", "/dev/null",
            "--interface", physBSD, "--noproxy", "*",
            "--resolve", "\(host):443:\(realA)",
            "--max-time", "3.5", "-4",
            "-w", "%{remote_ip}\t%{time_appconnect}",
            urlString
        ]
        guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 4.5),
              !out.timedOut, out.status == 0 else {
            return nil
        }
        let parts = String(decoding: out.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t")
            .map(String.init)
        guard parts.count >= 2, let sec = Double(parts[1]), sec > 0 else { return nil }
        return (parts[0], sec * 1000.0)
    }

    // MARK: - 3. Authoritative DNS Leak & EDNS Client Subnet Test

    func runDNSLeakCheck(diagnostics: NetworkDiagnosticsService, expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
        isCheckingDNSLeak = true
        let hasActiveTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel) || diagnostics.detectedProxyModeLabel == "TUN"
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
                        // 使用 item.id (dnsIP|ednsSubnet) 做键，避免后到的无 ECS 记录覆盖已检出的 ECS 泄露
                        observed[item.id] = item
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
                    || LANClassifier.isPrivateV4(ip)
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

        guard auditGeneration == gen else { return }
        dnsLeakReport = report
        isCheckingDNSLeak = false
    }

    // MARK: - 4. Dual-Engine WebRTC & UDP STUN Leak Test (RFC-5389 UDP + Real WKWebView ICE)

    func runWebRTCLeakCheck(diagnostics: NetworkDiagnosticsService, expectedGen: UInt64? = nil) async {
        let gen = expectedGen ?? auditGeneration
        isCheckingWebRTC = true
        if !diagnostics.directPublicIP.contains(".") {
            await diagnostics.ensurePublicIPsReady()
        }
        guard auditGeneration == gen else { return }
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
        let hasProxyOrTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel)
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
            let totalCount = stunList.count
            let matchedProxyCount = stunList.filter { !proxyIP.isEmpty && $0.reflexiveIP == proxyIP }.count
            let respondedCount = stunList.filter { $0.reflexiveIP != nil }.count
            let timeoutCount = max(0, totalCount - respondedCount)
            let hasBrowserSample = !iceResult.publicIPs.isEmpty || !iceResult.hostCandidates.isEmpty
            let browserNote = hasBrowserSample ? "浏览器已采集到 ICE 候选且无泄露" : "浏览器未返回 ICE 候选（可能被系统/WebKit 限制）"

            if respondedCount == 0 && !hasBrowserSample {
                report = WebRTCAuditReport(
                    isCompleted: true,
                    level: .notice,
                    headline: "STUN 探测全部超时（0/\(totalCount)）且无浏览器候选，无法确认是否已隔离",
                    detail: "当前所有 UDP STUN 节点均未响应，\(browserNote)；可能是网络阻断或临时超时，建议联网后复测，勿直接视为已安全隔离。",
                    stunResults: stunList,
                    webKitHostCandidates: iceResult.hostCandidates,
                    webKitPublicCandidates: iceResult.publicIPs,
                    leakedRealIPs: []
                )
            } else if totalCount > 0 && matchedProxyCount == totalCount {
                report = WebRTCAuditReport(
                    isCompleted: true,
                    level: .normal,
                    headline: "未发现 WebRTC 泄露（\(matchedProxyCount)/\(totalCount) 节点全部走代理）",
                    detail: "全部 \(totalCount) 个海外/国内 STUN 节点均返回代理出口 IP，\(browserNote)。",
                    stunResults: stunList,
                    webKitHostCandidates: iceResult.hostCandidates,
                    webKitPublicCandidates: iceResult.publicIPs,
                    leakedRealIPs: []
                )
            } else {
                // 部分匹配 + 部分超时/未知地址绝不夸大为「全部走代理」（修复 #4）
                report = WebRTCAuditReport(
                    isCompleted: true,
                    level: .notice,
                    headline: "部分 STUN 节点未确认（\(matchedProxyCount)/\(totalCount) 匹配代理 · \(timeoutCount) 超时）",
                    detail: "已响应 \(respondedCount)/\(totalCount) 个节点且未命中已知宽带公网 IP，但有 \(timeoutCount) 个节点超时或返回未知地址，\(browserNote)。",
                    stunResults: stunList,
                    webKitHostCandidates: iceResult.hostCandidates,
                    webKitPublicCandidates: iceResult.publicIPs,
                    leakedRealIPs: []
                )
            }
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

        guard auditGeneration == gen else { return }
        webrtcReport = report
        isCheckingWebRTC = false
    }

    // MARK: - Low-Level Protocol Implementations (Cloudflare Trace, ip-api, RFC-5389 STUN)

    private nonisolated static func fetchCloudflareTraceAsync(urlString: String, ipv6: Bool = false) async -> [String: String]? {
        if let res = await CurlHTTPProbe.fetch(urlString, timeout: 16.0, mode: ipv6 ? .v6Only : .v4Only, maxBytes: 4096) {
            let text = String(decoding: res.data, as: UTF8.self)
            let parsed = parseKeyValueTrace(text)
            if !parsed.isEmpty { return parsed }
        }
        // 首轮若受代理冷启动 DNS 解析耗时影响未拿到响应，自动轻量重试一次，杜绝误报「不可达」
        guard !ipv6, let retry = await CurlHTTPProbe.fetch(urlString, timeout: 12.0, mode: .v4Only, maxBytes: 4096) else {
            return nil
        }
        let text = String(decoding: retry.data, as: UTF8.self)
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

    /// 复用 STUNLeakProbe 非阻塞 poll() + RFC-5389 20 字节原生编解码器（支持 IPv4 / IPv6 XOR-MAPPED-ADDRESS）
    private nonisolated static func performRFC5389STUNBinding(host: String, port: UInt16, timeoutMs: Int) -> (reflexiveIP: String?, rttMs: Double?) {
        STUNLeakProbe.queryServer(host: host, port: port, timeoutMs: timeoutMs, allowIPv6: false)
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

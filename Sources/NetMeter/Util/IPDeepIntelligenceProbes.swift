import Darwin
import Foundation
import Network

// MARK: - 1. 深度出口情报：PTR 真伪家宽四级鉴别 · 防送中 · Google 风控态度 · WARP 套娃 · BGP 上游精品线

enum ExitLineageClass: String, Equatable, Sendable {
    case residentialISP = "真家宽住宅 (Residential)"
    case businessISP = "商业/专线宽带 (Business)"
    case cloudHosting = "云厂商/机房 (IDC Hosting)"
    case warpRelay = "WARP 套娃出口 (CF WARP)"

    var level: InsightLevel {
        switch self {
        case .residentialISP, .businessISP: return .normal
        case .cloudHosting, .warpRelay: return .notice
        }
    }
}

struct BGPUpstreamBadge: Identifiable, Equatable, Sendable {
    var id: String { asn }
    let asn: String
    let label: String
    let isPremiumRoute: Bool
}

struct ExitDeepIntelligenceReport: Equatable, Sendable {
    var isCompleted: Bool = false
    var targetIP: String = ""

    // 1) PTR 反向解析与四级家宽/机房血统
    var ptrHostname: String = ""
    var lineageClass: ExitLineageClass = .businessISP
    var lineageReason: String = "待检测反向解析与自治系统指纹"

    // 2) Cloudflare WARP 套娃识别
    var warpMode: String = "off"                // off / on / plus
    var isWarpRelay: Bool { warpMode == "on" || warpMode == "plus" }

    // 3) Google / YouTube 定位漂移（「送中」专项检测）
    var googleMappedCountry: String = ""        // 如 "US" / "HK" / "CN"
    var isSentToCN: Bool = false                // 海外 IP 被 Google 定位漂移到 CN
    var googleDriftLabel: String = "待检测"
    var googleDriftLevel: InsightLevel = .notice

    // 4) Google 搜索风控挑战被动状态评估（仅单次只读状态码检查，绝不交互验证码）
    var googleSearchClean: Bool = true
    var googleRiskBadge: String = "待检测"
    var googleRiskLevel: InsightLevel = .normal

    // 5) BGP 前缀与上游运营商线路 (RIPE Stat)
    var announcedPrefix: String = ""            // 如 "154.21.12.0/24"
    var isAnycast: Bool = false
    var upstreamBadges: [BGPUpstreamBadge] = []
    var bgpRouteSummary: String = "待拉取 BGP 自治系统上游路由"
}

// MARK: - 2. 现代加密协议栈、隧道接管阶差、Path MTU 与常用出站端口通透性

struct OutboundPortProbeItem: Identifiable, Equatable, Sendable {
    let id: String
    let serviceName: String
    let protoAndPort: String                    // 如 "TCP 22" / "UDP 443"
    let targetHost: String
    let usageHint: String
    var isChecking: Bool = false
    var isOpen: Bool = false
    var latencyMs: Double? = nil
    var statusText: String = "待检测"
}

struct ProtocolAndPortStackReport: Equatable, Sendable {
    var isCompleted: Bool = false

    // 现代加密协议栈 (1.1.1.1/help + Cloudflare ECH)
    var http3QuicSupported: Bool = false
    var http3Detail: String = "待检测"
    var tls13Supported: Bool = false
    var tlsVersionLabel: String = "—"
    var echSupported: Bool = false
    var echDetail: String = "待检测"
    var dohSupported: Bool = false
    var dohLatencyMs: Double? = nil

    // 隧道接管 RTT 阶差拆解 & Path MTU 不分片探测
    var localTCPHandshakeMs: Double? = nil
    var endToEndHTTPSMs: Double? = nil
    var isLocalProxyIntercepted: Bool = false
    var tunnelOverheadSummary: String = "待检测 TCP 与应用层 RTT 阶差"

    var pathMTU: Int = 0                        // 如 1500 / 1492 / 1420 / 1380
    var mtuGradeLabel: String = "待探测"
    var mtuLevel: InsightLevel = .normal
    var mtuDetail: String = "通过 DF 不分片探测当前链路最大包长，预防隧道分片黑洞导致网页卡白屏"

    var portItems: [OutboundPortProbeItem] = IPDeepIntelligenceEngine.defaultPortItems
}

// MARK: - 3. 任意目标 IP / 域名手动情报查询结果

struct CustomTargetIPReport: Equatable, Sendable {
    var queryInput: String = ""
    var resolvedIP: String = ""
    var isQuerying: Bool = false
    var isCompleted: Bool = false
    var errorMessage: String? = nil

    var profile: ExitIPProfile? = nil
    var blacklist: IPBlacklistAuditReport = IPBlacklistAuditReport()
    var deepIntel: ExitDeepIntelligenceReport = ExitDeepIntelligenceReport()
}

// MARK: - 4. 节点 A vs 节点 B 横向对比快照

struct AuditNodeSnapshot: Equatable, Sendable {
    let capturedAt: Date
    let label: String                           // 如 "🇺🇸 US · AS13335"
    let exitIP: String
    let countryFlagAndCode: String
    let healthScore: Int
    let riskScore: Int
    let lineageText: String
    let isNativeIP: Bool
    let isSentToCN: Bool
    let unlockedCount: Int
    let totalStreamingCount: Int
    let chatgptOK: Bool
    let claudeOK: Bool
    let quicOK: Bool
    let pathMTU: Int
    let avgSplitLatencyMs: Double?
}

// MARK: - Native Deep Intelligence Engine (Zero Third-Party Dependencies)

enum IPDeepIntelligenceEngine {
    static let defaultPortItems: [OutboundPortProbeItem] = [
        OutboundPortProbeItem(id: "p_ssh22", serviceName: "Git / SSH", protoAndPort: "TCP 22", targetHost: "github.com", usageHint: "代码推送与远程终端"),
        OutboundPortProbeItem(id: "p_smtps465", serviceName: "SMTPS 发信", protoAndPort: "TCP 465", targetHost: "smtp.gmail.com", usageHint: "国际加密邮件客户端发信"),
        OutboundPortProbeItem(id: "p_smtp587", serviceName: "SMTP 提交", protoAndPort: "TCP 587", targetHost: "smtp.gmail.com", usageHint: "国际邮件 STARTTLS"),
        OutboundPortProbeItem(id: "p_dot853", serviceName: "加密 DoT", protoAndPort: "TCP 853", targetHost: "1.1.1.1", usageHint: "DNS over TLS 防抢答"),
        OutboundPortProbeItem(id: "p_quic443", serviceName: "HTTP/3 QUIC", protoAndPort: "UDP 443", targetHost: "1.1.1.1", usageHint: "抗丢包高速传输协议"),
        OutboundPortProbeItem(id: "p_ntp123", serviceName: "NTP 授时", protoAndPort: "UDP 123", targetHost: "time.apple.com", usageHint: "系统时钟与双因素校准"),
    ]

    // MARK: A. 出口深度情报探测（本机出口或指定目标 IP）

    static func evaluateExitDeepIntelligence(
        profile: ExitIPProfile?,
        cfTrace: [String: String]?,
        isLocalExitMode: Bool
    ) async -> ExitDeepIntelligenceReport {
        guard let p = profile, !p.ip.isEmpty else {
            return ExitDeepIntelligenceReport()
        }

        let ip = p.ip
        let exitCC = p.countryCode.uppercased()
        let warpVal = (cfTrace?["warp"] ?? "off").lowercased()

        async let ptrTask = lookupReversePTR(ip: ip)
        async let bgpTask = fetchRIPEBGPIntelligence(ip: ip, asnRaw: p.asn)
        async let googleTask: (glCountry: String, searchOK: Bool, statusCode: Int) = isLocalExitMode
            ? probeGoogleDriftAndChallenge()
            : ("", true, 200)

        let (ptrHost, bgpInfo, googleRes) = await (ptrTask, bgpTask, googleTask)

        // 1. 四级血统判定（PTR + ASN + Hosting + WARP）
        let (lineage, lineageNote) = classifyLineage(
            profile: p,
            ptrHost: ptrHost,
            warpMode: warpVal
        )

        // 2. Google 送中判定
        var sentToCN = false
        var driftLabel = "不适用（目标 IP 静态查询）"
        var driftLevel: InsightLevel = .normal
        if isLocalExitMode {
            let gl = googleRes.glCountry.uppercased()
            if exitCC == "CN" {
                driftLabel = "大陆直连 (CN)"
                driftLevel = .notice
            } else if gl == "CN" && !exitCC.isEmpty && exitCC != "CN" {
                sentToCN = true
                driftLabel = "已送中预警 (\(exitCC) → Google 定位 CN)"
                driftLevel = .anomaly
            } else if !gl.isEmpty {
                driftLabel = "未送中 (Google 定位 \(gl))"
                driftLevel = .normal
            } else {
                driftLabel = "Google 未达或未返回区域"
                driftLevel = .notice
            }
        }

        // 3. Google 搜索验证码风控被动评估
        let (gClean, gBadge, gLevel): (Bool, String, InsightLevel) = {
            guard isLocalExitMode else {
                return (true, "静态 IP 查询", .normal)
            }
            if googleRes.statusCode == 200 && googleRes.searchOK {
                return (true, "免跳盾 (Google 200 直通)", .normal)
            } else if googleRes.statusCode == 429 || googleRes.statusCode == 403 || !googleRes.searchOK {
                return (false, "易弹验证码 (共享高频 HTTP \(googleRes.statusCode))", .notice)
            } else if googleRes.statusCode == 0 {
                return (false, "Google 不可达", .notice)
            } else {
                return (true, "常规响应 (HTTP \(googleRes.statusCode))", .normal)
            }
        }()

        return ExitDeepIntelligenceReport(
            isCompleted: true,
            targetIP: ip,
            ptrHostname: ptrHost,
            lineageClass: lineage,
            lineageReason: lineageNote,
            warpMode: warpVal,
            googleMappedCountry: googleRes.glCountry,
            isSentToCN: sentToCN,
            googleDriftLabel: driftLabel,
            googleDriftLevel: driftLevel,
            googleSearchClean: gClean,
            googleRiskBadge: gBadge,
            googleRiskLevel: gLevel,
            announcedPrefix: bgpInfo.prefix,
            isAnycast: bgpInfo.isAnycast,
            upstreamBadges: bgpInfo.upstreams,
            bgpRouteSummary: bgpInfo.summary
        )
    }

    private static func classifyLineage(
        profile: ExitIPProfile,
        ptrHost: String,
        warpMode: String
    ) -> (ExitLineageClass, String) {
        if warpMode == "on" || warpMode == "plus" {
            return (.warpRelay, "检测到 Cloudflare WARP (\(warpMode.uppercased())) 隧道封装出口，常用于解锁套娃")
        }

        let ptrLower = ptrHost.lowercased()
        let orgLower = "\(profile.org) \(profile.isp) \(profile.asn)".lowercased()

        let residentialPTRTokens = [
            "dynamic", "dyn.", "dhcp", "pppoe", "adsl", "vdsl", "cable", "fios", "hsd1.comcast",
            "rr.com", "sbcglobal", "btcentralplus", "virginm", "t-ipconnect", "proxad.net",
            "hinet.net", "bbtec.net", "ocn.ne.jp", "so-net", "au-net", "plala", "optusnet",
            "telstra", "bell.ca", "rogers", "charter", "cox.net", "att.net", "verizon"
        ]
        let cloudPTRTokens = [
            "vultr", "choopa", "amazonaws", "googleusercontent", "bc.googleusercontent",
            "digitalocean", "linode", "akamai", "hetzner", "your-server.de", "ovh.", "contabo",
            "datapacket", "m247", "tzulo", "psychz", "sharktech", "multacom", "racknerd",
            "zenlayer", "cloudflare", "oraclecloud", "azure"
        ]

        if cloudPTRTokens.contains(where: { ptrLower.contains($0) || orgLower.contains($0) }) || profile.isHostingDatacenter {
            let pNote = ptrHost.isEmpty ? "无反向 PTR 记录，ASN 归属数据中心" : "PTR (\(ptrHost)) 指向云机房托管网段"
            return (.cloudHosting, pNote)
        }

        if residentialPTRTokens.contains(where: { ptrLower.contains($0) }) {
            return (.residentialISP, "PTR (\(ptrHost)) 含宽带拨号动态分配特征，确认为高纯净真家宽")
        }

        let domesticResidential = ["电信", "联通", "移动", "chinanet", "unicom", "cmnet", "hkt", "netvigator", "hkbn", "chunghwa", "hinet", "singtel", "starhub", "kddi", "ntt docomo", "softbank", "kt corp", "sk broadband"]
        if domesticResidential.contains(where: { orgLower.contains($0) }) && !profile.isHostingDatacenter {
            let suffix = ptrHost.isEmpty ? "本地运营商宽带直连/家宽网段" : "运营商宽带网段 · PTR \(ptrHost)"
            return (.residentialISP, suffix)
        }

        let fallbackNote = ptrHost.isEmpty ? "非云机房自治系统（商业或静态宽带）" : "静态宽带/专线 · PTR \(ptrHost)"
        return (.businessISP, fallbackNote)
    }

    private static func lookupReversePTR(ip: String) async -> String {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let cleanIP = String(ip.split(separator: "%", maxSplits: 1).first ?? Substring(ip))
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if cleanIP.contains(":") {
                    var sa6 = sockaddr_in6()
                    sa6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                    sa6.sin6_family = sa_family_t(AF_INET6)
                    guard inet_pton(AF_INET6, cleanIP, &sa6.sin6_addr) == 1 else {
                        cont.resume(returning: "")
                        return
                    }
                    let rc = withUnsafePointer(to: &sa6) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            getnameinfo(saPtr, socklen_t(MemoryLayout<sockaddr_in6>.size), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NAMEREQD)
                        }
                    }
                    if rc == 0 {
                        let resolved = String(cString: hostBuf)
                        cont.resume(returning: resolved == cleanIP ? "" : resolved)
                    } else {
                        cont.resume(returning: "")
                    }
                } else {
                    var sa = sockaddr_in()
                    sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    sa.sin_family = sa_family_t(AF_INET)
                    guard inet_pton(AF_INET, cleanIP, &sa.sin_addr) == 1 else {
                        cont.resume(returning: "")
                        return
                    }
                    let rc = withUnsafePointer(to: &sa) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            getnameinfo(saPtr, socklen_t(MemoryLayout<sockaddr_in>.size), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NAMEREQD)
                        }
                    }
                    if rc == 0 {
                        let resolved = String(cString: hostBuf)
                        cont.resume(returning: resolved == cleanIP ? "" : resolved)
                    } else {
                        cont.resume(returning: "")
                    }
                }
            }
        }
    }

    /// 被动单次状态检查：读取 YouTube GL 定位与 Google 搜索首包 HTTP 状态（绝不跟随或触碰任何验证码挑战）
    private static func probeGoogleDriftAndChallenge() async -> (glCountry: String, searchOK: Bool, statusCode: Int) {
        async let ytProbe = CurlHTTPProbe.fetch(
            "https://www.youtube.com/premium",
            timeout: 14.0,
            mode: .v4Only,
            cookie: "CONSENT=YES+cb.20210720-07-p0.en+FX+410",
            maxBytes: 96_000
        )
        // 不跟随重定向至 /sorry/，仅读取首个响应头状态码以被动识别 200 vs 302(sorry)/429（放宽至 14s 兼容本机 6s DNS 冷解析）
        async let gSearchProbe = fetchSingleShotStatusNoRedirect("https://www.google.com/search?q=apple&hl=en", timeout: 14.0)

        let (ytRes, gStatus) = await (ytProbe, gSearchProbe)
        var gl = ""
        if let ytRes {
            let html = String(decoding: ytRes.data, as: UTF8.self)
            gl = extractRegex(in: html, pattern: #""INNERTUBE_CONTEXT_GL":"([A-Z]{2})""#)
                ?? extractRegex(in: html, pattern: #""countryCode":"([A-Z]{2})""#) ?? ""
        }
        return (gl, gStatus.clean200, gStatus.code)
    }

    private static func fetchSingleShotStatusNoRedirect(_ urlStr: String, timeout: TimeInterval) async -> (clean200: Bool, code: Int) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                var args: [String] = [
                    "-s", "-I",
                    "--max-time", String(format: "%.1f", timeout),
                    "-A", CurlHTTPProbe.chromeUA,
                    "-w", "\n__NM_SC__%{http_code}\t%{redirect_url}",
                    "-4",
                ]
                args.append(contentsOf: CurlHTTPProbe.activeSystemProxyArg())
                args.append(urlStr)

                guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: timeout + 1.5),
                      !out.timedOut else {
                    cont.resume(returning: (false, 0))
                    return
                }
                let text = String(decoding: out.stdout, as: UTF8.self)
                guard let r = text.range(of: "\n__NM_SC__", options: .backwards) else {
                    cont.resume(returning: (false, 0))
                    return
                }
                let tail = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = tail.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                let code = Int(parts.first ?? "0") ?? 0
                let redir = (parts.count > 1 ? parts[1] : "").lowercased()
                if code == 429 || redir.contains("/sorry") {
                    cont.resume(returning: (false, 429))
                } else if code == 200 || (code >= 301 && code <= 302 && !redir.contains("sorry")) {
                    cont.resume(returning: (true, code == 0 ? 200 : code))
                } else {
                    cont.resume(returning: (false, code))
                }
            }
        }
    }

    // MARK: B. RIPE Stat BGP 前缀与上游精品线路识别（免 Key 纯 HTTPS）

    private static let famousASNMap: [String: (name: String, premium: Bool)] = [
        "AS4809": ("电信 CN2 GIA/GT", true),
        "AS9929": ("联通 AS9929 精品网", true),
        "AS10099": ("联通 CUG 国际精品", true),
        "AS58453": ("移动 CMI 国际精品", true),
        "AS58807": ("移动 CMIN2 精品网", true),
        "AS4134": ("中国电信 163 骨干", false),
        "AS4837": ("中国联通 4837 骨干", false),
        "AS9808": ("中国移动骨干网", false),
        "AS906": ("DMIT 精品云机房", true),
        "AS25820": ("IT7 (搬瓦工 Bandwagon)", true),
        "AS17676": ("日本软银 SoftBank", true),
        "AS24482": ("SG.GS 新加坡精品", true),
        "AS2914": ("NTT 国际 Tier-1", true),
        "AS1299": ("Arelion (Telia) Tier-1", true),
        "AS3356": ("Lumen (Level3) Tier-1", false),
        "AS174": ("Cogent 国际骨干", false),
        "AS6939": ("Hurricane Electric", false),
        "AS6453": ("TATA 国际骨干", false),
        "AS3491": ("PCCW Global 香港精品", true),
        "AS4637": ("Telstra Global", true),
        "AS2516": ("KDDI 日本骨干", true),
        "AS2497": ("IIJ 日本骨干", true),
        "AS3257": ("GTT Tier-1", false),
        "AS20473": ("Vultr (Choopa)", false),
        "AS14061": ("DigitalOcean", false),
        "AS24940": ("Hetzner 欧洲云", false),
        "AS16276": ("OVHcloud", false),
        "AS31898": ("Oracle Cloud", false),
        "AS45102": ("阿里云国际", false),
        "AS132203": ("腾讯云国际", false),
        "AS13335": ("Cloudflare Anycast", false),
        "AS16509": ("Amazon AWS", false),
        "AS15169": ("Google Cloud", false),
    ]

    private static func fetchRIPEBGPIntelligence(
        ip: String,
        asnRaw: String
    ) async -> (prefix: String, isAnycast: Bool, upstreams: [BGPUpstreamBadge], summary: String) {
        let cleanASN = asnRaw.uppercased().hasPrefix("AS") ? asnRaw.uppercased() : (asnRaw.isEmpty ? "" : "AS\(asnRaw)")
        async let prefixRes = CurlHTTPProbe.fetch(
            "https://stat.ripe.net/data/prefix-overview/data.json?resource=\(ip)",
            timeout: 14.0,
            mode: .v4Only,
            maxBytes: 24_576
        )
        async let neighRes: CurlProbeResult? = cleanASN.isEmpty ? nil : CurlHTTPProbe.fetch(
            "https://stat.ripe.net/data/asn-neighbours/data.json?resource=\(cleanASN)",
            timeout: 14.0,
            mode: .v4Only,
            maxBytes: 48_000
        )

        let (pResp, nResp) = await (prefixRes, neighRes)
        var prefixStr = ""
        var resolvedASN = cleanASN

        if let pResp, pResp.statusCode == 200,
           let json = try? JSONSerialization.jsonObject(with: pResp.data) as? [String: Any],
           let data = json["data"] as? [String: Any] {
            prefixStr = (data["resource"] as? String) ?? ""
            if resolvedASN.isEmpty,
               let asns = data["asns"] as? [[String: Any]],
               let firstASN = asns.first?["asn"] {
                resolvedASN = "AS\(firstASN)"
            }
        }

        var badges: [BGPUpstreamBadge] = []
        if let selfHit = famousASNMap[resolvedASN] {
            badges.append(BGPUpstreamBadge(asn: resolvedASN, label: selfHit.name, isPremiumRoute: selfHit.premium))
        }

        if let nResp, nResp.statusCode == 200,
           let json = try? JSONSerialization.jsonObject(with: nResp.data) as? [String: Any],
           let data = json["data"] as? [String: Any],
           let neighbours = data["neighbours"] as? [[String: Any]] {
            // type == "left" 在 RIPE Stat 中代表上游 Transit Provider
            let leftASNs = neighbours
                .filter { ($0["type"] as? String) == "left" }
                .sorted { (($0["power"] as? Int) ?? 0) > (($1["power"] as? Int) ?? 0) }

            for item in leftASNs {
                guard let asnVal = item["asn"] else { continue }
                let asnCode = "AS\(asnVal)"
                if badges.contains(where: { $0.asn == asnCode }) { continue }
                if let known = famousASNMap[asnCode] {
                    badges.append(BGPUpstreamBadge(asn: asnCode, label: known.name, isPremiumRoute: known.premium))
                } else if badges.count < 4 {
                    badges.append(BGPUpstreamBadge(asn: asnCode, label: asnCode, isPremiumRoute: false))
                }
                if badges.count >= 5 { break }
            }
        }

        let anycastASNs: Set<String> = ["AS13335", "AS15169", "AS8075", "AS20940", "AS54113"]
        let isAnycast = anycastASNs.contains(resolvedASN)

        let summary: String = {
            let pfxPart = prefixStr.isEmpty ? resolvedASN : "宣告路由段 \(prefixStr)"
            if badges.contains(where: \.isPremiumRoute) {
                let prem = badges.filter(\.isPremiumRoute).map(\.label).joined(separator: " / ")
                return "\(pfxPart) · 检测到精品国际/回国上游 (\(prem))"
            } else if !badges.isEmpty {
                let ups = badges.map(\.label).joined(separator: " · ")
                return "\(pfxPart) · 上游自治系统：\(ups)"
            } else if !pfxPart.isEmpty {
                return "\(pfxPart)" + (isAnycast ? " · 全球 Anycast 泛播路由" : "")
            } else {
                return "基础自治系统直连"
            }
        }()

        return (prefixStr, isAnycast, badges, summary)
    }

    // MARK: C. 现代加密协议栈 + 隧道阶差 + Path MTU + 6 大出站端口并发探活

    static func runProtocolAndPortStackAudit() async -> ProtocolAndPortStackReport {
        async let cfTraceTask = CurlHTTPProbe.fetch("https://crypto.cloudflare.com/cdn-cgi/trace", timeout: 14.0, mode: .v4Only, maxBytes: 4096)
        async let dohTask = probeDoHAndECHRecord()
        async let quicTask = probeQUICUDP443Handshake(host: "1.1.1.1", port: 443)
        async let tcpSplitTask = probeTCPvsHTTPSOverhead()
        async let mtuTask = probePathMTU()
        async let portsTask = probeOutboundPorts()

        let (cfRes, dohRes, quicRes, splitRes, mtuVal, portResults) = await (
            cfTraceTask, dohTask, quicTask, tcpSplitTask, mtuTask, portsTask
        )

        var rep = ProtocolAndPortStackReport()
        rep.isCompleted = true

        let kv = cfRes.map { parseTraceKV(String(decoding: $0.data, as: UTF8.self)) } ?? [:]
        let tlsVer = kv["tls"] ?? "—"
        let sniState = kv["sni"] ?? ""
        rep.tlsVersionLabel = tlsVer
        rep.tls13Supported = (tlsVer == "TLSv1.3")

        // QUIC / HTTP/3 判定
        rep.http3QuicSupported = quicRes.supported
        rep.http3Detail = quicRes.supported
            ? String(format: "UDP 443 通畅 (QUIC v1 握手 %.0f ms)", quicRes.rttMs ?? 0)
            : "UDP 443 被代理或防火墙阻断（回退 HTTP/2）"

        // ECH & DoH 判定
        rep.dohSupported = dohRes.dohOK
        rep.dohLatencyMs = dohRes.latencyMs
        if sniState == "encrypted" {
            rep.echSupported = true
            rep.echDetail = "已启用 ECH 加密 SNI"
        } else if dohRes.hasECHRecord {
            rep.echSupported = false
            rep.echDetail = "仅 DNS HTTPS 记录含 ECH 公钥（未完成实际 ECH TLS 握手验证）"
        } else {
            rep.echSupported = false
            rep.echDetail = dohRes.dohOK ? "DNS 未返回 ECH 参数（明文 SNI）" : "DoH 通道受阻"
        }

        // TCP vs TLS 隧道接管阶差
        rep.localTCPHandshakeMs = splitRes.tcpMs
        rep.endToEndHTTPSMs = splitRes.httpsMs
        rep.isLocalProxyIntercepted = splitRes.localIntercepted
        rep.tunnelOverheadSummary = splitRes.summary

        // Path MTU 评级
        rep.pathMTU = mtuVal
        if mtuVal >= 1500 {
            rep.mtuGradeLabel = "1500 B (标准以太网满血)"
            rep.mtuLevel = .normal
            rep.mtuDetail = "全链路支持 1500 字节标准帧不分片直通，吞吐效率最优。"
        } else if mtuVal >= 1492 {
            rep.mtuGradeLabel = "\(mtuVal) B (PPPoE 光猫拨号标准)"
            rep.mtuLevel = .normal
            rep.mtuDetail = "符合家庭宽带 PPPoE 8 字节头部扣除后的满血 MTU (\(mtuVal))，无异常分片。"
        } else if mtuVal >= 1400 {
            rep.mtuGradeLabel = "\(mtuVal) B (含 TUN / WireGuard 隧道开销)"
            rep.mtuLevel = .normal
            rep.mtuDetail = "检测到约 \(1500 - mtuVal) 字节虚拟网卡/加密隧道封装头开销，建议代理开启 TCP MSS Clamping。"
        } else if mtuVal > 0 {
            rep.mtuGradeLabel = "\(mtuVal) B (MTU 偏小 · 易引发分片卡顿)"
            rep.mtuLevel = .notice
            rep.mtuDetail = "当前有效 Path MTU 仅 \(mtuVal) 字节（可能存在多层代理套娃封装），部分不支持 PMTUD 的大包 TLS 握手可能卡死。"
        } else {
            rep.mtuGradeLabel = "未收到 ICMP 回包 (待确认)"
            rep.mtuLevel = .notice
            rep.mtuDetail = "未收到带 DF 不分片标志的 ICMP Echo Reply 回包，无法确认全链路 1500 B 满血通透性。"
        }

        rep.portItems = portResults
        return rep
    }

    /// 发送合法 RFC 9000 QUIC v1 Initial 探测包至 UDP 443（使用保留版本号 0x0a0a0a0a 触发标准零副作用 Version Negotiation 立即回包，80ms 内精准验证 UDP 443 QUIC 通透性）
    private static func probeQUICUDP443Handshake(host: String, port: UInt16) async -> (supported: Bool, rttMs: Double?) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_INET
                hints.ai_socktype = SOCK_DGRAM
                var res: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
                    cont.resume(returning: (false, nil))
                    return
                }
                defer { freeaddrinfo(first) }

                let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                guard sock >= 0 else {
                    cont.resume(returning: (false, nil))
                    return
                }
                defer { close(sock) }

                var tv = timeval(tv_sec: 2, tv_usec: 200_000)
                setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                // RFC 9000 Section 14.1: QUIC Long Header Initial >= 1200 bytes, Grease Version 0x1a2a3a4a triggers immediate RFC-compliant Version Negotiation response
                for _ in 0..<2 {
                    var pkt = [UInt8](repeating: 0, count: 1200)
                    pkt[0] = 0xC0 // Long Header + Fixed Bit
                    pkt[1] = 0x1A; pkt[2] = 0x2A; pkt[3] = 0x3A; pkt[4] = 0x4A // Reserved Version
                    pkt[5] = 0x08 // DCID Len = 8
                    for i in 6..<14 { pkt[i] = UInt8.random(in: 1...254) }
                    pkt[14] = 0x08 // SCID Len = 8
                    for i in 15..<23 { pkt[i] = UInt8.random(in: 1...254) }

                    let t0 = DispatchTime.now().uptimeNanoseconds
                    let sent = pkt.withUnsafeBytes { raw in
                        sendto(sock, raw.baseAddress, pkt.count, 0, first.pointee.ai_addr, first.pointee.ai_addrlen)
                    }
                    guard sent == pkt.count else { continue }

                    var rx = [UInt8](repeating: 0, count: 512)
                    let n = recv(sock, &rx, rx.count, 0)
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    if n >= 7 && (rx[0] & 0x80) != 0 {
                        let ms = Double(t1 - t0) / 1_000_000.0
                        cont.resume(returning: (true, max(1.0, ms)))
                        return
                    }
                }
                cont.resume(returning: (false, nil))
            }
        }
    }

    private static func probeDoHAndECHRecord() async -> (dohOK: Bool, hasECHRecord: Bool, latencyMs: Double?) {
        let url = "https://cloudflare-dns.com/dns-query?name=crypto.cloudflare.com&type=HTTPS"
        var args: [String] = [
            "-s", "--max-time", "14.0",
            "-H", "Accept: application/dns-json",
            "-w", "\n__NM_DOH__%{http_code}\t%{time_total}",
            "-4",
        ]
        args.append(contentsOf: CurlHTTPProbe.activeSystemProxyArg())
        args.append(url)

        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 15.5),
                      !out.timedOut else {
                    cont.resume(returning: (false, false, nil))
                    return
                }
                let text = String(decoding: out.stdout, as: UTF8.self)
                guard let r = text.range(of: "\n__NM_DOH__", options: .backwards) else {
                    cont.resume(returning: (false, false, nil))
                    return
                }
                let body = String(text[..<r.lowerBound])
                let meta = text[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t")
                let code = Int(meta.first ?? "0") ?? 0
                let sec = Double(meta.count > 1 ? meta[1] : "0") ?? 0
                let hasECH = body.contains("ech=") || body.contains("echconfig")
                cont.resume(returning: (code == 200, hasECH, code == 200 ? max(1, sec * 1000.0) : nil))
            }
        }
    }

    private static func probeTCPvsHTTPSOverhead() async -> (tcpMs: Double?, httpsMs: Double?, localIntercepted: Bool, summary: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                var args: [String] = [
                    "-s", "-o", "/dev/null", "--max-time", "12.0",
                    "-w", "%{http_code}\t%{time_connect}\t%{time_starttransfer}\t%{remote_ip}",
                    "-4",
                ]
                args.append(contentsOf: CurlHTTPProbe.activeSystemProxyArg())
                args.append("https://1.1.1.1/cdn-cgi/trace")

                guard let out = SafeProcessRunner.run(executable: "/usr/bin/curl", arguments: args, timeout: 13.5),
                      !out.timedOut else {
                    cont.resume(returning: (nil, nil, false, "未能完成 TCP/TLS 阶差采样"))
                    return
                }
                let parts = String(decoding: out.stdout, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: "\t")
                    .map(String.init)
                guard parts.count >= 4, (Int(parts[0]) ?? 0) > 0 else {
                    cont.resume(returning: (nil, nil, false, "阶差采样响应异常"))
                    return
                }
                let tcpMs = max(0.2, (Double(parts[1]) ?? 0) * 1000.0)
                let ttfbMs = max(tcpMs, (Double(parts[2]) ?? 0) * 1000.0)
                let remoteIP = parts[3]
                let isLocalProxy = tcpMs < 4.5 && (ttfbMs - tcpMs) > 28.0
                    || remoteIP == "127.0.0.1"
                    || LANClassifier.isFakeIP(remoteIP)

                let summary: String = {
                    if isLocalProxy {
                        return String(format: "检测到透明隧道/本地代理接管：本地握手 %.1f ms → 远端代理落地响应 %.0f ms", tcpMs, ttfbMs)
                    } else {
                        return String(format: "物理路由直通握手：TCP 建连 %.0f ms → TLS+HTTP 首包 %.0f ms（无本地中间层接管）", tcpMs, ttfbMs)
                    }
                }()
                cont.resume(returning: (tcpMs, ttfbMs, isLocalProxy, summary))
            }
        }
    }

    private static func probePathMTU() async -> Int {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                // 标准以太网 1500 MTU = 1472B ICMP Payload + 20B IPv4 Header + 8B ICMP Header；必须收到真实 Echo Reply 回包才认定通过
                let candidatePayloads = [1472, 1464, 1452, 1420, 1392, 1360, 1252]
                for target in ["223.5.5.5", "1.1.1.1"] {
                    for payload in candidatePayloads {
                        if let out = SafeProcessRunner.run(
                            executable: "/sbin/ping",
                            arguments: ["-n", "-D", "-c", "1", "-W", "800", "-s", "\(payload)", target],
                            timeout: 1.5
                        ), !out.timedOut, out.status == 0,
                           let text = String(data: out.stdout, encoding: .utf8),
                           (text.contains("bytes from") || text.contains("time=")) {
                            cont.resume(returning: payload + 28)
                            return
                        }
                    }
                }
                cont.resume(returning: 0)
            }
        }
    }

    private static func probeOutboundPorts() async -> [OutboundPortProbeItem] {
        let items = defaultPortItems
        var results: [OutboundPortProbeItem] = []

        await withTaskGroup(of: (Int, OutboundPortProbeItem).self) { group in
            for (idx, base) in items.enumerated() {
                group.addTask {
                    var item = base
                    item.isChecking = false
                    switch base.id {
                    case "p_ssh22":
                        let r = await runBlockingPortCheck {
                            tcpApplicationBannerProbe(host: "github.com", port: 22, expectedPrefix: "SSH-", timeoutMs: 9000)
                        }
                        item.isOpen = r.ok
                        item.latencyMs = r.ms
                        item.statusText = r.ok ? "SSH 通畅" : "22 端口被封禁"
                    case "p_smtps465":
                        let r = await tlsHandshakeProbe(host: "smtp.gmail.com", port: 465, timeoutSeconds: 9.5)
                        item.isOpen = r.ok
                        item.latencyMs = r.ms
                        item.statusText = r.ok ? "发信开放" : "465 发信被封"
                    case "p_smtp587":
                        let r = await runBlockingPortCheck {
                            tcpApplicationBannerProbe(host: "smtp.gmail.com", port: 587, expectedPrefix: "220", timeoutMs: 9000)
                        }
                        item.isOpen = r.ok
                        item.latencyMs = r.ms
                        item.statusText = r.ok ? "发信开放" : "587 发信被封"
                    case "p_dot853":
                        let r = await tlsHandshakeProbe(host: "1.1.1.1", port: 853, serverName: "cloudflare-dns.com", timeoutSeconds: 8.5)
                        item.isOpen = r.ok
                        item.latencyMs = r.ms
                        item.statusText = r.ok ? "DoT 通畅" : "853 被拦截"
                    case "p_quic443":
                        let q = await probeQUICUDP443Handshake(host: "1.1.1.1", port: 443)
                        item.isOpen = q.supported
                        item.latencyMs = q.rttMs
                        item.statusText = q.supported ? "QUIC 通畅" : "UDP 443 阻断"
                    case "p_ntp123":
                        let n = await runBlockingPortCheck {
                            udpNTPProbe(host: "time.apple.com", timeoutMs: 7500)
                        }
                        item.isOpen = n.ok
                        item.latencyMs = n.ms
                        item.statusText = n.ok ? "授时通畅" : "UDP 123 受阻"
                    default:
                        break
                    }
                    return (idx, item)
                }
            }
            var indexed: [(Int, OutboundPortProbeItem)] = []
            for await pair in group { indexed.append(pair) }
            indexed.sort { $0.0 < $1.0 }
            results = indexed.map(\.1)
        }
        return results
    }

    private static func runBlockingPortCheck(_ work: @escaping @Sendable () -> (ok: Bool, ms: Double?)) async -> (ok: Bool, ms: Double?) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: work())
            }
        }
    }

    /// 穿透 Fake-IP 本地 SYN 秒回假象：不仅完成 TCP 连接，且必须收到远端真实应用层协议首包（如 SSH-2.0 或 SMTP 220）才判定开放
    private static func tcpApplicationBannerProbe(
        host: String,
        port: UInt16,
        expectedPrefix: String,
        timeoutMs: Int
    ) -> (ok: Bool, ms: Double?) {
        guard let sock = openConnectedSocket(host: host, port: port, timeoutMs: timeoutMs) else {
            return (false, nil)
        }
        defer { close(sock.fd) }

        var pfd = pollfd(fd: sock.fd, events: Int16(POLLIN), revents: 0)
        let prc = Darwin.poll(&pfd, 1, Int32(timeoutMs))
        guard prc > 0 && (pfd.revents & Int16(POLLIN)) != 0 else {
            return (false, nil)
        }

        var rx = [UInt8](repeating: 0, count: 128)
        let n = recv(sock.fd, &rx, rx.count, 0)
        guard n >= expectedPrefix.utf8.count else { return (false, nil) }
        let banner = String(decoding: rx.prefix(n), as: UTF8.self)
        guard banner.hasPrefix(expectedPrefix) else { return (false, nil) }
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - sock.t0) / 1_000_000.0
        return (true, max(1, totalMs))
    }

    /// 使用系统 Network.framework 原生 TLS 1.3 引擎完成完整端到端握手验证（穿透 Fake-IP 本地 SYN 秒回假象，精准识别机房/运营商对 465 / 853 的封禁）
    private static func tlsHandshakeProbe(
        host: String,
        port: UInt16,
        serverName: String? = nil,
        timeoutSeconds: Double
    ) async -> (ok: Bool, ms: Double?) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return (false, nil) }
        return await withCheckedContinuation { cont in
            final class ProbeGate: @unchecked Sendable {
                let lock = NSLock()
                var resumed = false
                func finish(_ val: (Bool, Double?), conn: NWConnection, cont: CheckedContinuation<(ok: Bool, ms: Double?), Never>) {
                    lock.lock()
                    let already = resumed
                    resumed = true
                    lock.unlock()
                    guard !already else { return }
                    conn.cancel()
                    cont.resume(returning: val)
                }
            }

            let tlsOptions = NWProtocolTLS.Options()
            if let sni = serverName, !sni.isEmpty {
                sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, sni)
            }
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = max(3, Int(timeoutSeconds))
            let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)

            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
            let gate = ProbeGate()
            let t0 = DispatchTime.now().uptimeNanoseconds
            let q = DispatchQueue(label: "com.local.netmeter.tlsprobe")

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
                    gate.finish((true, max(1, ms)), conn: conn, cont: cont)
                case .failed, .cancelled:
                    gate.finish((false, nil), conn: conn, cont: cont)
                default:
                    break
                }
            }
            conn.start(queue: q)

            q.asyncAfter(deadline: .now() + timeoutSeconds) {
                gate.finish((false, nil), conn: conn, cont: cont)
            }
        }
    }

    private static func openConnectedSocket(host: String, port: UInt16, timeoutMs: Int) -> (fd: Int32, t0: UInt64)? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            return nil
        }
        defer { freeaddrinfo(first) }

        let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { return nil }

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        let t0 = DispatchTime.now().uptimeNanoseconds
        let rc = Darwin.connect(sock, first.pointee.ai_addr, first.pointee.ai_addrlen)
        if rc == 0 {
            return (sock, t0)
        }
        guard errno == EINPROGRESS else {
            close(sock)
            return nil
        }

        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let prc = Darwin.poll(&pfd, 1, Int32(timeoutMs))
        guard prc > 0 && (pfd.revents & Int16(POLLOUT)) != 0 else {
            close(sock)
            return nil
        }

        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len)
        guard soErr == 0 else {
            close(sock)
            return nil
        }
        return (sock, t0)
    }

    private static func udpNTPProbe(host: String, timeoutMs: Int) -> (ok: Bool, ms: Double?) {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "123", &hints, &res) == 0, let first = res else {
            return (false, nil)
        }
        defer { freeaddrinfo(first) }

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return (false, nil) }
        defer { close(sock) }

        var tv = timeval(tv_sec: timeoutMs / 1000, tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000))
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // 双次探测防 Fake-IP 首包冷启动丢弃
        for _ in 0..<2 {
            var pkt = [UInt8](repeating: 0, count: 48)
            pkt[0] = 0x23
            let t0 = DispatchTime.now().uptimeNanoseconds
            let sent = pkt.withUnsafeBytes { raw in
                sendto(sock, raw.baseAddress, pkt.count, 0, first.pointee.ai_addr, first.pointee.ai_addrlen)
            }
            guard sent == pkt.count else { continue }

            var rx = [UInt8](repeating: 0, count: 48)
            let n = recv(sock, &rx, rx.count, 0)
            if n >= 48 {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
                return (true, max(1, ms))
            }
        }
        return (false, nil)
    }

    // MARK: D. 域名/IP 解析辅助（供任意目标 IP 查询台使用）

    static func resolveInputToIP(_ rawInput: String) async -> String? {
        var cleaned = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: cleaned), let host = url.host, !host.isEmpty {
            cleaned = host
        } else if let slashIdx = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slashIdx])
        }
        if let colonIdx = cleaned.lastIndex(of: ":"), cleaned.filter({ $0 == ":" }).count == 1 {
            cleaned = String(cleaned[..<colonIdx])
        }
        guard !cleaned.isEmpty else { return nil }

        // 若已是合法 IPv4 或 IPv6 直接返回
        var v4 = in_addr()
        if inet_pton(AF_INET, cleaned, &v4) == 1 { return cleaned }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, cleaned, &v6) == 1 { return cleaned }

        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_INET
                hints.ai_socktype = SOCK_STREAM
                var res: UnsafeMutablePointer<addrinfo>?
                if getaddrinfo(cleaned, nil, &hints, &res) == 0, let first = res {
                    defer { freeaddrinfo(first) }
                    var addr = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let candidate = String(cString: buf)
                        if !LANClassifier.isFakeIP(candidate, isV6: false) {
                            cont.resume(returning: candidate)
                            return
                        }
                    }
                }
                let physBSD = NetworkInfoReader.primaryPhysicalInterface() ?? "en0"
                let fallback = NetworkDiagnosticsService.resolveHostViaBoundUDPDNS(cleaned, interfaceBSD: physBSD, ipv6: false)
                cont.resume(returning: fallback)
            }
        }
    }

    private static func parseTraceKV(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    private static func extractRegex(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let m = regex.firstMatch(in: text, range: nsRange), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text) else {
            return nil
        }
        return String(text[r])
    }
}

import Foundation

// MARK: - 1. 智能输入清洗器（自动提取 IPv4 / IPv6 / 域名，支持 http://、:port、ip:port:user:pass 代理串）

enum IPTargetParser {
    static let maxBatchCount = 20

    /// 从单条原始输入中提取干净的主机名或 IP
    static func extractHost(from raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // 剥离 scheme（http://, https://, socks5://, vless:// 等）
        if let range = s.range(of: "://") {
            s = String(s[range.upperBound...])
        }
        // 剥离路径/查询/锚点
        if let idx = s.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            s = String(s[..<idx])
        }
        // 剥离 user:pass@ 前缀
        if let atIdx = s.lastIndex(of: "@") {
            s = String(s[s.index(after: atIdx)...])
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'<>(),;"))
        guard !s.isEmpty else { return nil }

        // 方括号 IPv6: [2001:db8::1]:8080
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let inner = String(s[s.index(after: s.startIndex)..<close])
            return isValidIPv6(inner) ? inner : nil
        }

        // 纯 IPv6（多个冒号且合法）
        if isValidIPv6(s) {
            return s
        }

        // 处理 ip:port 或 ip:port:user:pass 或 host:port
        if let colon = s.firstIndex(of: ":") {
            let candidate = String(s[..<colon])
            if isValidIPv4(candidate) || isValidDomain(candidate) {
                return candidate.lowercased()
            }
        }

        if isValidIPv4(s) || isValidDomain(s) {
            return s.lowercased()
        }
        return nil
    }

    /// 批量提取最多 20 个去重有效目标
    static func parseBatchTargets(from text: String, limit: Int = maxBatchCount) -> [String] {
        let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: ",; \t"))
        let tokens = text.components(separatedBy: separators)
        var seen = Set<String>()
        var result: [String] = []
        for tok in tokens {
            guard let host = extractHost(from: tok) else { continue }
            if seen.insert(host).inserted {
                result.append(host)
                if result.count >= limit { break }
            }
        }
        return result
    }

    static func isValidIPv4(_ s: String) -> Bool {
        var addr = in_addr()
        return s.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
    }

    static func isValidIPv6(_ s: String) -> Bool {
        guard s.contains(":") else { return false }
        var addr = in6_addr()
        return s.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }

    static func isValidDomain(_ s: String) -> Bool {
        let lower = s.lowercased()
        guard lower.contains("."), lower.count <= 253, !lower.hasPrefix("."), !lower.hasSuffix(".") else { return false }
        let labels = lower.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.allSatisfy(\.isLetter) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }
}

// MARK: - 2. 双 ISP 住宅 / 单 ISP / 机房三态分类与风控光谱模型

enum DualISPClass: String, Equatable, Sendable {
    case dualISP = "双 ISP 住宅"
    case singleISP = "单 ISP 宽带"
    case datacenter = "机房 / IDC"
    case mobile = "移动蜂窝"
    case unknown = "待核验"

    var level: InsightLevel {
        switch self {
        case .dualISP, .mobile: return .normal
        case .singleISP, .unknown: return .notice
        case .datacenter: return .anomaly
        }
    }
}

struct GeoCrossCheckRow: Identifiable, Equatable, Sendable {
    let id: String
    let sourceName: String
    let countryCode: String
    let locationText: String
    let isDomesticSource: Bool
    let isRIRSource: Bool

    var flagEmoji: String {
        guard countryCode.count == 2 else { return "🌐" }
        let base: UInt32 = 127397
        var s = ""
        for scalar in countryCode.uppercased().unicodeScalars {
            if let f = UnicodeScalar(base + scalar.value) {
                s.unicodeScalars.append(f)
            }
        }
        return s.isEmpty ? "🌐" : s
    }
}

struct IPPurityEnhancedDossier: Equatable, Sendable {
    var targetIP: String = ""
    var isLoaded: Bool = false
    var dualISPClass: DualISPClass = .unknown
    var asnType: String = ""
    var companyType: String = ""
    var abuserScoreText: String = ""
    var riskScore: Int = 0                  // 0...100（越低越纯净）
    var cleanPercent: Double = 100.0
    var riskPercent: Double = 0.0
    var isVPNOrProxy: Bool = false
    var isAbuser: Bool = false
    var isTor: Bool = false
    var rirRegistry: String = ""
    var rirCountryCode: String = ""
    var isNativeIP: Bool? = nil
    var geoRows: [GeoCrossCheckRow] = []
    var hasCountryDrift: Bool = false
    var isSuspectedCNDrift: Bool = false
    var driftSummary: String = ""

    var riskGrade: String {
        switch riskScore {
        case ..<15: return "A 级 · 极净"
        case 15..<30: return "B 级 · 优质"
        case 30..<55: return "C 级 · 留意"
        case 55..<75: return "D 级 · 偏高"
        default: return "E 级 · 高危"
        }
    }

    var riskLevel: InsightLevel {
        switch riskScore {
        case ..<30: return .normal
        case 30..<55: return .notice
        default: return .anomaly
        }
    }
}

// MARK: - 3. 批量 IP / 节点并发体检模型

struct BatchIPAuditItem: Identifiable, Equatable, Sendable {
    let id: String
    let rawTarget: String
    var resolvedIP: String = ""
    var countryCode: String = ""
    var locationText: String = "检测中…"
    var asnText: String = "—"
    var orgName: String = "—"
    var dualISPClass: DualISPClass = .unknown
    var isNativeIP: Bool? = nil
    var riskScore: Int = 0
    var isCompleted: Bool = false
    var errorMessage: String? = nil

    var flagEmoji: String {
        guard countryCode.count == 2 else { return "🌐" }
        let base: UInt32 = 127397
        var s = ""
        for scalar in countryCode.uppercased().unicodeScalars {
            if let f = UnicodeScalar(base + scalar.value) {
                s.unicodeScalars.append(f)
            }
        }
        return s.isEmpty ? "🌐" : s
    }

    var gradeShort: String {
        guard isCompleted, errorMessage == nil else { return "—" }
        switch riskScore {
        case ..<15: return "A"
        case 15..<30: return "B"
        case 30..<55: return "C"
        case 55..<75: return "D"
        default: return "E"
        }
    }

    var riskLevel: InsightLevel {
        switch riskScore {
        case ..<30: return .normal
        case 30..<55: return .notice
        default: return .anomaly
        }
    }
}

// MARK: - 4. 核心并发探测引擎（免付费 API Key：ipapi.is + IPInfo + ip-api + ipwho.is + Bilibili + RIPEstat）

enum IPBatchAndGeoEngine {
    private static func makeSession(timeout: TimeInterval = 6.5) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 1.5
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }

    private struct IPAPIIsPayload {
        var countryCode: String = ""
        var locationText: String = ""
        var asn: String = ""
        var org: String = ""
        var asnType: String = ""
        var companyType: String = ""
        var isDatacenter: Bool = false
        var isMobile: Bool = false
        var isProxy: Bool = false
        var isVPN: Bool = false
        var isAbuser: Bool = false
        var isTor: Bool = false
        var abuserScoreFloat: Double = 0
        var abuserScoreLabel: String = ""
    }

    private static func fetchIPAPIIs(ip: String, session: URLSession) async -> IPAPIIsPayload? {
        guard let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.ipapi.is/?q=\(encoded)") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("NetMeter/3.5", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        var out = IPAPIIsPayload()
        out.isDatacenter = (obj["is_datacenter"] as? Bool) ?? false
        out.isMobile = (obj["is_mobile"] as? Bool) ?? false
        out.isProxy = (obj["is_proxy"] as? Bool) ?? false
        out.isVPN = (obj["is_vpn"] as? Bool) ?? false
        out.isAbuser = (obj["is_abuser"] as? Bool) ?? false
        out.isTor = (obj["is_tor"] as? Bool) ?? false

        if let loc = obj["location"] as? [String: Any] {
            out.countryCode = ((loc["country_code"] as? String) ?? "").uppercased()
            let parts = [
                loc["country"] as? String,
                loc["state"] as? String,
                loc["city"] as? String
            ].compactMap { $0 }.filter { !$0.isEmpty }
            var seen = Set<String>()
            out.locationText = parts.filter { seen.insert($0).inserted }.joined(separator: " · ")
        }

        if let asnObj = obj["asn"] as? [String: Any] {
            if let num = asnObj["asn"] as? Int {
                out.asn = "AS\(num)"
            } else if let numStr = asnObj["asn"] as? String, !numStr.isEmpty {
                out.asn = numStr.hasPrefix("AS") ? numStr : "AS\(numStr)"
            }
            out.asnType = ((asnObj["type"] as? String) ?? "").lowercased()
            if let org = asnObj["org"] as? String, !org.isEmpty {
                out.org = org
            }
        }

        if let comp = obj["company"] as? [String: Any] {
            out.companyType = ((comp["type"] as? String) ?? "").lowercased()
            if out.org.isEmpty, let name = comp["name"] as? String {
                out.org = name
            }
            if let scoreRaw = comp["abuser_score"] as? String, !scoreRaw.isEmpty {
                out.abuserScoreLabel = scoreRaw
                if let firstNum = scoreRaw.split(separator: " ").first, let v = Double(firstNum) {
                    out.abuserScoreFloat = min(1.0, max(0.0, v))
                }
            }
        }
        return out
    }

    private static func fetchRIPEstatRIR(ip: String, session: URLSession) async -> (registry: String, countryCode: String)? {
        guard let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://stat.ripe.net/data/rir/data.json?resource=\(encoded)") else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any],
              let rirs = d["rirs"] as? [[String: Any]],
              let first = rirs.first else {
            return nil
        }
        let reg = ((first["rir"] as? String) ?? "").uppercased()
        let cc = ((first["country"] as? String) ?? "").uppercased()
        guard !reg.isEmpty || !cc.isEmpty else { return nil }
        return (reg, cc)
    }

    private static func fetchIPInfoGeo(ip: String, session: URLSession) async -> GeoCrossCheckRow? {
        guard let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://ipinfo.io/\(encoded)/json") else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let cc = ((obj["country"] as? String) ?? "").uppercased()
        let parts = [cc, obj["region"] as? String, obj["city"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return GeoCrossCheckRow(id: "ipinfo", sourceName: "IPInfo.io", countryCode: cc, locationText: parts.joined(separator: " · "), isDomesticSource: false, isRIRSource: false)
    }

    private static func fetchIPAPIComGeo(ip: String, session: URLSession) async -> GeoCrossCheckRow? {
        guard let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "http://ip-api.com/json/\(encoded)?fields=status,country,countryCode,regionName,city&lang=zh-CN") else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["status"] as? String) == "success" else { return nil }
        let cc = ((obj["countryCode"] as? String) ?? "").uppercased()
        let parts = [obj["country"] as? String, obj["regionName"] as? String, obj["city"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
        var seen = Set<String>()
        let loc = parts.filter { seen.insert($0).inserted }.joined(separator: " · ")
        guard !loc.isEmpty else { return nil }
        return GeoCrossCheckRow(id: "ipapi_com", sourceName: "ip-api", countryCode: cc, locationText: loc, isDomesticSource: false, isRIRSource: false)
    }

    private static func fetchIPWhoIsGeo(ip: String, session: URLSession) async -> GeoCrossCheckRow? {
        guard let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://ipwho.is/\(encoded)") else { return nil }
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["success"] as? Bool) == true else { return nil }
        let cc = ((obj["country_code"] as? String) ?? "").uppercased()
        let parts = [obj["country"] as? String, obj["region"] as? String, obj["city"] as? String].compactMap { $0 }.filter { !$0.isEmpty }
        var seen = Set<String>()
        let loc = parts.filter { seen.insert($0).inserted }.joined(separator: " · ")
        guard !loc.isEmpty else { return nil }
        return GeoCrossCheckRow(id: "ipwhois", sourceName: "ipwho.is", countryCode: cc, locationText: loc, isDomesticSource: false, isRIRSource: false)
    }

    private static func fetchBilibiliZoneGeo(session: URLSession) async -> GeoCrossCheckRow? {
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/zone") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any] else { return nil }
        let country = (d["country"] as? String) ?? ""
        let province = (d["province"] as? String) ?? ""
        let city = (d["city"] as? String) ?? ""
        let parts = [country, province, city].filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        let cc: String = {
            if country.contains("中国") || country.contains("香港") || country.contains("澳门") || country.contains("台湾") {
                if country.contains("香港") || province.contains("香港") { return "HK" }
                if country.contains("澳门") || province.contains("澳门") { return "MO" }
                if country.contains("台湾") || province.contains("台湾") { return "TW" }
                return "CN"
            }
            if country.contains("美国") { return "US" }
            if country.contains("日本") { return "JP" }
            if country.contains("新加坡") { return "SG" }
            if country.contains("英国") { return "GB" }
            if country.contains("德国") { return "DE" }
            if country.contains("韩国") { return "KR" }
            return ""
        }()
        return GeoCrossCheckRow(id: "bilibili", sourceName: "Bilibili 国内库", countryCode: cc, locationText: parts.joined(separator: " · "), isDomesticSource: true, isRIRSource: false)
    }

    private static func classifyDualISP(from p: IPAPIIsPayload?) -> DualISPClass {
        guard let p else { return .unknown }
        if p.isMobile { return .mobile }
        if p.isDatacenter || (p.asnType == "hosting" && p.companyType == "hosting") {
            return .datacenter
        }
        if p.asnType == "isp" && p.companyType == "isp" {
            return .dualISP
        }
        if p.asnType == "isp" || p.companyType == "isp" {
            return .singleISP
        }
        return .datacenter
    }

    private static func computeRiskScore(
        payload: IPAPIIsPayload?,
        dualISP: DualISPClass,
        isNativeIP: Bool?,
        dnsblHitCount: Int
    ) -> Int {
        var score: Double = 6.0
        if let p = payload {
            if dualISP == .datacenter { score += 34 }
            else if dualISP == .singleISP { score += 12 }
            if p.isVPN || p.isProxy { score += 26 }
            if p.isAbuser { score += 18 }
            if p.isTor { score += 24 }
            score += min(18.0, p.abuserScoreFloat * 400.0)
        }
        if isNativeIP == false {
            score += 10
        }
        if dnsblHitCount > 0 {
            score += Double(min(30, dnsblHitCount * 12))
        }
        return min(100, max(2, Int(round(score))))
    }

    /// 执行当前出口 IP 的完整增强体检（5 源地理比对 + 双 ISP 鉴别 + 综合风控光谱）
    static func evaluateEnhancedDossier(
        targetIP: String,
        includeBilibiliCurrentExit: Bool,
        dnsblHitCount: Int
    ) async -> IPPurityEnhancedDossier {
        let session = makeSession(timeout: 6.5)
        async let ipapiTask = fetchIPAPIIs(ip: targetIP, session: session)
        async let rirTask = fetchRIPEstatRIR(ip: targetIP, session: session)
        async let ipinfoTask = fetchIPInfoGeo(ip: targetIP, session: session)
        async let ipapiComTask = fetchIPAPIComGeo(ip: targetIP, session: session)
        async let ipwhoisTask = fetchIPWhoIsGeo(ip: targetIP, session: session)
        async let biliTask: GeoCrossCheckRow? = includeBilibiliCurrentExit ? fetchBilibiliZoneGeo(session: session) : nil

        let (ipapi, rir, ipinfo, ipapiCom, ipwhois, bili) = await (ipapiTask, rirTask, ipinfoTask, ipapiComTask, ipwhoisTask, biliTask)

        var rows: [GeoCrossCheckRow] = []
        if let ipinfo { rows.append(ipinfo) }
        if let ipapiCom { rows.append(ipapiCom) }
        if let ipwhois { rows.append(ipwhois) }
        if let bili { rows.append(bili) }
        if let rir {
            rows.append(
                GeoCrossCheckRow(
                    id: "rir",
                    sourceName: "RIR 注册归属",
                    countryCode: rir.countryCode,
                    locationText: [rir.registry, rir.countryCode].filter { !$0.isEmpty }.joined(separator: " · "),
                    isDomesticSource: false,
                    isRIRSource: true
                )
            )
        }

        let primaryCC = ipapi?.countryCode.isEmpty == false
            ? (ipapi?.countryCode ?? "")
            : (ipinfo?.countryCode ?? ipapiCom?.countryCode ?? ipwhois?.countryCode ?? "")
        let isNative: Bool? = {
            guard let rirCC = rir?.countryCode, !rirCC.isEmpty, !primaryCC.isEmpty else { return nil }
            return rirCC.uppercased() == primaryCC.uppercased()
        }()

        let nonRIRCCs = Set(rows.filter { !$0.isRIRSource && !$0.countryCode.isEmpty }.map(\.countryCode))
        let hasDrift = nonRIRCCs.count > 1
        let hasCNOrHK = nonRIRCCs.contains("CN") || nonRIRCCs.contains("HK")
        let hasOverseas = nonRIRCCs.contains(where: { $0 != "CN" && $0 != "HK" && $0 != "MO" })
        let suspectedCNDrift = hasDrift && hasCNOrHK && hasOverseas

        let driftText: String = {
            if suspectedCNDrift {
                return "检测到海外库与国内库国家码不一致（疑似定位漂移/送中）"
            }
            if hasDrift {
                return "多源地理库返回了不同国家码（\(nonRIRCCs.sorted().joined(separator: " / "))）"
            }
            return rows.isEmpty ? "暂无多源地理数据" : "多源地理库定位高度一致"
        }()

        let dualClass = classifyDualISP(from: ipapi)
        let risk = computeRiskScore(
            payload: ipapi,
            dualISP: dualClass,
            isNativeIP: isNative,
            dnsblHitCount: dnsblHitCount
        )

        var d = IPPurityEnhancedDossier()
        d.targetIP = targetIP
        d.isLoaded = true
        d.dualISPClass = dualClass
        d.asnType = ipapi?.asnType ?? ""
        d.companyType = ipapi?.companyType ?? ""
        d.abuserScoreText = ipapi?.abuserScoreLabel ?? ""
        d.riskScore = risk
        d.riskPercent = Double(risk)
        d.cleanPercent = Double(100 - risk)
        d.isVPNOrProxy = (ipapi?.isVPN ?? false) || (ipapi?.isProxy ?? false)
        d.isAbuser = ipapi?.isAbuser ?? false
        d.isTor = ipapi?.isTor ?? false
        d.rirRegistry = rir?.registry ?? ""
        d.rirCountryCode = rir?.countryCode ?? ""
        d.isNativeIP = isNative
        d.geoRows = rows
        d.hasCountryDrift = hasDrift
        d.isSuspectedCNDrift = suspectedCNDrift
        d.driftSummary = driftText
        return d
    }

    /// 单个批量目标探测
    static func probeSingleBatchTarget(_ rawTarget: String) async -> BatchIPAuditItem {
        var item = BatchIPAuditItem(id: rawTarget, rawTarget: rawTarget)
        guard let resolved = await IPDeepIntelligenceEngine.resolveInputToIP(rawTarget) else {
            item.isCompleted = true
            item.locationText = "解析失败"
            item.errorMessage = "无法解析为有效 IP"
            item.riskScore = 100
            return item
        }
        item.resolvedIP = resolved

        let session = makeSession(timeout: 6.0)
        async let ipapiTask = fetchIPAPIIs(ip: resolved, session: session)
        async let rirTask = fetchRIPEstatRIR(ip: resolved, session: session)
        let (ipapi, rir) = await (ipapiTask, rirTask)

        let dualClass = classifyDualISP(from: ipapi)
        let primaryCC = ipapi?.countryCode ?? ""
        let isNative: Bool? = {
            guard let rirCC = rir?.countryCode, !rirCC.isEmpty, !primaryCC.isEmpty else { return nil }
            return rirCC.uppercased() == primaryCC.uppercased()
        }()
        let risk = computeRiskScore(payload: ipapi, dualISP: dualClass, isNativeIP: isNative, dnsblHitCount: 0)

        item.countryCode = primaryCC
        item.locationText = (ipapi?.locationText.isEmpty == false) ? (ipapi?.locationText ?? "未知") : (primaryCC.isEmpty ? "未知地区" : primaryCC)
        item.asnText = (ipapi?.asn.isEmpty == false) ? (ipapi?.asn ?? "—") : "—"
        item.orgName = (ipapi?.org.isEmpty == false) ? (ipapi?.org ?? "—") : "—"
        item.dualISPClass = dualClass
        item.isNativeIP = isNative
        item.riskScore = risk
        item.isCompleted = true
        return item
    }
}

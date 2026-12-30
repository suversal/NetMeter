import Foundation

// MARK: - AI Guard Fail-Closed Policy & State Models

enum AIGuardIntent: String, Codable, Equatable, Sendable {
    case disabled
    case automatic
    case manualHold
}

enum AIGuardProtectionMode: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case strict = "严格保护"
    case balanced = "平衡保护"

    var id: String { rawValue }

    var summary: String {
        switch self {
        case .strict:
            return "未知/切网/超时一律先阻断，连续两轮验证通过再放行"
        case .balanced:
            return "违规出口立即阻断，路径未变时允许单次探针短时重试"
        }
    }
}

enum AIGuardRegionPolicy: Codable, Equatable, Sendable {
    case denyList(Set<String>)
    case allowList(Set<String>)

    static let defaultDeniedRegions: Set<String> = [
        "CN", "HK", "MO", "RU", "BY", "IR", "KP", "CU", "SY"
    ]

    static let defaultAllowedRegions: Set<String> = [
        "US", "JP", "SG", "GB", "DE", "CA", "AU", "KR", "TW", "NL", "FR"
    ]

    static let defaultPolicy: AIGuardRegionPolicy = .denyList(defaultDeniedRegions)

    var isAllowList: Bool {
        if case .allowList = self { return true }
        return false
    }

    var displaySummary: String {
        switch self {
        case .denyList(let denied):
            let sorted = denied.sorted().prefix(6).joined(separator: "/")
            return "拒绝受限地区（\(sorted)…）及未知地区"
        case .allowList(let allowed):
            let sorted = allowed.sorted().joined(separator: "/")
            return "仅允许白名单地区（\(sorted)）"
        }
    }

    func isCountryAllowed(_ rawCountryCode: String) -> Bool {
        let cc = rawCountryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard cc.count == 2,
              cc.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }),
              cc != "XX", cc != "T1" else {
            return false
        }
        switch self {
        case .denyList(let denied):
            return !denied.contains(cc)
        case .allowList(let allowed):
            return allowed.contains(cc)
        }
    }
}

enum AIGuardBlockReason: Equatable, Sendable {
    case initialArming
    case manualHold
    case nodeNotAllowed(actual: String, allowed: [String])
    case cnExitDetected(ip: String)
    case restrictedRegion(countryCode: String, ip: String)
    case directExposureDetected(ip: String)
    case stickyIPMismatch(expected: String, actual: String)
    case nodeChanged(newNode: String)
    case networkChanged(reason: String)
    case evidenceExpired
    case candidateInvalid(detail: String)
    case probeFailed(detail: String)

    var shortLabel: String {
        switch self {
        case .initialArming: return "首次启动核验中"
        case .manualHold: return "换节点手动锁定中"
        case .nodeNotAllowed(let actual, _): return "节点不在允许列表（\(actual)）"
        case .cnExitDetected: return "出口落回中国内地 (CN)"
        case .restrictedRegion(let cc, _): return "出口位于不允许地区 (\(cc))"
        case .directExposureDetected: return "检测到物理直连暴露"
        case .stickyIPMismatch: return "出口 IP 偏离锁定基准"
        case .nodeChanged: return "节点已变更"
        case .networkChanged: return "网络或路由已变化"
        case .evidenceExpired: return "出口验证证据已过期"
        case .candidateInvalid: return "当前节点不合规"
        case .probeFailed: return "出口验证未通过"
        }
    }

    var detailText: String {
        switch self {
        case .initialArming:
            return "保护已启动，正在核验当前策略组出口，通过前已拒绝 AI 连接。"
        case .manualHold:
            return "已将策略组切为 REJECT 阻断 AI 连接；在 Clash 切好合规节点后点击「验证并放行」。"
        case .nodeNotAllowed(let actual, let allowed):
            let list = allowed.prefix(3).joined(separator: "、")
            return "当前节点「\(actual)」不在您允许的节点列表（\(list)）中，已自动拒绝 AI 连接。"
        case .cnExitDetected(let ip):
            return "实测出口位于 CN (\(ip.isEmpty ? "未知 IP" : ip))，已自动拒绝 AI 连接。"
        case .restrictedRegion(let cc, let ip):
            return "实测出口位于 \(cc)\(ip.isEmpty ? "" : " (\(ip))")，不符合您设定的地区条件，已自动拒绝 AI 连接。"
        case .directExposureDetected(let ip):
            return "检测到 AI 出口与国内直连公网 IP (\(ip)) 一致，已自动拒绝 AI 连接。"
        case .stickyIPMismatch(let expected, let actual):
            return "当前出口 \(actual) 与您锁定的出口 IP \(expected) 不一致，已自动阻断。"
        case .nodeChanged(let newNode):
            return "检测到策略组节点切换为「\(newNode)」，正在重新核验出口合规性。"
        case .networkChanged(let reason):
            return "\(reason)，旧出口证据已作废，正在重新核验。"
        case .evidenceExpired:
            return "上次出口验证已超过有效期且未能及时复核，按严格策略已阻断。"
        case .candidateInvalid(let detail):
            return detail
        case .probeFailed(let detail):
            return detail
        }
    }
}

enum AIGuardEnforcementLossReason: Equatable, Sendable {
    case controllerUnavailable
    case unsupportedProxyMode(String)
    case missingInfrastructure(String)
    case rulesIntegrityBroken(String)
    case gatewayMutationFailed(String)

    var title: String {
        switch self {
        case .controllerUnavailable: return "无法连接 Mihomo 控制接口"
        case .unsupportedProxyMode(let mode): return "Mihomo 当前处于 \(mode) 模式"
        case .missingInfrastructure: return "未检测到 AI 保护策略组或探针入口"
        case .rulesIntegrityBroken: return "AI 保护分流规则被修改或覆盖"
        case .gatewayMutationFailed: return "切换业务闸门失败"
        }
    }

    var detailText: String {
        switch self {
        case .controllerUnavailable:
            return "NetMeter 当前无法控制本机代理内核，Mihomo 规则层保护已失效；如已启用 CLI 本地强保护代理，终端仍会继续拒连。"
        case .unsupportedProxyMode(let mode):
            return "Mihomo 处于「\(mode)」模式时会绕过普通规则匹配，请切回 Rule 模式以恢复保护。"
        case .missingInfrastructure(let msg):
            return msg
        case .rulesIntegrityBroken(let msg):
            return msg
        case .gatewayMutationFailed(let msg):
            return msg
        }
    }
}

enum AIGuardState: Equatable, Sendable {
    case disabled
    case arming
    case blocking
    case blocked(AIGuardBlockReason)
    case validating(AIGuardBlockReason?)
    case allowing(node: String)
    case protected(AIGuardVerifiedExit)
    case degraded(String)
    case enforcementLost(AIGuardEnforcementLossReason)
    case recoveryRequired(String)

    var statusLabel: String {
        switch self {
        case .disabled: return "未开启保护"
        case .arming: return "正在建立保护"
        case .blocking: return "正在阻断"
        case .blocked: return "已验证阻断"
        case .validating: return "已阻断 · 正在验证出口"
        case .allowing: return "正在放行已验证节点"
        case .protected: return "出口已验证并放行"
        case .degraded: return "验证证据不足"
        case .enforcementLost: return "保护失效"
        case .recoveryRequired: return "需要恢复配置"
        }
    }

    var isAllowingAI: Bool {
        if case .protected = self { return true }
        return false
    }

    var isActivelyBlocking: Bool {
        switch self {
        case .blocked, .validating, .arming, .blocking:
            return true
        default:
            return false
        }
    }
}

enum AIGuardEnforcementEvidence: Equatable, Sendable {
    case unavailable
    case unknown
    case rejectVerified
    case routeVerified(node: String)
    case partial(String)
}

enum AIGuardEnforcementResult: Equatable, Sendable {
    case verified
    case partiallyApplied(String)
    case verificationFailed(String)
    case controllerUnavailable
    case rollbackFailed(String)

    var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}

enum AIGuardRouteSafety: Equatable, Sendable {
    case verifiedFixedProxy
    case reachableDirect
    case dynamicSelection
    case passThrough
    case emptyFallbackUnsafe
    case unsupportedProxyType
    case cyclicDependency
    case unresolvedDependency

    var isSafeForGate: Bool {
        self == .verifiedFixedProxy
    }

    var description: String {
        switch self {
        case .verifiedFixedProxy: return "已验证固定代理节点"
        case .reachableDirect: return "节点链路包含 DIRECT 直连"
        case .dynamicSelection: return "动态策略组（URLTest/Fallback/LoadBalance）不可直接放行"
        case .passThrough: return "包含 PASS/COMPATIBLE 透传回退"
        case .emptyFallbackUnsafe: return "空策略组未设置 REJECT 回退"
        case .unsupportedProxyType: return "未知或不支持的代理类型"
        case .cyclicDependency: return "策略组存在循环引用"
        case .unresolvedDependency: return "节点不存在或已从订阅移除"
        }
    }
}

struct AIGuardVerifiedExit: Equatable, Sendable {
    let generation: UInt64
    let controllerIdentity: String
    let candidateNode: String
    let routeFingerprint: String
    let observedIPv4: String?
    let observedIPv6: String?
    let countryCode: String
    let observedAt: Date
    let evidenceSources: [String]

    var primaryIP: String {
        observedIPv4 ?? observedIPv6 ?? ""
    }
}

struct AIGuardConnectionCleanupResult: Equatable, Sendable {
    var matchedCount: Int = 0
    var closedCount: Int = 0
    var remainingCount: Int = 0
    var readFailed: Bool = false
    var errorMessage: String? = nil

    var isClean: Bool {
        !readFailed && remainingCount == 0
    }

    var summaryText: String {
        if readFailed {
            return "存量连接核查失败：\(errorMessage ?? "无法读取 /connections")"
        }
        if matchedCount == 0 {
            return "无活跃受保护存量连接"
        }
        if remainingCount == 0 {
            return "已关闭 \(closedCount) 条受保护存量连接"
        }
        return "已关闭 \(closedCount)/\(matchedCount) 条存量连接，仍有 \(remainingCount) 条待确认"
    }
}

struct AIGuardTimingPolicy: Equatable, Sendable {
    var settleDelay: TimeInterval = 0.8
    var confirmationInterval: TimeInterval = 1.5
    var validEvidenceTTL: TimeInterval = 60.0
    var routineRecheckInterval: TimeInterval = 25.0
    var minimumBlockedDuration: TimeInterval = 2.0
    var requiredSuccessCount: Int = 2

    static let `default` = AIGuardTimingPolicy()
}

struct AIGuardPolicyConfig: Codable, Equatable, Sendable {
    var isEnforcementEnabled: Bool = false
    /// 用户选择直接守护的现有 Clash 策略组名称（空字符串时自动匹配如「🤖 AI 服务」）
    var guardedGroupName: String = ""
    /// 粒度 1：按指定节点放行（空或关闭时不限制节点名）
    var enforceAllowedNodes: Bool = false
    var allowedNodes: [String] = []
    /// 粒度 2：按指定出口 IP 放行
    var strictStickyIP: String = ""
    var isStrictStickyIPEnabled: Bool = false
    /// 粒度 3：按国家/地区策略放行
    var enforceRegionPolicy: Bool = true
    var regionPolicy: AIGuardRegionPolicy = .defaultPolicy

    var protectionMode: AIGuardProtectionMode = .strict
    var customProtectedHosts: [String] = []
    var loopbackProxyEnabled: Bool = false
    var loopbackProxyPort: Int = 17890
    var probeListenerPort: Int = 17891
    var aiListenerPort: Int = 17892

    private static let defaultsKey = "nm.aiguard.failclosed.policy.v2"

    static func load() -> AIGuardPolicyConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AIGuardPolicyConfig.self, from: data) else {
            return AIGuardPolicyConfig()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

// MARK: - Pure Exit Compliance Evaluator (Unit-Testable)

enum AIGuardComplianceEvaluator {
    /// Normalize a proxy node name by stripping volatile trailing remaining-traffic suffixes (e.g. `| 334.62GB`, `| 120MB`)
    nonisolated static func normalizeNodeNameForMatching(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: #"\s*\|\s*[0-9]+(?:\.[0-9]+)?\s*(?:TB|GB|MB|KB|G|M)\s*$"#, options: [.caseInsensitive]) else {
            return trimmed
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func nodeMatchesAllowedList(_ actual: String, allowed: [String]) -> Bool {
        let normActual = normalizeNodeNameForMatching(actual)
        guard !normActual.isEmpty else { return false }
        return allowed.contains { normalizeNodeNameForMatching($0) == normActual }
    }

    nonisolated static func evaluate(
        countryCode: String,
        observedIP: String,
        policy: AIGuardPolicyConfig,
        knownDirectCNIP: String = "",
        activeNodeName: String = ""
    ) -> AIGuardBlockReason? {
        // 1. Node-name granularity check (zero network cost; ignores volatile trailing traffic counters like `| 334.62GB`)
        if policy.enforceAllowedNodes && !policy.allowedNodes.isEmpty {
            let trimmedNode = activeNodeName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedNode.isEmpty && !nodeMatchesAllowedList(trimmedNode, allowed: policy.allowedNodes) {
                return .nodeNotAllowed(actual: trimmedNode, allowed: policy.allowedNodes)
            }
        }

        let cc = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let ip = observedIP.trimmingCharacters(in: .whitespacesAndNewlines)

        // 2. Direct domestic IP exposure always blocks
        if !knownDirectCNIP.isEmpty && !ip.isEmpty && ip == knownDirectCNIP {
            return .directExposureDetected(ip: ip)
        }

        // 3. Country/region granularity check
        if policy.enforceRegionPolicy {
            if cc == "CN" {
                return .cnExitDetected(ip: ip)
            }
            if !policy.regionPolicy.isCountryAllowed(cc) {
                if cc.isEmpty || cc.count != 2 || cc == "XX" || cc == "T1" {
                    return .probeFailed(detail: "未能确认出口地区码（\(cc.isEmpty ? "空" : cc)），按安全策略拒绝放行")
                }
                return .restrictedRegion(countryCode: cc, ip: ip)
            }
        }

        // 4. Exact sticky IP granularity check
        if policy.isStrictStickyIPEnabled {
            let expected = policy.strictStickyIP.trimmingCharacters(in: .whitespacesAndNewlines)
            if !expected.isEmpty && !ip.isEmpty && ip != expected {
                return .stickyIPMismatch(expected: expected, actual: ip)
            }
        }

        return nil
    }
}

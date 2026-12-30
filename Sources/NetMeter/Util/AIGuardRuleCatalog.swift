import Foundation

// MARK: - Single Source of Truth for AI Guard Protected Domains, Processes & Mihomo Rules

enum AIServiceCategory: String, CaseIterable, Identifiable, Sendable {
    case claude = "Claude / Anthropic"
    case openai = "OpenAI / ChatGPT / Codex"
    case cursor = "Cursor"
    case gemini = "Google Gemini"
    case grok = "Grok / xAI"
    case copilot = "GitHub & MS Copilot"

    var id: String { rawValue }
}

enum AIGuardRuleCatalog {
    // Mihomo named infrastructure identifiers
    static let candidateGroupName = "NM-AI-CANDIDATE"
    static let gateGroupName = "NM-AI-GATE"
    static let probeListenerName = "nm-probe"
    static let aiListenerName = "nm-ai"

    static let defaultGuardProxyPort = 17890
    static let defaultProbeListenerPort = 17891
    static let defaultAIListenerPort = 17892

    // Managed injection markers (used in Clash Verge profile Script / runtime YAML)
    static let scriptMarkerBegin = "// >>> netmeter:ai-guard-v2 >>>"
    static let scriptMarkerEnd = "// <<< netmeter:ai-guard-v2 <<<"
    static let yamlBlockBegin = "# >>> netmeter:ai-guard-v2 >>>"
    static let yamlBlockEnd = "# <<< netmeter:ai-guard-v2 <<<"

    // Non-AI HTTPS probe endpoints allowed exclusively via nm-probe listener
    static let probeAllowedHosts: [String] = [
        "1.1.1.1",
        "api.ip.sb",
        "ifconfig.me",
        "ipinfo.io",
    ]

    // L1: Dedicated AI service domains (safe for global NM-AI-GATE enforcement)
    static let domainsByService: [AIServiceCategory: [String]] = [
        .claude: [
            "anthropic.com",
            "claude.ai",
            "claude.com",
            "claudeusercontent.com",
        ],
        .openai: [
            "openai.com",
            "chatgpt.com",
            "oaistatic.com",
            "oaiusercontent.com",
            "oaistatsig.com",
        ],
        .cursor: [
            "cursor.sh",
            "cursor.com",
            "cursorapi.com",
            "cursor-cdn.com",
        ],
        .gemini: [
            "gemini.google.com",
            "generativelanguage.googleapis.com",
            "aistudio.google.com",
            "cloudcode-pa.googleapis.com",
        ],
        .grok: [
            "grok.com",
            "x.ai",
        ],
        .copilot: [
            "githubcopilot.com",
            "copilot-proxy.githubusercontent.com",
            "copilot-telemetry.githubusercontent.com",
            "copilot.microsoft.com",
        ],
    ]

    static let allL1CoreDomains: [String] = {
        var out: [String] = []
        for cat in AIServiceCategory.allCases {
            for d in domainsByService[cat] ?? [] where !out.contains(d) {
                out.append(d)
            }
        }
        return out
    }()

    // L2: AI CLI processes routed through NM-AI-GATE as defense-in-depth
    static let protectedCLIProcesses: [String] = [
        "claude",
        "claude-code",
        "codex",
    ]

    // L3: Shared auth / telemetry / billing domains — NEVER globally blocked, ONLY scoped to AI CLI processes
    static let sharedAuthTelemetryDomains: [String] = [
        "statsig.com",
        "statsigapi.net",
        "featuregates.org",
        "intercom.io",
        "intercomcdn.com",
        "sentry.io",
        "stripe.com",
        "stripe.network",
        "challenges.cloudflare.com",
        "datadoghq.com",
        "browser-intake-datadoghq.com",
    ]

    /// Normalize a hostname (strip scheme, port, trailing dot, brackets, lowercase)
    nonisolated static func normalizeHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let schemeRange = s.range(of: "://") {
            s = String(s[schemeRange.upperBound...])
        }
        if let slashIdx = s.firstIndex(of: "/") {
            s = String(s[..<slashIdx])
        }
        if s.hasPrefix("[") {
            if let close = s.firstIndex(of: "]") {
                s = String(s[s.index(after: s.startIndex)..<close])
            }
        } else if let colon = s.lastIndex(of: ":"), s.firstIndex(of: ":") == colon {
            s = String(s[..<colon])
        }
        while s.hasSuffix(".") {
            s.removeLast()
        }
        return s
    }

    nonisolated static func isIPAddressLiteral(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return false }
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 { return true }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 { return true }
        return false
    }

    nonisolated static func hostMatchesDomain(_ host: String, domain: String) -> Bool {
        let h = normalizeHost(host)
        let d = normalizeHost(domain)
        guard !h.isEmpty, !d.isEmpty else { return false }
        return h == d || h.hasSuffix(".\(d)")
    }

    /// Determines whether a target host belongs to protected overseas AI services (L1 + custom hosts)
    nonisolated static func isProtectedAIHost(_ rawHost: String, customHosts: [String] = []) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return false }
        for domain in allL1CoreDomains {
            if hostMatchesDomain(host, domain: domain) {
                return true
            }
        }
        for custom in customHosts {
            let norm = normalizeHost(custom)
            guard !norm.isEmpty else { continue }
            if hostMatchesDomain(host, domain: norm) {
                return true
            }
        }
        return false
    }

    /// Determines whether a target host is one of the shared auth/telemetry domains (used for CLI-scoped protection)
    nonisolated static func isSharedAuthTelemetryHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return false }
        return sharedAuthTelemetryDomains.contains { hostMatchesDomain(host, domain: $0) }
    }

    /// Build the authoritative Mihomo rule list (ordered highest-priority first)
    nonisolated static func buildMihomoRules(
        customHosts: [String] = [],
        includeProbeRules: Bool = true,
        includeUDPBlock: Bool = true,
        includeCLIProcesses: Bool = true
    ) -> [String] {
        var rules: [String] = []

        // 1. Dedicated probe listener: only allow non-AI probe hosts via NM-AI-CANDIDATE, reject everything else
        if includeProbeRules {
            for host in probeAllowedHosts {
                if isIPAddressLiteral(host) {
                    rules.append("AND,((IN-NAME,\(probeListenerName)),(IP-CIDR,\(host)/32,no-resolve),(DST-PORT,443)),\(candidateGroupName)")
                } else {
                    rules.append("AND,((IN-NAME,\(probeListenerName)),(DOMAIN,\(host)),(DST-PORT,443)),\(candidateGroupName)")
                }
            }
            rules.append("IN-NAME,\(probeListenerName),REJECT")
        }

        // 2. Reject UDP for protected AI domains & CLI processes (prevents UDP fallback to MATCH,DIRECT when proxy lacks UDP)
        let normalizedCustom = customHosts.map(normalizeHost).filter { !$0.isEmpty && !isIPAddressLiteral($0) }
        let allDomains = allL1CoreDomains + normalizedCustom.filter { !allL1CoreDomains.contains($0) }

        if includeUDPBlock {
            for domain in allDomains {
                rules.append("AND,((NETWORK,UDP),(DOMAIN-SUFFIX,\(domain))),REJECT")
            }
            if includeCLIProcesses {
                for proc in protectedCLIProcesses {
                    rules.append("AND,((NETWORK,UDP),(PROCESS-NAME,\(proc))),REJECT")
                }
            }
        }

        // 3. Route all protected AI domains through NM-AI-GATE
        for domain in allDomains {
            rules.append("DOMAIN-SUFFIX,\(domain),\(gateGroupName)")
        }

        // 4. Route protected AI CLI processes (and their shared telemetry) through NM-AI-GATE
        if includeCLIProcesses {
            for proc in protectedCLIProcesses {
                rules.append("PROCESS-NAME,\(proc),\(gateGroupName)")
            }
        }

        return rules
    }
}

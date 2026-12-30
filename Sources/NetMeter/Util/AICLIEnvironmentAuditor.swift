import Darwin
import Foundation

// MARK: - Data Models for Read-Only CLI, Host Consistency, & Proxy Rule Inspection

struct ClashCLINetblockStatus: Equatable, Sendable {
    var isSupportedClientFound: Bool = false
    var isNetblocked: Bool = false
    var isBusy: Bool = false
    var clientName: String = "未检测到运行态 Mihomo"
    var statusNote: String = "准备切换代理节点前可临时开启，在代理内核层拦截终端 claude 请求防直连暴露。"
}

enum AIRepairActionKind: String, Codable, Equatable, Sendable {
    case injectClashAntiBanMergeRules
    case bindClaudeSettingsProxy
    case lockCurrentStickyExitIP
}

struct AIRepairPlanItem: Identifiable, Equatable, Sendable {
    let id: String
    let kind: AIRepairActionKind
    let title: String
    let targetPath: String
    let backupPath: String
    let summary: String
    let impactNote: String
    let undoNote: String
    let manualSnippet: String?
}

struct LegacyNetMeterBackupState: Equatable, Sendable {
    var hasClashNetblockMarker: Bool = false
    var hasClashBackupFiles: Bool = false
    var hasClaudeSettingsBackup: Bool = false
    var summaryText: String = ""

    var anyPendingRecovery: Bool {
        hasClashNetblockMarker || hasClashBackupFiles || hasClaudeSettingsBackup
    }
}

struct MaskedEnvOverrideItem: Identifiable, Equatable, Sendable {
    var id: String { "\(source):\(key)" }
    let key: String
    let maskedValue: String
    let source: String // "~/.claude/settings.json" | "应用继承环境"
    let isRiskyOverride: Bool
    let note: String
}

struct ClaudeCLIDeepAuditReport: Equatable, Sendable {
    var isInstalled: Bool = false
    var binaryPath: String = ""
    var resolvedPath: String = ""
    var installChannel: String = "未检测到"
    var passiveVersionHint: String = "—"
    var installLocationsFound: [String] = []
    var hasMultiInstallConflict: Bool = false
    var hasLocalOAuthRecord: Bool = false
    var maskedAccountHint: String = "无本地 OAuth 记录"
    var envOverrides: [MaskedEnvOverrideItem] = []
    var scopePrecedenceNote: String = "注：此处仅只读检查用户级 ~/.claude/settings.json；实际运行时受托管策略、项目级 .claude/settings.local.json 及当前终端 export 变量优先级影响。"
    var level: InsightLevel = .normal
}

struct HostEnvironmentConsistencyReport: Equatable, Sendable {
    var localTimezoneID: String = TimeZone.current.identifier
    var localUTCOffsetText: String = ""
    var exitTimezoneID: String = ""
    var exitUTCOffsetText: String = ""
    var timezoneBadge: String = "尚未比对"
    var timezoneDetail: String = "完成出口检测后可对比本机与节点所在地时区偏移"
    var timezoneLevel: InsightLevel = .notice

    var defaultBrowserName: String = "系统默认浏览器"
    var browserAcceptLanguage: String = ""
    var browserLanguageSource: String = "系统语言偏好"
    var browserLanguageBadge: String = "待读取"
    var browserLanguageDetail: String = ""
    var browserLanguageLevel: InsightLevel = .normal

    var physicalInterfaceName: String = "en0"
    var hasGlobalIPv6OnPhysical: Bool = false
    var hasProxyIPv6Tunnel: Bool = false
    var ipv6BypassBadge: String = "尚未核查"
    var ipv6BypassDetail: String = ""
    var ipv6BypassLevel: InsightLevel = .normal
}

struct ClashStandardPillarItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let statusLabel: String
    let level: InsightLevel
    let detail: String
}

enum ProxyRuleEvidenceSource: String, Equatable, Sendable {
    case notDetected = "未检测到 Clash / Mihomo"
    case staticFileOnly = "仅静态文件线索（未连接运行态 API）"
    case liveControllerVerified = "已连接本机 Mihomo 接口核对运行态规则"
}

struct ClashSixPillarReport: Equatable, Sendable {
    var evidenceSource: ProxyRuleEvidenceSource = .notDetected
    var isClashDetected: Bool = false
    var clientSummary: String = "未检测到本地 Clash / Mihomo 实例"
    var detectedAIGroupName: String = "AI-Fixed"
    var needsDomainOrStunRuleRepair: Bool = false
    var hasDirectFallbackInAIGroup: Bool = false
    var hasAppliedRepairRulesMarker: Bool = false
    var level: InsightLevel = .notice
    var pillars: [ClashStandardPillarItem] = []
    var netblock = ClashCLINetblockStatus()
    var legacyBackup = LegacyNetMeterBackupState()
}

struct LocalSentinelFingerprint: Equatable, Sendable {
    let profilesMtimeNs: Int64
    let vergeMtimeNs: Int64
    let runtimeMtimeNs: Int64
    let claudeSettingsMtimeNs: Int64
    let utunAddressesDigest: String
    let localTimezoneID: String
}

// MARK: - Safe Local Mihomo Controller Reader & Block-Safe YAML Helpers

struct MihomoRuntimeDescriptor: Equatable, Sendable {
    var processName: String
    var workDir: String
    var runtimeConfigPath: String
    var mergeConfigPath: String
    var vergeConfigPath: String
    var profilesConfigPath: String
    var unixSocketPath: String
    var loopbackHostPort: String
    var secret: String
}

enum MihomoControllerClient {
    static let netblockCommentMarker = "# netmeter:cli-netblock"
    static let origFPMMarkerPrefix = "# netmeter:orig-fpm:"
    static let repairGroupMarkerBegin = "# >>> netmeter:ai-guard-group >>>"
    static let repairGroupMarkerEnd = "# <<< netmeter:ai-guard-group <<<"
    static let repairRuleMarkerBegin = "# >>> netmeter:ai-guard-rules >>>"
    static let repairRuleMarkerEnd = "# <<< netmeter:ai-guard-rules <<<"
    static let dedicatedCleanGroupName = "🛡️ AI 出口保护"

    static let requiredClaudeTelemetryDomains: [String] = [
        "anthropic.com",
        "claude.ai",
        "claude.com",
        "claudeusercontent.com",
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

    private static let runtimeCacheLock = NSLock()
    nonisolated(unsafe) private static var cachedDescriptor: MihomoRuntimeDescriptor? = nil
    nonisolated(unsafe) private static var cachedDescriptorTimestamp: TimeInterval = 0

    /// 只读发现本机 Mihomo / Clash Verge 实例（优先零子进程读取已知目录活跃 Socket + 60s 内存缓存，避免高频派生 /bin/ps！）
    nonisolated static func discoverRuntime() -> MihomoRuntimeDescriptor? {
        let now = Date().timeIntervalSince1970
        runtimeCacheLock.lock()
        if let cached = cachedDescriptor, (now - cachedDescriptorTimestamp) < 60.0 {
            let stillValid = (!cached.unixSocketPath.isEmpty && isTrustedLocalUnixSocket(cached.unixSocketPath))
                || (!cached.loopbackHostPort.isEmpty && FileManager.default.fileExists(atPath: cached.runtimeConfigPath))
            if stillValid {
                runtimeCacheLock.unlock()
                return cached
            }
        }
        runtimeCacheLock.unlock()

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let standardVergeDirs = [
            "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev",
            "\(home)/.config/clash-verge",
            "\(home)/.config/mihomo",
            "\(home)/.config/clash",
        ]

        // 快速路径：直接从标准目录的运行态配置读取活跃 Unix Socket / 回环控制口，零 /bin/ps 派生开销！
        for candidateDir in standardVergeDirs where FileManager.default.fileExists(atPath: candidateDir) {
            let candidateCfgs = ["\(candidateDir)/clash-verge.yaml", "\(candidateDir)/config.yaml"]
            guard let cfgPath = candidateCfgs.first(where: { FileManager.default.fileExists(atPath: $0) }),
                  let cfgText = try? String(contentsOfFile: cfgPath, encoding: .utf8) else { continue }
            var fastUnix = ""
            var fastHttp = ""
            var fastSecret = ""
            for raw in cfgText.split(whereSeparator: \.isNewline) {
                // 仅匹配顶层（0 缩进）配置项，避免误把 proxies 节点下的缩进 secret 当成控制端口密码
                guard !raw.hasPrefix(" "), !raw.hasPrefix("\t") else { continue }
                let s = String(raw).trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("external-controller-unix:"), fastUnix.isEmpty {
                    fastUnix = cleanYAMLScalar(String(s.dropFirst("external-controller-unix:".count)))
                } else if s.hasPrefix("external-controller:"), fastHttp.isEmpty {
                    fastHttp = cleanYAMLScalar(String(s.dropFirst("external-controller:".count)))
                } else if s.hasPrefix("secret:"), fastSecret.isEmpty {
                    fastSecret = cleanYAMLScalar(String(s.dropFirst("secret:".count)))
                }
            }
            let validUnix = isTrustedLocalUnixSocket(fastUnix) ? fastUnix : ""
            let validLoop = validateStrictLoopbackHostPort(fastHttp)
            if !validUnix.isEmpty {
                let desc = MihomoRuntimeDescriptor(
                    processName: "verge-mihomo",
                    workDir: candidateDir,
                    runtimeConfigPath: cfgPath,
                    mergeConfigPath: "\(candidateDir)/profiles/Merge.yaml",
                    vergeConfigPath: "\(candidateDir)/verge.yaml",
                    profilesConfigPath: "\(candidateDir)/profiles.yaml",
                    unixSocketPath: validUnix,
                    loopbackHostPort: validLoop,
                    secret: fastSecret
                )
                runtimeCacheLock.lock()
                cachedDescriptor = desc
                cachedDescriptorTimestamp = now
                runtimeCacheLock.unlock()
                return desc
            }
        }

        // 慢速回退（最多 60s 触发一次）：扫描进程命令行参数定位自定义工作目录的 Mihomo 实例
        runtimeCacheLock.lock()
        if (now - cachedDescriptorTimestamp) < 30.0, cachedDescriptor == nil && cachedDescriptorTimestamp > 0 {
            runtimeCacheLock.unlock()
            return nil
        }
        runtimeCacheLock.unlock()

        var procName = ""
        var workDir = ""
        var runtimeCfg = ""
        var unixSock = ""
        var httpCtl = ""
        var secret = ""

        if let out = SafeProcessRunner.run(
            executable: "/bin/ps",
            arguments: ["-axo", "command="],
            environment: ["PATH": "/bin:/usr/bin", "LC_ALL": "C"],
            timeout: 2.0,
            maxStdoutBytes: 512 * 1024
        ), !out.timedOut,
           let text = String(data: out.stdout, encoding: .utf8) {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                let tokens = splitCommandTokens(line)
                guard let first = tokens.first else { continue }
                let execBase = (first as NSString).lastPathComponent.lowercased()
                guard execBase == "mihomo"
                    || execBase == "verge-mihomo"
                    || execBase == "clash-meta"
                    || execBase == "clash"
                    || execBase.hasPrefix("verge-mihomo-") else {
                    continue
                }
                procName = (first as NSString).lastPathComponent
                var i = 1
                while i < tokens.count {
                    let t = tokens[i]
                    if t == "-d", i + 1 < tokens.count {
                        workDir = tokens[i + 1]
                        i += 2
                        continue
                    } else if t == "-f", i + 1 < tokens.count {
                        runtimeCfg = tokens[i + 1]
                        i += 2
                        continue
                    } else if t == "-ext-ctl-unix", i + 1 < tokens.count {
                        unixSock = tokens[i + 1]
                        i += 2
                        continue
                    } else if t == "-ext-ctl", i + 1 < tokens.count {
                        httpCtl = tokens[i + 1]
                        i += 2
                        continue
                    } else if t == "-secret", i + 1 < tokens.count {
                        secret = tokens[i + 1]
                        i += 2
                        continue
                    }
                    i += 1
                }
                break
            }
        }

        if workDir.isEmpty {
            guard let existing = standardVergeDirs.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
                return nil
            }
            workDir = existing
        }

        if runtimeCfg.isEmpty {
            let candidates = ["\(workDir)/clash-verge.yaml", "\(workDir)/config.yaml"]
            runtimeCfg = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) ?? "\(workDir)/clash-verge.yaml"
        } else if !runtimeCfg.hasPrefix("/") {
            runtimeCfg = "\(workDir)/\(runtimeCfg)"
        }

        if (unixSock.isEmpty && httpCtl.isEmpty) || secret.isEmpty,
           let cfgText = try? String(contentsOfFile: runtimeCfg, encoding: .utf8) {
            for raw in cfgText.split(whereSeparator: \.isNewline) {
                guard !raw.hasPrefix(" "), !raw.hasPrefix("\t") else { continue }
                let s = String(raw).trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("external-controller-unix:"), unixSock.isEmpty {
                    unixSock = cleanYAMLScalar(String(s.dropFirst("external-controller-unix:".count)))
                } else if s.hasPrefix("external-controller:"), httpCtl.isEmpty {
                    httpCtl = cleanYAMLScalar(String(s.dropFirst("external-controller:".count)))
                } else if s.hasPrefix("secret:"), secret.isEmpty {
                    secret = cleanYAMLScalar(String(s.dropFirst("secret:".count)))
                }
            }
        }

        let validatedLoopback = validateStrictLoopbackHostPort(httpCtl)
        let validatedUnix = isTrustedLocalUnixSocket(unixSock) ? unixSock : ""

        let desc = MihomoRuntimeDescriptor(
            processName: procName.isEmpty ? "静态配置目录" : procName,
            workDir: workDir,
            runtimeConfigPath: runtimeCfg,
            mergeConfigPath: "\(workDir)/profiles/Merge.yaml",
            vergeConfigPath: "\(workDir)/verge.yaml",
            profilesConfigPath: "\(workDir)/profiles.yaml",
            unixSocketPath: validatedUnix,
            loopbackHostPort: validatedLoopback,
            secret: secret
        )
        runtimeCacheLock.lock()
        cachedDescriptor = desc
        cachedDescriptorTimestamp = now
        runtimeCacheLock.unlock()
        return desc
    }

    /// 安全本地控制请求（优先 AF_UNIX + SO_NOSIGPIPE；回退仅允许 127.0.0.1 原生内存 URLSession，绝不通过 curl 参数泄露 secret）
    nonisolated static func requestController(
        descriptor: MihomoRuntimeDescriptor,
        method: String,
        path: String,
        jsonBody: Data? = nil,
        timeoutMs: Int = 1500
    ) -> (statusCode: Int, body: Data)? {
        if !descriptor.unixSocketPath.isEmpty, isTrustedLocalUnixSocket(descriptor.unixSocketPath) {
            if let res = requestOverUnixSocket(
                socketPath: descriptor.unixSocketPath,
                method: method,
                path: path,
                secret: descriptor.secret,
                body: jsonBody,
                timeoutMs: timeoutMs
            ) {
                return res
            }
        }

        if !descriptor.loopbackHostPort.isEmpty,
           let url = URL(string: "http://\(descriptor.loopbackHostPort)\(path)") {
            return requestOverStrictLoopbackHTTP(
                url: url,
                method: method,
                secret: descriptor.secret,
                body: jsonBody,
                timeoutMs: timeoutMs
            )
        }

        return nil
    }

    // MARK: - Safe YAML Transformation Helpers (Validates Flow-Sequence `rules: [...]` Without Producing Invalid YAML)

    nonisolated static func transformYAMLForCLINetblock(
        yaml: String,
        enable: Bool,
        targets: [String] = ["claude", "claude-code"],
        isMergeProfile: Bool = false
    ) -> String {
        var lines = yaml.components(separatedBy: "\n")
        lines.removeAll { $0.contains(netblockCommentMarker) }

        if enable {
            if !isMergeProfile {
                var foundFPM = false
                var savedOrig: String? = nil
                for idx in lines.indices {
                    let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix(origFPMMarkerPrefix) {
                        savedOrig = String(trimmed.dropFirst(origFPMMarkerPrefix.count)).trimmingCharacters(in: .whitespaces)
                    }
                    if trimmed.hasPrefix("find-process-mode:") && !trimmed.hasPrefix("#") {
                        foundFPM = true
                        let curVal = cleanYAMLScalar(String(trimmed.dropFirst("find-process-mode:".count)))
                        if curVal != "strict" {
                            if savedOrig == nil {
                                lines.insert("\(origFPMMarkerPrefix) \(curVal)", at: idx)
                                lines[idx + 1] = "find-process-mode: strict"
                            } else {
                                lines[idx] = "find-process-mode: strict"
                            }
                        }
                        break
                    }
                }
                if !foundFPM {
                    lines.insert("\(origFPMMarkerPrefix) __ABSENT__", at: 0)
                    lines.insert("find-process-mode: strict", at: 1)
                }
            }

            let ruleLines = targets.map { "  - PROCESS-NAME,\($0),REJECT \(netblockCommentMarker)" }
            let primaryKey = isMergeProfile ? "prepend-rules:" : "rules:"
            insertSequenceItemsSafely(into: &lines, key: primaryKey, newItems: ruleLines)
        } else {
            var origVal: String? = nil
            lines.removeAll { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix(origFPMMarkerPrefix) {
                    origVal = String(t.dropFirst(origFPMMarkerPrefix.count)).trimmingCharacters(in: .whitespaces)
                    return true
                }
                return false
            }
            if let orig = origVal,
               let fpmIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("find-process-mode:") }) {
                if orig == "__ABSENT__" {
                    lines.remove(at: fpmIdx)
                } else {
                    lines[fpmIdx] = "find-process-mode: \(orig)"
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    nonisolated static func stripNetMeterRepairMarkers(from yaml: String) -> String {
        var lines = yaml.components(separatedBy: "\n")
        while let s = lines.firstIndex(where: { $0.contains(repairGroupMarkerBegin) }),
              let e = lines.firstIndex(where: { $0.contains(repairGroupMarkerEnd) }),
              s <= e {
            lines.removeSubrange(s...e)
        }
        while let s = lines.firstIndex(where: { $0.contains(repairRuleMarkerBegin) }),
              let e = lines.firstIndex(where: { $0.contains(repairRuleMarkerEnd) }),
              s <= e {
            lines.removeSubrange(s...e)
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func injectAntiBanRulesIntoMergeYAML(
        yaml: String,
        groupName: String,
        createDedicatedCleanGroup: Bool = false
    ) -> String {
        injectAntiBanConfigIntoYAML(
            yaml: yaml,
            isMergeFile: true,
            groupName: groupName,
            createDedicatedCleanGroup: createDedicatedCleanGroup
        )
    }

    nonisolated static func injectAntiBanConfigIntoYAML(
        yaml: String,
        isMergeFile: Bool,
        groupName: String,
        createDedicatedCleanGroup: Bool
    ) -> String {
        let stripped = stripNetMeterRepairMarkers(from: yaml)
        var lines = stripped.components(separatedBy: "\n")

        if createDedicatedCleanGroup {
            let groupKey = isMergeFile ? "prepend-proxy-groups:" : "proxy-groups:"
            let groupBlock: [String] = [
                "  \(repairGroupMarkerBegin)",
                "  - name: \"\(groupName)\"",
                "    type: select",
                "    include-all: true",
                "    exclude-filter: \"(?i)^(DIRECT|REJECT|REJECT-DROP)$|直连|回国|国内|中国|香港|HK|Hong Kong|澳门|MO|Macau|俄罗斯|RU|Russia|剩余|到期|流量|官网|套餐\"",
                "  \(repairGroupMarkerEnd)",
            ]
            insertSequenceItemsSafely(into: &lines, key: groupKey, newItems: groupBlock)
        }

        let ruleKey = isMergeFile ? "prepend-rules:" : "rules:"
        var ruleBlock: [String] = [
            "  \(repairRuleMarkerBegin)",
            "  - \"AND,((NETWORK,UDP),(DST-PORT,3478)),REJECT\"",
            "  - \"AND,((NETWORK,UDP),(DST-PORT,5349)),REJECT\"",
            "  - \"AND,((NETWORK,UDP),(DST-PORT,19302)),REJECT\"",
            "  - \"AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,anthropic.com)),REJECT\"",
            "  - \"AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,claude.ai)),REJECT\"",
            "  - \"DOMAIN-SUFFIX,openai.com,\(groupName)\"",
            "  - \"DOMAIN-SUFFIX,chatgpt.com,\(groupName)\"",
        ]
        for dom in requiredClaudeTelemetryDomains {
            ruleBlock.append("  - \"DOMAIN-SUFFIX,\(dom),\(groupName)\"")
        }
        ruleBlock.append("  \(repairRuleMarkerEnd)")

        insertSequenceItemsSafely(into: &lines, key: ruleKey, newItems: ruleBlock)
        return lines.joined(separator: "\n")
    }

    /// 严格仅匹配顶层 YAML 键（绝不误触 `sub-rules:` 或缩进子键），兼容空数组 `key: [] # comment`、行内数组 `key: [a, b]` 与顶格 `- ` 序列（修复 #6）
    private nonisolated static func insertSequenceItemsSafely(
        into lines: inout [String],
        key: String,
        newItems: [String]
    ) {
        if let keyIdx = lines.firstIndex(where: { line in
            guard !line.hasPrefix(" ") && !line.hasPrefix("\t") else { return false }
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#") && t.hasPrefix(key) else { return false }
            let rest = stripTrailingYAMLComment(String(t.dropFirst(key.count))).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty || rest == "[]" || rest.hasPrefix("[")
        }) {
            let rawLine = lines[keyIdx]
            let afterKey = stripTrailingYAMLComment(String(rawLine.dropFirst(key.count))).trimmingCharacters(in: .whitespaces)

            // 探测现有序列项的真实缩进（兼容 0 空格顶格 `- MATCH,DIRECT` 与常规 2 空格 `  - ...`）
            var targetIndent = "  "
            var scan = keyIdx + 1
            while scan < lines.count {
                let s = lines[scan]
                let trimmed = s.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") {
                    scan += 1
                    continue
                }
                if trimmed.hasPrefix("- ") || trimmed == "-" {
                    let leadingCount = s.prefix(while: { $0 == " " }).count
                    targetIndent = String(repeating: " ", count: leadingCount)
                }
                break
            }

            let reindentedNewItems: [String] = newItems.map { item in
                if targetIndent == "  " { return item }
                if item.hasPrefix("  ") {
                    return targetIndent + String(item.dropFirst(2))
                }
                return targetIndent + item
            }

            if afterKey == "[]" {
                lines[keyIdx] = key
            } else if afterKey.hasPrefix("[") && afterKey.hasSuffix("]") {
                let inner = String(afterKey.dropFirst().dropLast())
                let existingFlowItems = splitFlowYAMLItems(inner).map { "\(targetIndent)- \($0)" }
                lines[keyIdx] = key
                lines.insert(contentsOf: existingFlowItems, at: keyIdx + 1)
            } else if afterKey.hasPrefix("[") {
                // 多行行内数组（如 rules: [\n  "MATCH,DIRECT"\n]）：收集至闭合 ] 统一展开为块序列，避免生成非法 YAML（修复 #6）
                var endBracketIdx = keyIdx
                var collected = String(afterKey.dropFirst())
                var foundClose = false
                var cursor = keyIdx + 1
                while cursor < lines.count {
                    let cleanLine = stripTrailingYAMLComment(lines[cursor]).trimmingCharacters(in: .whitespaces)
                    if let closePos = cleanLine.firstIndex(of: "]") {
                        collected += "," + String(cleanLine[..<closePos])
                        endBracketIdx = cursor
                        foundClose = true
                        break
                    } else {
                        collected += "," + cleanLine
                        cursor += 1
                    }
                }
                guard foundClose else { return }
                let existingFlowItems = splitFlowYAMLItems(collected).map { "\(targetIndent)- \($0)" }
                lines.replaceSubrange(keyIdx...endBracketIdx, with: [key] + existingFlowItems)
            }

            // 若序列顶部已有 cli-netblock 规则且当前插入的不是 cli-netblock，插在 cli-netblock 之后避免抢占其最高优先级
            var insertPos = keyIdx + 1
            let isInsertingNetblock = reindentedNewItems.contains { $0.contains(netblockCommentMarker) }
            if !isInsertingNetblock {
                while insertPos < lines.count && lines[insertPos].contains(netblockCommentMarker) {
                    insertPos += 1
                }
            }
            lines.insert(contentsOf: reindentedNewItems, at: insertPos)
        } else {
            if let last = lines.last, !last.isEmpty {
                lines.append("")
            }
            lines.append(key)
            lines.append(contentsOf: newItems)
        }
    }

    private nonisolated static func stripTrailingYAMLComment(_ value: String) -> String {
        var inSingle = false
        var inDouble = false
        var prevWasSpace = true
        for (idx, ch) in value.enumerated() {
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "#" && !inSingle && !inDouble && prevWasSpace {
                let cutIndex = value.index(value.startIndex, offsetBy: idx)
                return String(value[..<cutIndex])
            }
            prevWasSpace = (ch == " " || ch == "\t")
        }
        return value
    }

    private nonisolated static func splitFlowYAMLItems(_ inner: String) -> [String] {
        var items: [String] = []
        var cur = ""
        var quote: Character? = nil
        var parenDepth = 0
        for ch in inner {
            if let q = quote {
                cur.append(ch)
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
                cur.append(ch)
            } else if ch == "(" || ch == "[" {
                parenDepth += 1
                cur.append(ch)
            } else if ch == ")" || ch == "]" {
                parenDepth = max(0, parenDepth - 1)
                cur.append(ch)
            } else if ch == "," && parenDepth == 0 {
                let trimmed = cleanYAMLScalar(cur)
                if !trimmed.isEmpty { items.append(trimmed) }
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        let last = cleanYAMLScalar(cur)
        if !last.isEmpty { items.append(last) }
        return items
    }

    // MARK: - Private Secure Transport Helpers

    private nonisolated static func isTrustedLocalUnixSocket(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.isEmpty else { return false }
        var st = Darwin.stat()
        let rc = path.withCString { lstat($0, &st) }
        guard rc == 0 else { return false }
        let isSock = (st.st_mode & S_IFMT) == S_IFSOCK
        let myUID = getuid()
        return isSock && (st.st_uid == myUID || st.st_uid == 0)
    }

    private nonisolated static func validateStrictLoopbackHostPort(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let normalized = trimmed.hasPrefix(":") ? "127.0.0.1\(trimmed)" : trimmed
        guard let comps = URLComponents(string: "http://\(normalized)"),
              let host = comps.host?.lowercased(),
              (host == "127.0.0.1" || host == "localhost"),
              let port = comps.port, (1...65535).contains(port) else {
            return ""
        }
        return "127.0.0.1:\(port)"
    }

    private nonisolated static func requestOverStrictLoopbackHTTP(
        url: URL,
        method: String,
        secret: String,
        body: Data?,
        timeoutMs: Int
    ) -> (statusCode: Int, body: Data)? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = Double(timeoutMs) / 1000.0
        cfg.timeoutIntervalForResource = Double(timeoutMs) / 1000.0 + 0.5
        let delegate = NoRedirectLoopbackDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = method
        if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let sem = DispatchSemaphore(value: 0)
        var outcome: (Int, Data)? = nil
        let task = session.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            guard err == nil,
                  let http = resp as? HTTPURLResponse,
                  let data, data.count <= 8_000_000 else { return }
            outcome = (http.statusCode, data)
        }
        task.resume()
        if sem.wait(timeout: .now() + .milliseconds(timeoutMs + 400)) == .timedOut {
            task.cancel()
            return nil
        }
        return outcome
    }

    private nonisolated static func requestOverUnixSocket(
        socketPath: String,
        method: String,
        path: String,
        secret: String,
        body: Data?,
        timeoutMs: Int
    ) -> (statusCode: Int, body: Data)? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        // 防止远端关闭 Unix Socket 时向 NetMeter 发送 SIGPIPE 导致应用崩溃（Codex P0）
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = startNs &+ UInt64(max(300, timeoutMs)) * 1_000_000

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8Path = Array(socketPath.utf8)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8Path.count < maxSunPath else { return nil }

        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<utf8Path.count {
                buf[i] = utf8Path[i]
            }
            buf[utf8Path.count] = 0
        }

        let connRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connRC != 0 {
            guard errno == EINPROGRESS else { return nil }
            var wfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let waitMs = remainingMs(until: deadlineNs)
            guard waitMs > 0, Darwin.poll(&wfd, 1, waitMs) > 0, (wfd.revents & Int16(POLLOUT)) != 0 else {
                return nil
            }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
                return nil
            }
        }

        var headerLines = [
            "\(method) \(path) HTTP/1.1",
            "Host: localhost",
            "Connection: close",
        ]
        if !secret.isEmpty {
            headerLines.append("Authorization: Bearer \(secret)")
        }
        if let body {
            headerLines.append("Content-Type: application/json")
            headerLines.append("Content-Length: \(body.count)")
        }
        let headerStr = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var reqData = Data(headerStr.utf8)
        if let body { reqData.append(body) }

        let sentOk = reqData.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            var totalSent = 0
            while totalSent < reqData.count {
                let waitMs = remainingMs(until: deadlineNs)
                guard waitMs > 0 else { return false }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard Darwin.poll(&pfd, 1, waitMs) > 0 else { return false }
                let n = Darwin.send(fd, base.advanced(by: totalSent), reqData.count - totalSent, 0)
                if n > 0 {
                    totalSent += n
                } else if n < 0 && (errno == EAGAIN || errno == EINTR) {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard sentOk else { return nil }

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        let maxResponseBytes = 8_000_000
        while respData.count < maxResponseBytes {
            let waitMs = remainingMs(until: deadlineNs)
            guard waitMs > 0 else { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, waitMs)
            if ready == 0 { return nil }
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                respData.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR || errno == EAGAIN {
                continue
            } else {
                return nil
            }
        }
        if respData.count >= maxResponseBytes {
            return nil
        }
        return parseStrictHTTPResponse(respData)
    }

    private nonisolated static func remainingMs(until deadlineNs: UInt64) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadlineNs else { return 0 }
        return max(1, Int32((deadlineNs - now) / 1_000_000))
    }

    nonisolated static func parseStrictHTTPResponse(_ raw: Data) -> (statusCode: Int, body: Data)? {
        guard !raw.isEmpty else { return nil }
        let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let sepRange = raw.range(of: crlfcrlf) else { return nil }

        let headerData = raw.subdata(in: 0..<sepRange.lowerBound)
        let rawBody = raw.subdata(in: sepRange.upperBound..<raw.count)
        let headerText = String(decoding: headerData, as: UTF8.self)
        let headerLines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = headerLines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]), (100...599).contains(code) else { return nil }

        var contentLength: Int? = nil
        var isChunked = false
        for line in headerLines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let len = Int(val), len >= 0, len <= 512_000 else { return nil }
                contentLength = len
            } else if lower.hasPrefix("transfer-encoding:") && lower.contains("chunked") {
                isChunked = true
            }
        }

        if isChunked {
            guard let decoded = decodeStrictChunkedBody(rawBody) else { return nil }
            return (code, decoded)
        }
        if let expectedLen = contentLength {
            guard rawBody.count >= expectedLen else { return nil }
            return (code, rawBody.prefix(expectedLen))
        }
        return (code, rawBody)
    }

    private nonisolated static func decodeStrictChunkedBody(_ data: Data) -> Data? {
        var out = Data()
        var idx = 0
        let bytes = [UInt8](data)
        while idx < bytes.count {
            var lineEnd = idx
            while lineEnd + 1 < bytes.count && !(bytes[lineEnd] == 0x0D && bytes[lineEnd + 1] == 0x0A) {
                lineEnd += 1
            }
            guard lineEnd + 1 < bytes.count else { return nil }
            let hexStr = String(decoding: bytes[idx..<lineEnd], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexStr.isEmpty,
                  !hexStr.hasPrefix("-"),
                  let chunkSize = Int(hexStr, radix: 16),
                  chunkSize >= 0,
                  chunkSize <= 512_000 else {
                return nil
            }
            let chunkStart = lineEnd + 2
            if chunkSize == 0 {
                return out
            }
            guard chunkStart + chunkSize + 2 <= bytes.count,
                  bytes[chunkStart + chunkSize] == 0x0D,
                  bytes[chunkStart + chunkSize + 1] == 0x0A,
                  out.count + chunkSize <= 512_000 else {
                return nil
            }
            out.append(contentsOf: bytes[chunkStart..<(chunkStart + chunkSize)])
            idx = chunkStart + chunkSize + 2
        }
        return nil
    }

    private nonisolated static func splitCommandTokens(_ command: String) -> [String] {
        var tokens: [String] = []
        var cur = ""
        var quote: Character? = nil
        for ch in command {
            if let q = quote {
                if ch == q { quote = nil } else { cur.append(ch) }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == " " || ch == "\t" {
                if !cur.isEmpty { tokens.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { tokens.append(cur) }
        return tokens
    }

    /// 安全提取 YAML 标量（仅剥离引号外的行尾注释，绝不截断引号内包含 `#` 的合法值）
    nonisolated static func cleanYAMLScalar(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var cur = ""
        var quote: Character? = nil
        for ch in trimmed {
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    cur.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "#" {
                break
            } else {
                cur.append(ch)
            }
        }
        return cur.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class NoRedirectLoopbackDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - Passive Read-Only CLI, Host Consistency, & Proxy Rule Auditor

enum AICLIEnvironmentAuditor {
    static let multiTimezoneCountries: Set<String> = [
        "US", "CA", "RU", "AU", "BR", "MX", "ID", "KZ", "MN", "CD"
    ]

    static let auditedEnvKeys: [(key: String, isSecret: Bool, isURL: Bool, riskyNote: String)] = [
        ("ANTHROPIC_BASE_URL", false, true, "重定向请求地址（若指向第三方中转站，出口与官方直连不同）"),
        ("ANTHROPIC_API_KEY", true, false, "显式覆盖 API Key（优先于本地 OAuth 登录状态）"),
        ("ANTHROPIC_AUTH_TOKEN", true, false, "显式覆盖鉴权令牌"),
        ("CLAUDE_CODE_OAUTH_TOKEN", true, false, "覆盖 Claude Code OAuth 令牌"),
        ("CLAUDE_CODE_USE_BEDROCK", false, false, "使用 AWS Bedrock 路由"),
        ("CLAUDE_CODE_USE_VERTEX", false, false, "使用 Google Vertex AI 路由"),
        ("HTTPS_PROXY", false, true, "显式 HTTPS 代理地址"),
        ("HTTP_PROXY", false, true, "显式 HTTP 代理地址"),
        ("ALL_PROXY", false, true, "全局代理地址"),
        ("NO_PROXY", false, false, "代理绕过列表（注意勿包含 anthropic.com / claude.ai / openai.com）"),
        ("DISABLE_TELEMETRY", false, false, "遥测开关配置"),
    ]

    static var backupDirectoryURL: URL {
        Database.supportDir.appendingPathComponent("clash_backups", isDirectory: true)
    }

    /// 严格脱敏敏感键值与一切 URL 凭据/查询串（解析失败时回退安全掩码，确保零明文进入 UI 或日志）
    nonisolated static func maskSensitiveEnvValue(key: String, value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "（空）" }
        let upper = key.uppercased()
        let isSecretKey = upper.contains("KEY")
            || upper.contains("TOKEN")
            || upper.contains("SECRET")
            || upper.contains("PASSWORD")
            || upper.contains("CREDENTIAL")

        if isSecretKey {
            return "•••••••• (长度=\(trimmed.count))"
        }

        let isURLKey = upper.contains("URL") || upper.contains("PROXY") || trimmed.contains("://")
        if isURLKey {
            if let comps = URLComponents(string: trimmed),
               let scheme = comps.scheme,
               let host = comps.host, !host.isEmpty {
                let authPart = (comps.user != nil || comps.password != nil) ? "***@" : ""
                let portPart = comps.port.map { ":\($0)" } ?? ""
                // 剥离 query / fragment 防止 ?token=... 或路径密钥外泄
                return "\(scheme.lowercased())://\(authPart)\(host)\(portPart)"
            }
            if trimmed.contains("@") || trimmed.contains("?") {
                return "已脱敏地址 (长度=\(trimmed.count))"
            }
        }
        return trimmed
    }

    /// 时区偏移一致性对比（未测得出口或美/加/澳等多时区国无城市时区时，诚实标为待核对，绝不给满分或假绿）
    nonisolated static func evaluateTimezoneConsistency(
        localTZIdentifier: String,
        exitTZIdentifier: String,
        exitCountryCode: String,
        now: Date = Date()
    ) -> (badge: String, detail: String, level: InsightLevel) {
        let localTZ = TimeZone(identifier: localTZIdentifier) ?? .current
        let localOffsetHrs = Double(localTZ.secondsFromGMT(for: now)) / 3600.0
        let localOffsetStr = formatUTCOffset(localOffsetHrs)
        let cc = exitCountryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        if !exitTZIdentifier.isEmpty, let exitTZ = TimeZone(identifier: exitTZIdentifier) {
            let exitOffsetHrs = Double(exitTZ.secondsFromGMT(for: now)) / 3600.0
            let exitOffsetStr = formatUTCOffset(exitOffsetHrs)
            let diff = abs(localOffsetHrs - exitOffsetHrs)

            if localTZ.identifier == exitTZ.identifier || diff < 0.1 {
                return (
                    "时区一致",
                    "本机 \(localTZ.identifier) (UTC\(localOffsetStr)) 与出口 \(exitTZ.identifier) (UTC\(exitOffsetStr)) 时差一致",
                    .normal
                )
            } else if diff <= 1.5 {
                return (
                    String(format: "邻近时差 %.0fh", diff),
                    "本机 \(localTZ.identifier) (UTC\(localOffsetStr)) · 出口 \(exitTZ.identifier) (UTC\(exitOffsetStr))，属亚太邻近时差",
                    .normal
                )
            } else {
                return (
                    String(format: "跨洲时差 %.0fh", diff),
                    "本机 \(localTZ.identifier) (UTC\(localOffsetStr)) 与出口 \(exitTZ.identifier) (UTC\(exitOffsetStr)) 相差约 \(Int(diff.rounded())) 小时（网页端脚本可读取该偏移）",
                    .notice
                )
            }
        }

        if multiTimezoneCountries.contains(cc) {
            return (
                "多时区国家 (\(cc)) 待核对",
                "\(cc) 横跨多个时区（含夏令时差异），未拿到出口城市时区前不做盲判；可在「IP 体检」页查看详细落点",
                .notice
            )
        }

        if ["JP", "KR"].contains(cc) {
            let diff = abs(localOffsetHrs - 9.0)
            return (
                diff <= 1.5 ? "邻近时区" : "跨时区",
                "本机 \(localTZ.identifier) (UTC\(localOffsetStr)) · 出口地区 \(cc) (UTC+9)",
                diff <= 1.5 ? .normal : .notice
            )
        }
        if ["SG", "TW", "MY"].contains(cc) {
            let diff = abs(localOffsetHrs - 8.0)
            return (
                diff <= 1.0 ? "同 UTC+8 时区" : "跨时区",
                "本机 \(localTZ.identifier) (UTC\(localOffsetStr)) · 出口地区 \(cc) (UTC+8)",
                diff <= 1.0 ? .normal : .notice
            )
        }

        return (
            "尚未获取出口时区",
            "本机 \(localTZ.identifier) (UTC\(localOffsetStr)) · 完成出口检测后可对比节点时区",
            .notice
        )
    }

    /// 100% 被动只读扫描 Claude CLI 安装痕迹与脱敏配置（零二进制执行、零钥匙串读取）
    nonisolated static func auditClaudeCLISync(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ClaudeCLIDeepAuditReport {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        let candidateBins = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "\(home)/.bun/bin/claude",
        ]

        var foundBins: [String] = []
        for path in candidateBins where fm.isExecutableFile(atPath: path) {
            foundBins.append(path)
        }
        if let pathEnv = processEnvironment["PATH"] {
            for dir in pathEnv.split(separator: ":").map(String.init) {
                let p = "\(dir)/claude"
                if fm.isExecutableFile(atPath: p), !foundBins.contains(p) {
                    foundBins.append(p)
                }
            }
        }

        let primaryBin = foundBins.first ?? ""
        let resolved = primaryBin.isEmpty ? "" : URL(fileURLWithPath: primaryBin).resolvingSymlinksInPath().path

        var installChannelsFound: [String] = []
        if fm.fileExists(atPath: "\(home)/.local/share/claude") || fm.fileExists(atPath: "\(home)/.claude/local") {
            installChannelsFound.append("Native (~/.local)")
        }
        if fm.fileExists(atPath: "/opt/homebrew/Caskroom/claude-code")
            || fm.fileExists(atPath: "/opt/homebrew/Cellar/claude-code")
            || fm.fileExists(atPath: "/usr/local/Cellar/claude-code") {
            installChannelsFound.append("Homebrew")
        }
        if fm.fileExists(atPath: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code")
            || fm.fileExists(atPath: "/usr/local/lib/node_modules/@anthropic-ai/claude-code")
            || fm.fileExists(atPath: "\(home)/.npm-global/lib/node_modules/@anthropic-ai/claude-code")
            || fm.fileExists(atPath: "\(home)/.bun/install/global/node_modules/@anthropic-ai/claude-code") {
            installChannelsFound.append("npm / Bun 全局包")
        }

        let activeChannel: String = {
            guard !resolved.isEmpty else { return "未检测到" }
            let lower = resolved.lowercased()
            if lower.contains("/.local/") || lower.contains("/.claude/local") {
                return "官方 Native 安装"
            } else if lower.contains("homebrew") || lower.contains("caskroom") || lower.contains("cellar") {
                return "Homebrew 安装"
            } else if lower.contains("node_modules") || lower.contains(".npm") || lower.contains(".bun") {
                return "npm / Bun 安装"
            }
            return "PATH 可执行文件"
        }()

        // 被动读取版本号（仅解析静态 package.json 或路径中的语义化版本，绝不主动执行 PATH 中的未知二进制！）
        let passiveVer = readPassiveVersionWithoutExec(resolvedPath: resolved, home: home)

        var hasOAuth = false
        var accountHint = "无本地 oauthAccount 字段"
        let claudeJSONPath = "\(home)/.claude.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: claudeJSONPath)),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let oauth = json["oauthAccount"] as? [String: Any] {
            hasOAuth = true
            if let email = oauth["emailAddress"] as? String, !email.isEmpty {
                accountHint = "存在本地记录 (\(maskEmail(email)))"
            } else {
                accountHint = "存在本地 oauthAccount 记录"
            }
        }

        var settingsEnv: [String: String] = [:]
        let settingsPath = "\(home)/.claude/settings.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let envDict = root["env"] as? [String: Any] {
            for (k, v) in envDict {
                settingsEnv[k] = "\(v)"
            }
        }

        var overrides: [MaskedEnvOverrideItem] = []
        for spec in auditedEnvKeys {
            if let val = settingsEnv[spec.key] ?? settingsEnv[spec.key.lowercased()], !val.isEmpty {
                let isRisky = spec.key == "ANTHROPIC_BASE_URL"
                    || (spec.key == "NO_PROXY" && (val.lowercased().contains("anthropic") || val.lowercased().contains("claude") || val == "*"))
                overrides.append(MaskedEnvOverrideItem(
                    key: spec.key,
                    maskedValue: maskSensitiveEnvValue(key: spec.key, value: val),
                    source: "~/.claude/settings.json",
                    isRiskyOverride: isRisky,
                    note: spec.riskyNote
                ))
            } else if let procVal = processEnvironment[spec.key] ?? processEnvironment[spec.key.lowercased()], !procVal.isEmpty {
                let isRisky = spec.key == "ANTHROPIC_BASE_URL"
                overrides.append(MaskedEnvOverrideItem(
                    key: spec.key,
                    maskedValue: maskSensitiveEnvValue(key: spec.key, value: procVal),
                    source: "NetMeter 继承环境",
                    isRiskyOverride: isRisky,
                    note: spec.riskyNote
                ))
            }
        }

        let conflict = installChannelsFound.count > 1 || Set(foundBins.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }).count > 1
        let hasRiskyEnv = overrides.contains(where: \.isRiskyOverride)
        let lvl: InsightLevel = (hasRiskyEnv || conflict) ? .notice : .normal

        return ClaudeCLIDeepAuditReport(
            isInstalled: !primaryBin.isEmpty,
            binaryPath: primaryBin,
            resolvedPath: resolved,
            installChannel: activeChannel,
            passiveVersionHint: passiveVer,
            installLocationsFound: installChannelsFound,
            hasMultiInstallConflict: conflict,
            hasLocalOAuthRecord: hasOAuth,
            maskedAccountHint: accountHint,
            envOverrides: overrides,
            level: lvl
        )
    }

    /// 本机时区、默认浏览器语言信号与物理网卡 IPv6 线索只读核查
    nonisolated static func auditHostConsistencySync(
        exitTimezoneID: String,
        exitCountryCode: String,
        primaryPhysicalBSD: String
    ) -> HostEnvironmentConsistencyReport {
        var localTZID = TimeZone.autoupdatingCurrent.identifier
        if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: "/etc/localtime"),
           let range = dest.range(of: "zoneinfo/") {
            let parsed = String(dest[range.upperBound...])
            if !parsed.isEmpty { localTZID = parsed }
        }

        let now = Date()
        let localTZ = TimeZone(identifier: localTZID) ?? .autoupdatingCurrent
        let localOffset = formatUTCOffset(Double(localTZ.secondsFromGMT(for: now)) / 3600.0)
        let exitOffset: String = {
            guard !exitTimezoneID.isEmpty, let tz = TimeZone(identifier: exitTimezoneID) else { return "" }
            return formatUTCOffset(Double(tz.secondsFromGMT(for: now)) / 3600.0)
        }()

        let tzEval = evaluateTimezoneConsistency(
            localTZIdentifier: localTZID,
            exitTZIdentifier: exitTimezoneID,
            exitCountryCode: exitCountryCode,
            now: now
        )

        let browserInfo = inspectDefaultBrowserLanguageSync()
        let lowerLang = browserInfo.acceptLanguage.lowercased()
        let langBadge: String = {
            if !browserInfo.fromBrowserProfile {
                return "系统语言 \(browserInfo.acceptLanguage)"
            }
            if lowerLang.hasPrefix("zh") {
                return "首选中文 (\(browserInfo.acceptLanguage))"
            }
            if lowerLang.hasPrefix("en") {
                return "首选英文 (\(browserInfo.acceptLanguage))"
            }
            return "首选 \(browserInfo.acceptLanguage)"
        }()
        let langDetail = browserInfo.fromBrowserProfile
            ? "读取自 \(browserInfo.sourceLabel) 的语言配置：\(browserInfo.acceptLanguage)（仅作网页登录头参考，多 Profile 下以实际打开窗口为准）"
            : "未能读取 \(browserInfo.browserName) 独立 Profile 语言配置，当前展示系统首选语言：\(browserInfo.acceptLanguage)"

        let v6State = inspectIPv6BypassState(primaryPhysicalBSD: primaryPhysicalBSD)

        return HostEnvironmentConsistencyReport(
            localTimezoneID: localTZID,
            localUTCOffsetText: "UTC\(localOffset)",
            exitTimezoneID: exitTimezoneID,
            exitUTCOffsetText: exitOffset.isEmpty ? "" : "UTC\(exitOffset)",
            timezoneBadge: tzEval.badge,
            timezoneDetail: tzEval.detail,
            timezoneLevel: tzEval.level,
            defaultBrowserName: browserInfo.browserName,
            browserAcceptLanguage: browserInfo.acceptLanguage,
            browserLanguageSource: browserInfo.sourceLabel,
            browserLanguageBadge: langBadge,
            browserLanguageDetail: langDetail,
            browserLanguageLevel: .normal,
            physicalInterfaceName: primaryPhysicalBSD,
            hasGlobalIPv6OnPhysical: v6State.hasPhysicalGlobalV6,
            hasProxyIPv6Tunnel: v6State.hasProxyTunV6,
            ipv6BypassBadge: v6State.badge,
            ipv6BypassDetail: v6State.detail,
            ipv6BypassLevel: v6State.level
        )
    }

    /// 只读检查本地 Clash / Mihomo 规则顺序与策略组嵌套（优先读取运行态 API 按规则顺序评估；API 不可达时诚实标为静态线索/未知）
    nonisolated static func inspectClashRuntimeReadOnlySync(hasLiveTUN: Bool) -> ClashSixPillarReport {
        let legacy = detectLegacyBackupsSync()
        guard let desc = MihomoControllerClient.discoverRuntime() else {
            var empty = ClashSixPillarReport()
            empty.legacyBackup = legacy
            return empty
        }

        let runtimeText = (try? String(contentsOfFile: desc.runtimeConfigPath, encoding: .utf8)) ?? ""
        let vergeText = (try? String(contentsOfFile: desc.vergeConfigPath, encoding: .utf8)) ?? ""

        // 尝试读取运行态 /rules 与 /proxies
        let rulesResp = MihomoControllerClient.requestController(descriptor: desc, method: "GET", path: "/rules", timeoutMs: 1200)
        let proxiesResp = MihomoControllerClient.requestController(descriptor: desc, method: "GET", path: "/proxies", timeoutMs: 1200)

        let liveRules: [[String: Any]]? = {
            guard let r = rulesResp, r.statusCode == 200,
                  let json = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] else { return nil }
            return json["rules"] as? [[String: Any]]
        }()
        let liveProxies: [String: Any]? = {
            guard let p = proxiesResp, p.statusCode == 200,
                  let json = (try? JSONSerialization.jsonObject(with: p.body)) as? [String: Any] else { return nil }
            return json["proxies"] as? [String: Any]
        }()

        let evidence: ProxyRuleEvidenceSource = (liveRules != nil && liveProxies != nil) ? .liveControllerVerified : .staticFileOnly

        // 1. TUN 接管线索
        let configTUN = vergeText.contains("enable_tun_mode: true")
        let p1 = ClashStandardPillarItem(
            id: "tun",
            title: "TUN 虚拟网卡",
            statusLabel: hasLiveTUN ? "运行中" : (configTUN ? "配置已开·网卡未见" : "未开启"),
            level: hasLiveTUN ? .normal : .notice,
            detail: hasLiveTUN
                ? "检测到代理虚拟网卡在线（注：macOS 下仍建议配合分流无 DIRECT 规则使用）"
                : "当前未观察到代理虚拟网卡，未显式配置代理变量的命令行子进程将走系统默认路由"
        )

        guard let liveRules, let liveProxies else {
            // 未连上内核 API：绝不用子串匹配冒充通过，诚实展示未知状态
            let pUnknown = ClashStandardPillarItem(
                id: "live_api",
                title: "运行态规则顺序与策略组",
                statusLabel: "未连接内核接口",
                level: .notice,
                detail: "仅发现本地配置目录 (\(desc.processName))，未能连接运行态控制接口核实规则优先级与策略组是否含 DIRECT。"
            )
            return ClashSixPillarReport(
                evidenceSource: evidence,
                isClashDetected: true,
                clientSummary: "\(desc.processName) · 未连接运行态接口",
                detectedAIGroupName: "AI-Fixed",
                level: .notice,
                pillars: [p1, pUnknown],
                legacyBackup: legacy
            )
        }

        // 2. 按真实规则顺序检查核心域名与附属域名命中的首条规则及目标组
        var matchedGroupByDomain: [String: String] = [:]
        for dom in MihomoControllerClient.requiredClaudeTelemetryDomains {
            if let hit = firstMatchingRuleProxy(forDomain: dom, inOrderedRules: liveRules) {
                matchedGroupByDomain[dom] = hit
            }
        }

        let primaryGroup = matchedGroupByDomain["claude.ai"] ?? matchedGroupByDomain["anthropic.com"] ?? "AI-Fixed"

        // 递归检查策略组是否包含 DIRECT（若组不存在则标未知）
        let directCheck = groupCanReachDirect(groupName: primaryGroup, proxiesMap: liveProxies, visited: [])
        let p2: ClashStandardPillarItem = {
            switch directCheck {
            case .cleanNoDirect:
                return ClashStandardPillarItem(
                    id: "fail_closed",
                    title: "AI 策略组无直连回退",
                    statusLabel: "不含 DIRECT",
                    level: .normal,
                    detail: "运行态策略组「\(primaryGroup)」及其嵌套子组未包含 DIRECT 出站"
                )
            case .containsDirect:
                return ClashStandardPillarItem(
                    id: "fail_closed",
                    title: "AI 策略组无直连回退",
                    statusLabel: "含 DIRECT 提示",
                    level: .notice,
                    detail: "策略组「\(primaryGroup)」或子组内包含 DIRECT 选项（正常使用不会自动回退，注意避免误切即可）"
                )
            case .unknown:
                return ClashStandardPillarItem(
                    id: "fail_closed",
                    title: "AI 策略组无直连回退",
                    statusLabel: "未能确认",
                    level: .notice,
                    detail: "未能在运行态代理表中解析策略组「\(primaryGroup)」的完整成员列表"
                )
            }
        }()

        // 3. 15 项域名是否全部在 MATCH/DIRECT 之前命中非 DIRECT 代理组
        let safelyRoutedDomains = MihomoControllerClient.requiredClaudeTelemetryDomains.filter { dom in
            guard let g = matchedGroupByDomain[dom] else { return false }
            let upper = g.uppercased()
            return upper != "DIRECT" && upper != "REJECT"
        }
        let domAllSafe = safelyRoutedDomains.count == MihomoControllerClient.requiredClaudeTelemetryDomains.count
        let p3 = ClashStandardPillarItem(
            id: "domains15",
            title: "主站与附属域名分流",
            statusLabel: "\(safelyRoutedDomains.count)/\(MihomoControllerClient.requiredClaudeTelemetryDomains.count) 走代理",
            level: domAllSafe ? .normal : .notice,
            detail: domAllSafe
                ? "15 项核心及验证/统计域名按优先级均命中代理策略组"
                : "有 \(MihomoControllerClient.requiredClaudeTelemetryDomains.count - safelyRoutedDomains.count) 项附属统计或验证域名未命中专用代理规则（可能落入兜底规则）"
        )

        // 4. STUN 端口是否在 MATCH 之前被 REJECT
        let stunPorts = ["3478", "5349", "19302"]
        let rejectedStun = stunPorts.filter { isPortRejectedInOrderedRules(port: $0, orderedRules: liveRules) }
        let stunAllRejected = rejectedStun.count == stunPorts.count
        let p4 = ClashStandardPillarItem(
            id: "stun_ports",
            title: "STUN 端口拦截规则",
            statusLabel: "\(rejectedStun.count)/3 已拦截",
            level: stunAllRejected ? .normal : .notice,
            detail: stunAllRejected
                ? "运行态规则已按序拦截 3478 / 5349 / 19302 穿透端口"
                : "运行态规则仅拦截 \(rejectedStun.count)/3 个常见 STUN 端口，可在下方复制规则片段补充"
        )

        // 5. Fake-IP DNS 模式检查（去除注释行后匹配 enhanced-mode: fake-ip，避免注释误判）
        let isFakeIP = runtimeText
            .split(whereSeparator: \.isNewline)
            .contains { rawLine in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("#") else { return false }
                let withoutComment = trimmed.split(separator: "#", maxSplits: 1).first.map(String.init) ?? trimmed
                let lower = withoutComment.lowercased()
                return lower.contains("enhanced-mode") && lower.contains("fake-ip")
            }
        let p5 = ClashStandardPillarItem(
            id: "fake_ip",
            title: "DNS 解析模式",
            statusLabel: isFakeIP ? "Fake-IP" : "非 Fake-IP / 未知",
            level: isFakeIP ? .normal : .notice,
            detail: isFakeIP ? "配置文件声明使用 Fake-IP 虚拟地址映射" : "未在配置文件检测到 fake-ip 声明"
        )

        let pillars = [p1, p2, p3, p4, p5]
        let hasAnomaly = pillars.contains { $0.level == .anomaly }
        let allNormal = pillars.allSatisfy { $0.level == .normal }

        let mergeText = (try? String(contentsOfFile: desc.mergeConfigPath, encoding: .utf8)) ?? ""
        let hasOwnMarker = runtimeText.contains(MihomoControllerClient.netblockCommentMarker)
            || mergeText.contains(MihomoControllerClient.netblockCommentMarker)
        let hasRepairRulesMarker = runtimeText.contains(MihomoControllerClient.repairRuleMarkerBegin)
            || mergeText.contains(MihomoControllerClient.repairRuleMarkerBegin)
        let liveHasReject = liveRules.contains { r in
            let typ = ((r["type"] as? String) ?? "").uppercased()
            let payload = ((r["payload"] as? String) ?? "").lowercased()
            let proxy = ((r["proxy"] as? String) ?? "").uppercased()
            return typ.contains("PROCESS") && payload == "claude" && proxy.hasPrefix("REJECT")
        }
        let nbStatus = ClashCLINetblockStatus(
            isSupportedClientFound: true,
            isNetblocked: hasOwnMarker && liveHasReject,
            isBusy: false,
            clientName: desc.processName,
            statusNote: (hasOwnMarker && liveHasReject)
                ? "当前已在 Mihomo 内核层暂停终端 claude 联网；浏览器与其他应用正常上网，换好节点后点击即可恢复。"
                : "准备换节点前可临时开启，在代理内核层拦截终端 claude 新请求，不影响其他软件。"
        )

        return ClashSixPillarReport(
            evidenceSource: evidence,
            isClashDetected: true,
            clientSummary: "\(desc.processName) · 已连接运行态核对",
            detectedAIGroupName: primaryGroup,
            needsDomainOrStunRuleRepair: !domAllSafe || !stunAllRejected,
            hasDirectFallbackInAIGroup: directCheck == .containsDirect,
            hasAppliedRepairRulesMarker: hasRepairRulesMarker,
            level: hasAnomaly ? .anomaly : (allNormal ? .normal : .notice),
            pillars: pillars,
            netblock: nbStatus,
            legacyBackup: legacy
        )
    }

    /// 事务化切换 Mihomo 内核 CLI 临时断流保护（预校验双文件 UTF-8 + 保留原文件权限 + 热重载 + 读回 /rules 实证校验，任一步失败全量回滚）
    nonisolated static func setCLINetblockSync(enable: Bool) -> (ok: Bool, message: String) {
        guard let desc = MihomoControllerClient.discoverRuntime(),
              (!desc.unixSocketPath.isEmpty || !desc.loopbackHostPort.isEmpty) else {
            return (false, "未能连接本机运行中的 Mihomo 控制接口。")
        }

        let fm = FileManager.default
        let runtimeURL = URL(fileURLWithPath: desc.runtimeConfigPath)
        let mergeURL = URL(fileURLWithPath: desc.mergeConfigPath)
        guard fm.fileExists(atPath: runtimeURL.path),
              let origRuntimeData = try? Data(contentsOf: runtimeURL),
              let origRuntimeStr = String(data: origRuntimeData, encoding: .utf8) else {
            return (false, "无法读取 Mihomo 运行态配置文件。")
        }

        let runtimeAttrs = try? fm.attributesOfItem(atPath: runtimeURL.path)
        let hasMerge = fm.fileExists(atPath: mergeURL.path)
        var origMergeData: Data? = nil
        var origMergeStr: String? = nil
        let mergeAttrs = hasMerge ? (try? fm.attributesOfItem(atPath: mergeURL.path)) : nil

        if hasMerge {
            guard let mData = try? Data(contentsOf: mergeURL),
                  let mStr = String(data: mData, encoding: .utf8) else {
                return (false, "无法解码 Merge.yaml 配置文件，已中止操作。")
            }
            origMergeData = mData
            origMergeStr = mStr
        }

        // 先在内存完成全部转换，再原子落盘，失败可完整双边回滚
        let newRuntimeData = Data(MihomoControllerClient.transformYAMLForCLINetblock(yaml: origRuntimeStr, enable: enable, isMergeProfile: false).utf8)
        let newMergeData = origMergeStr.map { Data(MihomoControllerClient.transformYAMLForCLINetblock(yaml: $0, enable: enable, isMergeProfile: true).utf8) }

        let rollbackBoth = {
            try? origRuntimeData.write(to: runtimeURL, options: .atomic)
            if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
            }
            if let origMergeData {
                try? origMergeData.write(to: mergeURL, options: .atomic)
                if let posix = mergeAttrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: mergeURL.path)
                }
            }
        }

        do {
            if let newMergeData {
                try newMergeData.write(to: mergeURL, options: .atomic)
                if let posix = mergeAttrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: mergeURL.path)
                }
            }
            try newRuntimeData.write(to: runtimeURL, options: .atomic)
            if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
            }

            let reloadBody = try JSONSerialization.data(withJSONObject: ["path": runtimeURL.path])
            guard let reloadResp = MihomoControllerClient.requestController(
                descriptor: desc,
                method: "PUT",
                path: "/configs?force=true",
                jsonBody: reloadBody,
                timeoutMs: 2000
            ), (200...299).contains(reloadResp.statusCode) else {
                rollbackBoth()
                return (false, "Mihomo 控制接口未能完成热重载，已自动回滚原配置文件。")
            }

            // 读回 /rules 实证确认规则在内存已生效
            if let rulesResp = MihomoControllerClient.requestController(descriptor: desc, method: "GET", path: "/rules", timeoutMs: 1200),
               rulesResp.statusCode == 200,
               let json = (try? JSONSerialization.jsonObject(with: rulesResp.body)) as? [String: Any],
               let rulesArr = json["rules"] as? [[String: Any]] {
                let liveBlocked = rulesArr.contains { r in
                    let typ = ((r["type"] as? String) ?? "").uppercased()
                    let payload = ((r["payload"] as? String) ?? "").lowercased()
                    let proxy = ((r["proxy"] as? String) ?? "").uppercased()
                    return typ.contains("PROCESS") && payload == "claude" && proxy.hasPrefix("REJECT")
                }
                if liveBlocked != enable {
                    rollbackBoth()
                    _ = MihomoControllerClient.requestController(descriptor: desc, method: "PUT", path: "/configs?force=true", jsonBody: reloadBody, timeoutMs: 1500)
                    return (false, "运行态规则校验未达到预期状态，已安全回滚。")
                }
            }

            // 开启阻断时顺带关闭已建立的 claude 存量连接
            var closed = 0
            if enable,
               let connResp = MihomoControllerClient.requestController(descriptor: desc, method: "GET", path: "/connections", timeoutMs: 1200),
               connResp.statusCode == 200,
               let cJSON = (try? JSONSerialization.jsonObject(with: connResp.body)) as? [String: Any],
               let conns = cJSON["connections"] as? [[String: Any]] {
                for c in conns {
                    guard let cid = c["id"] as? String, !cid.isEmpty,
                          let meta = c["metadata"] as? [String: Any] else { continue }
                    let p = ((meta["process"] as? String) ?? "").lowercased()
                    let pp = (((meta["processPath"] as? String) ?? "") as NSString).lastPathComponent.lowercased()
                    if p == "claude" || p == "claude-code" || pp == "claude" || pp == "claude-code" {
                        if let d = MihomoControllerClient.requestController(descriptor: desc, method: "DELETE", path: "/connections/\(cid)", timeoutMs: 800),
                           (200...299).contains(d.statusCode) {
                            closed += 1
                        }
                    }
                }
            }

            return (
                true,
                enable
                    ? "已在代理内核层启用终端 claude 临时断流保护" + (closed > 0 ? "（并关闭 \(closed) 条存量连接）" : "") + "；换好节点后再次点击即可恢复。"
                    : "已移除临时断流规则并经内核确认恢复终端 claude 正常联网。"
            )
        } catch {
            rollbackBoth()
            return (false, "操作异常，已回滚原文件：\(error.localizedDescription)")
        }
    }

    /// 建立无 DIRECT 独立防漏策略组（或复用已有无 DIRECT 的 AI 组），写入顶层 AI 域名与 STUN UDP 拦截规则并经 Mihomo API 实证校验
    nonisolated static func applyClashAntiBanMergeRepairSync() -> (ok: Bool, message: String) {
        guard let desc = MihomoControllerClient.discoverRuntime(),
              (!desc.unixSocketPath.isEmpty || !desc.loopbackHostPort.isEmpty) else {
            return (false, "未能连接本机运行中的 Mihomo 控制接口，建议使用「仅复制片段」手动粘贴。")
        }

        let report = inspectClashRuntimeReadOnlySync(hasLiveTUN: false)
        let baseGroup = report.detectedAIGroupName

        guard let proxResp = MihomoControllerClient.requestController(descriptor: desc, method: "GET", path: "/proxies", timeoutMs: 1200),
              proxResp.statusCode == 200,
              let pJSON = (try? JSONSerialization.jsonObject(with: proxResp.body)) as? [String: Any],
              let proxiesMap = pJSON["proxies"] as? [String: Any] else {
            return (false, "未能读取运行态代理组列表，为安全起见未修改文件。")
        }

        // 顺着当前策略组的 now 指针找到用户正在使用的真实叶子节点（例如美国节点），以便新策略组无缝继承同一节点
        let activeLeafNode: String = {
            var cur = baseGroup
            for _ in 0..<6 {
                guard let obj = proxiesMap[cur] as? [String: Any],
                      let next = obj["now"] as? String,
                      !next.isEmpty else { break }
                cur = next
            }
            let u = cur.uppercased()
            return (u == "DIRECT" || u == "REJECT" || cur == baseGroup) ? "" : cur
        }()

        // 选择无 DIRECT 策略组：1) 原组已干净则沿用；2) 若订阅已有干净的 AI 专用组则复用；3) 否则自动创建「🛡️ AI 出口保护」无 DIRECT 组
        let baseClean = (proxiesMap[baseGroup] != nil) && (groupCanReachDirect(groupName: baseGroup, proxiesMap: proxiesMap, visited: []) == .cleanNoDirect)
        let existingCleanAIGroup: String? = {
            if baseClean { return baseGroup }
            let aiKeywords = ["ai", "claude", "gpt", "openai", "anthropic"]
            for (name, val) in proxiesMap {
                guard let item = val as? [String: Any] else { continue }
                let typ = ((item["type"] as? String) ?? "").lowercased()
                guard typ == "selector" || typ == "urltest" || typ == "fallback" else { continue }
                let lower = name.lowercased()
                if aiKeywords.contains(where: { lower.contains($0) }),
                   groupCanReachDirect(groupName: name, proxiesMap: proxiesMap, visited: []) == .cleanNoDirect {
                    return name
                }
            }
            return nil
        }()

        let fm = FileManager.default
        let bakDir = backupDirectoryURL
        let mergeURL = URL(fileURLWithPath: desc.mergeConfigPath)
        let runtimeURL = URL(fileURLWithPath: desc.runtimeConfigPath)

        guard fm.fileExists(atPath: runtimeURL.path),
              let origRuntimeData = try? Data(contentsOf: runtimeURL),
              let origRuntimeStr = String(data: origRuntimeData, encoding: .utf8) else {
            return (false, "无法读取 Mihomo 运行态配置文件，已中止操作。")
        }
        let runtimeAttrs = try? fm.attributesOfItem(atPath: runtimeURL.path)

        var origMergeData: Data? = nil
        var origMergeStr = "prepend-rules: []\n"
        var mergeAttrs: [FileAttributeKey: Any]? = nil
        let mergeExistedBefore = fm.fileExists(atPath: mergeURL.path)
        if mergeExistedBefore {
            guard let mData = try? Data(contentsOf: mergeURL),
                  let mStr = String(data: mData, encoding: .utf8) else {
                return (false, "现有的 Merge.yaml 无法读取或编码异常，已中止写入以保护原文件。")
            }
            origMergeData = mData
            origMergeStr = mStr
            mergeAttrs = try? fm.attributesOfItem(atPath: mergeURL.path)
        }

        let rollbackAll: () -> Bool = {
            var ok = true
            do {
                try origRuntimeData.write(to: runtimeURL, options: .atomic)
                if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
                }
            } catch {
                ok = false
            }
            if let origMergeData {
                do {
                    try origMergeData.write(to: mergeURL, options: .atomic)
                    if let posix = mergeAttrs?[.posixPermissions] as? NSNumber {
                        try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: mergeURL.path)
                    }
                } catch {
                    ok = false
                }
            } else if !mergeExistedBefore {
                try? fm.removeItem(at: mergeURL)
            }
            return ok
        }

        do {
            try fm.createDirectory(at: bakDir, withIntermediateDirectories: true)
            _ = Darwin.chmod(bakDir.path, mode_t(0o700))

            if let origMergeData {
                let bakURL = bakDir.appendingPathComponent("Merge.repair.bak")
                try origMergeData.write(to: bakURL, options: .atomic)
                _ = Darwin.chmod(bakURL.path, mode_t(0o600))
            } else {
                try fm.createDirectory(at: mergeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            let rBakURL = bakDir.appendingPathComponent("runtime.repair.bak")
            try origRuntimeData.write(to: rBakURL, options: .atomic)
            _ = Darwin.chmod(rBakURL.path, mode_t(0o600))

            // 尝试方案列表：仅复用已通过「无 DIRECT」检查的干净组；否则新建独立干净组，绝不悄悄回退到含 DIRECT 的原组（修复 #6）
            var attempts: [(groupName: String, createGroup: Bool)] = []
            if let cleanExisting = existingCleanAIGroup {
                attempts.append((cleanExisting, false))
            } else {
                attempts.append((MihomoControllerClient.dedicatedCleanGroupName, true))
                if proxiesMap[baseGroup] != nil,
                   Self.groupCanReachDirect(groupName: baseGroup, proxiesMap: proxiesMap, visited: []) == .cleanNoDirect {
                    attempts.append((baseGroup, false))
                }
            }

            let reloadBody = try JSONSerialization.data(withJSONObject: ["path": runtimeURL.path])

            for candidate in attempts {
                let updatedMerge = MihomoControllerClient.injectAntiBanConfigIntoYAML(
                    yaml: origMergeStr,
                    isMergeFile: true,
                    groupName: candidate.groupName,
                    createDedicatedCleanGroup: candidate.createGroup
                )
                let updatedRuntime = MihomoControllerClient.injectAntiBanConfigIntoYAML(
                    yaml: origRuntimeStr,
                    isMergeFile: false,
                    groupName: candidate.groupName,
                    createDedicatedCleanGroup: candidate.createGroup
                )

                try Data(updatedMerge.utf8).write(to: mergeURL, options: .atomic)
                if let posix = mergeAttrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: mergeURL.path)
                }
                try Data(updatedRuntime.utf8).write(to: runtimeURL, options: .atomic)
                if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
                }

                guard let reloadResp = MihomoControllerClient.requestController(
                    descriptor: desc,
                    method: "PUT",
                    path: "/configs?force=true",
                    jsonBody: reloadBody,
                    timeoutMs: 2500
                ), (200...299).contains(reloadResp.statusCode) else {
                    continue
                }

                // 读回 /proxies 确认目标策略组在运行态真实可用
                if let verifyResp = MihomoControllerClient.requestController(descriptor: desc, method: "GET", path: "/proxies", timeoutMs: 1200),
                   verifyResp.statusCode == 200,
                   let vJSON = (try? JSONSerialization.jsonObject(with: verifyResp.body)) as? [String: Any],
                   let vMap = vJSON["proxies"] as? [String: Any],
                   let grpObj = vMap[candidate.groupName] as? [String: Any] {
                    let members = (grpObj["all"] as? [String]) ?? []
                    if candidate.createGroup && members.isEmpty {
                        continue
                    }
                    // 若新建了「🛡️ AI 出口保护」且包含用户当前正在用的海外节点，自动切到该节点并核验返回值（修复 #6）
                    var nodeSwitchOK = false
                    if candidate.createGroup, !activeLeafNode.isEmpty, members.contains(activeLeafNode),
                       let encodedGroup = candidate.groupName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                       let selBody = try? JSONSerialization.data(withJSONObject: ["name": activeLeafNode]),
                       let selResp = MihomoControllerClient.requestController(
                           descriptor: desc,
                           method: "PUT",
                           path: "/proxies/\(encodedGroup)",
                           jsonBody: selBody,
                           timeoutMs: 1000
                       ), (200...299).contains(selResp.statusCode) {
                        nodeSwitchOK = true
                    }

                    if candidate.createGroup {
                        let nodeNote = nodeSwitchOK ? "（已自动对齐您当前的海外节点）" : "（请在代理客户端中为该策略组手动确认目标海外节点）"
                        return (true, "已建立不含 DIRECT 的独立策略组「\(candidate.groupName)」并置顶 AI 域名与 STUN UDP 拦截规则\(nodeNote)。")
                    } else {
                        return (true, "已将 AI 域名与 STUN UDP 穿透拦截规则置顶补充至策略组「\(candidate.groupName)」，并经 Mihomo 内核热重载确认生效。")
                    }
                }
            }

            let rbOK = rollbackAll()
            let rbReload = MihomoControllerClient.requestController(descriptor: desc, method: "PUT", path: "/configs?force=true", jsonBody: reloadBody, timeoutMs: 1800)
            let rbReloadOK = rbReload.map { (200...299).contains($0.statusCode) } ?? false
            if rbOK && rbReloadOK {
                return (false, "Mihomo 内核未能接受生成的规则配置，已自动完整回滚原文件并重载，您的原有配置未受影响。")
            }
            return (false, "Mihomo 内核未能接受生成的规则配置，且回滚阶段部分失败（文件回滚：\(rbOK ? "成功" : "失败")，热重载：\(rbReloadOK ? "成功" : "失败")），请从备份目录手动核对。")
        } catch {
            let rbOK = rollbackAll()
            return (false, "写入规则异常（文件回滚：\(rbOK ? "成功" : "失败")）：\(error.localizedDescription)")
        }
    }

    // MARK: - Legacy Backup Detection & Safe User-Confirmed Restoration

    nonisolated static func detectLegacyBackupsSync() -> LegacyNetMeterBackupState {
        let fm = FileManager.default
        let bakDir = backupDirectoryURL
        let hasClashBak = fm.fileExists(atPath: bakDir.appendingPathComponent("runtime.netblock.bak").path)
            || fm.fileExists(atPath: bakDir.appendingPathComponent("merge.netblock.bak").path)
            || fm.fileExists(atPath: bakDir.appendingPathComponent("Merge.repair.bak").path)
            || fm.fileExists(atPath: bakDir.appendingPathComponent("runtime.repair.bak").path)

        var hasMarker = false
        if let desc = MihomoControllerClient.discoverRuntime() {
            let rText = (try? String(contentsOfFile: desc.runtimeConfigPath, encoding: .utf8)) ?? ""
            let mText = (try? String(contentsOfFile: desc.mergeConfigPath, encoding: .utf8)) ?? ""
            hasMarker = rText.contains(MihomoControllerClient.netblockCommentMarker)
                || mText.contains(MihomoControllerClient.netblockCommentMarker)
                || rText.contains(MihomoControllerClient.repairRuleMarkerBegin)
                || mText.contains(MihomoControllerClient.repairRuleMarkerBegin)
                || rText.contains(MihomoControllerClient.repairGroupMarkerBegin)
                || mText.contains(MihomoControllerClient.repairGroupMarkerBegin)
        }

        let home = fm.homeDirectoryForCurrentUser.path
        let hasClaudeBak = fm.fileExists(atPath: "\(home)/.claude/settings.json.netmeter.bak")

        var parts: [String] = []
        if hasMarker { parts.append("Clash 配置中存在已应用的防漏标记规则") }
        else if hasClashBak { parts.append("存在 Clash 配置备份") }
        if hasClaudeBak { parts.append("存在 ~/.claude/settings.json 备份") }

        return LegacyNetMeterBackupState(
            hasClashNetblockMarker: hasMarker,
            hasClashBackupFiles: hasClashBak,
            hasClaudeSettingsBackup: hasClaudeBak,
            summaryText: parts.joined(separator: "；")
        )
    }

    /// 精确移除带有 NetMeter 注释标记的策略组与规则块并热重载恢复，绝不用旧完整备份覆盖用户近期修改过的配置
    nonisolated static func cleanLegacyClashMarkersSync() -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let bakDir = backupDirectoryURL
        var cleanedAny = false

        if let desc = MihomoControllerClient.discoverRuntime() {
            for path in [desc.mergeConfigPath, desc.runtimeConfigPath] where fm.fileExists(atPath: path) {
                if let text = try? String(contentsOfFile: path, encoding: .utf8) {
                    var updated = MihomoControllerClient.transformYAMLForCLINetblock(yaml: text, enable: false)
                    updated = MihomoControllerClient.stripNetMeterRepairMarkers(from: updated)
                    if updated != text {
                        do {
                            let attrs = try? fm.attributesOfItem(atPath: path)
                            try Data(updated.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                            if let posix = attrs?[.posixPermissions] as? NSNumber {
                                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: path)
                            }
                            cleanedAny = true
                        } catch {
                            return (false, "还原配置标记失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
            if cleanedAny,
               let payload = try? JSONSerialization.data(withJSONObject: ["path": desc.runtimeConfigPath]) {
                _ = MihomoControllerClient.requestController(
                    descriptor: desc,
                    method: "PUT",
                    path: "/configs?force=true",
                    jsonBody: payload,
                    timeoutMs: 1800
                )
            }
        }

        for name in ["runtime.netblock.bak", "merge.netblock.bak", "Merge.repair.bak", "runtime.repair.bak"] {
            let p = bakDir.appendingPathComponent(name)
            if fm.fileExists(atPath: p.path) {
                try? fm.removeItem(at: p)
                cleanedAny = true
            }
        }

        return (
            true,
            cleanedAny
                ? "已精确移除带有 NetMeter 标记的遗留规则并保留您的其他配置，建议在代理客户端确认当前配置已刷新。"
                : "未发现需要清理的遗留标记。"
        )
    }

    /// 生成可选的终端启动前出口自检 Shell 包装函数（用户可自行复制进 ~/.zshrc，实现手动敲 claude/codex 前先验出口，零后台修改）
    nonisolated static func generatePreLaunchShellGuardScript() -> String {
        """
        # NetMeter 可选终端启动前出口检查函数（可自行粘贴至 ~/.zshrc，随时删除即失效）
        # 作用：在终端输入 claude 或 codex 启动前，先用 2 秒检查 claude.ai/cdn-cgi/trace 是否已走非受限海外出口；若处于直连或受限区则拒绝启动进程。
        _nm_check_ai_exit() {
          local trace
          trace=$(/usr/bin/curl -q -s -4 --max-redirs 0 --max-time 2.5 "https://claude.ai/cdn-cgi/trace" 2>/dev/null)
          local loc
          loc=$(printf "%s\\n" "$trace" | /usr/bin/awk -F= '/^loc=/{print $2}' | /usr/bin/tr -d '\\r\\n ')
          if [ -z "$loc" ]; then
            echo "⚠️ [出口检查] 无法连接 claude.ai 验证当前出口，已中止启动（请先确认代理或 TUN 已开启）。" >&2
            return 1
          fi
          case "$loc" in
            CN|HK|MO|RU|BY|IR|KP)
              echo "🛑 [出口检查] 当前出口位于受限或直连区域 ($loc)，已阻止启动以防暴露真实 IP。" >&2
              return 1
              ;;
          esac
          return 0
        }
        claude() { _nm_check_ai_exit && command claude "$@"; }
        codex()  { _nm_check_ai_exit && command codex "$@"; }
        """
    }

    /// 本地轻量文件 mtime + utun 快照（仅用于失效旧观测缓存，零网络请求、零子进程）
    nonisolated static func computeLocalSentinelFingerprint() -> LocalSentinelFingerprint {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let vergeDir = "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
        let pMtime = fileMtimeNs("\(vergeDir)/profiles.yaml")
        let vMtime = fileMtimeNs("\(vergeDir)/verge.yaml")
        let rMtime = fileMtimeNs("\(vergeDir)/clash-verge.yaml")
        let cMtime = fileMtimeNs("\(home)/.claude/settings.json")

        var utunPairs: [String] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { freeifaddrs(first) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let entry = cur {
                let flags = Int32(entry.pointee.ifa_flags)
                if (flags & IFF_UP) != 0, let addr = entry.pointee.ifa_addr {
                    let name = String(cString: entry.pointee.ifa_name)
                    if name.hasPrefix("utun") {
                        let fam = Int32(addr.pointee.sa_family)
                        if fam == AF_INET || fam == AF_INET6 {
                            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                                let ip = String(cString: hostBuf)
                                if !ip.lowercased().hasPrefix("fe80:") {
                                    utunPairs.append("\(name):\(ip)")
                                }
                            }
                        }
                    }
                }
                cur = entry.pointee.ifa_next
            }
        }
        utunPairs.sort()

        return LocalSentinelFingerprint(
            profilesMtimeNs: pMtime,
            vergeMtimeNs: vMtime,
            runtimeMtimeNs: rMtime,
            claudeSettingsMtimeNs: cMtime,
            utunAddressesDigest: utunPairs.joined(separator: "|"),
            localTimezoneID: TimeZone.autoupdatingCurrent.identifier
        )
    }

    // MARK: - Private Rule Graph & Passive Helpers

    enum DirectReachability {
        case cleanNoDirect
        case containsDirect
        case unknown
    }

    nonisolated static func groupCanReachDirect(
        groupName: String,
        proxiesMap: [String: Any],
        visited: Set<String>
    ) -> DirectReachability {
        let upper = groupName.uppercased()
        if upper == "DIRECT" { return .containsDirect }
        if upper == "REJECT" || upper == "REJECT-DROP" { return .cleanNoDirect }
        // 遇到循环引用时不可静默判为安全，返回 unknown（修复 #3）
        if visited.contains(groupName) { return .unknown }

        guard let entry = proxiesMap[groupName] as? [String: Any] else {
            return .unknown
        }
        guard let members = entry["all"] as? [String] else {
            // 叶子节点（如 vless / trojan / ss 代理节点）没有 all 数组，其本身不是 DIRECT
            let nodeType = ((entry["type"] as? String) ?? "").lowercased()
            if nodeType == "direct" { return .containsDirect }
            return nodeType.isEmpty ? .unknown : .cleanNoDirect
        }
        if members.isEmpty {
            return .unknown
        }

        var nextVisited = visited
        nextVisited.insert(groupName)
        var sawUnknown = false
        for member in members {
            let sub = groupCanReachDirect(groupName: member, proxiesMap: proxiesMap, visited: nextVisited)
            if sub == .containsDirect { return .containsDirect }
            if sub == .unknown { sawUnknown = true }
        }
        return sawUnknown ? .unknown : .cleanNoDirect
    }

    private nonisolated static func isRuleDisabled(_ r: [String: Any]) -> Bool {
        if (r["disabled"] as? Bool) == true { return true }
        if let extra = r["extra"] as? [String: Any], (extra["disabled"] as? Bool) == true { return true }
        return false
    }

    private nonisolated static func normalizedRuleType(_ raw: String) -> String {
        raw.uppercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    nonisolated static func firstMatchingRuleProxy(
        forDomain domain: String,
        inOrderedRules rules: [[String: Any]]
    ) -> String? {
        let d = domain.lowercased()
        for r in rules {
            if isRuleDisabled(r) { continue }
            let typ = normalizedRuleType((r["type"] as? String) ?? "")
            let payload = ((r["payload"] as? String) ?? "").lowercased()
            let proxy = (r["proxy"] as? String) ?? ""
            guard !proxy.isEmpty else { continue }

            switch typ {
            case "DOMAIN":
                if payload == d { return proxy }
            case "DOMAINSUFFIX":
                if d == payload || d.hasSuffix(".\(payload)") { return proxy }
            case "DOMAINKEYWORD":
                if !payload.isEmpty && d.contains(payload) { return proxy }
            case "GEOSITE", "RULESET":
                if Self.doesRuleSetPayloadMatchDomain(payload: payload, domain: d) { return proxy }
            case "MATCH", "FINAL":
                return proxy
            default:
                continue
            }
        }
        return nil
    }

    private nonisolated static func doesRuleSetPayloadMatchDomain(payload: String, domain: String) -> Bool {
        guard !payload.isEmpty else { return false }
        let isAnthropic = domain.contains("anthropic") || domain.contains("claude")
        let isOpenAI = domain.contains("openai") || domain.contains("chatgpt")
        guard isAnthropic || isOpenAI else { return false }

        if isAnthropic && (payload.contains("anthropic") || payload.contains("claude")) {
            return true
        }
        if isOpenAI && (payload.contains("openai") || payload.contains("chatgpt")) {
            return true
        }
        if payload.contains("category-ai") || payload.contains("aigc") || payload.contains("llm") {
            return true
        }
        let tokens = payload.split { !$0.isLetter && !$0.isNumber }.map { String($0) }
        return tokens.contains("ai") || tokens.contains("ai_service") || tokens.contains("aiservice")
    }

    /// 纯本机零外发读取系统代理与 Mihomo 当前选中节点签名（捕获在 Clash UI 点击切换节点但未改写 YAML 的场景）
    nonisolated static func readLocalProxySelectionSignatureSync() -> String {
        let sysProxy = CurlHTTPProbe.activeSystemProxyArg()
        guard let desc = MihomoControllerClient.discoverRuntime(),
              (!desc.unixSocketPath.isEmpty || !desc.loopbackHostPort.isEmpty),
              let resp = MihomoControllerClient.requestController(
                  descriptor: desc,
                  method: "GET",
                  path: "/proxies",
                  timeoutMs: 600
              ),
              resp.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
              let proxies = json["proxies"] as? [String: Any] else {
            return "sys:\(sysProxy)"
        }

        var pairs: [String] = []
        pairs.reserveCapacity(proxies.count)
        for (name, val) in proxies {
            guard let item = val as? [String: Any],
                  let now = item["now"] as? String,
                  !now.isEmpty else { continue }
            let typ = ((item["type"] as? String) ?? "").lowercased()
            // 仅跟踪用户可切换或自动回退策略组的当前落点，忽略纯静态内置项
            if typ == "selector" || typ == "fallback" || typ == "urltest" || typ == "loadbalance" {
                pairs.append("\(name)=\(now)")
            }
        }
        pairs.sort()
        return "sys:\(sysProxy)|mihomo:\(pairs.joined(separator: ";"))"
    }

    nonisolated static func isPortRejectedInOrderedRules(
        port: String,
        orderedRules: [[String: Any]]
    ) -> Bool {
        for r in orderedRules {
            if isRuleDisabled(r) { continue }
            let typ = normalizedRuleType((r["type"] as? String) ?? "")
            let payload = ((r["payload"] as? String) ?? "").lowercased()
            let proxy = ((r["proxy"] as? String) ?? "").uppercased()
            if (typ == "DSTPORT" || typ == "DESTPORT") && payload == port {
                return proxy.hasPrefix("REJECT")
            }
            if typ == "AND" || typ == "LOGICAL" {
                // 仅当规则覆盖全量 UDP（未限定 TCP、未限定特定域名）且精确匹配目标端口（防 13478 误命中 3478）才视为拦截全端口 UDP STUN（修复 #3）
                let isTCPOnly = payload.contains("network,tcp") || payload.contains("network, tcp")
                let isDomainScoped = payload.contains("domain") || payload.contains("geosite") || payload.contains("rule-set")
                let exactPortPattern = "(dst-port,\(port))"
                let exactPortPattern2 = "(dstport,\(port))"
                let exactPortPattern3 = "(dest-port,\(port))"
                let hasExactPort = payload.contains(exactPortPattern)
                    || payload.contains(exactPortPattern2)
                    || payload.contains(exactPortPattern3)
                if !isTCPOnly && !isDomainScoped && hasExactPort {
                    return proxy.hasPrefix("REJECT")
                }
            }
            if typ == "MATCH" || typ == "FINAL" {
                return proxy.hasPrefix("REJECT")
            }
        }
        return false
    }

    private nonisolated static func readPassiveVersionWithoutExec(resolvedPath: String, home: String) -> String {
        guard !resolvedPath.isEmpty else { return "—" }
        // 若为 npm / bun / Homebrew node_modules 符号链接，向上查找 package.json 读取静态 version 字段
        var dirURL = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent()
        for _ in 0..<4 {
            let pkgURL = dirURL.appendingPathComponent("package.json")
            if let data = try? Data(contentsOf: pkgURL),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let name = json["name"] as? String,
               name.contains("claude"),
               let ver = json["version"] as? String, !ver.isEmpty {
                return ver
            }
            dirURL.deleteLastPathComponent()
        }
        // 若路径自身含版本号（如 ~/.local/share/claude/versions/2.1.x 或 Cellar/claude-code/x.y.z/）
        for comp in resolvedPath.split(separator: "/") {
            if comp.first?.isNumber == true && comp.contains(".") {
                return String(comp.prefix(24))
            }
        }
        return "已安装（只读未执行）"
    }

    private nonisolated static func fileMtimeNs(_ path: String) -> Int64 {
        var st = Darwin.stat()
        let rc = path.withCString { cPath in
            stat(cPath, &st)
        }
        guard rc == 0 else { return 0 }
        return Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
    }

    private nonisolated static func maskEmail(_ email: String) -> String {
        let parts = email.split(separator: "@", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return "已记录" }
        return "\(parts[0].prefix(1))***@\(parts[1])"
    }

    private nonisolated static func formatUTCOffset(_ hours: Double) -> String {
        if abs(hours.rounded() - hours) < 0.05 {
            return String(format: "%+d", Int(hours.rounded()))
        }
        return String(format: "%+.1f", hours)
    }

    private nonisolated static func inspectDefaultBrowserLanguageSync() -> (
        browserName: String,
        sourceLabel: String,
        acceptLanguage: String,
        fromBrowserProfile: Bool
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let lsPlist = "\(home)/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist"
        var bundleID = "com.apple.safari"

        if let data = try? Data(contentsOf: URL(fileURLWithPath: lsPlist)),
           let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
           let handlers = plist["LSHandlers"] as? [[String: Any]] {
            for h in handlers {
                if (h["LSHandlerURLScheme"] as? String)?.lowercased() == "https",
                   let role = h["LSHandlerRoleAll"] as? String, !role.isEmpty {
                    bundleID = role.lowercased()
                    break
                }
            }
        }

        let chromiumMap: [(match: String, name: String, baseRelDir: String)] = [
            ("com.google.chrome", "Google Chrome", "Library/Application Support/Google/Chrome"),
            ("company.thebrowser.browser", "Arc", "Library/Application Support/Arc/User Data"),
            ("com.microsoft.edgemac", "Microsoft Edge", "Library/Application Support/Microsoft Edge"),
            ("com.brave.browser", "Brave", "Library/Application Support/BraveSoftware/Brave-Browser"),
        ]

        for entry in chromiumMap where bundleID.contains(entry.match) {
            let baseDir = "\(home)/\(entry.baseRelDir)"
            var profileDir = "Default"
            if let lsData = try? Data(contentsOf: URL(fileURLWithPath: "\(baseDir)/Local State")),
               let lsJSON = (try? JSONSerialization.jsonObject(with: lsData)) as? [String: Any],
               let profObj = lsJSON["profile"] as? [String: Any],
               let lastUsed = profObj["last_used"] as? String, !lastUsed.isEmpty {
                profileDir = lastUsed
            }
            let prefPath = "\(baseDir)/\(profileDir)/Preferences"
            if let data = try? Data(contentsOf: URL(fileURLWithPath: prefPath)),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let intl = json["intl"] as? [String: Any],
               let langs = intl["accept_languages"] as? String, !langs.isEmpty {
                let firstLang = langs.split(separator: ",").first.map(String.init) ?? langs
                return (entry.name, "\(entry.name) (\(profileDir))", firstLang, true)
            }
            return (entry.name, "系统首选语言", Locale.preferredLanguages.first ?? "en", false)
        }

        let name = bundleID.contains("firefox") ? "Firefox" : "Safari"
        let sysLang = Locale.preferredLanguages.first ?? "zh-Hans-CN"
        return (name, name == "Safari" ? "Safari (跟随系统语言)" : "系统首选语言", sysLang, name == "Safari")
    }

    private nonisolated static func inspectIPv6BypassState(primaryPhysicalBSD: String) -> (
        hasPhysicalGlobalV6: Bool,
        hasProxyTunV6: Bool,
        badge: String,
        detail: String,
        level: InsightLevel
    ) {
        var physGlobalV6: [String] = []
        var proxyTunNames = Set<String>()
        var tunV6Names = Set<String>()
        var sawAnyInterface = false

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>? = nil
        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { freeifaddrs(first) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let entry = cur {
                let flags = Int32(entry.pointee.ifa_flags)
                if (flags & IFF_UP) != 0, let addr = entry.pointee.ifa_addr {
                    sawAnyInterface = true
                    let name = String(cString: entry.pointee.ifa_name)
                    let fam = Int32(addr.pointee.sa_family)
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let rawIP = String(cString: hostBuf).split(separator: "%").first.map(String.init)?.lowercased() ?? ""
                        if fam == AF_INET, name.hasPrefix("utun") {
                            if LANClassifier.isFakeIP(rawIP, isV6: false) || rawIP.hasPrefix("172.19.") {
                                proxyTunNames.insert(name)
                            }
                        } else if fam == AF_INET6, !rawIP.hasPrefix("fe80:"), rawIP != "::1", !rawIP.isEmpty {
                            if name.hasPrefix("utun") {
                                tunV6Names.insert(name)
                            } else if name == primaryPhysicalBSD || name.hasPrefix("en") {
                                var v6 = in6_addr()
                                if rawIP.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
                                    let firstByte = withUnsafeBytes(of: &v6) { $0[0] }
                                    // RFC 4291: 2000::/3 全球单播地址 (前 3 bit 为 001 -> 0x20...0x3f)
                                    if (firstByte & 0xE0) == 0x20 {
                                        physGlobalV6.append(rawIP)
                                    }
                                }
                            }
                        }
                    }
                }
                cur = entry.pointee.ifa_next
            }
        }

        guard sawAnyInterface else {
            return (false, false, "读取网卡失败", "未能读取本机网络接口地址列表", .notice)
        }

        // 仅当持有代理 Fake-IP 的同一张 utun 网卡同时也配置了非链路本地 IPv6 时，才视为代理双栈接管线索（避免把系统 utun0 或其他 VPN 误判为代理接管！）
        let hasSameProxyTunV6 = !proxyTunNames.intersection(tunV6Names).isEmpty

        if !physGlobalV6.isEmpty && !hasSameProxyTunV6 {
            return (
                true,
                false,
                "物理网卡含公网 IPv6",
                "\(primaryPhysicalBSD) 已分配运营商全球单播 IPv6，且未观察到代理虚拟网卡启用双栈接管；访问双栈目标时可能绕过仅 IPv4 的代理通道",
                .notice
            )
        } else if !physGlobalV6.isEmpty && hasSameProxyTunV6 {
            return (
                true,
                true,
                "物理与代理均含 IPv6",
                "\(primaryPhysicalBSD) 与代理虚拟网卡均配置了 IPv6 地址（实际分流以代理客户端 IPv6 规则为准）",
                .normal
            )
        } else {
            return (
                false,
                hasSameProxyTunV6,
                "无公网单播 IPv6",
                "当前物理网卡 (\(primaryPhysicalBSD)) 未分配 2000::/3 全球单播 IPv6 地址",
                .normal
            )
        }
    }
}

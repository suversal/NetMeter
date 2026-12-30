import Foundation

// MARK: - Mihomo Guard Controller (Direct Existing-Group Guarding + Strict Readback & Integrity Verification)

struct MihomoSelectableGroupInfo: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let now: String
    let all: [String]
    let hasRejectOption: Bool
    let resolvedLeaf: String
    let routeSafety: AIGuardRouteSafety
}

struct MihomoGuardRuntimeSnapshot: Equatable, Sendable {
    var controllerAvailable: Bool = false
    var controllerIdentity: String = ""
    var proxyMode: String = ""
    var mixedPort: Int = 0

    // Direct existing-group guarding (primary mode — preserves user's own Clash rules!)
    var guardedGroupName: String = ""
    var hasGuardedGroup: Bool = false
    var guardedGroupHasReject: Bool = false
    var guardedGroupNow: String = ""
    var guardedGroupAll: [String] = []
    var availableSelectableGroups: [MihomoSelectableGroupInfo] = []

    // Legacy / dual-group compatibility fields
    var hasCandidateGroup: Bool = false
    var hasGateGroup: Bool = false
    var candidateNow: String = ""
    var candidateAll: [String] = []
    var gateNow: String = ""
    var gateAll: [String] = []

    var candidateResolvedLeaf: String = ""
    var candidateRouteSafety: AIGuardRouteSafety = .unresolvedDependency
    var routeFingerprint: String = ""
    var rulesIntegrityOK: Bool = true
    var rulesIntegrityDetail: String = ""

    var isRuleMode: Bool {
        proxyMode.lowercased() == "rule"
    }

    var effectiveGroupName: String {
        if !guardedGroupName.isEmpty { return guardedGroupName }
        if hasGateGroup { return AIGuardRuleCatalog.gateGroupName }
        return ""
    }

    var effectiveGroupNow: String {
        if !guardedGroupName.isEmpty { return guardedGroupNow }
        return gateNow
    }
}

protocol AIGuardEnforcing: Sendable {
    func inspectRuntime(guardedGroupName: String, customHosts: [String]) async -> MihomoGuardRuntimeSnapshot
    func setGroup(_ groupName: String, to targetName: String) async -> (result: AIGuardEnforcementResult, evidence: AIGuardEnforcementEvidence)
    func closeProtectedConnections(guardedGroupName: String, customHosts: [String]) async -> AIGuardConnectionCleanupResult
}

extension AIGuardEnforcing {
    func inspectRuntime(customHosts: [String]) async -> MihomoGuardRuntimeSnapshot {
        await inspectRuntime(guardedGroupName: "", customHosts: customHosts)
    }

    func setGateToReject(groupName: String = AIGuardRuleCatalog.gateGroupName) async -> (result: AIGuardEnforcementResult, evidence: AIGuardEnforcementEvidence) {
        await setGroup(groupName, to: "REJECT")
    }

    func setGateToNode(_ nodeName: String, groupName: String = AIGuardRuleCatalog.gateGroupName) async -> (result: AIGuardEnforcementResult, evidence: AIGuardEnforcementEvidence) {
        await setGroup(groupName, to: nodeName)
    }

    func closeProtectedConnections(customHosts: [String]) async -> AIGuardConnectionCleanupResult {
        await closeProtectedConnections(guardedGroupName: "", customHosts: customHosts)
    }
}

final class MihomoGuardController: AIGuardEnforcing, @unchecked Sendable {
    private let descriptorOverride: MihomoRuntimeDescriptor?

    init(descriptorOverride: MihomoRuntimeDescriptor? = nil) {
        self.descriptorOverride = descriptorOverride
    }

    private func currentDescriptor() -> MihomoRuntimeDescriptor? {
        if let override = descriptorOverride {
            return override
        }
        return MihomoControllerClient.discoverRuntime()
    }

    func inspectRuntime(guardedGroupName: String = "", customHosts: [String] = []) async -> MihomoGuardRuntimeSnapshot {
        let desc = currentDescriptor()
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                guard let desc else {
                    cont.resume(returning: MihomoGuardRuntimeSnapshot(controllerAvailable: false))
                    return
                }
                cont.resume(returning: Self.inspectRuntimeSync(
                    descriptor: desc,
                    guardedGroupName: guardedGroupName,
                    customHosts: customHosts
                ))
            }
        }
    }

    func setGroup(_ groupName: String, to targetName: String) async -> (result: AIGuardEnforcementResult, evidence: AIGuardEnforcementEvidence) {
        let trimmedGroup = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGroup.isEmpty else {
            return (.verificationFailed("未指定要控制的 Clash 策略组"), .unknown)
        }
        let upperTarget = targetName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upperTarget != "REJECT" && (upperTarget.isEmpty || upperTarget == "DIRECT" || upperTarget == "PASS" || upperTarget == "COMPATIBLE") {
            return (.verificationFailed("禁止将「\(trimmedGroup)」切换至不安全目标「\(targetName)」"), .unknown)
        }
        let desc = currentDescriptor()
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let desc else {
                    cont.resume(returning: (.controllerUnavailable, .unavailable))
                    return
                }
                cont.resume(returning: Self.switchGroupSync(descriptor: desc, groupName: trimmedGroup, targetName: targetName))
            }
        }
    }

    func closeProtectedConnections(guardedGroupName: String = "", customHosts: [String] = []) async -> AIGuardConnectionCleanupResult {
        let desc = currentDescriptor()
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let desc else {
                    cont.resume(returning: AIGuardConnectionCleanupResult(
                        readFailed: true,
                        errorMessage: "无法连接 Mihomo 控制接口"
                    ))
                    return
                }
                cont.resume(returning: AIConnectionReaper.closeProtectedConnections(
                    descriptor: desc,
                    customHosts: customHosts,
                    guardedGroupName: guardedGroupName
                ))
            }
        }
    }

    // MARK: - Synchronous Controller Operations

    nonisolated static func inspectRuntimeSync(
        descriptor: MihomoRuntimeDescriptor,
        guardedGroupName: String = "",
        customHosts: [String] = []
    ) -> MihomoGuardRuntimeSnapshot {
        var snap = MihomoGuardRuntimeSnapshot()
        snap.controllerIdentity = !descriptor.unixSocketPath.isEmpty
            ? "unix:\(descriptor.unixSocketPath)"
            : "http:\(descriptor.loopbackHostPort)"

        // 1. GET /configs (mode + ports)
        guard let cfgResp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: "/configs",
            timeoutMs: 1500
        ), cfgResp.statusCode == 200,
        let cfgJSON = (try? JSONSerialization.jsonObject(with: cfgResp.body)) as? [String: Any] else {
            return snap
        }
        snap.controllerAvailable = true
        snap.proxyMode = (cfgJSON["mode"] as? String) ?? ""
        let mixed = (cfgJSON["mixed-port"] as? Int) ?? 0
        let httpPort = (cfgJSON["port"] as? Int) ?? 0
        snap.mixedPort = mixed > 0 ? mixed : httpPort

        // 2. GET /proxies + GET /providers/proxies (nodes from proxy-providers live in /providers/proxies, NOT top-level /proxies!)
        guard let proxResp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: "/proxies",
            timeoutMs: 2000
        ), proxResp.statusCode == 200,
        let proxJSON = (try? JSONSerialization.jsonObject(with: proxResp.body)) as? [String: Any],
        var proxiesMap = proxJSON["proxies"] as? [String: [String: Any]] else {
            snap.rulesIntegrityOK = false
            snap.rulesIntegrityDetail = "无法读取 Mihomo /proxies 运行态"
            return snap
        }

        if let provResp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: "/providers/proxies",
            timeoutMs: 2000
        ), provResp.statusCode == 200 {
            Self.mergeProviderProxies(from: provResp.body, into: &proxiesMap)
        }

        // Collect user's real Selector groups (skip internal GLOBAL & hidden NM-AI-GATE)
        var selectableGroups: [MihomoSelectableGroupInfo] = []
        for (name, obj) in proxiesMap {
            let typ = ((obj["type"] as? String) ?? "").lowercased()
            guard typ == "selector" else { continue }
            if name == "GLOBAL" || name == AIGuardRuleCatalog.gateGroupName { continue }
            let now = (obj["now"] as? String) ?? ""
            let all = (obj["all"] as? [String]) ?? []
            let hasReject = all.contains { $0.uppercased() == "REJECT" }
            let resolved = resolveCandidateSafety(startName: now, proxiesMap: proxiesMap)
            selectableGroups.append(MihomoSelectableGroupInfo(
                name: name,
                now: now,
                all: all,
                hasRejectOption: hasReject,
                resolvedLeaf: resolved.leafName,
                routeSafety: resolved.safety
            ))
        }
        // Sort AI-related groups first so auto-pick & dropdown are intuitive
        selectableGroups.sort { a, b in
            let aAI = isLikelyAIGroupName(a.name)
            let bAI = isLikelyAIGroupName(b.name)
            if aAI != bAI { return aAI }
            return a.name < b.name
        }
        snap.availableSelectableGroups = selectableGroups

        // Determine target guarded group (explicit selection -> auto-detect AI group -> first selectable)
        let targetGroup: String = {
            if !guardedGroupName.isEmpty { return guardedGroupName }
            if let aiG = selectableGroups.first(where: { isLikelyAIGroupName($0.name) }) {
                return aiG.name
            }
            return selectableGroups.first?.name ?? ""
        }()
        snap.guardedGroupName = targetGroup

        if !targetGroup.isEmpty, let gObj = proxiesMap[targetGroup] {
            snap.hasGuardedGroup = true
            snap.guardedGroupNow = (gObj["now"] as? String) ?? ""
            snap.guardedGroupAll = (gObj["all"] as? [String]) ?? []
            snap.guardedGroupHasReject = snap.guardedGroupAll.contains { $0.uppercased() == "REJECT" }
            let resolved = resolveCandidateSafety(startName: snap.guardedGroupNow, proxiesMap: proxiesMap)
            snap.candidateResolvedLeaf = resolved.leafName
            snap.candidateRouteSafety = resolved.safety
            snap.routeFingerprint = "\(snap.controllerIdentity)|\(targetGroup):\(snap.guardedGroupNow)->\(resolved.leafName)|\(resolved.leafType)"
        }

        // Legacy dual-group metadata (if installed)
        if let candObj = proxiesMap[AIGuardRuleCatalog.candidateGroupName] {
            snap.hasCandidateGroup = true
            snap.candidateNow = (candObj["now"] as? String) ?? ""
            snap.candidateAll = (candObj["all"] as? [String]) ?? []
        }
        if let gateObj = proxiesMap[AIGuardRuleCatalog.gateGroupName] {
            snap.hasGateGroup = true
            snap.gateNow = (gateObj["now"] as? String) ?? ""
            snap.gateAll = (gateObj["all"] as? [String]) ?? []
        }

        // 3. GET /rules (verify AI domains are not hitting DIRECT before MATCH)
        if let rulesResp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: "/rules",
            timeoutMs: 2500
        ), rulesResp.statusCode == 200,
        let rulesJSON = (try? JSONSerialization.jsonObject(with: rulesResp.body)) as? [String: Any],
        let rulesArr = rulesJSON["rules"] as? [[String: Any]] {
            let expectedGroup = !targetGroup.isEmpty ? targetGroup : AIGuardRuleCatalog.gateGroupName
            let check = verifyRulesIntegrity(rulesArr: rulesArr, expectedProxyName: expectedGroup, customHosts: customHosts)
            snap.rulesIntegrityOK = check.ok
            snap.rulesIntegrityDetail = check.detail
        } else {
            snap.rulesIntegrityOK = false
            snap.rulesIntegrityDetail = "无法读取或解析 Mihomo /rules"
        }

        return snap
    }

    nonisolated static func isLikelyAIGroupName(_ name: String) -> Bool {
        let l = name.lowercased()
        return l.contains("ai") || l.contains("claude") || l.contains("openai") || l.contains("gpt") || l.contains("🤖")
    }

    /// Merge leaf proxies from Mihomo `GET /providers/proxies` into `proxiesMap` so provider-backed nodes resolve as `.verifiedFixedProxy`
    nonisolated static func mergeProviderProxies(from data: Data, into proxiesMap: inout [String: [String: Any]]) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let providers = root["providers"] as? [String: [String: Any]] else {
            return
        }
        for (_, provObj) in providers {
            guard let list = provObj["proxies"] as? [[String: Any]] else { continue }
            for node in list {
                guard let name = node["name"] as? String, !name.isEmpty else { continue }
                if proxiesMap[name] == nil {
                    proxiesMap[name] = node
                }
            }
        }
    }

    /// Recursively resolve a selected node name to a concrete leaf proxy and classify route safety
    nonisolated static func resolveCandidateSafety(
        startName: String,
        proxiesMap: [String: [String: Any]]
    ) -> (leafName: String, leafType: String, safety: AIGuardRouteSafety) {
        var current = startName.trimmingCharacters(in: .whitespacesAndNewlines)
        var visited = Set<String>()

        while !current.isEmpty {
            let upper = current.uppercased()
            if upper == "DIRECT" {
                return (current, "Direct", .reachableDirect)
            }
            if upper == "PASS" || upper == "COMPATIBLE" {
                return (current, upper, .passThrough)
            }
            if upper == "REJECT" || upper == "REJECT-DROP" {
                return (current, "Reject", .unsupportedProxyType)
            }
            if visited.contains(current) {
                return (current, "Cycle", .cyclicDependency)
            }
            visited.insert(current)

            guard let obj = proxiesMap[current] else {
                return (current, "Missing", .unresolvedDependency)
            }
            let typeRaw = ((obj["type"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let typeLower = typeRaw.lowercased()

            if typeLower == "direct" {
                return (current, typeRaw, .reachableDirect)
            }
            if typeLower == "pass" || typeLower == "compatible" {
                return (current, typeRaw, .passThrough)
            }
            if typeLower == "reject" || typeLower == "rejectdrop" {
                return (current, typeRaw, .unsupportedProxyType)
            }

            if typeLower == "urltest" || typeLower == "fallback" || typeLower == "loadbalance" || typeLower == "relay" {
                return (current, typeRaw, .dynamicSelection)
            }

            if typeLower == "selector" {
                guard let next = (obj["now"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !next.isEmpty else {
                    return (current, typeRaw, .emptyFallbackUnsafe)
                }
                current = next
                continue
            }

            let allList = obj["all"] as? [String]
            if allList == nil || allList?.isEmpty == true {
                return (current, typeRaw.isEmpty ? "Proxy" : typeRaw, .verifiedFixedProxy)
            }

            return (current, typeRaw, .unsupportedProxyType)
        }

        return ("", "", .unresolvedDependency)
    }

    /// Verify that core AI domains do not hit DIRECT (and when expectedProxyName is NM-AI-GATE, strictly require NM-AI-GATE or REJECT)
    nonisolated static func verifyRulesIntegrity(
        rulesArr: [[String: Any]],
        expectedProxyName: String = AIGuardRuleCatalog.gateGroupName,
        customHosts: [String] = []
    ) -> (ok: Bool, detail: String) {
        let requiredDomains = ["anthropic.com", "claude.ai", "openai.com", "chatgpt.com"]
            + customHosts.map(AIGuardRuleCatalog.normalizeHost).filter { !$0.isEmpty && !AIGuardRuleCatalog.isIPAddressLiteral($0) }
        let strictGate = (expectedProxyName == AIGuardRuleCatalog.gateGroupName)

        var missingOrBypassed: [String] = []

        for domain in requiredDomains {
            var matchedProxy: String? = nil
            for r in rulesArr {
                if let extra = r["extra"] as? [String: Any], (extra["disabled"] as? Bool) == true {
                    continue
                }
                if (r["disabled"] as? Bool) == true {
                    continue
                }
                let typ = ((r["type"] as? String) ?? "").uppercased()
                let payload = ((r["payload"] as? String) ?? "").lowercased()
                let proxy = (r["proxy"] as? String) ?? ""

                if typ == "MATCH" {
                    matchedProxy = proxy
                    break
                }
                if typ == "DOMAIN-SUFFIX" && AIGuardRuleCatalog.hostMatchesDomain(domain, domain: payload) {
                    matchedProxy = proxy
                    break
                }
                if typ == "DOMAIN" && payload == domain {
                    matchedProxy = proxy
                    break
                }
            }
            guard let hit = matchedProxy else {
                missingOrBypassed.append("\(domain)(未命中)")
                continue
            }
            let hitUpper = hit.uppercased()
            if strictGate {
                if hit != AIGuardRuleCatalog.gateGroupName && hitUpper != "REJECT" {
                    missingOrBypassed.append("\(domain)->\(hit)")
                }
            } else {
                if hitUpper == "DIRECT" || hitUpper == "PASS" || hitUpper == "COMPATIBLE" {
                    missingOrBypassed.append("\(domain)->\(hit)")
                }
            }
        }

        if missingOrBypassed.isEmpty {
            return (true, "全部核心 AI 域名均已走代理策略（无 DIRECT 绕过）")
        }
        return (false, "部分 AI 域名未受保护：\(missingOrBypassed.prefix(4).joined(separator: "、"))")
    }

    /// Switch any Selector group via Controller API and strictly read back GET /proxies/<group> to confirm
    nonisolated static func switchGroupSync(
        descriptor: MihomoRuntimeDescriptor,
        groupName: String,
        targetName: String
    ) -> (result: AIGuardEnforcementResult, evidence: AIGuardEnforcementEvidence) {
        let encodedGroup = groupName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? groupName
        let path = "/proxies/\(encodedGroup)"
        guard let body = try? JSONSerialization.data(withJSONObject: ["name": targetName]) else {
            return (.verificationFailed("无法编码策略组切换请求"), .unknown)
        }

        guard let putResp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "PUT",
            path: path,
            jsonBody: body,
            timeoutMs: 2000
        ) else {
            return (.controllerUnavailable, .unavailable)
        }

        guard (200...299).contains(putResp.statusCode) else {
            let errSnippet = String(decoding: putResp.body.prefix(160), as: UTF8.self)
            return (.verificationFailed("PUT \(path) 返回 HTTP \(putResp.statusCode): \(errSnippet)"), .unknown)
        }

        // Strict readback: NEVER trust 204 alone!
        guard let getResp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: path,
            timeoutMs: 1500
        ), getResp.statusCode == 200,
        let json = (try? JSONSerialization.jsonObject(with: getResp.body)) as? [String: Any],
        let now = json["now"] as? String else {
            return (.verificationFailed("读回 GET \(path) 失败，无法确认策略组状态"), .unknown)
        }

        if now != targetName {
            return (
                .verificationFailed("策略组读回不符：期望 \(targetName)，实际仍为 \(now)"),
                .partial("实际为 \(now)")
            )
        }

        if targetName.uppercased() == "REJECT" {
            return (.verified, .rejectVerified)
        }
        return (.verified, .routeVerified(node: now))
    }
}

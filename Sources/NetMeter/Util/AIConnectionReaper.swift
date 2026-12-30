import Foundation

// MARK: - Mihomo Active Connection Reaper (Reaps Protected AI Connections & Re-Verifies)

struct MihomoActiveConnectionEntry: Equatable, Sendable {
    let id: String
    let host: String
    let sniffHost: String
    let destinationIP: String
    let process: String
    let processPath: String
    let inboundName: String
    let chains: [String]
    let rule: String
    let rulePayload: String
}

enum AIConnectionReaper {
    /// Parse Mihomo `GET /connections` JSON payload into structured entries
    nonisolated static func parseConnections(from data: Data) -> [MihomoActiveConnectionEntry]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let arr = root["connections"] as? [[String: Any]] else {
            return nil
        }
        var out: [MihomoActiveConnectionEntry] = []
        out.reserveCapacity(arr.count)
        for item in arr {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            let meta = (item["metadata"] as? [String: Any]) ?? [:]
            let host = (meta["host"] as? String) ?? ""
            let sniffHost = (meta["sniffHost"] as? String) ?? ""
            let dstIP = (meta["destinationIP"] as? String) ?? ""
            let proc = (meta["process"] as? String) ?? ""
            let procPath = (meta["processPath"] as? String) ?? ""
            let inbound = (meta["inboundName"] as? String) ?? ""
            let chains = (item["chains"] as? [String]) ?? []
            let rule = (item["rule"] as? String) ?? ""
            let rulePayload = (item["rulePayload"] as? String) ?? ""
            out.append(MihomoActiveConnectionEntry(
                id: id,
                host: host,
                sniffHost: sniffHost,
                destinationIP: dstIP,
                process: proc,
                processPath: procPath,
                inboundName: inbound,
                chains: chains,
                rule: rule,
                rulePayload: rulePayload
            ))
        }
        return out
    }

    /// Determine whether an active Mihomo connection belongs to protected AI traffic
    nonisolated static func matchesProtectedAI(
        _ entry: MihomoActiveConnectionEntry,
        customHosts: [String] = [],
        guardedGroupName: String = ""
    ) -> Bool {
        // 1. Dedicated AI listener, NM-AI-GATE, or user's guarded existing group
        if entry.inboundName == AIGuardRuleCatalog.aiListenerName {
            return true
        }
        if entry.chains.contains(AIGuardRuleCatalog.gateGroupName) {
            return true
        }
        if !guardedGroupName.isEmpty && entry.chains.contains(guardedGroupName) {
            return true
        }

        // 2. Protected AI hostname (host or sniffHost)
        if !entry.host.isEmpty && AIGuardRuleCatalog.isProtectedAIHost(entry.host, customHosts: customHosts) {
            return true
        }
        if !entry.sniffHost.isEmpty && AIGuardRuleCatalog.isProtectedAIHost(entry.sniffHost, customHosts: customHosts) {
            return true
        }

        // 3. Protected AI CLI process
        let procLower = entry.process.lowercased()
        let pathBase = (entry.processPath as NSString).lastPathComponent.lowercased()
        for target in AIGuardRuleCatalog.protectedCLIProcesses {
            if procLower == target || pathBase == target {
                return true
            }
        }

        // 4. Rule payload directly matching an L1 AI domain
        if !entry.rulePayload.isEmpty && AIGuardRuleCatalog.isProtectedAIHost(entry.rulePayload, customHosts: customHosts) {
            return true
        }

        return false
    }

    /// Close all matched protected AI connections and re-scan to confirm they are actually gone
    nonisolated static func closeProtectedConnections(
        descriptor: MihomoRuntimeDescriptor,
        customHosts: [String] = [],
        guardedGroupName: String = ""
    ) -> AIGuardConnectionCleanupResult {
        guard let resp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: "/connections",
            timeoutMs: 2000
        ), resp.statusCode == 200,
        let entries = parseConnections(from: resp.body) else {
            return AIGuardConnectionCleanupResult(
                matchedCount: 0,
                closedCount: 0,
                remainingCount: 0,
                readFailed: true,
                errorMessage: "无法读取 Mihomo /connections（超时或响应异常）"
            )
        }

        let matched = entries.filter { matchesProtectedAI($0, customHosts: customHosts, guardedGroupName: guardedGroupName) }
        guard !matched.isEmpty else {
            return AIGuardConnectionCleanupResult(
                matchedCount: 0,
                closedCount: 0,
                remainingCount: 0,
                readFailed: false
            )
        }

        var deletedIDs = Set<String>()
        for entry in matched {
            let escapedID = entry.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? entry.id
            if let delResp = MihomoControllerClient.requestController(
                descriptor: descriptor,
                method: "DELETE",
                path: "/connections/\(escapedID)",
                timeoutMs: 1000
            ), (200...299).contains(delResp.statusCode) {
                deletedIDs.insert(entry.id)
            }
        }

        // Brief settle then re-read /connections to verify deletion (204 alone does not prove removal)
        Thread.sleep(forTimeInterval: 0.15)

        guard let verifyResp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: "/connections",
            timeoutMs: 2000
        ), verifyResp.statusCode == 200,
        let afterEntries = parseConnections(from: verifyResp.body) else {
            return AIGuardConnectionCleanupResult(
                matchedCount: matched.count,
                closedCount: deletedIDs.count,
                remainingCount: matched.count,
                readFailed: true,
                errorMessage: "删除后复核 /connections 失败"
            )
        }

        let remaining = afterEntries.filter { matchesProtectedAI($0, customHosts: customHosts, guardedGroupName: guardedGroupName) }
        let confirmedClosed = max(0, matched.count - remaining.count)
        return AIGuardConnectionCleanupResult(
            matchedCount: matched.count,
            closedCount: confirmedClosed,
            remainingCount: remaining.count,
            readFailed: false
        )
    }
}

import Foundation
import Security

// MARK: - Transactional Mihomo Infrastructure Installer & Clean Rollback (Clash Verge Script + Runtime YAML)

struct GuardListenerCredentials: Codable, Equatable, Sendable {
    var probeUsername: String
    var probePassword: String
    var probePort: Int
    var aiUsername: String
    var aiPassword: String
    var aiPort: Int
    var installedAt: Date
    var wrappedScriptPath: String?

    static func generateNew(probePort: Int, aiPort: Int) -> GuardListenerCredentials {
        GuardListenerCredentials(
            probeUsername: "nmprobe",
            probePassword: randomToken(bytes: 16),
            probePort: probePort,
            aiUsername: "nmai",
            aiPassword: randomToken(bytes: 16),
            aiPort: aiPort,
            installedAt: Date(),
            wrappedScriptPath: nil
        )
    }

    private static func randomToken(bytes: Int) -> String {
        var raw = [UInt8](repeating: 0, count: bytes)
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes, &raw)
        if rc == errSecSuccess {
            return raw.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }
}

struct MihomoTransactionResult: Equatable, Sendable {
    let ok: Bool
    let message: String
    let credentials: GuardListenerCredentials?
}

enum MihomoConfigTransaction {
    private static let credentialsFileName = "guard_credentials.json"

    private nonisolated static func supportDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("NetMeter/guard_backups", isDirectory: true)
    }

    nonisolated static func loadCredentials() -> GuardListenerCredentials? {
        let url = supportDir().appendingPathComponent(credentialsFileName)
        guard let data = try? Data(contentsOf: url),
              let creds = try? JSONDecoder().decode(GuardListenerCredentials.self, from: data) else {
            return nil
        }
        return creds
    }

    nonisolated static func saveCredentials(_ creds: GuardListenerCredentials) {
        let dir = supportDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent(credentialsFileName)
        if let data = try? JSONEncoder().encode(creds) {
            try? data.write(to: url, options: .atomic)
            _ = Darwin.chmod(url.path, mode_t(0o600))
        }
    }

    /// Install NM-AI-CANDIDATE, NM-AI-GATE, nm-probe/nm-ai listeners, and top-priority rules
    /// Persists via Clash Verge profile Script wrapper (when present) and applies immediately to runtime YAML with atomic backup & rollback.
    nonisolated static func installInfrastructure(
        descriptor: MihomoRuntimeDescriptor? = nil,
        policy: AIGuardPolicyConfig,
        mihomoBinaryPath: String? = nil
    ) -> MihomoTransactionResult {
        guard let desc = descriptor ?? MihomoControllerClient.discoverRuntime(),
              (!desc.unixSocketPath.isEmpty || !desc.loopbackHostPort.isEmpty) else {
            return MihomoTransactionResult(ok: false, message: "未检测到运行中的 Mihomo 控制接口。", credentials: nil)
        }

        let fm = FileManager.default
        let runtimeURL = URL(fileURLWithPath: desc.runtimeConfigPath)
        guard fm.fileExists(atPath: runtimeURL.path),
              let origRuntimeData = try? Data(contentsOf: runtimeURL),
              let origRuntimeStr = String(data: origRuntimeData, encoding: .utf8) else {
            return MihomoTransactionResult(ok: false, message: "无法读取 Mihomo 运行态配置文件。", credentials: nil)
        }

        let runtimeAttrs = try? fm.attributesOfItem(atPath: runtimeURL.path)
        var creds = loadCredentials() ?? GuardListenerCredentials.generateNew(
            probePort: policy.probeListenerPort,
            aiPort: policy.aiListenerPort
        )
        creds.probePort = policy.probeListenerPort
        creds.aiPort = policy.aiListenerPort

        // Discover proxy-providers & top-level proxies from runtime YAML so both provider-based and static subscriptions work
        let providerNames = extractProviderNames(fromYAML: origRuntimeStr)
        let hasTopLevelProxies = runtimeHasTopLevelProxies(origRuntimeStr)
        let initialSeedNode = detectCurrentOverseasSeedNode(descriptor: desc)

        // 1. Transform runtime YAML in memory
        let transformedRuntime = injectGuardIntoRuntimeYAML(
            yaml: origRuntimeStr,
            creds: creds,
            providerNames: providerNames,
            hasTopLevelProxies: hasTopLevelProxies,
            customHosts: policy.customProtectedHosts,
            seedCandidateNode: initialSeedNode
        )

        // 2. Pre-validate with `verge-mihomo -t` when binary is available
        if let bin = findMihomoBinary(override: mihomoBinaryPath) {
            let tempCfg = FileManager.default.temporaryDirectory
                .appendingPathComponent("nm-guard-validate-\(UUID().uuidString).yaml")
            defer { try? fm.removeItem(at: tempCfg) }
            do {
                try Data(transformedRuntime.utf8).write(to: tempCfg, options: .atomic)
                if let out = SafeProcessRunner.run(
                    executable: bin,
                    arguments: ["-t", "-d", desc.workDir, "-f", tempCfg.path],
                    environment: ["PATH": "/usr/bin:/bin"],
                    timeout: 5.0,
                    maxStdoutBytes: 64 * 1024
                ), out.timedOut || out.status != 0 {
                    let errStr = String(decoding: out.stdout, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return MihomoTransactionResult(
                        ok: false,
                        message: "Mihomo 配置预检 (-t) 未通过，已中止写入：\(errStr.prefix(200))",
                        credentials: nil
                    )
                }
            } catch {
                return MihomoTransactionResult(ok: false, message: "创建预检临时配置失败：\(error.localizedDescription)", credentials: nil)
            }
        }

        // 3. Persist backup before modifying files
        let bakDir = supportDir()
        try? fm.createDirectory(at: bakDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let runtimeBakURL = bakDir.appendingPathComponent("runtime.guard-v2.bak")
        if !fm.fileExists(atPath: runtimeBakURL.path) {
            try? origRuntimeData.write(to: runtimeBakURL, options: .atomic)
            _ = Darwin.chmod(runtimeBakURL.path, mode_t(0o600))
        }

        // 4. Optional Clash Verge active profile Script persistence wrapper (runs LAST after configureAI())
        var scriptURL: URL? = nil
        var origScriptData: Data? = nil
        var scriptAttrs: [FileAttributeKey: Any]? = nil
        if let activeScriptPath = discoverActiveVergeScriptPath(profilesYAMLPath: desc.profilesConfigPath, workDir: desc.workDir),
           fm.fileExists(atPath: activeScriptPath),
           let sData = try? Data(contentsOf: URL(fileURLWithPath: activeScriptPath)),
           let sStr = String(data: sData, encoding: .utf8) {
            scriptURL = URL(fileURLWithPath: activeScriptPath)
            origScriptData = sData
            scriptAttrs = try? fm.attributesOfItem(atPath: activeScriptPath)
            creds.wrappedScriptPath = activeScriptPath

            let scriptBakURL = bakDir.appendingPathComponent("profile-script.guard-v2.bak")
            if !fm.fileExists(atPath: scriptBakURL.path) {
                try? sData.write(to: scriptBakURL, options: .atomic)
                _ = Darwin.chmod(scriptBakURL.path, mode_t(0o600))
            }

            let wrapped = wrapVergeScriptJS(
                originalJS: sStr,
                creds: creds,
                providerNames: providerNames,
                hasTopLevelProxies: hasTopLevelProxies,
                customHosts: policy.customProtectedHosts
            )
            try? Data(wrapped.utf8).write(to: URL(fileURLWithPath: activeScriptPath), options: .atomic)
            if let posix = scriptAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: activeScriptPath)
            }
        }

        let rollbackAll = {
            try? origRuntimeData.write(to: runtimeURL, options: .atomic)
            if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
            }
            if let sURL = scriptURL, let origScriptData {
                try? origScriptData.write(to: sURL, options: .atomic)
                if let posix = scriptAttrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: sURL.path)
                }
            }
        }

        // 5. Write runtime YAML atomically and reload Mihomo
        do {
            try Data(transformedRuntime.utf8).write(to: runtimeURL, options: .atomic)
            if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
            }

            // Use `payload` for PUT /configs?force=true so Clash Verge Service Mode (running as root under
            // /Library/Application Support/clash-verge-service/users/...) never rejects the user-dir path via safe-paths!
            let reloadBody = try JSONSerialization.data(withJSONObject: ["payload": transformedRuntime])
            let reloadResp = MihomoControllerClient.requestController(
                descriptor: desc,
                method: "PUT",
                path: "/configs?force=true",
                jsonBody: reloadBody,
                timeoutMs: 12000
            )
            guard let reloadResp, (200...299).contains(reloadResp.statusCode) else {
                rollbackAll()
                let reasonDetail: String = {
                    guard let reloadResp else { return "请求超时或无法连接控制端口（127.0.0.1 / Unix Socket）" }
                    let bodyMsg = String(decoding: reloadResp.body.prefix(180), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return "HTTP \(reloadResp.statusCode)\(bodyMsg.isEmpty ? "" : " · \(bodyMsg)")"
                }()
                return MihomoTransactionResult(ok: false, message: "Mihomo 热重载失败（\(reasonDetail)），已自动回滚原配置。", credentials: nil)
            }

            let rollbackReload = {
                if let origBody = try? JSONSerialization.data(withJSONObject: ["payload": origRuntimeStr]) {
                    _ = MihomoControllerClient.requestController(descriptor: desc, method: "PUT", path: "/configs?force=true", jsonBody: origBody, timeoutMs: 8000)
                }
            }

            // 6. Verify live runtime state: both groups exist + rules integrity OK
            let snap = MihomoGuardController.inspectRuntimeSync(descriptor: desc, customHosts: policy.customProtectedHosts)
            guard snap.hasCandidateGroup && snap.hasGateGroup else {
                rollbackAll()
                rollbackReload()
                return MihomoTransactionResult(ok: false, message: "重载后未检测到 \(AIGuardRuleCatalog.gateGroupName) 策略组，已安全回滚。", credentials: nil)
            }

            // Ensure NM-AI-GATE starts closed (REJECT) regardless of store-selected cache
            let gateInit = MihomoGuardController.switchGroupSync(descriptor: desc, groupName: AIGuardRuleCatalog.gateGroupName, targetName: "REJECT")
            guard gateInit.result.isVerified else {
                rollbackAll()
                rollbackReload()
                return MihomoTransactionResult(ok: false, message: "初始化闸门为 REJECT 失败，已安全回滚。", credentials: nil)
            }

            // If we found an initial candidate seed node, pre-select it on NM-AI-CANDIDATE (never on GATE!)
            if !initialSeedNode.isEmpty {
                let encodedCand = AIGuardRuleCatalog.candidateGroupName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? AIGuardRuleCatalog.candidateGroupName
                if let body = try? JSONSerialization.data(withJSONObject: ["name": initialSeedNode]) {
                    _ = MihomoControllerClient.requestController(descriptor: desc, method: "PUT", path: "/proxies/\(encodedCand)", jsonBody: body, timeoutMs: 1200)
                }
            }

            saveCredentials(creds)
            let persistNote = scriptURL != nil ? "（已同步持久化至当前订阅脚本）" : ""
            return MihomoTransactionResult(
                ok: true,
                message: "已建立双策略组隔离闸门（\(AIGuardRuleCatalog.candidateGroupName) / \(AIGuardRuleCatalog.gateGroupName)）并完成内核校验\(persistNote)。",
                credentials: creds
            )
        } catch {
            rollbackAll()
            return MihomoTransactionResult(ok: false, message: "安装 AI 保护配置失败，已回滚：\(error.localizedDescription)", credentials: nil)
        }
    }

    /// Cleanly remove NetMeter AI Guard v2 managed blocks from profile Script & runtime YAML without clobbering user edits
    nonisolated static func uninstallInfrastructure(
        descriptor: MihomoRuntimeDescriptor? = nil
    ) -> (ok: Bool, message: String) {
        let fm = FileManager.default
        let desc = descriptor ?? MihomoControllerClient.discoverRuntime()
        let savedCreds = loadCredentials()

        // 1. Strip wrapper from profile script if present
        var scriptPaths: [String] = []
        if let p = savedCreds?.wrappedScriptPath { scriptPaths.append(p) }
        if let desc,
           let activeP = discoverActiveVergeScriptPath(profilesYAMLPath: desc.profilesConfigPath, workDir: desc.workDir),
           !scriptPaths.contains(activeP) {
            scriptPaths.append(activeP)
        }
        for sPath in scriptPaths where fm.fileExists(atPath: sPath) {
            if let text = try? String(contentsOfFile: sPath, encoding: .utf8),
               text.contains(AIGuardRuleCatalog.scriptMarkerBegin) {
                let cleaned = unwrapVergeScriptJS(text)
                let attrs = try? fm.attributesOfItem(atPath: sPath)
                try? Data(cleaned.utf8).write(to: URL(fileURLWithPath: sPath), options: .atomic)
                if let posix = attrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: sPath)
                }
            }
        }

        // 2. Strip managed YAML blocks from runtime config & reload Mihomo
        guard let desc else {
            return (true, "已清理本地脚本包装（未检测到运行中的 Mihomo）。")
        }

        let runtimeURL = URL(fileURLWithPath: desc.runtimeConfigPath)
        guard fm.fileExists(atPath: runtimeURL.path),
              let rawText = try? String(contentsOfFile: runtimeURL.path, encoding: .utf8) else {
            return (false, "无法读取 Mihomo 运行态配置文件。")
        }

        let cleanedYAML = removeGuardBlocksFromYAML(rawText)
        let attrs = try? fm.attributesOfItem(atPath: runtimeURL.path)
        do {
            try Data(cleanedYAML.utf8).write(to: runtimeURL, options: .atomic)
            if let posix = attrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
            }
            if !desc.unixSocketPath.isEmpty || !desc.loopbackHostPort.isEmpty {
                let reloadBody = try JSONSerialization.data(withJSONObject: ["payload": cleanedYAML])
                guard let resp = MihomoControllerClient.requestController(
                    descriptor: desc,
                    method: "PUT",
                    path: "/configs?force=true",
                    jsonBody: reloadBody,
                    timeoutMs: 12000
                ), (200...299).contains(resp.statusCode) else {
                    return (false, "已移除配置文件中的保护块，但 Mihomo 热重载失败，请在 Clash 客户端手动重载一次。")
                }
            }
            return (true, "已彻底移除 AI 保护策略组、探针入口与分流规则，并恢复原配置运行。")
        } catch {
            return (false, "恢复配置失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Surgical Minimal Patch: ONLY add REJECT option to user's existing group (Zero rule / listener changes!)

    /// 最小化改造：仅为用户指定的现有策略组（如「🤖 AI 服务」）补充一个可选的 REJECT 选项，完全不改任何分流规则、监听器或其他策略组！
    nonisolated static func ensureRejectOptionInGroup(
        groupName: String,
        descriptor: MihomoRuntimeDescriptor? = nil,
        mihomoBinaryPath: String? = nil
    ) -> MihomoTransactionResult {
        let trimmedGroup = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGroup.isEmpty else {
            return MihomoTransactionResult(ok: false, message: "未指定目标策略组名称。", credentials: nil)
        }
        guard let desc = descriptor ?? MihomoControllerClient.discoverRuntime(),
              (!desc.unixSocketPath.isEmpty || !desc.loopbackHostPort.isEmpty) else {
            return MihomoTransactionResult(ok: false, message: "未检测到运行中的 Mihomo 控制接口。", credentials: nil)
        }

        // If group already has REJECT in live runtime, zero modification needed!
        let liveSnap = MihomoGuardController.inspectRuntimeSync(descriptor: desc, guardedGroupName: trimmedGroup)
        if liveSnap.hasGuardedGroup && liveSnap.guardedGroupHasReject {
            return MihomoTransactionResult(ok: true, message: "策略组「\(trimmedGroup)」已支持 REJECT，无需修改任何 Clash 配置。", credentials: nil)
        }

        let fm = FileManager.default
        let runtimeURL = URL(fileURLWithPath: desc.runtimeConfigPath)
        guard fm.fileExists(atPath: runtimeURL.path),
              let origRuntimeData = try? Data(contentsOf: runtimeURL),
              let origRuntimeStr = String(data: origRuntimeData, encoding: .utf8) else {
            return MihomoTransactionResult(ok: false, message: "无法读取 Mihomo 运行态配置文件。", credentials: nil)
        }
        let runtimeAttrs = try? fm.attributesOfItem(atPath: runtimeURL.path)

        let patchedYAML = injectRejectOptionIntoGroupYAML(yaml: origRuntimeStr, groupName: trimmedGroup)
        guard patchedYAML != origRuntimeStr else {
            return MihomoTransactionResult(ok: false, message: "未在运行态配置中找到策略组「\(trimmedGroup)」，请在 Clash 中手动为该组加入 REJECT 选项。", credentials: nil)
        }

        // Pre-validate with verge-mihomo -t if binary is available
        if let bin = findMihomoBinary(override: mihomoBinaryPath) {
            let tempCfg = FileManager.default.temporaryDirectory
                .appendingPathComponent("nm-group-reject-\(UUID().uuidString).yaml")
            defer { try? fm.removeItem(at: tempCfg) }
            do {
                try Data(patchedYAML.utf8).write(to: tempCfg, options: .atomic)
                if let out = SafeProcessRunner.run(
                    executable: bin,
                    arguments: ["-t", "-d", desc.workDir, "-f", tempCfg.path],
                    environment: ["PATH": "/usr/bin:/bin"],
                    timeout: 5.0,
                    maxStdoutBytes: 64 * 1024
                ), out.timedOut || out.status != 0 {
                    let errStr = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    return MihomoTransactionResult(ok: false, message: "配置预检 (-t) 未通过，已中止：\(errStr.prefix(180))", credentials: nil)
                }
            } catch {
                return MihomoTransactionResult(ok: false, message: "预检失败：\(error.localizedDescription)", credentials: nil)
            }
        }

        // Backup original runtime + optional active Verge script
        let bakDir = supportDir()
        try? fm.createDirectory(at: bakDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let runtimeBakURL = bakDir.appendingPathComponent("runtime.group-reject.bak")
        if !fm.fileExists(atPath: runtimeBakURL.path) {
            try? origRuntimeData.write(to: runtimeBakURL, options: .atomic)
            _ = Darwin.chmod(runtimeBakURL.path, mode_t(0o600))
        }

        var scriptURL: URL? = nil
        var origScriptData: Data? = nil
        var scriptAttrs: [FileAttributeKey: Any]? = nil
        if let activeScriptPath = discoverActiveVergeScriptPath(profilesYAMLPath: desc.profilesConfigPath, workDir: desc.workDir),
           fm.fileExists(atPath: activeScriptPath),
           let sData = try? Data(contentsOf: URL(fileURLWithPath: activeScriptPath)),
           let sStr = String(data: sData, encoding: .utf8) {
            scriptURL = URL(fileURLWithPath: activeScriptPath)
            origScriptData = sData
            scriptAttrs = try? fm.attributesOfItem(atPath: activeScriptPath)
            let scriptBakURL = bakDir.appendingPathComponent("profile-script.group-reject.bak")
            if !fm.fileExists(atPath: scriptBakURL.path) {
                try? sData.write(to: scriptBakURL, options: .atomic)
                _ = Darwin.chmod(scriptBakURL.path, mode_t(0o600))
            }
            let wrapped = wrapVergeScriptForGroupReject(originalJS: sStr, groupName: trimmedGroup)
            try? Data(wrapped.utf8).write(to: URL(fileURLWithPath: activeScriptPath), options: .atomic)
            if let posix = scriptAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: activeScriptPath)
            }
        }

        let rollbackAll = {
            try? origRuntimeData.write(to: runtimeURL, options: .atomic)
            if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
            }
            if let sURL = scriptURL, let origScriptData {
                try? origScriptData.write(to: sURL, options: .atomic)
                if let posix = scriptAttrs?[.posixPermissions] as? NSNumber {
                    try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: sURL.path)
                }
            }
        }

        do {
            try Data(patchedYAML.utf8).write(to: runtimeURL, options: .atomic)
            if let posix = runtimeAttrs?[.posixPermissions] as? NSNumber {
                try? fm.setAttributes([.posixPermissions: posix], ofItemAtPath: runtimeURL.path)
            }
            let reloadBody = try JSONSerialization.data(withJSONObject: ["payload": patchedYAML])
            let reloadResp = MihomoControllerClient.requestController(
                descriptor: desc,
                method: "PUT",
                path: "/configs?force=true",
                jsonBody: reloadBody,
                timeoutMs: 12000
            )
            guard let reloadResp, (200...299).contains(reloadResp.statusCode) else {
                rollbackAll()
                let reason: String = {
                    guard let reloadResp else { return "请求超时或控制端口不可达" }
                    let bodyMsg = String(decoding: reloadResp.body.prefix(160), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    return "HTTP \(reloadResp.statusCode)\(bodyMsg.isEmpty ? "" : " · \(bodyMsg)")"
                }()
                return MihomoTransactionResult(ok: false, message: "Mihomo 热重载失败（\(reason)），已自动回滚。", credentials: nil)
            }

            let verifySnap = MihomoGuardController.inspectRuntimeSync(descriptor: desc, guardedGroupName: trimmedGroup)
            guard verifySnap.hasGuardedGroup && verifySnap.guardedGroupHasReject else {
                rollbackAll()
                if let origBody = try? JSONSerialization.data(withJSONObject: ["payload": origRuntimeStr]) {
                    _ = MihomoControllerClient.requestController(descriptor: desc, method: "PUT", path: "/configs?force=true", jsonBody: origBody, timeoutMs: 8000)
                }
                return MihomoTransactionResult(ok: false, message: "重载后策略组「\(trimmedGroup)」仍未出现 REJECT 选项，已安全回滚。", credentials: nil)
            }

            let persistNote = scriptURL != nil ? "（已同步持久化至订阅脚本，刷新订阅不丢失）" : ""
            return MihomoTransactionResult(
                ok: true,
                message: "已为「\(trimmedGroup)」补充 REJECT 选项（未改动您任何分流规则）\(persistNote)。",
                credentials: nil
            )
        } catch {
            rollbackAll()
            return MihomoTransactionResult(ok: false, message: "写入配置失败，已回滚：\(error.localizedDescription)", credentials: nil)
        }
    }

    /// Pure YAML helper: surgically adds `REJECT` to a single proxy-group's `proxies` and removes `Reject` (keeping `RejectDrop`) from its `exclude-type`.
    nonisolated static func injectRejectOptionIntoGroupYAML(yaml: String, groupName: String) -> String {
        var lines = yaml.components(separatedBy: "\n")
        guard let pgIdx = lines.firstIndex(where: { !$0.hasPrefix(" ") && !$0.hasPrefix("\t") && $0.trimmingCharacters(in: .whitespaces) == "proxy-groups:" }) else {
            return yaml
        }

        // Find end of proxy-groups top-level section
        var pgEnd = lines.count
        for i in (pgIdx + 1)..<lines.count {
            let raw = lines[i]
            let t = raw.trimmingCharacters(in: .whitespaces)
            if !raw.hasPrefix(" ") && !raw.hasPrefix("\t") && !t.isEmpty && !t.hasPrefix("#") && !t.hasPrefix("-") {
                pgEnd = i
                break
            }
        }

        // Locate the list item spans inside proxy-groups
        var itemStarts: [Int] = []
        var itemIndent: Int? = nil
        for i in (pgIdx + 1)..<pgEnd {
            let raw = lines[i]
            let leading = raw.prefix(while: { $0 == " " }).count
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- ") {
                if itemIndent == nil { itemIndent = leading }
                if leading == itemIndent {
                    itemStarts.append(i)
                }
            }
        }

        guard let baseIndent = itemIndent else { return yaml }

        // Find the specific group span whose `name:` matches `groupName`
        var targetRange: Range<Int>? = nil
        for idx in itemStarts.indices {
            let start = itemStarts[idx]
            let end = (idx + 1 < itemStarts.count) ? itemStarts[idx + 1] : pgEnd
            for i in start..<end {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                let cleaned = t.hasPrefix("- ") ? String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces) : t
                if cleaned.hasPrefix("name:") {
                    let val = String(cleaned.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if val == groupName {
                        targetRange = start..<end
                        break
                    }
                }
            }
            if targetRange != nil { break }
        }

        guard let range = targetRange else { return yaml }
        let propIndent = String(repeating: " ", count: baseIndent + 2)
        var groupLines = Array(lines[range])

        // 1. Remove standalone `Reject` from `exclude-type:` (keep `RejectDrop`)
        for i in groupLines.indices {
            let raw = groupLines[i]
            let t = raw.trimmingCharacters(in: .whitespaces)
            let isDashLine = t.hasPrefix("- ")
            let cleaned = isDashLine ? String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces) : t
            if cleaned.hasPrefix("exclude-type:") {
                let rawVal = String(cleaned.dropFirst("exclude-type:".count)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                let parts = rawVal.split(separator: "|").map(String.init).filter { $0.lowercased() != "reject" }
                let newVal = parts.joined(separator: "|")
                let prefix = isDashLine ? "\(String(repeating: " ", count: baseIndent))- " : propIndent
                groupLines[i] = "\(prefix)exclude-type: \(newVal)"
            }
        }

        // 2. Ensure `proxies:` contains `REJECT`
        if let proxIdx = groupLines.firstIndex(where: {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return t == "proxies:" || t.hasPrefix("proxies:") || t.hasPrefix("- proxies:")
        }) {
            let line = groupLines[proxIdx]
            let alreadyHasReject = groupLines[proxIdx..<groupLines.count].contains {
                let t = $0.trimmingCharacters(in: .whitespaces)
                return t == "- REJECT" || t == "- \"REJECT\"" || t.contains("[REJECT") || t.contains(", REJECT")
            }
            if !alreadyHasReject {
                if line.contains("[") && line.contains("]") {
                    groupLines[proxIdx] = line.replacingOccurrences(of: "[", with: "[REJECT, ")
                } else {
                    groupLines.insert("\(propIndent)- REJECT", at: proxIdx + 1)
                }
            }
        } else {
            // Append proxies: with REJECT right inside this group
            groupLines.append("\(propIndent)proxies:")
            groupLines.append("\(propIndent)- REJECT")
        }

        lines.replaceSubrange(range, with: groupLines)
        return lines.joined(separator: "\n")
    }

    nonisolated static func wrapVergeScriptForGroupReject(originalJS: String, groupName: String) -> String {
        var base = unwrapVergeScriptJS(originalJS)
        while base.hasSuffix("\n") { base.removeLast() }
        let escapedGroup = escapeJSString(groupName)
        let suffix = """

        \(AIGuardRuleCatalog.scriptMarkerBegin)
        (function () {
          if (typeof main !== "function") return;
          const __nmOrigMain = main;
          main = function (config, profileName) {
            const out = __nmOrigMain(config, profileName) || config || {};
            if (Array.isArray(out["proxy-groups"])) {
              for (const g of out["proxy-groups"]) {
                if (g && g.name === "\(escapedGroup)") {
                  if (typeof g["exclude-type"] === "string") {
                    g["exclude-type"] = g["exclude-type"].split("|").filter(t => t.toLowerCase() !== "reject").join("|");
                  }
                  if (!Array.isArray(g.proxies)) g.proxies = [];
                  if (!g.proxies.some(p => typeof p === "string" && p.toUpperCase() === "REJECT")) {
                    g.proxies.unshift("REJECT");
                  }
                }
              }
            }
            return out;
          };
        })();
        \(AIGuardRuleCatalog.scriptMarkerEnd)
        """
        return base + suffix
    }

    // MARK: - Pure YAML & JS Transformation Helpers (Unit-Testable)

    nonisolated static func removeGuardBlocksFromYAML(_ yaml: String) -> String {
        let lines = yaml.components(separatedBy: "\n")
        var out: [String] = []
        var skipping = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == AIGuardRuleCatalog.yamlBlockBegin {
                skipping = true
                continue
            }
            if trimmed == AIGuardRuleCatalog.yamlBlockEnd {
                skipping = false
                continue
            }
            if !skipping {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    nonisolated static func injectGuardIntoRuntimeYAML(
        yaml: String,
        creds: GuardListenerCredentials,
        providerNames: [String],
        hasTopLevelProxies: Bool,
        customHosts: [String],
        seedCandidateNode: String = ""
    ) -> String {
        // Idempotent: remove any previous managed blocks first
        let cleaned = removeGuardBlocksFromYAML(yaml)
        var lines = cleaned.components(separatedBy: "\n")

        // Ensure find-process-mode: strict exists at top level
        let hasFPM = lines.contains {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !$0.hasPrefix(" ") && !$0.hasPrefix("\t") && t.hasPrefix("find-process-mode:")
        }
        if !hasFPM {
            lines.insert(AIGuardRuleCatalog.yamlBlockBegin, at: 0)
            lines.insert("find-process-mode: strict", at: 1)
            lines.insert(AIGuardRuleCatalog.yamlBlockEnd, at: 2)
        }

        // 1. Proxy groups: NM-AI-CANDIDATE & NM-AI-GATE
        let groupBlock = buildProxyGroupsYAMLItems(
            providerNames: providerNames,
            hasTopLevelProxies: hasTopLevelProxies
        )
        insertTaggedSequenceItems(into: &lines, topLevelKey: "proxy-groups:", items: groupBlock)

        // 2. Listeners: nm-probe & nm-ai (preserving existing listeners!)
        let listenerBlock = buildListenersYAMLItems(creds: creds)
        insertTaggedSequenceItems(into: &lines, topLevelKey: "listeners:", items: listenerBlock)

        // 3. Rules: probe allowlist + UDP reject + L1 domains -> NM-AI-GATE + CLI processes -> NM-AI-GATE
        let rules = AIGuardRuleCatalog.buildMihomoRules(customHosts: customHosts)
        let ruleItems = rules.map { "  - \"\(escapeYAMLQuoted($0))\"" }
        insertTaggedSequenceItems(into: &lines, topLevelKey: "rules:", items: ruleItems)

        return lines.joined(separator: "\n")
    }

    private nonisolated static func buildProxyGroupsYAMLItems(
        providerNames: [String],
        hasTopLevelProxies: Bool
    ) -> [String] {
        func makeGroupLines(name: String, hidden: Bool) -> [String] {
            var g: [String] = [
                "  - name: \"\(name)\"",
                "    type: select",
                "    proxies:",
                "      - REJECT",
            ]
            if hasTopLevelProxies || providerNames.isEmpty {
                g.append("    include-all-proxies: true")
            }
            if !providerNames.isEmpty {
                g.append("    use:")
                for p in providerNames {
                    g.append("      - \"\(escapeYAMLQuoted(p))\"")
                }
            }
            // Never exclude Reject here, otherwise explicit REJECT is stripped!
            g.append("    exclude-type: \"Direct|Pass|Compatible|RejectDrop\"")
            g.append("    default-selected: REJECT")
            g.append("    empty-fallback: REJECT")
            if hidden {
                g.append("    hidden: true")
            }
            return g
        }
        return makeGroupLines(name: AIGuardRuleCatalog.candidateGroupName, hidden: false)
            + makeGroupLines(name: AIGuardRuleCatalog.gateGroupName, hidden: true)
    }

    private nonisolated static func buildListenersYAMLItems(creds: GuardListenerCredentials) -> [String] {
        return [
            "  - name: \"\(AIGuardRuleCatalog.probeListenerName)\"",
            "    type: http",
            "    port: \(creds.probePort)",
            "    listen: 127.0.0.1",
            "    users:",
            "      - username: \"\(escapeYAMLQuoted(creds.probeUsername))\"",
            "        password: \"\(escapeYAMLQuoted(creds.probePassword))\"",
            "  - name: \"\(AIGuardRuleCatalog.aiListenerName)\"",
            "    type: http",
            "    port: \(creds.aiPort)",
            "    listen: 127.0.0.1",
            "    proxy: \"\(AIGuardRuleCatalog.gateGroupName)\"",
            "    users:",
            "      - username: \"\(escapeYAMLQuoted(creds.aiUsername))\"",
            "        password: \"\(escapeYAMLQuoted(creds.aiPassword))\"",
        ]
    }

    /// Safely prepend tagged sequence items under a top-level YAML key (handles empty inline `[]`, multiline `[...]`, 0-indent sequences, or absent key)
    private nonisolated static func insertTaggedSequenceItems(
        into lines: inout [String],
        topLevelKey: String,
        items: [String]
    ) {
        let taggedBlock = ["  \(AIGuardRuleCatalog.yamlBlockBegin)"] + items + ["  \(AIGuardRuleCatalog.yamlBlockEnd)"]

        if let keyIdx = lines.firstIndex(where: { raw in
            guard !raw.hasPrefix(" "), !raw.hasPrefix("\t") else { return false }
            let t = raw.trimmingCharacters(in: .whitespaces)
            return t == topLevelKey || t.hasPrefix("\(topLevelKey) ")
        }) {
            let afterKey = String(lines[keyIdx].dropFirst(topLevelKey.count)).trimmingCharacters(in: .whitespaces)
            if afterKey == "[]" || afterKey == "null" || afterKey == "~" {
                lines[keyIdx] = topLevelKey
                lines.insert(contentsOf: taggedBlock, at: keyIdx + 1)
                return
            }
            if afterKey.hasPrefix("[") {
                // Collect inline / multiline flow sequence and expand to block sequence
                var collected = afterKey
                var endIdx = keyIdx
                while !collected.contains("]") && endIdx + 1 < lines.count {
                    endIdx += 1
                    collected += " " + lines[endIdx].trimmingCharacters(in: .whitespaces)
                }
                if let open = collected.firstIndex(of: "["), let close = collected.lastIndex(of: "]"), open < close {
                    let inner = String(collected[collected.index(after: open)..<close])
                    let existing = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    let replacement = [topLevelKey] + taggedBlock + existing.map { "  - \($0)" }
                    if endIdx > keyIdx {
                        lines.replaceSubrange(keyIdx...endIdx, with: replacement)
                    } else {
                        lines.replaceSubrange(keyIdx...keyIdx, with: replacement)
                    }
                    return
                }
            }

            // Normal block sequence: detect existing item indentation
            var indent = "  "
            var scan = keyIdx + 1
            while scan < lines.count {
                let raw = lines[scan]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") {
                    scan += 1
                    continue
                }
                if trimmed.hasPrefix("- ") {
                    let leading = raw.prefix(while: { $0 == " " })
                    indent = String(leading)
                }
                break
            }

            let reindented = taggedBlock.map { line -> String in
                if line.hasPrefix("  ") {
                    return indent + String(line.dropFirst(2))
                }
                return indent + line
            }
            lines.insert(contentsOf: reindented, at: keyIdx + 1)
        } else {
            lines.append("")
            lines.append(AIGuardRuleCatalog.yamlBlockBegin)
            lines.append(topLevelKey)
            lines.append(contentsOf: items)
            lines.append(AIGuardRuleCatalog.yamlBlockEnd)
        }
    }

    // MARK: - Clash Verge Rev Profile Script Wrapper (Runs AFTER original main() return)

    nonisolated static func wrapVergeScriptJS(
        originalJS: String,
        creds: GuardListenerCredentials,
        providerNames: [String],
        hasTopLevelProxies: Bool,
        customHosts: [String]
    ) -> String {
        var base = unwrapVergeScriptJS(originalJS)
        while base.hasSuffix("\n") { base.removeLast() }
        let rulesJSON = jsonArrayLiteral(AIGuardRuleCatalog.buildMihomoRules(customHosts: customHosts))
        let providersJSON = jsonArrayLiteral(providerNames)

        let suffix = """

        \(AIGuardRuleCatalog.scriptMarkerBegin)
        (function () {
          if (typeof main !== "function") return;
          const __nmOrigMain = main;
          main = function (config, profileName) {
            const out = __nmOrigMain(config, profileName) || config || {};
            if (!Array.isArray(out["proxy-groups"])) out["proxy-groups"] = [];
            if (!Array.isArray(out["listeners"])) out["listeners"] = [];
            if (!Array.isArray(out["rules"])) out["rules"] = [];
            out["find-process-mode"] = "strict";

            const nmGroupNames = ["\(AIGuardRuleCatalog.candidateGroupName)", "\(AIGuardRuleCatalog.gateGroupName)"];
            out["proxy-groups"] = out["proxy-groups"].filter(g => g && !nmGroupNames.includes(g.name));

            const providerList = \(providersJSON);
            const hasTopProxies = \(hasTopLevelProxies ? "true" : "false") || (Array.isArray(out.proxies) && out.proxies.length > 0);
            function buildNMGroup(name, hidden) {
              const g = {
                name: name,
                type: "select",
                proxies: ["REJECT"],
                "exclude-type": "Direct|Pass|Compatible|RejectDrop",
                "default-selected": "REJECT",
                "empty-fallback": "REJECT"
              };
              if (hasTopProxies || providerList.length === 0) g["include-all-proxies"] = true;
              if (providerList.length > 0) g.use = providerList.slice();
              if (hidden) g.hidden = true;
              return g;
            }
            out["proxy-groups"].unshift(
              buildNMGroup("\(AIGuardRuleCatalog.candidateGroupName)", false),
              buildNMGroup("\(AIGuardRuleCatalog.gateGroupName)", true)
            );

            const nmListenerNames = ["\(AIGuardRuleCatalog.probeListenerName)", "\(AIGuardRuleCatalog.aiListenerName)"];
            out["listeners"] = out["listeners"].filter(l => l && !nmListenerNames.includes(l.name));
            out["listeners"].push(
              {
                name: "\(AIGuardRuleCatalog.probeListenerName)",
                type: "http",
                port: \(creds.probePort),
                listen: "127.0.0.1",
                users: [{ username: "\(escapeJSString(creds.probeUsername))", password: "\(escapeJSString(creds.probePassword))" }]
              },
              {
                name: "\(AIGuardRuleCatalog.aiListenerName)",
                type: "http",
                port: \(creds.aiPort),
                listen: "127.0.0.1",
                proxy: "\(AIGuardRuleCatalog.gateGroupName)",
                users: [{ username: "\(escapeJSString(creds.aiUsername))", password: "\(escapeJSString(creds.aiPassword))" }]
              }
            );

            const nmRules = \(rulesJSON);
            const nmRuleSet = new Set(nmRules);
            out["rules"] = nmRules.concat(out["rules"].filter(r => !nmRuleSet.has(r)));
            return out;
          };
        })();
        \(AIGuardRuleCatalog.scriptMarkerEnd)
        """
        return base + suffix
    }

    nonisolated static func unwrapVergeScriptJS(_ js: String) -> String {
        guard let beginRange = js.range(of: AIGuardRuleCatalog.scriptMarkerBegin),
              let endRange = js.range(of: AIGuardRuleCatalog.scriptMarkerEnd, range: beginRange.upperBound..<js.endIndex) else {
            return js
        }
        var prefix = String(js[..<beginRange.lowerBound])
        let suffix = String(js[endRange.upperBound...])
        while prefix.hasSuffix("\n") { prefix.removeLast() }
        return prefix + suffix
    }

    // MARK: - Helpers

    nonisolated static func extractProviderNames(fromYAML yaml: String) -> [String] {
        let lines = yaml.components(separatedBy: "\n")
        var inProviders = false
        var names: [String] = []
        for raw in lines {
            if !raw.hasPrefix(" ") && !raw.hasPrefix("\t") {
                let t = raw.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") { continue }
                if t == "proxy-providers:" || t.hasPrefix("proxy-providers: ") {
                    inProviders = true
                    continue
                }
                if inProviders { break }
            } else if inProviders {
                // Exactly 2-space indented key under proxy-providers:
                if raw.hasPrefix("  ") && !raw.hasPrefix("   ") {
                    let t = raw.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty && !t.hasPrefix("#") && t.hasSuffix(":") {
                        let key = String(t.dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                        if !key.isEmpty && !names.contains(key) {
                            names.append(key)
                        }
                    }
                }
            }
        }
        return names
    }

    private nonisolated static func runtimeHasTopLevelProxies(_ yaml: String) -> Bool {
        let lines = yaml.components(separatedBy: "\n")
        var inProxies = false
        for raw in lines {
            if !raw.hasPrefix(" ") && !raw.hasPrefix("\t") {
                let t = raw.trimmingCharacters(in: .whitespaces)
                if t == "proxies:" {
                    inProxies = true
                    continue
                }
                if inProxies && !t.isEmpty && !t.hasPrefix("#") { break }
            } else if inProxies {
                if raw.trimmingCharacters(in: .whitespaces).hasPrefix("- ") {
                    return true
                }
            }
        }
        return false
    }

    private nonisolated static func detectCurrentOverseasSeedNode(descriptor: MihomoRuntimeDescriptor) -> String {
        guard let resp = MihomoControllerClient.requestController(
            descriptor: descriptor,
            method: "GET",
            path: "/proxies",
            timeoutMs: 1200
        ), resp.statusCode == 200,
        let root = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any],
        let map = root["proxies"] as? [String: [String: Any]] else {
            return ""
        }
        // Prefer any existing AI group's resolved leaf if safe
        let aiGroupNames = map.keys.filter {
            let l = $0.lowercased()
            return l.contains("ai") || l.contains("claude") || l.contains("openai") || l.contains("gpt")
        }
        for g in aiGroupNames {
            let res = MihomoGuardController.resolveCandidateSafety(startName: g, proxiesMap: map)
            if res.safety.isSafeForGate && !res.leafName.isEmpty {
                return res.leafName
            }
        }
        return ""
    }

    private nonisolated static func discoverActiveVergeScriptPath(profilesYAMLPath: String, workDir: String) -> String? {
        guard FileManager.default.fileExists(atPath: profilesYAMLPath),
              let text = try? String(contentsOfFile: profilesYAMLPath, encoding: .utf8) else {
            return nil
        }
        var currentUID = ""
        let lines = text.components(separatedBy: "\n")
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("current:") {
                currentUID = String(t.dropFirst("current:".count)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                break
            }
        }
        guard !currentUID.isEmpty else { return nil }

        // Locate item with uid: <currentUID> and find its script: <scriptUID>
        var inTargetItem = false
        var scriptUID = ""
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- uid:") || t.hasPrefix("uid:") {
                let uid = t.replacingOccurrences(of: "- uid:", with: "")
                    .replacingOccurrences(of: "uid:", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                inTargetItem = (uid == currentUID)
                continue
            }
            if inTargetItem && t.hasPrefix("script:") {
                scriptUID = String(t.dropFirst("script:".count)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                break
            }
        }
        guard !scriptUID.isEmpty else { return nil }

        // Find file: for scriptUID
        var inScriptItem = false
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- uid:") || t.hasPrefix("uid:") {
                let uid = t.replacingOccurrences(of: "- uid:", with: "")
                    .replacingOccurrences(of: "uid:", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                inScriptItem = (uid == scriptUID)
                continue
            }
            if inScriptItem && t.hasPrefix("file:") {
                let fileName = String(t.dropFirst("file:".count)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if !fileName.isEmpty {
                    let full = "\(workDir)/profiles/\(fileName)"
                    if FileManager.default.fileExists(atPath: full) {
                        return full
                    }
                }
                break
            }
        }
        return nil
    }

    private nonisolated static func findMihomoBinary(override: String?) -> String? {
        if let override, FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let candidates = [
            "/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo",
            "/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo-alpha",
            "/opt/homebrew/bin/mihomo",
            "/usr/local/bin/mihomo",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private nonisolated static func escapeYAMLQuoted(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private nonisolated static func escapeJSString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private nonisolated static func jsonArrayLiteral(_ items: [String]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: items),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "[]"
    }
}

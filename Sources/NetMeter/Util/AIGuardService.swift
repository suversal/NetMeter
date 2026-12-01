import AppKit
import Darwin
import Foundation
@preconcurrency import UserNotifications

// MARK: - AI Guard Models

enum AIRelayHopKind: Equatable, Sendable {
    case localProxy(port: Int)          // 127.0.0.1:7897 显式代理端口
    case tunTunnel(bsdName: String)     // utun4 虚拟网卡透明接管
    case directPhysical(bsdName: String)// en0 物理网卡直连（高危暴露！）
    case localLoopbackOnly              // 仅本地模型交互 (127.0.0.1:11434)
    case standby                        // 进程驻留中，当前瞬时无外网套接字

    var badgeText: String {
        switch self {
        case .localProxy(let port): return "本地代理 :\(port)"
        case .tunTunnel(let bsd): return "TUN 隧道 (\(bsd))"
        case .directPhysical(let bsd): return "物理直连 (\(bsd))"
        case .localLoopbackOnly: return "本机回环"
        case .standby: return "驻留待命"
        }
    }

    var isSafeForOverseasAI: Bool {
        switch self {
        case .localProxy, .tunTunnel, .localLoopbackOnly, .standby:
            return true
        case .directPhysical:
            return false
        }
    }
}

struct AIWatchedProcessItem: Identifiable, Equatable, Sendable {
    var id: String { "\(pid):\(rawProcess)" }
    let pid: Int32
    var memberPIDs: [Int32] = []
    let rawProcess: String
    let displayName: String
    let roleTag: String                 // 如 "桌面客户端" / "CLI 编程代理" / "AI IDE" / "本地模型"
    let isLocalModelOnly: Bool          // Ollama / LM Studio 等纯本地服务
    let isHostProtected: Bool           // 宿主终端/当前 IDE 免冻结保护
    var isFrozenSIGSTOP: Bool           // 当前是否处于 SIGSTOP 暂停态 ("T")
    var relayHop: AIRelayHopKind
    var exitBadge: String               // 如 "🇺🇸 154.21.87.197 · 美国"
    var activeSocketCount: Int
    var directWanEndpoints: [String]    // 若非空，说明存在物理直连外联！
    var hasSplitTelemetryLeak: Bool     // 同时存在代理连接与物理直连连接
    var upRate: Double
    var downRate: Double
}

enum AIShieldActionMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case freezeSIGSTOP = "温和冻结保上下文 (SIGSTOP)"
    case terminateSIGTERM = "严格退出进程 (SIGTERM)"
    case notifyOnly = "仅系统通知告警"

    var id: String { rawValue }
}

struct AIShieldEventLog: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: InsightLevel
    let title: String
    let detail: String
}

struct AIFingerprintDimension: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let weightPoints: Int
    let earnedPoints: Int
    let statusBadge: String
    let level: InsightLevel
    let currentFact: String
    let advice: String
}

struct AIFingerprintRadarReport: Equatable, Sendable {
    var score: Int = 100
    var gradeLabel: String = "极低风险 · 环境自洽"
    var level: InsightLevel = .normal
    var dimensions: [AIFingerprintDimension] = []
}

struct AIGatewayHealthItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let providerTag: String
    let endpointURL: String
    var isChecking: Bool = false
    var reachable: Bool = false
    var ttfbMs: Double? = nil
    var httpStatus: Int = 0
    var statusLabel: String = "待探测"
    var level: InsightLevel = .normal
}

enum ProxyRuleClientFormat: String, CaseIterable, Identifiable, Sendable {
    case clashMihomo = "Clash / Mihomo"
    case surge = "Surge"
    case shadowrocket = "Shadowrocket"
    case singBox = "Sing-box"
    case quantumultX = "Quantumult X"

    var id: String { rawValue }
}

struct ClaudeCLIProxyStatus: Equatable, Sendable {
    var settingsFilePath: String = ""
    var fileExists: Bool = false
    var configuredHTTPSProxy: String = ""
    var configuredHTTPProxy: String = ""
    var backupExists: Bool = false
    var recommendedProxyURL: String = "http://127.0.0.1:7890"
    var statusMessage: String = "尚未检测"
    var isBoundProperly: Bool = false
}

struct LocalLLMExposureItem: Identifiable, Equatable, Sendable {
    var id: String { "\(pid):\(port)" }
    let pid: Int32
    let serviceName: String
    let processName: String
    let port: Int
    let bindSummary: String
    let isExposedToLAN: Bool
    let hardenCommand: String
}

// MARK: - AI Guard Core Service

@MainActor
final class AIGuardService: ObservableObject {
    // 静态线程安全冻结表：保证应用崩溃/退出/收到 SIGTERM 时 100% 恢复被 SIGSTOP 冻结的用户进程
    private nonisolated static let frozenLock = NSLock()
    private nonisolated(unsafe) static var globalFrozenPIDs: Set<Int32> = []

    nonisolated static func emergencyResumeAllFrozenProcessesSync() {
        frozenLock.lock()
        let pids = Array(globalFrozenPIDs)
        globalFrozenPIDs.removeAll()
        frozenLock.unlock()
        for pid in pids where pid > 100 {
            _ = Darwin.kill(pid, SIGCONT)
        }
    }

    private static func recordFrozenPID(_ pid: Int32) {
        frozenLock.lock()
        globalFrozenPIDs.insert(pid)
        frozenLock.unlock()
    }

    private static func removeFrozenPID(_ pid: Int32) {
        frozenLock.lock()
        globalFrozenPIDs.remove(pid)
        frozenLock.unlock()
    }

    // MARK: - Published State

    @Published var isShieldEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isShieldEnabled, forKey: "nm.aiguard.enabled")
            if !isShieldEnabled {
                resumeAllFrozenProcesses(reason: "已手动关闭防漏护航盾")
            }
        }
    }

    @Published var actionMode: AIShieldActionMode {
        didSet {
            UserDefaults.standard.set(actionMode.rawValue, forKey: "nm.aiguard.mode")
        }
    }

    @Published var wakeProtectionEnabled: Bool {
        didSet {
            UserDefaults.standard.set(wakeProtectionEnabled, forKey: "nm.aiguard.wakeGuard")
        }
    }

    @Published var isStickyIPLocked: Bool {
        didSet {
            UserDefaults.standard.set(isStickyIPLocked, forKey: "nm.aiguard.stickyLocked")
        }
    }

    @Published var lockedStickyIP: String {
        didSet {
            UserDefaults.standard.set(lockedStickyIP, forKey: "nm.aiguard.stickyIP")
        }
    }

    @Published var watchedProcesses: [AIWatchedProcessItem] = []
    @Published var frozenPIDs: Set<Int32> = []
    @Published var shieldLogs: [AIShieldEventLog] = []
    @Published var activeDangerBanner: String? = nil

    @Published var pauseUntilDate: Date? = nil
    @Published var pauseRemainingSeconds: Int = 0
    @Published var isInWakeHoldWindow: Bool = false

    @Published var fingerprintRadar: AIFingerprintRadarReport = AIFingerprintRadarReport()
    @Published var gatewayItems: [AIGatewayHealthItem] = AIGuardService.defaultGateways()
    @Published var isProbingGateways: Bool = false
    @Published var claudeCLIStatus: ClaudeCLIProxyStatus = ClaudeCLIProxyStatus()
    @Published var localLLMExposures: [LocalLLMExposureItem] = []
    @Published var selectedRuleFormat: ProxyRuleClientFormat = .clashMihomo
    @Published var verifiedAIExitIP: String = ""
    @Published var verifiedAICountryCode: String = ""
    @Published var verifiedAIColo: String = ""
    @Published var isVerifyingAIRoute: Bool = false

    private struct EstablishedSocketPair: Sendable {
        let localHost: String
        let localPort: Int
        let remoteHost: String
        let remotePort: Int
    }

    private var pauseCountdownTimer: Timer? = nil
    private var lastProcessScanTimestamp: TimeInterval = 0
    private var lastAIRouteVerifyTimestamp: TimeInterval = 0
    private var hasCompletedAIRouteCheckOnce: Bool = false
    private var cachedProcessTable: [(pid: Int32, ppid: Int32, stat: String, comm: String)] = []
    private var cachedSocketsByPID: [Int32: [EstablishedSocketPair]] = [:]
    private var lastAlertReasonKey: String = ""

    private static let restrictedRegions: Set<String> = ["CN", "HK", "MO", "RU", "BY", "IR", "KP"]

    init() {
        self.isShieldEnabled = UserDefaults.standard.bool(forKey: "nm.aiguard.enabled")
        let rawMode = UserDefaults.standard.string(forKey: "nm.aiguard.mode") ?? ""
        self.actionMode = AIShieldActionMode(rawValue: rawMode) ?? .freezeSIGSTOP
        if UserDefaults.standard.object(forKey: "nm.aiguard.wakeGuard") == nil {
            self.wakeProtectionEnabled = true
        } else {
            self.wakeProtectionEnabled = UserDefaults.standard.bool(forKey: "nm.aiguard.wakeGuard")
        }
        self.isStickyIPLocked = UserDefaults.standard.bool(forKey: "nm.aiguard.stickyLocked")
        self.lockedStickyIP = UserDefaults.standard.string(forKey: "nm.aiguard.stickyIP") ?? ""
        refreshClaudeCLIProxyStatus(discoveredPorts: [])
    }

    var badgeAlertCount: Int {
        let splitCount = watchedProcesses.filter { $0.hasSplitTelemetryLeak || !$0.relayHop.isSafeForOverseasAI }.count
        let llmExposed = localLLMExposures.filter(\.isExposedToLAN).count
        let dangerCount = activeDangerBanner != nil ? 1 : 0
        return splitCount + llmExposed + dangerCount
    }

    // MARK: - Default Gateways

    static func defaultGateways() -> [AIGatewayHealthItem] {
        [
            AIGatewayHealthItem(
                id: "anthropic",
                name: "Anthropic Claude API",
                providerTag: "Claude / Claude Code",
                endpointURL: "https://api.anthropic.com"
            ),
            AIGatewayHealthItem(
                id: "openai",
                name: "OpenAI ChatGPT Edge",
                providerTag: "ChatGPT / Codex",
                endpointURL: "https://chatgpt.com/cdn-cgi/trace"
            ),
            AIGatewayHealthItem(
                id: "cursor",
                name: "Cursor Agent Gateway",
                providerTag: "Cursor IDE",
                endpointURL: "https://api2.cursor.sh"
            ),
            AIGatewayHealthItem(
                id: "gemini",
                name: "Google Gemini API",
                providerTag: "Gemini / AI Studio",
                endpointURL: "https://generativelanguage.googleapis.com"
            ),
            AIGatewayHealthItem(
                id: "deepseek",
                name: "DeepSeek API",
                providerTag: "DeepSeek R1 / V3",
                endpointURL: "https://api.deepseek.com"
            ),
        ]
    }

    // MARK: - Pause & Sticky IP Controls

    func pauseShield(minutes: Int) {
        let target = Date().addingTimeInterval(TimeInterval(minutes * 60))
        pauseUntilDate = target
        pauseRemainingSeconds = minutes * 60
        resumeAllFrozenProcesses(reason: "进入 \(minutes) 分钟切节点暂停窗口")
        appendLog(level: .notice, title: "护航已临时暂停 \(minutes) 分钟", detail: "您可以放心切换代理节点或重启订阅，倒计时结束后将自动恢复防漏监控。")

        pauseCountdownTimer?.invalidate()
        pauseCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let until = self.pauseUntilDate else { return }
                let rem = Int(ceil(until.timeIntervalSinceNow))
                if rem <= 0 {
                    self.resumeFromPause()
                } else {
                    self.pauseRemainingSeconds = rem
                }
            }
        }
    }

    func resumeFromPause() {
        pauseCountdownTimer?.invalidate()
        pauseCountdownTimer = nil
        pauseUntilDate = nil
        pauseRemainingSeconds = 0
        appendLog(level: .normal, title: "防漏护航已恢复", detail: "临时暂停结束，重新开始监控 AI 进程三跳链路与出口围栏。")
    }

    func lockCurrentExitIP(_ ip: String) {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(".") || trimmed.contains(":") else { return }
        lockedStickyIP = trimmed
        isStickyIPLocked = true
        appendLog(level: .normal, title: "已锁定基准出口 IP", detail: "当前固定出口围栏设为 \(trimmed)，若代理自动测速跳变至其他 IP 将立即拦截。")
    }

    func unlockStickyIP() {
        isStickyIPLocked = false
        appendLog(level: .normal, title: "已解除固定 IP 锁定", detail: "允许同合规地区内更换代理节点 IP。")
    }

    // MARK: - Sleep / Wake 5s Protection Window

    func handleSystemDidWake(diagnostics: NetworkDiagnosticsService) {
        guard isShieldEnabled && wakeProtectionEnabled && pauseUntilDate == nil else { return }
        isInWakeHoldWindow = true
        appendLog(level: .notice, title: "唤醒头 5 秒防闪漏保护已激活", detail: "Mac 刚从休眠唤醒，正在等待 Wi‑Fi 与代理隧道重建完成后再放行 AI 进程。")
        freezeEligibleAIProcesses(reason: "休眠唤醒头 5 秒防直连抢跑保护")

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self else { return }
            self.isInWakeHoldWindow = false
            diagnostics.refreshNetworkAndIPs(force: true)
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if self.activeDangerBanner == nil {
                self.resumeAllFrozenProcesses(reason: "唤醒后代理出口校验正常，自动恢复续传")
            }
        }
    }

    // MARK: - Main Periodic Evaluation (Fed from AppState)

    func evaluateSnapshot(
        connections: [ActiveConnection],
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService,
        forceProcessRefresh: Bool = false
    ) {
        let now = Date().timeIntervalSince1970
        let shouldVerifyAIRoute = !isVerifyingAIRoute && (
            !hasCompletedAIRouteCheckOnce
                || (forceProcessRefresh && (now - lastAIRouteVerifyTimestamp >= 8.0))
                || (now - lastAIRouteVerifyTimestamp >= 45.0)
        )
        if shouldVerifyAIRoute {
            triggerRealAIRouteVerification(
                discoveredProxyPorts: discoveredProxyPorts,
                connections: connections,
                diagnostics: diagnostics,
                ipAudit: ipAudit
            )
        }

        let shouldScanPS = forceProcessRefresh || (now - lastProcessScanTimestamp >= 5.0)
        if shouldScanPS {
            lastProcessScanTimestamp = now
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let table = Self.scanRunningAIProcessTableSync()
                let pidSet = Set(table.map(\.pid))
                let sockMap = Self.scanEstablishedSocketsForPIDsSync(targetPIDs: pidSet)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.cachedProcessTable = table
                    self.cachedSocketsByPID = sockMap
                    self.rebuildState(
                        connections: connections,
                        discoveredProxyPorts: discoveredProxyPorts,
                        diagnostics: diagnostics,
                        ipAudit: ipAudit
                    )
                }
            }
        } else {
            rebuildState(
                connections: connections,
                discoveredProxyPorts: discoveredProxyPorts,
                diagnostics: diagnostics,
                ipAudit: ipAudit
            )
        }
    }

    private func triggerRealAIRouteVerification(
        discoveredProxyPorts: [Int],
        connections: [ActiveConnection],
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService
    ) {
        isVerifyingAIRoute = true
        lastAIRouteVerifyTimestamp = Date().timeIntervalSince1970
        let ports = discoveredProxyPorts

        Task { @MainActor [weak self] in
            let res = await Task.detached(priority: .utility) {
                Self.probeRealClaudeAndChatGPTTraceSync(hintPorts: ports)
            }.value
            guard let self else { return }
            self.isVerifyingAIRoute = false
            self.hasCompletedAIRouteCheckOnce = true
            if let res {
                self.verifiedAIExitIP = res.ip
                self.verifiedAICountryCode = res.countryCode
                self.verifiedAIColo = res.colo
            }
            self.rebuildState(
                connections: connections,
                discoveredProxyPorts: ports,
                diagnostics: diagnostics,
                ipAudit: ipAudit
            )
        }
    }

    /// 直接请求 claude.ai / chatgpt.com 的边缘 trace，100% 真实反映 TUN / 分流规则下发往 AI 平台的实际出口 IP 与国家（兼容慢 DNS 与仅 AI 分流模式）
    nonisolated private static func probeRealClaudeAndChatGPTTraceSync(
        hintPorts: [Int]
    ) -> (ip: String, countryCode: String, colo: String)? {
        let urls = [
            "https://claude.ai/cdn-cgi/trace",
            "https://chatgpt.com/cdn-cgi/trace",
        ]

        // 1. 优先尝试走默认系统路由（TUN 透明网卡或系统网络栈），给予 11.5s 充足超时穿透慢 DNS 回退
        for u in urls {
            if let hit = runTraceCurlSync(url: u, proxyArg: nil, timeoutSec: 11.5) {
                return hit
            }
        }

        // 2. 若默认栈被防火墙拦截但存在本地显式代理监听端口，回退探测本地端口
        for port in (hintPorts + [7897, 7890, 6152, 10808]) {
            let pArg = "http://127.0.0.1:\(port)"
            if let hit = runTraceCurlSync(url: "https://chatgpt.com/cdn-cgi/trace", proxyArg: pArg, timeoutSec: 6.5) {
                return hit
            }
        }
        return nil
    }

    nonisolated private static func runTraceCurlSync(
        url: String,
        proxyArg: String?,
        timeoutSec: Double
    ) -> (ip: String, countryCode: String, colo: String)? {
        var args = ["-s", "-A", "Mozilla/5.0", "--max-time", String(format: "%.1f", timeoutSec), "-4"]
        if let proxyArg {
            args += ["-x", proxyArg]
        }
        args.append(url)

        guard let out = SafeProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: args,
            timeout: timeoutSec + 1.5
        ), !out.timedOut, out.status == 0,
        let text = String(data: out.stdout, encoding: .utf8),
        text.contains("ip=") else {
            return nil
        }

        var ip = ""
        var loc = ""
        var colo = ""
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("ip=") {
                ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if line.hasPrefix("loc=") {
                loc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            } else if line.hasPrefix("colo=") {
                colo = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            }
        }
        guard ip.contains("."), !ip.hasPrefix("198.18."), !ip.hasPrefix("127.") else { return nil }
        return (ip, loc, colo)
    }

    private func rebuildState(
        connections: [ActiveConnection],
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService
    ) {
        let proxyPortsSet = Set(discoveredProxyPorts + [7890, 7897, 7891, 6152, 6153, 1080, 10808, 2080])
        let activeTunnelNames = diagnostics.activeTunnels.map(\.bsdName)
        let tunLocalIPs = Set(diagnostics.activeTunnels.map(\.ipv4).filter { !$0.isEmpty })
        let hasSocketOnTUN = cachedSocketsByPID.values.contains { list in
            list.contains {
                $0.localHost.hasPrefix("198.18.") || $0.localHost.hasPrefix("198.19.")
                    || $0.remoteHost.hasPrefix("198.18.") || $0.remoteHost.hasPrefix("198.19.")
                    || tunLocalIPs.contains($0.localHost)
            }
        }
        let hasActiveTUN = !activeTunnelNames.isEmpty
            || hasSocketOnTUN
            || (diagnostics.detectedProxyModeLabel?.uppercased().contains("TUN") == true)
        let primaryTUNName = activeTunnelNames.first(where: { $0 != "utun1024" }) ?? activeTunnelNames.first ?? "utun"

        let directIP = diagnostics.directPublicIP
        let directGeo = diagnostics.directGeoBadge?.displayText ?? "🇨🇳 本地直连"

        // 优先使用实测打到 Claude/ChatGPT 的真实隧道出口（完美兼容 TUN 全局模式与仅 AI 规则分流模式），其次回退全局代理出口
        let effectiveProxyIP: String
        let effectiveProxyGeo: String
        if !verifiedAIExitIP.isEmpty && verifiedAIExitIP != directIP {
            effectiveProxyIP = verifiedAIExitIP
            let flag = NetworkDiagnosticsService.isoCountryFlag(verifiedAICountryCode)
            let coloSuffix = verifiedAIColo.isEmpty ? "" : "(\(verifiedAIColo))"
            effectiveProxyGeo = "\(flag) \(verifiedAICountryCode)\(coloSuffix)".trimmingCharacters(in: .whitespaces)
        } else {
            effectiveProxyIP = diagnostics.proxyPublicIP
            effectiveProxyGeo = diagnostics.proxyGeoBadge?.displayText ?? ""
        }

        let hasValidProxyExit = effectiveProxyIP.contains(".")
            && effectiveProxyIP != "未开启代理"
            && effectiveProxyIP != "检测中…"
            && effectiveProxyIP != directIP

        // 1. 按进程聚合活跃连接（合并 nettop 物理连接 + lsof 实时 TUN/代理连接）
        var connsByPID: [Int32: [ActiveConnection]] = [:]
        var connsByLowerName: [String: [ActiveConnection]] = [:]
        for c in connections {
            if let pid = c.pid, pid > 0 {
                connsByPID[pid, default: []].append(c)
            }
            connsByLowerName[c.process.lowercased(), default: []].append(c)
        }

        var items: [AIWatchedProcessItem] = []
        var seenPIDs = Set<Int32>()

        for row in cachedProcessTable {
            guard let spec = Self.classifyAIProcess(comm: row.comm) else { continue }
            guard seenPIDs.insert(row.pid).inserted else { continue }
            let procConns = connsByPID[row.pid] ?? connsByLowerName[spec.matchKey] ?? []
            let lsofSocks = cachedSocketsByPID[row.pid] ?? []
            let item = buildWatchedItem(
                pid: row.pid,
                rawProcess: row.comm,
                stat: row.stat,
                spec: spec,
                conns: procConns,
                lsofSockets: lsofSocks,
                tunLocalIPs: tunLocalIPs,
                primaryTUNName: primaryTUNName,
                proxyPortsSet: proxyPortsSet,
                hasActiveTUN: hasActiveTUN,
                hasValidProxyExit: hasValidProxyExit,
                proxyIP: effectiveProxyIP,
                proxyGeo: effectiveProxyGeo,
                directIP: directIP,
                directGeo: directGeo
            )
            items.append(item)
        }

        // 补充在 nettop 活跃连接里出现但 ps 尚未扫到的瞬时 AI CLI 子进程
        for c in connections {
            let pid = c.pid ?? 0
            if pid > 0 && seenPIDs.contains(pid) { continue }
            guard let spec = Self.classifyAIProcess(comm: c.process) ?? Self.classifyAIProcess(comm: c.displayName) else { continue }
            if pid > 0 { seenPIDs.insert(pid) }
            let procConns = pid > 0 ? (connsByPID[pid] ?? [c]) : [c]
            let lsofSocks = pid > 0 ? (cachedSocketsByPID[pid] ?? []) : []
            let item = buildWatchedItem(
                pid: pid,
                rawProcess: c.process,
                stat: "",
                spec: spec,
                conns: procConns,
                lsofSockets: lsofSocks,
                tunLocalIPs: tunLocalIPs,
                primaryTUNName: primaryTUNName,
                proxyPortsSet: proxyPortsSet,
                hasActiveTUN: hasActiveTUN,
                hasValidProxyExit: hasValidProxyExit,
                proxyIP: effectiveProxyIP,
                proxyGeo: effectiveProxyGeo,
                directIP: directIP,
                directGeo: directGeo
            )
            items.append(item)
        }

        // 按应用 displayName 智能归并多进程树（如 Claude Desktop + Claude Helper、多个 Antigravity / Codex 窗口），汇总连接数、速率与全量 PIDs
        var mergedByApp: [String: AIWatchedProcessItem] = [:]
        var orderedKeys: [String] = []
        for var item in items {
            if item.memberPIDs.isEmpty { item.memberPIDs = item.pid > 0 ? [item.pid] : [] }
            let key = item.displayName
            if var existing = mergedByApp[key] {
                for mp in item.memberPIDs where !existing.memberPIDs.contains(mp) {
                    existing.memberPIDs.append(mp)
                }
                existing.activeSocketCount += item.activeSocketCount
                existing.upRate += item.upRate
                existing.downRate += item.downRate
                if item.isFrozenSIGSTOP { existing.isFrozenSIGSTOP = true }
                for ep in item.directWanEndpoints where !existing.directWanEndpoints.contains(ep) && existing.directWanEndpoints.count < 3 {
                    existing.directWanEndpoints.append(ep)
                }
                // 优先保留更具体的活跃链路跳点（直连暴露 > 本地代理/TUN > 待命）
                if !item.relayHop.isSafeForOverseasAI {
                    existing.relayHop = item.relayHop
                    existing.exitBadge = item.exitBadge
                } else if existing.relayHop == .standby || existing.relayHop == .localLoopbackOnly {
                    if item.relayHop != .standby {
                        existing.relayHop = item.relayHop
                        existing.exitBadge = item.exitBadge
                    }
                }
                let hasProxy = (existing.relayHop != .directPhysical(bsdName: "en0") && existing.relayHop != .standby) || (!item.directWanEndpoints.isEmpty && item.hasSplitTelemetryLeak)
                if !existing.directWanEndpoints.isEmpty && hasProxy && !existing.isLocalModelOnly {
                    existing.hasSplitTelemetryLeak = true
                }
                mergedByApp[key] = existing
            } else {
                mergedByApp[key] = item
                orderedKeys.append(key)
            }
        }

        var deduplicated = orderedKeys.compactMap { mergedByApp[$0] }
        deduplicated.sort { a, b in
            if a.hasSplitTelemetryLeak != b.hasSplitTelemetryLeak { return a.hasSplitTelemetryLeak }
            if a.isFrozenSIGSTOP != b.isFrozenSIGSTOP { return a.isFrozenSIGSTOP }
            if (a.activeSocketCount > 0) != (b.activeSocketCount > 0) { return a.activeSocketCount > 0 }
            return a.displayName < b.displayName
        }
        if watchedProcesses != deduplicated {
            watchedProcesses = deduplicated
        }

        // 2. 更新 6 维防封指纹雷达
        let radar = computeFingerprintRadar(
            diagnostics: diagnostics,
            ipAudit: ipAudit,
            effectiveProxyIP: effectiveProxyIP,
            effectiveProxyGeo: effectiveProxyGeo,
            hasValidProxyExit: hasValidProxyExit,
            hasActiveTUN: hasActiveTUN,
            watched: deduplicated
        )
        if fingerprintRadar != radar {
            fingerprintRadar = radar
        }

        // 3. 评估防漏盾触发条件
        evaluateShieldEnforcement(
            diagnostics: diagnostics,
            ipAudit: ipAudit,
            effectiveProxyIP: effectiveProxyIP,
            hasValidProxyExit: hasValidProxyExit,
            hasActiveTUN: hasActiveTUN,
            watched: deduplicated
        )
    }

    private func buildWatchedItem(
        pid: Int32,
        rawProcess: String,
        stat: String,
        spec: AIProcessSpec,
        conns: [ActiveConnection],
        lsofSockets: [EstablishedSocketPair],
        tunLocalIPs: Set<String>,
        primaryTUNName: String,
        proxyPortsSet: Set<Int>,
        hasActiveTUN: Bool,
        hasValidProxyExit: Bool,
        proxyIP: String,
        proxyGeo: String,
        directIP: String,
        directGeo: String
    ) -> AIWatchedProcessItem {
        var matchedProxyPort: Int? = nil
        var matchedTUNName: String? = nil
        var directBSD: String? = nil
        var directEndpoints: [String] = []
        var hasLoopback = false
        var upSum: Double = 0
        var downSum: Double = 0
        var totalExternalSockets = 0

        // A. 解析 lsof 实时 ESTABLISHED TCP 套接字（准确捕获 FlowSampler 未放入 physicalMap 的 utun 与 lo0 代理连接）
        for s in lsofSockets {
            if s.remoteHost == "127.0.0.1" || s.remoteHost == "::1" || s.remoteHost == "localhost" {
                if proxyPortsSet.contains(s.remotePort) {
                    matchedProxyPort = s.remotePort
                    totalExternalSockets += 1
                } else {
                    hasLoopback = true
                }
                continue
            }

            if s.localHost.hasPrefix("fe80:") || s.remoteHost.hasPrefix("fe80:") {
                continue
            }

            // 源 IP 为 TUN 虚拟网段 (198.18.* / utun IPv4) 或目的 IP 为 Fake-IP -> 100% 走 TUN 隧道
            if s.localHost.hasPrefix("198.18.") || s.localHost.hasPrefix("198.19.") || s.localHost.hasPrefix("28.")
                || s.remoteHost.hasPrefix("198.18.") || s.remoteHost.hasPrefix("198.19.") || s.remoteHost.hasPrefix("28.")
                || tunLocalIPs.contains(s.localHost) {
                matchedTUNName = primaryTUNName
                totalExternalSockets += 1
                continue
            }

            // 排除局域网私有地址与 Tailscale 100.64/10
            let isV6 = s.remoteHost.contains(":")
            if LANClassifier.isLANAddress(s.remoteHost, isV6: isV6) || LANClassifier.isOverlayOrCGNAT(s.remoteHost, isV6: isV6) {
                continue
            }

            totalExternalSockets += 1
            if hasActiveTUN && s.localHost.isEmpty {
                matchedTUNName = primaryTUNName
            } else {
                directBSD = "en0"
                let ep = s.remotePort > 0 ? "\(s.remoteHost):\(s.remotePort)" : s.remoteHost
                if !directEndpoints.contains(ep) && directEndpoints.count < 3 {
                    directEndpoints.append(ep)
                }
            }
        }

        // B. 合入 nettop 采样速率与补充套接字
        for c in conns {
            upSum += c.upRate
            downSum += c.downRate
            let rAddr = c.remoteAddress
            let rPort = Int(c.remotePort) ?? 0
            let iface = c.interfaceName

            if rAddr == "127.0.0.1" || rAddr == "::1" || rAddr == "localhost" {
                if proxyPortsSet.contains(rPort) {
                    matchedProxyPort = rPort
                } else {
                    hasLoopback = true
                }
                continue
            }

            if iface.hasPrefix("utun") || rAddr.hasPrefix("198.18.") || rAddr.hasPrefix("28.") {
                matchedTUNName = iface.isEmpty ? primaryTUNName : iface
                continue
            }

            let isV6 = rAddr.contains(":")
            if !c.isLAN && !LANClassifier.isOverlayOrCGNAT(rAddr, isV6: isV6) && !rAddr.isEmpty && rAddr != "*" && rAddr != "0.0.0.0" {
                if lsofSockets.isEmpty { totalExternalSockets += 1 }
                if hasActiveTUN && iface.isEmpty {
                    matchedTUNName = primaryTUNName
                } else {
                    directBSD = iface.isEmpty ? "en0" : iface
                    let ep = rPort > 0 ? "\(rAddr):\(rPort)" : rAddr
                    if !directEndpoints.contains(ep) && directEndpoints.count < 3 {
                        directEndpoints.append(ep)
                    }
                }
            }
        }

        let hasProxiedPath = (matchedProxyPort != nil || matchedTUNName != nil)
        let hasDirectWan = !directEndpoints.isEmpty && !spec.isLocalModelOnly
        let splitLeak = hasProxiedPath && hasDirectWan

        let shownExitSummary: String = {
            if hasValidProxyExit {
                return "\(proxyGeo) \(proxyIP)".trimmingCharacters(in: .whitespaces)
            }
            if isVerifyingAIRoute || diagnosticsIsStillPending(proxyIP: proxyIP) {
                return "正在核验隧道出口…"
            }
            return hasActiveTUN ? "TUN 隧道已接管" : "未检测到代理出口"
        }()

        let hop: AIRelayHopKind
        let exitText: String
        if spec.isLocalModelOnly {
            hop = .localLoopbackOnly
            exitText = "🏠 本机离线推理（零外发）"
        } else if hasDirectWan && !hasProxiedPath {
            hop = .directPhysical(bsdName: directBSD ?? "en0")
            let shownIP = directIP.contains(".") ? directIP : (directEndpoints.first ?? "直连")
            exitText = "⚠️ \(directGeo) \(shownIP)"
        } else if let port = matchedProxyPort {
            hop = .localProxy(port: port)
            exitText = shownExitSummary
        } else if let tun = matchedTUNName {
            hop = .tunTunnel(bsdName: tun)
            exitText = shownExitSummary
        } else if hasActiveTUN {
            hop = .standby
            exitText = hasValidProxyExit ? "待命 · 走 \(shownExitSummary)" : "待命 · TUN 隧道在线 (\(primaryTUNName))"
        } else if hasLoopback {
            hop = .localLoopbackOnly
            exitText = hasValidProxyExit ? "待命 · 走 \(shownExitSummary)" : "本机 IPC 待命"
        } else {
            hop = .standby
            exitText = hasValidProxyExit ? "待命 · 走 \(shownExitSummary)" : shownExitSummary
        }

        let isStopped = stat.contains("T") || frozenPIDs.contains(pid)

        return AIWatchedProcessItem(
            pid: pid,
            rawProcess: spec.shortBinary,
            displayName: spec.displayName,
            roleTag: spec.roleTag,
            isLocalModelOnly: spec.isLocalModelOnly,
            isHostProtected: spec.isHostProtected,
            isFrozenSIGSTOP: isStopped,
            relayHop: hop,
            exitBadge: exitText,
            activeSocketCount: totalExternalSockets,
            directWanEndpoints: directEndpoints,
            hasSplitTelemetryLeak: splitLeak,
            upRate: upSum,
            downRate: downSum
        )
    }

    private func diagnosticsIsStillPending(proxyIP: String) -> Bool {
        proxyIP == "检测中…" || proxyIP.isEmpty
    }

    // MARK: - Kill Switch Enforcement (SIGSTOP / SIGCONT)

    private func evaluateShieldEnforcement(
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService,
        effectiveProxyIP: String,
        hasValidProxyExit: Bool,
        hasActiveTUN: Bool,
        watched: [AIWatchedProcessItem]
    ) {
        let overseasAIActive = watched.contains { !$0.isLocalModelOnly }
        let exitCountry: String = {
            if !verifiedAICountryCode.isEmpty { return verifiedAICountryCode.uppercased() }
            return (ipAudit.globalExitProfile?.countryCode ?? "").uppercased()
        }()
        let proxyBadgeText = verifiedAICountryCode.isEmpty ? (diagnostics.proxyGeoBadge?.shortLabel ?? "") : verifiedAICountryCode

        var dangerReasons: [String] = []

        // 1. 代理掉线 / 退回国内直连：
        //    必须等待实测 Claude/ChatGPT 路由探针与系统诊断均收敛完成后再判定，杜绝冷启动或慢 DNS 期间对正常 TUN 用户误报！
        let probesSettled = !diagnostics.isRefreshingIPs
            && diagnostics.directPublicIP != "查询中…"
            && hasCompletedAIRouteCheckOnce
            && !isVerifyingAIRoute

        let confirmedDirectFallback = probesSettled
            && !hasValidProxyExit
            && (!hasActiveTUN || verifiedAIExitIP == diagnostics.directPublicIP || verifiedAICountryCode == "CN")

        if confirmedDirectFallback && overseasAIActive {
            dangerReasons.append("实测访问 Claude / ChatGPT 未走海外代理隧道（流量将直接暴露本机宽带 IP）")
        }

        // 2. 命中高危受限地区 (CN / HK / MO / RU)
        if !exitCountry.isEmpty && Self.restrictedRegions.contains(exitCountry) {
            dangerReasons.append("实测 AI 隧道出口位于受限风控地区 (\(exitCountry))")
        } else if verifiedAICountryCode.isEmpty && (proxyBadgeText.contains("香港") || proxyBadgeText.contains("澳门") || proxyBadgeText.contains("俄罗斯") || proxyBadgeText.contains("中国")) {
            dangerReasons.append("当前代理出口疑似位于受限地区 (\(proxyBadgeText))")
        }

        // 3. 固定出口围栏 (Sticky IP) 漂移检测
        if isStickyIPLocked && !lockedStickyIP.isEmpty && hasValidProxyExit && effectiveProxyIP != lockedStickyIP {
            dangerReasons.append("代理出口 IP 发生漂移（基准 \(lockedStickyIP) → 当前 \(effectiveProxyIP)）")
        }

        // 4. 遥测分裂直连泄露
        let leakingApps = watched.filter { !$0.isLocalModelOnly && ($0.hasSplitTelemetryLeak || !$0.relayHop.isSafeForOverseasAI) }
        if !leakingApps.isEmpty {
            let names = leakingApps.map(\.displayName).joined(separator: "、")
            dangerReasons.append("\(names) 存在绕过代理的物理网卡直连连接")
        }

        if let firstReason = dangerReasons.first {
            activeDangerBanner = firstReason
            if isShieldEnabled && pauseUntilDate == nil {
                if lastAlertReasonKey != firstReason {
                    lastAlertReasonKey = firstReason
                    triggerProtectionAction(reason: firstReason)
                }
            }
        } else {
            activeDangerBanner = nil
            lastAlertReasonKey = ""
            if !isInWakeHoldWindow && !frozenPIDs.isEmpty {
                resumeAllFrozenProcesses(reason: "代理出口与地区围栏已恢复安全，自动解冻续传")
            }
        }
    }

    private func triggerProtectionAction(reason: String) {
        switch actionMode {
        case .freezeSIGSTOP:
            freezeEligibleAIProcesses(reason: reason)
        case .terminateSIGTERM:
            terminateEligibleAIProcesses(reason: reason)
        case .notifyOnly:
            appendLog(level: .anomaly, title: "AI 防漏告警（仅通知模式）", detail: reason)
            postSystemNotification(title: "⚠️ AI 网络防漏告警", body: reason)
        }
    }

    func freezeEligibleAIProcesses(reason: String) {
        let myPID = getpid()
        var newlyFrozen: [String] = []
        for item in watchedProcesses where !item.isLocalModelOnly && !item.isHostProtected {
            let pids = item.memberPIDs.isEmpty ? [item.pid] : item.memberPIDs
            for pid in pids where pid > 100 && pid != myPID {
                if Darwin.kill(pid, SIGSTOP) == 0 {
                    frozenPIDs.insert(pid)
                    Self.recordFrozenPID(pid)
                    newlyFrozen.append("\(item.displayName)(\(pid))")
                }
            }
        }
        if !newlyFrozen.isEmpty {
            let summary = "已瞬间 SIGSTOP 冻结 \(newlyFrozen.joined(separator: "、"))，完整保留对话上下文，阻断异常包外发。原因：\(reason)"
            appendLog(level: .anomaly, title: "防漏盾触发冻结保护", detail: summary)
            postSystemNotification(title: "🛡️ NetMeter AI 护航已冻结保护", body: summary)
        }
    }

    private func terminateEligibleAIProcesses(reason: String) {
        let myPID = getpid()
        var terminated: [String] = []
        for item in watchedProcesses where !item.isLocalModelOnly && !item.isHostProtected {
            let pids = item.memberPIDs.isEmpty ? [item.pid] : item.memberPIDs
            for pid in pids where pid > 100 && pid != myPID {
                if Darwin.kill(pid, SIGTERM) == 0 {
                    terminated.append("\(item.displayName)(\(pid))")
                }
            }
        }
        if !terminated.isEmpty {
            let summary = "已按严格策略终止 \(terminated.joined(separator: "、"))。原因：\(reason)"
            appendLog(level: .anomaly, title: "防漏盾触发严格退出", detail: summary)
            postSystemNotification(title: "🛑 NetMeter AI 护航已紧急终止进程", body: summary)
        }
    }

    func resumeAllFrozenProcesses(reason: String) {
        var targets = frozenPIDs
        for item in watchedProcesses where item.isFrozenSIGSTOP {
            let pids = item.memberPIDs.isEmpty ? [item.pid] : item.memberPIDs
            for pid in pids where pid > 100 {
                targets.insert(pid)
            }
        }
        guard !targets.isEmpty else { return }

        var resumedCount = 0
        for pid in targets where pid > 100 {
            if Darwin.kill(pid, SIGCONT) == 0 {
                resumedCount += 1
            }
            Self.removeFrozenPID(pid)
        }
        frozenPIDs.removeAll()
        if resumedCount > 0 {
            appendLog(level: .normal, title: "已自动解冻恢复 \(resumedCount) 个 AI 进程", detail: reason)
        }
    }

    func toggleFreezeSingleProcess(_ item: AIWatchedProcessItem) {
        guard !item.isHostProtected else { return }
        let pids = (item.memberPIDs.isEmpty ? [item.pid] : item.memberPIDs).filter { $0 > 100 }
        guard !pids.isEmpty else { return }
        if item.isFrozenSIGSTOP || pids.contains(where: { frozenPIDs.contains($0) }) {
            for pid in pids {
                _ = Darwin.kill(pid, SIGCONT)
                frozenPIDs.remove(pid)
                Self.removeFrozenPID(pid)
            }
            appendLog(level: .normal, title: "手动恢复 \(item.displayName)", detail: "已向 \(pids.count) 个实例发送 SIGCONT 恢复运行。")
        } else {
            var count = 0
            for pid in pids {
                if Darwin.kill(pid, SIGSTOP) == 0 {
                    frozenPIDs.insert(pid)
                    Self.recordFrozenPID(pid)
                    count += 1
                }
            }
            if count > 0 {
                appendLog(level: .notice, title: "手动冻结 \(item.displayName)", detail: "已向 \(count) 个实例发送 SIGSTOP 暂停网络收发。")
            }
        }
    }

    // MARK: - 6-Dimension Claude / ChatGPT Fingerprint Consistency Radar

    private func computeFingerprintRadar(
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService,
        effectiveProxyIP: String,
        effectiveProxyGeo: String,
        hasValidProxyExit: Bool,
        hasActiveTUN: Bool,
        watched: [AIWatchedProcessItem]
    ) -> AIFingerprintRadarReport {
        var dims: [AIFingerprintDimension] = []

        // 维度 1：出口国家与受限地区合规 (25 分)
        let profile = ipAudit.globalExitProfile
        let cc: String = {
            if !verifiedAICountryCode.isEmpty { return verifiedAICountryCode.uppercased() }
            return (profile?.countryCode ?? "").uppercased()
        }()
        let proxyLabel = effectiveProxyGeo.isEmpty ? (diagnostics.proxyGeoBadge?.shortLabel ?? "") : effectiveProxyGeo
        let isStillVerifying = !hasValidProxyExit && (isVerifyingAIRoute || diagnostics.isRefreshingIPs || !hasCompletedAIRouteCheckOnce)

        let regionPts: Int
        let regionLvl: InsightLevel
        let regionBadge: String
        let regionFact: String
        let regionAdvice: String

        if isStillVerifying {
            regionPts = hasActiveTUN ? 22 : 15
            regionLvl = .normal
            regionBadge = hasActiveTUN ? "TUN 核验中" : "核验中…"
            regionFact = hasActiveTUN ? "检测到 TUN 透明虚拟网卡在线，正在向 Claude/ChatGPT 边缘核验实际出口…" : "正在核验 AI 隧道出口…"
            regionAdvice = "等待首次边缘出口核验完成。"
        } else if !hasValidProxyExit {
            regionPts = 0
            regionLvl = .anomaly
            regionBadge = "直连暴露"
            regionFact = "当前未走海外代理出口（公网 \(diagnostics.directPublicIP)）"
            regionAdvice = "开启代理客户端并确保 Anthropic / OpenAI 域名分流至美、日、新、英等支持地区。"
        } else if Self.restrictedRegions.contains(cc) || proxyLabel.contains("香港") || proxyLabel.contains("澳门") || proxyLabel.contains("俄罗斯") {
            regionPts = 0
            regionLvl = .anomaly
            regionBadge = "高危禁区"
            regionFact = "出口位于受限区域 (\(cc.isEmpty ? proxyLabel : cc))"
            regionAdvice = "Claude 与 OpenAI 严禁中国大陆、香港、澳门及俄罗斯 IP 访问，极易触发秒封号，请立即切换至美西/日本/新加坡节点。"
        } else {
            regionPts = 25
            regionLvl = .normal
            regionBadge = "地区合规"
            regionFact = "实测 AI 隧道出口：\(effectiveProxyGeo.isEmpty ? cc : effectiveProxyGeo) (\(effectiveProxyIP))"
            regionAdvice = "出口位于主流支持地区，建议长期固定同一州/城市节点。"
        }
        dims.append(AIFingerprintDimension(
            id: "region",
            title: "出口地区合规性",
            weightPoints: 25,
            earnedPoints: regionPts,
            statusBadge: regionBadge,
            level: regionLvl,
            currentFact: regionFact,
            advice: regionAdvice
        ))

        // 维度 2：系统时区 vs 出口 IP 时区偏移 (20 分)
        let sysTZ = TimeZone.current
        let sysOffsetHours = Double(sysTZ.secondsFromGMT()) / 3600.0
        let exitTZId = profile?.timezone ?? ""
        let exitTZ = TimeZone(identifier: exitTZId)
        let tzPts: Int
        let tzLvl: InsightLevel
        let tzBadge: String
        let tzFact: String
        let tzAdvice: String

        if let exitTZ {
            let exitOffsetHours = Double(exitTZ.secondsFromGMT()) / 3600.0
            let diffHours = abs(sysOffsetHours - exitOffsetHours)
            if diffHours <= 1.5 {
                tzPts = 20
                tzLvl = .normal
                tzBadge = "时区一致"
            } else {
                tzPts = 8
                tzLvl = .notice
                tzBadge = String(format: "跨 %.0f 小时", diffHours)
            }
            tzFact = "本机 \(sysTZ.identifier) (UTC\(formatOffset(sysOffsetHours))) vs 出口 \(exitTZId) (UTC\(formatOffset(exitOffsetHours)))"
            tzAdvice = diffHours <= 1.5
                ? "本机时区与代理落地时区高度吻合（例如日本/新加坡节点配东八/东九区），网页端指纹最自然。"
                : "网页版 Claude/ChatGPT 会通过 JS 读取系统时区，跨洲时差会增加风控权重；日常若不想改系统时区，优先用日本/新加坡节点（仅差 0~1 小时）或使用桌面/API 客户端。"
        } else {
            // 根据 proxyGeoBadge 粗略估算日本/新加坡 vs 欧美
            let isAsianClose = proxyLabel.contains("日本") || proxyLabel.contains("新加坡") || proxyLabel.contains("台湾") || proxyLabel.contains("韩国")
            tzPts = isAsianClose ? 18 : 12
            tzLvl = isAsianClose ? .normal : .notice
            tzBadge = isAsianClose ? "邻近时区" : "待深查时区"
            tzFact = "本机 \(sysTZ.identifier) (UTC\(formatOffset(sysOffsetHours))) · 出口 \(proxyLabel.isEmpty ? "待体检确认" : proxyLabel)"
            tzAdvice = "点击「IP 体检 → 一键全面体检」可精确比对出口城市 IANA 时区。"
        }
        dims.append(AIFingerprintDimension(
            id: "timezone",
            title: "系统时区与出口时差",
            weightPoints: 20,
            earnedPoints: tzPts,
            statusBadge: tzBadge,
            level: tzLvl,
            currentFact: tzFact,
            advice: tzAdvice
        ))

        // 维度 3：系统首选语言 vs 出口特征 (10 分)
        let prefLang = Locale.preferredLanguages.first ?? "zh-Hans-CN"
        let isChineseLocale = prefLang.lowercased().hasPrefix("zh")
        let langPts = isChineseLocale ? 7 : 10
        dims.append(AIFingerprintDimension(
            id: "locale",
            title: "系统语言与浏览器 Accept-Language",
            weightPoints: 10,
            earnedPoints: langPts,
            statusBadge: isChineseLocale ? "中文环境" : "英文/国际",
            level: .normal,
            currentFact: "首选语言：\(prefLang)",
            advice: isChineseLocale
                ? "单独使用中文系统不会导致封号，但在注册新账号或申诉时建议浏览器无痕窗口将语言设为 en-US 并关闭定位权限。"
                : "系统语言与国际环境一致。"
        ))

        // 维度 4：IP 血统、机房属性与黑名单纯净度 (20 分)
        let deep = ipAudit.deepIntelReport
        let bl = ipAudit.blacklistReport
        var purityPts = 16
        var purityBadge = "待深查"
        var purityLvl: InsightLevel = .normal
        var purityFact = "等待运行 IP 纯净度扫描"
        var purityAdvice = "机房广播 IP 若被数千人共用极易连坐封号；独享原生 IP 或纯净双栈 ISP 最稳。"

        if let p = profile {
            purityPts = 20
            if p.isHostingDatacenter { purityPts -= 5 }
            if p.isProxyFlagged { purityPts -= 4 }
            if bl.isCompleted && bl.hitCount > 0 { purityPts -= min(10, bl.hitCount * 5) }
            if deep.isCompleted && deep.isWarpRelay { purityPts -= 3 }
            purityPts = max(0, purityPts)
            purityLvl = purityPts >= 15 ? .normal : (purityPts >= 9 ? .notice : .anomaly)
            purityBadge = p.isHostingDatacenter ? (bl.hitCount == 0 ? "纯净机房" : "黑名单命中") : "原生住宅 ISP"
            purityFact = "\(p.asn) · \(p.ipTypeBadge)" + (bl.isCompleted ? " · RBL \(bl.hitCount)/\(bl.nodes.count) 命中" : "")
            purityAdvice = purityPts >= 15
                ? "当前出口黑名单干净，无明显滥用污染。"
                : "当前节点为共享机房或存在黑名单记录，网页端使用 Claude Pro 建议换用独享家宽/双 ISP 静态节点。"
        }
        dims.append(AIFingerprintDimension(
            id: "purity",
            title: "IP 血统与反欺诈纯净度",
            weightPoints: 20,
            earnedPoints: purityPts,
            statusBadge: purityBadge,
            level: purityLvl,
            currentFact: purityFact,
            advice: purityAdvice
        ))

        // 维度 5：WebRTC / DNS / 遥测分裂零泄漏 (15 分)
        let webrtcLeak = ipAudit.webrtcReport.isCompleted && ipAudit.webrtcReport.level == .anomaly
        let splitLeak = watched.contains { !$0.isLocalModelOnly && ($0.hasSplitTelemetryLeak || !$0.relayHop.isSafeForOverseasAI) }
        let leakPts: Int
        let leakLvl: InsightLevel
        let leakBadge: String
        if splitLeak || webrtcLeak {
            leakPts = 0
            leakLvl = .anomaly
            leakBadge = splitLeak ? "进程直连泄漏" : "WebRTC 泄漏"
        } else {
            leakPts = 15
            leakLvl = .normal
            leakBadge = "零旁路泄漏"
        }
        dims.append(AIFingerprintDimension(
            id: "leak",
            title: "WebRTC 与附属遥测防泄漏",
            weightPoints: 15,
            earnedPoints: leakPts,
            statusBadge: leakBadge,
            level: leakLvl,
            currentFact: splitLeak
                ? "发现 AI 进程存在物理网卡直连旁路！"
                : (webrtcLeak ? "UDP STUN 暴露真实宽带公网 IP！" : "未发现 AI 进程直连旁路或 STUN 真实 IP 暴露"),
            advice: "务必将 statsig.com / sentry.io / intercom.io 等遥测域名一并纳入同一个 AI 固定代理组，切勿直连。"
        ))

        // 维度 6：多源出口固定性 Sticky Session (10 分)
        let overseasIPs = Set(
            ipAudit.multiSources
                .filter { !$0.scopeLabel.contains("国内") && $0.ip.contains(".") }
                .map(\.ip)
        )
        let stickyPts: Int
        let stickyLvl: InsightLevel
        let stickyBadge: String
        if overseasIPs.count > 1 {
            stickyPts = 2
            stickyLvl = .anomaly
            stickyBadge = "多出口跳变 (\(overseasIPs.count) IP)"
        } else {
            stickyPts = 10
            stickyLvl = .normal
            stickyBadge = isStickyIPLocked ? "已锁定围栏" : "单一固定出口"
        }
        dims.append(AIFingerprintDimension(
            id: "sticky",
            title: "会话出口固定性 (Sticky IP)",
            weightPoints: 10,
            earnedPoints: stickyPts,
            statusBadge: stickyBadge,
            level: stickyLvl,
            currentFact: overseasIPs.count > 1
                ? "海外探测命中 \(overseasIPs.count) 个不同出口 IP（疑似开启了自动测速负载均衡）"
                : (isStickyIPLocked ? "已启用固定出口围栏：\(lockedStickyIP)" : "当前海外连接保持单一出口 IP"),
            advice: "Claude / ChatGPT 最忌讳同一会话中途跳 IP！请勿对 AI 规则组使用 url-test 自动切换或负载均衡，应手动固定单节点。"
        ))

        let total = max(0, min(100, dims.reduce(0) { $0 + $1.earnedPoints }))
        let overallLevel: InsightLevel = total >= 82 ? .normal : (total >= 58 ? .notice : .anomaly)
        let grade: String
        if total >= 88 {
            grade = "安全稳固 · 极低封号风险"
        } else if total >= 72 {
            grade = "基本合规 · 存在跨时区或机房特征"
        } else if total >= 55 {
            grade = "中度风险 · 建议固定专线并排查分流"
        } else {
            grade = "高危预警 · 极易触发风控拦截或封号"
        }

        return AIFingerprintRadarReport(
            score: total,
            gradeLabel: grade,
            level: overallLevel,
            dimensions: dims
        )
    }

    private func formatOffset(_ hours: Double) -> String {
        if abs(hours.rounded() - hours) < 0.05 {
            return String(format: "%+d", Int(hours.rounded()))
        }
        return String(format: "%+.1f", hours)
    }

    // MARK: - AI Gateway Streaming Health (TTFB)

    func runGatewayHealthProbe() {
        guard !isProbingGateways else { return }
        isProbingGateways = true
        for idx in gatewayItems.indices {
            gatewayItems[idx].isChecking = true
        }

        let snapshotTargets = gatewayItems
        Task {
            var results: [AIGatewayHealthItem] = snapshotTargets
            await withTaskGroup(of: (Int, AIGatewayHealthItem).self) { group in
                for (idx, item) in snapshotTargets.enumerated() {
                    group.addTask {
                        let updated = await Self.probeSingleGateway(item)
                        return (idx, updated)
                    }
                }
                for await (idx, updated) in group {
                    results[idx] = updated
                }
            }
            let finalItems = results
            await MainActor.run {
                self.gatewayItems = finalItems
                self.isProbingGateways = false
            }
        }
    }

    private nonisolated static func probeSingleGateway(_ base: AIGatewayHealthItem) async -> AIGatewayHealthItem {
        var out = base
        out.isChecking = false
        guard let url = URL(string: base.endpointURL) else {
            out.statusLabel = "URL 无效"
            out.level = .anomaly
            return out
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 12.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) NetMeter/3.5", forHTTPHeaderField: "User-Agent")

        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let (data, resp) = try await session.data(for: req)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
            let bodySnippet = String(data: data.prefix(512), encoding: .utf8)?.lowercased() ?? ""

            out.ttfbMs = ms
            out.httpStatus = code

            if code == 403 && (bodySnippet.contains("unsupported_country") || bodySnippet.contains("forbidden") && bodySnippet.contains("country")) {
                out.reachable = false
                out.statusLabel = "地区受限 (403)"
                out.level = .anomaly
            } else if (200...499).contains(code) {
                // 对 API 根路径而言，401 / 404 / 421 / 200 均证明 TLS 握手与反向代理网关毫秒级直通！
                out.reachable = true
                if ms < 350 {
                    out.statusLabel = String(format: "流式极速 %.0f ms", ms)
                    out.level = .normal
                } else if ms < 900 {
                    out.statusLabel = String(format: "可用 %.0f ms", ms)
                    out.level = .normal
                } else {
                    out.statusLabel = String(format: "首包偏慢 %.0f ms", ms)
                    out.level = .notice
                }
            } else {
                out.reachable = false
                out.statusLabel = "网关异常 (\(code))"
                out.level = .notice
            }
        } catch {
            out.reachable = false
            out.ttfbMs = nil
            out.statusLabel = "连接超时 / 阻断"
            out.level = .anomaly
        }
        return out
    }

    // MARK: - Claude CLI (~/.claude/settings.json) Proxy Inspector & Safe Writer

    func refreshClaudeCLIProxyStatus(discoveredPorts: [Int], hasActiveTUN: Bool = false) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")
        let backupURL = claudeDir.appendingPathComponent("settings.json.netmeter.bak")

        let preferredPort = discoveredPorts.first ?? 7897
        let recommended = "http://127.0.0.1:\(preferredPort)"

        var st = ClaudeCLIProxyStatus(
            settingsFilePath: settingsURL.path,
            fileExists: FileManager.default.fileExists(atPath: settingsURL.path),
            configuredHTTPSProxy: "",
            configuredHTTPProxy: "",
            backupExists: FileManager.default.fileExists(atPath: backupURL.path),
            recommendedProxyURL: recommended,
            statusMessage: "",
            isBoundProperly: false
        )

        if st.fileExists,
           let data = try? Data(contentsOf: settingsURL),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let env = root["env"] as? [String: Any] {
            st.configuredHTTPSProxy = (env["HTTPS_PROXY"] as? String) ?? (env["https_proxy"] as? String) ?? ""
            st.configuredHTTPProxy = (env["HTTP_PROXY"] as? String) ?? (env["http_proxy"] as? String) ?? ""
        }

        if !st.configuredHTTPSProxy.isEmpty {
            st.isBoundProperly = true
            st.statusMessage = "已显式绑定 HTTPS_PROXY = \(st.configuredHTTPSProxy)（即便未开 TUN 也不会直连泄漏）"
        } else if hasActiveTUN {
            st.isBoundProperly = true
            st.statusMessage = "当前已开启 TUN 虚拟网卡透明接管终端流量；如需防止日后关闭 TUN 时终端 claude 直连侧漏，也可可选写入显式代理作为双保险。"
        } else {
            st.isBoundProperly = false
            st.statusMessage = "未在 ~/.claude/settings.json 配置显式代理，且当前未开启 TUN 模式，终端里的 claude 命令会直接走本机宽带裸连！"
        }

        claudeCLIStatus = st
    }

    func applyClaudeCLIProxyBinding(proxyURL: String) {
        let trimmed = proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("socks5://") else { return }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")
        let backupURL = claudeDir.appendingPathComponent("settings.json.netmeter.bak")

        do {
            try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
            var root: [String: Any] = [:]
            if FileManager.default.fileExists(atPath: settingsURL.path) {
                let rawData = try Data(contentsOf: settingsURL)
                if !FileManager.default.fileExists(atPath: backupURL.path) {
                    try? rawData.write(to: backupURL, options: .atomic)
                }
                if let parsed = try JSONSerialization.jsonObject(with: rawData) as? [String: Any] {
                    root = parsed
                }
            }
            var env = (root["env"] as? [String: Any]) ?? [:]
            env["HTTPS_PROXY"] = trimmed
            env["HTTP_PROXY"] = trimmed
            root["env"] = env

            let outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try outData.write(to: settingsURL, options: .atomic)
            appendLog(level: .normal, title: "已加固 Claude CLI 代理绑定", detail: "已安全写入 \(settingsURL.path) 并保留原配置备份。")
            refreshClaudeCLIProxyStatus(discoveredPorts: [])
        } catch {
            appendLog(level: .anomaly, title: "写入 Claude CLI 配置失败", detail: error.localizedDescription)
        }
    }

    func restoreClaudeCLIBackup() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")
        let backupURL = claudeDir.appendingPathComponent("settings.json.netmeter.bak")
        guard FileManager.default.fileExists(atPath: backupURL.path) else { return }
        do {
            let bak = try Data(contentsOf: backupURL)
            try bak.write(to: settingsURL, options: .atomic)
            try? FileManager.default.removeItem(at: backupURL)
            appendLog(level: .normal, title: "已回滚 ~/.claude/settings.json", detail: "已恢复绑定前的原始配置文件。")
            refreshClaudeCLIProxyStatus(discoveredPorts: [])
        } catch {
            appendLog(level: .anomaly, title: "回滚失败", detail: error.localizedDescription)
        }
    }

    // MARK: - Local LLM / MCP LAN Port Exposure Scanner

    func scanLocalLLMExposuresAsync() {
        ListeningPortsScanner.scanAsync { [weak self] allPorts in
            guard let self else { return }
            let knownLLMPorts: [Int: (name: String, fixCmd: String)] = [
                11434: ("Ollama 本地大模型 API", "launchctl setenv OLLAMA_HOST 127.0.0.1:11434"),
                1234: ("LM Studio 本地推理服务", "在 LM Studio -> Developer -> 关闭 Serve on Local Network"),
                8000: ("vLLM / FastAPI 推理端口", "启动参数添加 --host 127.0.0.1"),
                8188: ("ComfyUI 绘图工作流", "启动参数移除 --listen 0.0.0.0，改为 --listen 127.0.0.1"),
                7860: ("Gradio / WebUI 推理面板", "关闭 share=True 与 server_name='0.0.0.0'"),
                3000: ("OpenWebUI / MCP 本地网关", "Docker 映射改为 -p 127.0.0.1:3000:3000"),
            ]

            var found: [LocalLLMExposureItem] = []
            for p in allPorts {
                let lowerProc = p.rawProcess.lowercased()
                let isAIPort = knownLLMPorts[p.port] != nil
                    || lowerProc.contains("ollama")
                    || lowerProc.contains("lmstudio")
                    || lowerProc.contains("llama")
                    || lowerProc.contains("mlx")
                guard isAIPort else { continue }
                let meta = knownLLMPorts[p.port] ?? ("本地 AI 服务 (:\(p.port))", "建议仅绑定 127.0.0.1 回环地址")
                found.append(LocalLLMExposureItem(
                    pid: p.pid,
                    serviceName: meta.name,
                    processName: p.displayName,
                    port: p.port,
                    bindSummary: p.bindSummary,
                    isExposedToLAN: p.isExposedToLAN,
                    hardenCommand: meta.fixCmd
                ))
            }
            self.localLLMExposures = found.sorted { ($0.isExposedToLAN ? 0 : 1) < ($1.isExposedToLAN ? 0 : 1) }
        }
    }

    // MARK: - 5-Client Anti-Ban Proxy Rule Snippet Generator

    nonisolated static func generateAntiBanRules(format: ProxyRuleClientFormat, groupName: String = "AI-Sticky") -> String {
        switch format {
        case .clashMihomo:
            return """
            # NetMeter AI 防封加固规则片段（Clash / Mihomo）
            # 1. 请创建一个 manual 手动固定单节点策略组（切勿用 url-test 自动跳 IP）：
            # proxy-groups:
            #   - name: \(groupName)
            #     type: select
            #     proxies: [🇺🇸 固定美西原生节点]

            rules:
              # 阻断 AI 站点 HTTP/3 QUIC (UDP 443)，强制走稳定 TCP TLS 防 UDP 绕过与断流
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,anthropic.com)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,claude.ai)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,openai.com)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,chatgpt.com)),REJECT
              # 阻断常见 WebRTC STUN 端口防真实宽带 IP 侧漏
              - DST-PORT,3478,REJECT
              - DST-PORT,19302,REJECT
              # 核心 AI 与附属风控遥测统一锁定同一出口（杜绝遥测直连分裂）
              - DOMAIN-SUFFIX,anthropic.com,\(groupName)
              - DOMAIN-SUFFIX,claude.ai,\(groupName)
              - DOMAIN-SUFFIX,claudeusercontent.com,\(groupName)
              - DOMAIN-SUFFIX,openai.com,\(groupName)
              - DOMAIN-SUFFIX,chatgpt.com,\(groupName)
              - DOMAIN-SUFFIX,oaistatic.com,\(groupName)
              - DOMAIN-SUFFIX,oaiusercontent.com,\(groupName)
              - DOMAIN-SUFFIX,cursor.sh,\(groupName)
              - DOMAIN-SUFFIX,cursor.com,\(groupName)
              - DOMAIN-SUFFIX,statsig.com,\(groupName)
              - DOMAIN-SUFFIX,featuregates.org,\(groupName)
              - DOMAIN-SUFFIX,intercom.io,\(groupName)
              - DOMAIN-SUFFIX,sentry.io,\(groupName)
              - DOMAIN-SUFFIX,stripe.com,\(groupName)
            """
        case .surge:
            return """
            # NetMeter AI 防封加固规则片段（Surge）
            [Rule]
            PROTOCOL,QUIC,REJECT-NO-DROP
            DEST-PORT,3478,REJECT
            DEST-PORT,19302,REJECT
            DOMAIN-SUFFIX,anthropic.com,\(groupName)
            DOMAIN-SUFFIX,claude.ai,\(groupName)
            DOMAIN-SUFFIX,claudeusercontent.com,\(groupName)
            DOMAIN-SUFFIX,openai.com,\(groupName)
            DOMAIN-SUFFIX,chatgpt.com,\(groupName)
            DOMAIN-SUFFIX,oaistatic.com,\(groupName)
            DOMAIN-SUFFIX,cursor.sh,\(groupName)
            DOMAIN-SUFFIX,statsig.com,\(groupName)
            DOMAIN-SUFFIX,featuregates.org,\(groupName)
            DOMAIN-SUFFIX,intercom.io,\(groupName)
            DOMAIN-SUFFIX,sentry.io,\(groupName)
            """
        case .shadowrocket:
            return """
            # NetMeter AI 防封加固规则片段（Shadowrocket）
            DEST-PORT,3478,REJECT
            DEST-PORT,19302,REJECT
            DOMAIN-SUFFIX,anthropic.com,\(groupName)
            DOMAIN-SUFFIX,claude.ai,\(groupName)
            DOMAIN-SUFFIX,openai.com,\(groupName)
            DOMAIN-SUFFIX,chatgpt.com,\(groupName)
            DOMAIN-SUFFIX,cursor.sh,\(groupName)
            DOMAIN-SUFFIX,statsig.com,\(groupName)
            DOMAIN-SUFFIX,featuregates.org,\(groupName)
            DOMAIN-SUFFIX,intercom.io,\(groupName)
            DOMAIN-SUFFIX,sentry.io,\(groupName)
            """
        case .singBox:
            return """
            {
              "route": {
                "rules": [
                  {
                    "network": "udp",
                    "port": [443, 3478, 19302],
                    "domain_suffix": ["anthropic.com", "claude.ai", "openai.com", "chatgpt.com"],
                    "action": "reject"
                  },
                  {
                    "domain_suffix": [
                      "anthropic.com", "claude.ai", "claudeusercontent.com",
                      "openai.com", "chatgpt.com", "oaistatic.com",
                      "cursor.sh", "statsig.com", "featuregates.org", "intercom.io", "sentry.io"
                    ],
                    "outbound": "\(groupName)"
                  }
                ]
              }
            }
            """
        case .quantumultX:
            return """
            ; NetMeter AI 防封加固规则片段（Quantumult X）
            host-suffix, anthropic.com, \(groupName)
            host-suffix, claude.ai, \(groupName)
            host-suffix, openai.com, \(groupName)
            host-suffix, chatgpt.com, \(groupName)
            host-suffix, cursor.sh, \(groupName)
            host-suffix, statsig.com, \(groupName)
            host-suffix, featuregates.org, \(groupName)
            host-suffix, intercom.io, \(groupName)
            host-suffix, sentry.io, \(groupName)
            """
        }
    }

    // MARK: - Helpers & Process Classification

    private struct AIProcessSpec: Sendable {
        let matchKey: String
        let shortBinary: String
        let displayName: String
        let roleTag: String
        let isLocalModelOnly: Bool
        let isHostProtected: Bool
    }

    nonisolated private static func classifyAIProcess(comm: String) -> AIProcessSpec? {
        let base = (comm as NSString).lastPathComponent
        let lower = base.lowercased()
        let fullLower = comm.lowercased()

        // 排除与 AI 无关的系统守护进程与终端补全缓存
        if lower.contains("cloudd") || lower.contains("cloudphotod") || lower.contains("apple") || lower.contains("gitstatus") {
            return nil
        }

        // Claude Desktop 及其 Electron Helper 网络子进程 + Claude Code CLI
        if lower == "claude" || lower == "claude-code" || lower.hasPrefix("claude helper") || fullLower.contains("/claude.app/") {
            if comm.contains(".app/") || lower.hasPrefix("claude helper") {
                return AIProcessSpec(matchKey: "claude", shortBinary: "Claude", displayName: "Claude Desktop", roleTag: "桌面客户端", isLocalModelOnly: false, isHostProtected: false)
            }
            return AIProcessSpec(matchKey: "claude", shortBinary: "claude", displayName: "Claude Code CLI", roleTag: "CLI 编程代理", isLocalModelOnly: false, isHostProtected: false)
        }
        // ChatGPT Desktop 及其附属进程
        if lower == "chatgpt" || fullLower.contains("/chatgpt.app/") {
            return AIProcessSpec(matchKey: "chatgpt", shortBinary: "ChatGPT", displayName: "ChatGPT Desktop", roleTag: "桌面客户端", isLocalModelOnly: false, isHostProtected: false)
        }
        // OpenAI Codex CLI（兼容 ps 75 列截断 @openai/cod）
        if lower == "codex" || fullLower.contains("@openai/cod") || fullLower.contains("codex-runtimes") {
            return AIProcessSpec(matchKey: "codex", shortBinary: "codex", displayName: "OpenAI Codex CLI", roleTag: "CLI 编程代理", isLocalModelOnly: false, isHostProtected: false)
        }
        // Grok CLI
        if lower == "grok" {
            return AIProcessSpec(matchKey: "grok", shortBinary: "grok", displayName: "Grok CLI", roleTag: "CLI 编程代理", isLocalModelOnly: false, isHostProtected: false)
        }
        // Cursor 及其 Electron Helper 网络子进程
        if lower == "cursor" || lower.hasPrefix("cursor helper") || fullLower.contains("/cursor.app/") {
            return AIProcessSpec(matchKey: "cursor", shortBinary: "Cursor", displayName: "Cursor", roleTag: "AI IDE", isLocalModelOnly: false, isHostProtected: false)
        }
        // Windsurf 及其 Electron Helper 网络子进程
        if lower == "windsurf" || lower.hasPrefix("windsurf helper") || fullLower.contains("/windsurf.app/") {
            return AIProcessSpec(matchKey: "windsurf", shortBinary: "Windsurf", displayName: "Windsurf", roleTag: "AI IDE", isLocalModelOnly: false, isHostProtected: false)
        }
        if lower == "antigravity" || lower == "agy" {
            return AIProcessSpec(matchKey: lower, shortBinary: "agy", displayName: "Antigravity", roleTag: "AI Agent (宿主免冻结)", isLocalModelOnly: false, isHostProtected: true)
        }
        if lower == "aider" {
            return AIProcessSpec(matchKey: "aider", shortBinary: "aider", displayName: "Aider CLI", roleTag: "CLI 编程代理", isLocalModelOnly: false, isHostProtected: false)
        }
        if lower.contains("cherry studio") || lower == "cherrystudio" || fullLower.contains("/cherry studio.app/") {
            return AIProcessSpec(matchKey: lower, shortBinary: "CherryStudio", displayName: "Cherry Studio", roleTag: "聚合客户端", isLocalModelOnly: false, isHostProtected: false)
        }
        if lower == "chatbox" || fullLower.contains("/chatbox.app/") {
            return AIProcessSpec(matchKey: "chatbox", shortBinary: "Chatbox", displayName: "Chatbox", roleTag: "聚合客户端", isLocalModelOnly: false, isHostProtected: false)
        }
        if lower == "ollama" {
            return AIProcessSpec(matchKey: "ollama", shortBinary: "ollama", displayName: "Ollama", roleTag: "本地大模型", isLocalModelOnly: true, isHostProtected: true)
        }
        if lower.contains("lm studio") || lower == "lmstudio" {
            return AIProcessSpec(matchKey: lower, shortBinary: "LMStudio", displayName: "LM Studio", roleTag: "本地大模型", isLocalModelOnly: true, isHostProtected: true)
        }
        return nil
    }

    /// 扫描指定 AI 进程集合当前的 ESTABLISHED TCP 连接（直接从内核读取真实源/目的地址，100% 识别 198.18.* TUN 隧道与 127.0.0.1 代理端口）
    nonisolated private static func scanEstablishedSocketsForPIDsSync(targetPIDs: Set<Int32>) -> [Int32: [EstablishedSocketPair]] {
        guard !targetPIDs.isEmpty else { return [:] }
        guard let out = SafeProcessRunner.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-iTCP", "-sTCP:ESTABLISHED", "-F", "pn"],
            timeout: 2.5
        ), !out.timedOut,
        let text = String(data: out.stdout, encoding: .utf8), !text.isEmpty else {
            return [:]
        }

        var map: [Int32: [EstablishedSocketPair]] = [:]
        var curPID: Int32 = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            guard let prefix = raw.first else { continue }
            let body = String(raw.dropFirst())
            if prefix == "p" {
                curPID = Int32(body) ?? 0
            } else if prefix == "n", targetPIDs.contains(curPID) {
                // 格式：198.18.0.1:64493->198.18.0.236:443 或 [fe80::1]:123->[fe80::2]:456
                let parts = body.components(separatedBy: "->")
                guard parts.count == 2,
                      let lhs = splitHostPort(parts[0]),
                      let rhs = splitHostPort(parts[1]) else { continue }
                map[curPID, default: []].append(EstablishedSocketPair(
                    localHost: lhs.host,
                    localPort: lhs.port,
                    remoteHost: rhs.host,
                    remotePort: rhs.port
                ))
            }
        }
        return map
    }

    nonisolated private static func splitHostPort(_ endpoint: String) -> (host: String, port: Int)? {
        if endpoint.hasPrefix("["), let closeIdx = endpoint.firstIndex(of: "]") {
            let host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<closeIdx])
            let after = endpoint[endpoint.index(after: closeIdx)...]
            let port = after.hasPrefix(":") ? (Int(after.dropFirst()) ?? 0) : 0
            return (host, port)
        }
        guard let colonIdx = endpoint.lastIndex(of: ":") else { return nil }
        let host = String(endpoint[..<colonIdx])
        let port = Int(endpoint[endpoint.index(after: colonIdx)...]) ?? 0
        return (host, port)
    }

    nonisolated private static func scanRunningAIProcessTableSync() -> [(pid: Int32, ppid: Int32, stat: String, comm: String)] {
        guard let out = SafeProcessRunner.run(
            executable: "/bin/ps",
            arguments: ["-axo", "pid=,ppid=,stat=,comm="],
            timeout: 2.5
        ), !out.timedOut,
        let text = String(data: out.stdout, encoding: .utf8), !text.isEmpty else {
            return []
        }

        var rows: [(pid: Int32, ppid: Int32, stat: String, comm: String)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 4,
                  let pid = Int32(parts[0]),
                  let ppid = Int32(parts[1]) else { continue }
            let stat = String(parts[2])
            let comm = String(parts[3])
            if classifyAIProcess(comm: comm) != nil {
                rows.append((pid, ppid, stat, comm))
            }
        }
        return rows
    }

    private func appendLog(level: InsightLevel, title: String, detail: String) {
        let entry = AIShieldEventLog(timestamp: Date(), level: level, title: title, detail: detail)
        shieldLogs.insert(entry, at: 0)
        if shieldLogs.count > 25 {
            shieldLogs.removeLast(shieldLogs.count - 25)
        }
    }

    private func postSystemNotification(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let req = UNNotificationRequest(identifier: "nm.aiguard.\(UUID().uuidString)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
    }
}

import AppKit
import Darwin
import Foundation
import Network
@preconcurrency import UserNotifications

// MARK: - AI Exit Observation & Diagnostic Models

enum AIRelayHopKind: Equatable, Sendable {
    case localProxy(port: Int)          // 观察到连接本机端口 127.0.0.1:7897
    case tunTunnel(bsdName: String)     // 观察到连接经虚拟网卡 / Fake-IP
    case directPhysical(bsdName: String)// 观察到物理网卡公网直连
    case unknownEndpoint                // 仅见端点，无法确认出站网卡
    case standby                        // 当前采样时刻无活跃外网连接

    var badgeText: String {
        switch self {
        case .localProxy(let port): return "本地代理 :\(port)"
        case .tunTunnel: return "经 TUN 代理"
        case .directPhysical(let bsd): return "直连出海 (\(bsd))"
        case .unknownEndpoint: return "通道待确认"
        case .standby: return "当前待命"
        }
    }

    var technicalDetail: String {
        switch self {
        case .localProxy(let port): return "进程连接本机代理端口 127.0.0.1:\(port)"
        case .tunTunnel(let bsd): return "流量经虚拟网卡 \(bsd) 接管转发"
        case .directPhysical(let bsd): return "观察到经物理网卡 \(bsd) 直接出网，可能存在绕过代理风险"
        case .unknownEndpoint: return "仅观察到外连端点，暂无法确认出站网卡"
        case .standby: return "当前采样时刻无活跃外网连接"
        }
    }

    var isSafeForOverseasAI: Bool {
        switch self {
        case .localProxy, .tunTunnel, .standby:
            return true
        case .directPhysical, .unknownEndpoint:
            return false
        }
    }
}

struct AIWatchedProcessItem: Identifiable, Equatable, Sendable {
    var id: String { displayName }
    let pid: Int32
    let instanceCount: Int
    let rawProcess: String
    let displayName: String
    let roleTag: String
    let isLocalInferenceProduct: Bool
    var relayHop: AIRelayHopKind
    var exitBadge: String
    var activeSocketCount: Int
    var directWanEndpoints: [String]
    var hasSplitTelemetryLeak: Bool
    var upRate: Double
    var downRate: Double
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
    var isEvaluated: Bool = false
    var score: Int = 0
    var gradeLabel: String = "正在检测出口与环境…"
    var level: InsightLevel = .notice
    var dimensions: [AIFingerprintDimension] = []
}

struct AIShieldEventLog: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: InsightLevel
    let title: String
    let detail: String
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
    var statusLabel: String = "尚未测试"
    var level: InsightLevel = .notice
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
    var maskedHTTPSProxy: String = ""
    var maskedHTTPProxy: String = ""
    var backupExists: Bool = false
    var recommendedProxyURL: String = "http://127.0.0.1:7890"
    var statusMessage: String = "尚未检查"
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

// MARK: - AI Exit Observation & Reminder Service (Honest Boundary · Event-Driven · Off-Main 120Hz)

@MainActor
final class AIGuardService: ObservableObject {
    /// 兼容旧版信号退出钩子（现已彻底停用 SIGSTOP/SIGTERM 信号控制，此函数保持安全空操作）
    nonisolated static func emergencyResumeAllFrozenProcessesSync() {}

    // MARK: - Published State (窄变更提交，避免每秒广播重绘)

    /// 是否开启出口异常与变动系统通知提醒
    @Published var isShieldEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isShieldEnabled, forKey: "nm.aiguard.enabled")
            recomputeDerivedAlertState()
        }
    }

    /// 节点、代理配置或网络路由变动时自动发起出口复测（默认开启）
    @Published var autoReprobeOnNetworkChange: Bool {
        didSet {
            UserDefaults.standard.set(autoReprobeOnNetworkChange, forKey: "nm.aiguard.autoReprobeV2")
            if autoReprobeOnNetworkChange && !isVerifyingAIRoute && splitExitComparison.claudeWeb.state == .staleAfterNetworkChange {
                runExitAndBypassCheck(
                    discoveredProxyPorts: cachedDiscoveredPorts,
                    diagnostics: cachedDiagnostics,
                    ipAudit: cachedIPAudit,
                    triggerNote: "开启自动复测"
                )
            }
        }
    }

    /// 设为出口变更提醒基准（原固定出口围栏）
    @Published var isStickyIPLocked: Bool {
        didSet {
            UserDefaults.standard.set(isStickyIPLocked, forKey: "nm.aiguard.stickyLocked")
            recomputeDerivedAlertState()
        }
    }

    @Published var lockedStickyIP: String {
        didSet {
            UserDefaults.standard.set(lockedStickyIP, forKey: "nm.aiguard.stickyIP")
            recomputeDerivedAlertState()
        }
    }

    @Published var notificationAuthDenied: Bool = false
    @Published var watchedProcesses: [AIWatchedProcessItem] = []
    @Published var lastProcessSampleTime: Date? = nil
    @Published var shieldLogs: [AIShieldEventLog] = []
    @Published var activeDangerBanner: String? = nil
    @Published private(set) var badgeAlertCount: Int = 0

    @Published var pauseUntilDate: Date? = nil
    @Published var pauseRemainingSeconds: Int = 0

    @Published var splitExitComparison: AISplitExitComparisonSnapshot = AISplitExitComparisonSnapshot()
    @Published var stunDualTrack: STUNDualTrackSummary = STUNDualTrackSummary()
    @Published var claudeDeepAudit: ClaudeCLIDeepAuditReport = ClaudeCLIDeepAuditReport()
    @Published var hostConsistency: HostEnvironmentConsistencyReport = HostEnvironmentConsistencyReport()
    @Published var clashSixPillars: ClashSixPillarReport = ClashSixPillarReport()
    @Published var cliNetblockStatus: ClashCLINetblockStatus = ClashCLINetblockStatus()
    @Published var repairPlanItems: [AIRepairPlanItem] = []
    @Published var fingerprintRadar: AIFingerprintRadarReport = AIFingerprintRadarReport()
    @Published var isExecutingRepair: Bool = false

    @Published var gatewayItems: [AIGatewayHealthItem] = AIGuardService.defaultGateways()
    @Published var isProbingGateways: Bool = false
    @Published var claudeCLIStatus: ClaudeCLIProxyStatus = ClaudeCLIProxyStatus()
    @Published var localLLMExposures: [LocalLLMExposureItem] = []
    @Published var selectedRuleFormat: ProxyRuleClientFormat = .clashMihomo

    @Published var isVerifyingAIRoute: Bool = false
    @Published var isAuditingLocalEnv: Bool = false
    @Published var isRunningFullCheckup: Bool = false
    @Published var lastObservationStatusText: String = "开启自动复测时会在打开页面或切网时核验出口；关闭后仅在点击「检查当前出口」时探测"

    // MARK: - Fail-Closed Exit Protection (Phase 1 Mihomo Gate + Phase 2 Loopback Proxy)

    @Published var guardPolicy: AIGuardPolicyConfig = AIGuardPolicyConfig.load()
    @Published var guardSnapshot: AIGuardCoordinatorSnapshot = AIGuardCoordinatorSnapshot()
    @Published var loopbackProxyStats: AIGuardLoopbackProxyStats = AIGuardLoopbackProxyStats()
    @Published var isMutatingGuardInfrastructure: Bool = false
    @Published var lastGuardOperationMessage: String = ""

    let guardAuthBox = AIGuardAuthorizationBox()
    lazy var guardCoordinator = AIGuardCoordinator(
        policy: guardPolicy,
        authBox: guardAuthBox
    )
    lazy var loopbackProxy = AIGuardLoopbackProxy(authBox: guardAuthBox)
    private var guardReconcileTimer: Timer? = nil
    private var lastGuardSelfMutationTime: TimeInterval = 0

    /// AI 护航第一批能力：一键诊断 · 官方状态页 · 基线对比 · 恢复提醒 · 7 天脱敏时间线
    let diagnosis = AIGuardDiagnosisService()
    /// AI 护航高频主屏：本地只读 Claude Code / Codex 用量、费用估算与 5 小时窗口倒计时
    let usageTelemetry = AIUsageTelemetryService()
    var currentNetworkGeneration: UInt64 { networkGeneration }

    private var gatewayProbeGeneration: UInt64 = 0
    private var exitCheckGeneration: UInt64 = 0
    private var sleepObserver: NSObjectProtocol? = nil
    private var wakeObserver: NSObjectProtocol? = nil

    // MARK: - Internal Serial Coordinator & Event Monitors

    private struct EstablishedSocketPair: Sendable {
        let localHost: String
        let localPort: Int
        let remoteHost: String
        let remotePort: Int
    }

    private let workerQueue = DispatchQueue(label: "com.local.netmeter.aiguard.worker", qos: .utility)
    private var pathMonitor: NWPathMonitor? = nil
    private var vnodeSources: [DispatchSourceFileSystemObject] = []
    private var vnodeDebounceWorkItem: DispatchWorkItem? = nil
    private var autoReprobeWorkItem: DispatchWorkItem? = nil
    private var pauseCountdownTimer: Timer? = nil

    private var networkGeneration: UInt64 = 1
    private var activeCheckTask: Task<Void, Never>? = nil
    private var activeGatewayTask: Task<Void, Never>? = nil
    private var isProcessScanInFlight: Bool = false
    private var isLocalAuditInFlight: Bool = false
    private var hasPendingLocalAudit: Bool = false
    private var isProxySigCheckInFlight: Bool = false

    private var isPageCurrentlyVisible: Bool = false
    private var lastProcessScanTimestamp: TimeInterval = 0
    private var lastProxySigCheckTimestamp: TimeInterval = 0
    private var lastAlertReasonKey: String = ""
    private var lastKnownPathSignature: String = ""
    private var lastKnownProxySelectionSignature: String = ""
    private var cachedDiscoveredPorts: [Int] = []
    private var cachedHasLiveTUN: Bool = false
    private var cachedPrimaryPhysicalBSD: String = "en0"
    private weak var cachedDiagnostics: NetworkDiagnosticsService? = nil
    private weak var cachedIPAudit: IPPrivacyAuditService? = nil

    init() {
        // 历史偏好平滑迁移：若旧版保存过 SIGSTOP / SIGTERM，统一清理并迁移为仅通知提醒
        if let legacyMode = UserDefaults.standard.string(forKey: "nm.aiguard.mode"),
           legacyMode != "仅系统通知告警" {
            UserDefaults.standard.set("仅系统通知告警", forKey: "nm.aiguard.mode")
        }
        self.isShieldEnabled = UserDefaults.standard.bool(forKey: "nm.aiguard.enabled")
        self.autoReprobeOnNetworkChange = (UserDefaults.standard.object(forKey: "nm.aiguard.autoReprobeV2") as? Bool) ?? false
        self.isStickyIPLocked = UserDefaults.standard.bool(forKey: "nm.aiguard.stickyLocked")
        self.lockedStickyIP = UserDefaults.standard.string(forKey: "nm.aiguard.stickyIP") ?? ""

        #if !NETMETER_TESTS
        startEventDrivenMonitors()
        refreshNotificationAuthStatus()
        bootstrapFailClosedGuard()
        #endif
    }

    // MARK: - Fail-Closed Exit Protection Coordinator & Loopback Proxy Integration

    private func bootstrapFailClosedGuard() {
        let proxy = self.loopbackProxy
        let coord = self.guardCoordinator
        proxy.setStatsCallback { [weak self] st in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.loopbackProxyStats != st {
                    self.loopbackProxyStats = st
                }
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await coord.setCallbacks(
                onStateChange: { [weak self] snap in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if self.guardSnapshot != snap {
                            if self.guardSnapshot.state != snap.state {
                                self.lastGuardSelfMutationTime = Date().timeIntervalSince1970
                            }
                            self.guardSnapshot = snap
                            self.recomputeDerivedAlertState()
                        }
                    }
                },
                onTripKillLocalTunnels: {
                    proxy.killAllActiveAITunnels()
                }
            )
            // If protection was previously enabled, NEVER trust old cached success on startup: re-arm fail-closed!
            if await MainActor.run(body: { self.guardPolicy.isEnforcementEnabled }) {
                await MainActor.run {
                    self.syncLoopbackProxyConfig()
                    if self.guardPolicy.loopbackProxyEnabled {
                        _ = self.loopbackProxy.start()
                    }
                    self.startGuardReconcileTimer()
                }
                await coord.enableAutomaticProtection()
            } else if await MainActor.run(body: { self.guardPolicy.loopbackProxyEnabled }) {
                await MainActor.run {
                    self.syncLoopbackProxyConfig()
                    _ = self.loopbackProxy.start()
                }
            }
        }
    }

    private func startGuardReconcileTimer() {
        guardReconcileTimer?.invalidate()
        guardReconcileTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.guardPolicy.isEnforcementEnabled else { return }
                await self.guardCoordinator.reconcileRuntime()
            }
        }
    }

    private func stopGuardReconcileTimer() {
        guardReconcileTimer?.invalidate()
        guardReconcileTimer = nil
    }

    private func syncLoopbackProxyConfig() {
        let creds = MihomoConfigTransaction.loadCredentials()
        let mixed = guardSnapshot.lastRuntime.mixedPort > 0
            ? guardSnapshot.lastRuntime.mixedPort
            : (cachedDiscoveredPorts.first(where: { $0 > 0 }) ?? 7897)
        // If dedicated nm-ai listener credentials exist use them; otherwise route authorized AI traffic
        // to Mihomo's mixed-port so user's existing Clash routing rules handle it seamlessly!
        let aiPort = (creds?.aiPort ?? 0) > 0 ? creds!.aiPort : mixed
        let aiUser = (creds?.aiPort ?? 0) > 0 ? (creds?.aiUsername ?? "") : ""
        let aiPass = (creds?.aiPort ?? 0) > 0 ? (creds?.aiPassword ?? "") : ""
        let cfg = AIGuardLoopbackProxyConfig(
            listenPort: guardPolicy.loopbackProxyPort,
            aiUpstreamPort: aiPort,
            aiUpstreamUsername: aiUser,
            aiUpstreamPassword: aiPass,
            normalUpstreamPort: mixed,
            customProtectedHosts: guardPolicy.customProtectedHosts,
            strictBlockRawIPs: guardPolicy.protectionMode == .strict
        )
        loopbackProxy.updateConfig(cfg)
    }

    func refreshGuardRuntimeGroups() {
        Task {
            let snap = await guardCoordinator.refreshRuntimeSnapshotOnly()
            await MainActor.run {
                if self.guardPolicy.guardedGroupName.isEmpty && !snap.guardedGroupName.isEmpty {
                    self.guardPolicy.guardedGroupName = snap.guardedGroupName
                    self.guardPolicy.save()
                }
            }
        }
    }

    /// 一键开启保护：直接守护用户选定的现有 Clash 策略组（仅在该组缺少 REJECT 时最小化补充 REJECT，完全不动用户分流规则）
    func enableFailClosedGuard() {
        guard !isMutatingGuardInfrastructure else { return }
        isMutatingGuardInfrastructure = true
        let targetGroup = !guardPolicy.guardedGroupName.isEmpty
            ? guardPolicy.guardedGroupName
            : guardSnapshot.lastRuntime.guardedGroupName
        lastGuardOperationMessage = targetGroup.isEmpty
            ? "正在读取 Clash 策略组并建立保护…"
            : "正在检查策略组「\(targetGroup)」并启用零首包保护…"

        workerQueue.async { [weak self] in
            let resolvedGroup: String = {
                if !targetGroup.isEmpty { return targetGroup }
                if let desc = MihomoControllerClient.discoverRuntime() {
                    let s = MihomoGuardController.inspectRuntimeSync(descriptor: desc)
                    return s.guardedGroupName
                }
                return ""
            }()
            guard !resolvedGroup.isEmpty else {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isMutatingGuardInfrastructure = false
                    self.lastGuardOperationMessage = "未检测到运行中的 Clash / Mihomo 策略组，请先确认代理客户端已启动。"
                }
                return
            }

            let res = MihomoConfigTransaction.ensureRejectOptionInGroup(groupName: resolvedGroup)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isMutatingGuardInfrastructure = false
                self.lastGuardOperationMessage = res.message
                self.appendLog(
                    level: res.ok ? .normal : .anomaly,
                    title: res.ok ? "已启用「\(resolvedGroup)」防直连保护" : "启用防直连保护失败",
                    detail: res.message
                )
                guard res.ok else { return }
                self.lastGuardSelfMutationTime = Date().timeIntervalSince1970
                self.guardPolicy.guardedGroupName = resolvedGroup
                self.guardPolicy.isEnforcementEnabled = true
                self.guardPolicy.save()
                self.syncLoopbackProxyConfig()
                if self.guardPolicy.loopbackProxyEnabled {
                    _ = self.loopbackProxy.start()
                }
                self.startGuardReconcileTimer()
                Task {
                    await self.guardCoordinator.updatePolicy(self.guardPolicy)
                    await self.guardCoordinator.enableAutomaticProtection()
                }
                self.refreshPassiveLocalAuditAsync()
            }
        }
    }

    /// 关闭保护并恢复策略组原节点（若曾写入订阅脚本包装也会一并清理还原）
    func disableAndRestoreFailClosedGuard() {
        guard !isMutatingGuardInfrastructure else { return }
        isMutatingGuardInfrastructure = true
        lastGuardOperationMessage = "正在关闭保护并恢复策略组…"
        stopGuardReconcileTimer()
        loopbackProxy.stop()
        guardPolicy.isEnforcementEnabled = false
        guardPolicy.loopbackProxyEnabled = false
        guardPolicy.save()

        Task {
            await guardCoordinator.disableProtection(restoreNode: true)
            await MainActor.run {
                self.isMutatingGuardInfrastructure = false
                self.lastGuardOperationMessage = "已关闭 AI 防直连保护并恢复策略组原节点。"
                self.appendLog(level: .normal, title: "已关闭 AI 防直连保护", detail: "已停止拦截并恢复原策略组节点。")
                self.refreshPassiveLocalAuditAsync()
            }
        }
    }

    func beginManualNodeSwitchHold() {
        Task {
            await guardCoordinator.beginManualHold()
            await MainActor.run {
                self.appendLog(level: .notice, title: "已开启换节点手动阻断", detail: "NM-AI-GATE 已切为 REJECT 并清理存量连接，现在可以安全切换节点。")
            }
        }
    }

    func releaseManualNodeSwitchHold() {
        Task {
            let res = await guardCoordinator.releaseManualHold()
            await MainActor.run {
                self.lastGuardOperationMessage = res.message
                self.appendLog(
                    level: res.allowed ? .normal : .anomaly,
                    title: res.allowed ? "新节点已验证并恢复放行" : "新出口未通过核验 · 保持阻断",
                    detail: res.message
                )
            }
        }
    }

    func triggerGuardRevalidateNow() {
        Task {
            await guardCoordinator.triggerManualRevalidate()
        }
    }

    func updateGuardPolicy(_ newPolicy: AIGuardPolicyConfig) {
        guardPolicy = newPolicy
        guardPolicy.save()
        syncLoopbackProxyConfig()
        if guardPolicy.loopbackProxyEnabled {
            _ = loopbackProxy.start()
        } else {
            loopbackProxy.stop()
        }
        Task {
            await guardCoordinator.updatePolicy(newPolicy)
        }
    }

    func bindClaudeCLIToLoopbackGuardProxy() {
        if !guardPolicy.loopbackProxyEnabled {
            guardPolicy.loopbackProxyEnabled = true
            guardPolicy.save()
        }
        syncLoopbackProxyConfig()
        _ = loopbackProxy.start()
        let url = "http://127.0.0.1:\(guardPolicy.loopbackProxyPort)"
        applyClaudeCLIProxyBinding(proxyURL: url)
    }

    // MARK: - Default Gateways

    static func defaultGateways() -> [AIGatewayHealthItem] {
        [
            AIGatewayHealthItem(
                id: "anthropic",
                name: "Anthropic API",
                providerTag: "api.anthropic.com",
                endpointURL: "https://api.anthropic.com"
            ),
            AIGatewayHealthItem(
                id: "claude_web",
                name: "Claude Web",
                providerTag: "claude.ai",
                endpointURL: "https://claude.ai/cdn-cgi/trace"
            ),
            AIGatewayHealthItem(
                id: "openai",
                name: "ChatGPT / Codex",
                providerTag: "chatgpt.com",
                endpointURL: "https://chatgpt.com/cdn-cgi/trace"
            ),
            AIGatewayHealthItem(
                id: "cursor",
                name: "Cursor API",
                providerTag: "api2.cursor.sh",
                endpointURL: "https://api2.cursor.sh"
            ),
            AIGatewayHealthItem(
                id: "gemini",
                name: "Google Gemini API",
                providerTag: "googleapis.com",
                endpointURL: "https://generativelanguage.googleapis.com"
            ),
            AIGatewayHealthItem(
                id: "grok",
                name: "Grok / xAI API",
                providerTag: "api.x.ai",
                endpointURL: "https://api.x.ai/v1/models"
            ),
            AIGatewayHealthItem(
                id: "deepseek",
                name: "DeepSeek API",
                providerTag: "api.deepseek.com",
                endpointURL: "https://api.deepseek.com"
            ),
            AIGatewayHealthItem(
                id: "copilot",
                name: "GitHub Copilot",
                providerTag: "api.githubcopilot.com",
                endpointURL: "https://api.githubcopilot.com"
            ),
        ]
    }

    // MARK: - Native Event-Driven Invalidation (NWPathMonitor + Vnode Directory Watcher)

    private func startEventDrivenMonitors() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.joined(separator: ",")
            let sig = "\(path.status)|\(ifaces)|v4:\(path.supportsIPv4)|v6:\(path.supportsIPv6)|dns:\(path.supportsDNS)"
            DispatchQueue.main.async {
                guard let self else { return }
                let isInitial = self.lastKnownPathSignature.isEmpty
                guard self.lastKnownPathSignature != sig else { return }
                self.lastKnownPathSignature = sig
                if !isInitial {
                    self.handleEnvironmentInvalidation(reason: "网络路由或虚拟网卡状态发生变化", isOSNetworkOrWakeChange: true)
                }
            }
        }
        monitor.start(queue: workerQueue)
        self.pathMonitor = monitor

        installConfigDirectoryVnodeWatchers()

        // 休眠期间停止恢复提醒计时采样，唤醒后记录事件并避免旧监听跨休眠误报
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.diagnosis.handleSystemWillSleep()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.diagnosis.handleSystemDidWake()
            }
        }
    }

    private func installConfigDirectoryVnodeWatchers() {
        for src in vnodeSources { src.cancel() }
        vnodeSources.removeAll()

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let watchedDirs = [
            "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev",
            "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/profiles",
            "\(home)/.claude",
        ]

        for dirPath in watchedDirs where FileManager.default.fileExists(atPath: dirPath) {
            let fd = Darwin.open(dirPath, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete],
                queue: workerQueue
            )
            src.setEventHandler { [weak self] in
                DispatchQueue.main.async {
                    self?.scheduleDebouncedConfigChange()
                }
            }
            src.setCancelHandler {
                Darwin.close(fd)
            }
            src.resume()
            vnodeSources.append(src)
        }
    }

    private func scheduleDebouncedConfigChange() {
        vnodeDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 忽略 NetMeter 自身切换策略组触发 Mihomo 写 cache.db 或安装配置产生的目录事件，防止自激死循环
                if self.guardPolicy.isEnforcementEnabled,
                   (Date().timeIntervalSince1970 - self.lastGuardSelfMutationTime) < 6.0 {
                    return
                }
                self.handleEnvironmentInvalidation(reason: "代理配置或订阅规则已更新", isOSNetworkOrWakeChange: false)
            }
        }
        vnodeDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: item)
    }

    func handleSystemDidWake(diagnostics: NetworkDiagnosticsService) {
        cachedDiagnostics = diagnostics
        handleEnvironmentInvalidation(reason: "Mac 唤醒恢复联网", isOSNetworkOrWakeChange: true)
    }

    private func handleEnvironmentInvalidation(reason: String, isOSNetworkOrWakeChange: Bool = false) {
        networkGeneration &+= 1
        gatewayProbeGeneration &+= 1
        activeCheckTask?.cancel()
        activeCheckTask = nil
        activeGatewayTask?.cancel()
        activeGatewayTask = nil
        autoReprobeWorkItem?.cancel()
        autoReprobeWorkItem = nil
        isVerifyingAIRoute = false
        isProbingGateways = false
        for idx in gatewayItems.indices {
            gatewayItems[idx].isChecking = false
        }

        splitExitComparison.markAllStale()
        stunDualTrack.markStale()
        diagnosis.handleNetworkInvalidation(reason: reason, newGeneration: networkGeneration)
        // 仅将真实系统网络变化/唤醒转发给门禁状态机；策略组节点变化由 coordinator 自身的 2s reconcileRuntime 精准感知，杜绝自激循环！
        if guardPolicy.isEnforcementEnabled && isOSNetworkOrWakeChange {
            Task {
                await guardCoordinator.handleNetworkOrWakeChange(reason: reason)
            }
        }
        let stamp = Fmt.timeHMSFormatter.string(from: Date())

        if isPageCurrentlyVisible {
            refreshGuardRuntimeGroups()
            refreshPassiveLocalAuditAsync(diagnostics: cachedDiagnostics, ipAudit: cachedIPAudit)
        }

        if autoReprobeOnNetworkChange && (isPageCurrentlyVisible || isShieldEnabled) {
            lastObservationStatusText = "\(stamp) 检测到\(reason)，正在自动复测四路出口…"
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.autoReprobeOnNetworkChange, (self.isPageCurrentlyVisible || self.isShieldEnabled) else { return }
                    self.runExitAndBypassCheck(
                        discoveredProxyPorts: self.cachedDiscoveredPorts,
                        diagnostics: self.cachedDiagnostics,
                        ipAudit: self.cachedIPAudit,
                        triggerNote: "\(reason)自动复测"
                    )
                }
            }
            autoReprobeWorkItem = work
            // 留出 0.85 秒等待代理内核切流或虚拟网卡路由收敛，合并连续点击，避免切换半途测到旧通道
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
        } else {
            lastObservationStatusText = "\(stamp) \(reason)，先前观测结果已标为待复测"
            recomputeDerivedAlertState(ipAudit: cachedIPAudit)
        }
    }

    /// 本地零外发检测代理节点切换（如在 Clash UI 点击切换节点，不改写 YAML 也能秒级感知并触发自动复测）
    func checkProxyNodeSwitchIfNeeded(
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService
    ) {
        cachedDiagnostics = diagnostics
        cachedIPAudit = ipAudit
        if !discoveredProxyPorts.isEmpty {
            cachedDiscoveredPorts = discoveredProxyPorts
        }
        cachedHasLiveTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel)

        guard isPageCurrentlyVisible || isShieldEnabled else { return }
        let now = Date().timeIntervalSince1970
        let minInterval: TimeInterval = isPageCurrentlyVisible ? 4.0 : 12.0
        guard !isProxySigCheckInFlight, (now - lastProxySigCheckTimestamp >= minInterval) else { return }

        isProxySigCheckInFlight = true
        lastProxySigCheckTimestamp = now

        workerQueue.async { [weak self] in
            let sig = AICLIEnvironmentAuditor.readLocalProxySelectionSignatureSync()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProxySigCheckInFlight = false
                let wasEmpty = self.lastKnownProxySelectionSignature.isEmpty
                guard self.lastKnownProxySelectionSignature != sig else { return }
                self.lastKnownProxySelectionSignature = sig
                if !wasEmpty {
                    // 忽略门禁自身切 REJECT/放行 导致的签名变动，防止每 4 秒自激刷新
                    if self.guardPolicy.isEnforcementEnabled,
                       (Date().timeIntervalSince1970 - self.lastGuardSelfMutationTime) < 6.0 {
                        return
                    }
                    self.handleEnvironmentInvalidation(reason: "代理节点或系统代理切换", isOSNetworkOrWakeChange: false)
                }
            }
        }
    }

    // MARK: - Page Visibility Lifecycle (关闭页面即停止进程连接扫描，取消在途外发任务)

    func setPageVisible(
        _ visible: Bool,
        connections: [ActiveConnection],
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService
    ) {
        isPageCurrentlyVisible = visible
        cachedDiagnostics = diagnostics
        cachedIPAudit = ipAudit
        cachedDiscoveredPorts = discoveredProxyPorts
        cachedHasLiveTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel)
        let phys = diagnostics.detail(for: diagnostics.primaryInterfaceKind).bsdName
        if !phys.isEmpty { cachedPrimaryPhysicalBSD = phys }

        if visible {
            refreshNotificationAuthStatus()
            refreshGuardRuntimeGroups()
            refreshPassiveLocalAuditAsync(diagnostics: diagnostics, ipAudit: ipAudit)
            scanLocalLLMExposuresAsync()
            usageTelemetry.refreshIfNeeded()
            triggerProcessTableScanOffMain(
                connections: connections,
                discoveredProxyPorts: discoveredProxyPorts,
                diagnostics: diagnostics,
                force: true
            )
            // 仅在开启自动复测时打开页面自动核验，关闭后严格进入纯手动模式（修复 A2）
            if autoReprobeOnNetworkChange,
               !isVerifyingAIRoute,
               (!splitExitComparison.claudeWeb.isReady || splitExitComparison.claudeWeb.state == .staleAfterNetworkChange) {
                runExitAndBypassCheck(
                    discoveredProxyPorts: discoveredProxyPorts,
                    diagnostics: diagnostics,
                    ipAudit: ipAudit,
                    triggerNote: "打开页面自动检测"
                )
            }
        } else {
            // 退出页面时若未开启自动提醒，取消未完成的手动网关探测并复位全部行 isChecking 状态（修复 A1）
            if !isShieldEnabled {
                gatewayProbeGeneration &+= 1
                activeGatewayTask?.cancel()
                activeGatewayTask = nil
                isProbingGateways = false
                for idx in gatewayItems.indices {
                    gatewayItems[idx].isChecking = false
                }
            }
        }
    }

    // MARK: - Pause & Reference Benchmark Controls

    func pauseShield(minutes: Int) {
        let target = Date().addingTimeInterval(TimeInterval(minutes * 60))
        pauseUntilDate = target
        pauseRemainingSeconds = minutes * 60
        appendLog(level: .notice, title: "提醒已免打扰 \(minutes) 分钟", detail: "切节点期间暂停弹出系统通知提醒，倒计时结束后自动恢复。")
        recomputeDerivedAlertState()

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
        appendLog(level: .normal, title: "免打扰窗口结束", detail: "已恢复出口变动提醒。")
        recomputeDerivedAlertState()
    }

    func lockCurrentExitIP(_ ip: String) {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard STUNCodec.isPublicRoutableIP(trimmed) else { return }
        lockedStickyIP = trimmed
        isStickyIPLocked = true
        appendLog(level: .normal, title: "已设为出口变更提醒基准", detail: "已记录参考出口 IP，后续检测若发现出口变更为其他地址将发出提醒。")
    }

    func unlockStickyIP() {
        isStickyIPLocked = false
        appendLog(level: .normal, title: "已取消出口变更基准", detail: "不再比对固定出口 IP。")
    }

    // MARK: - Explicit User-Triggered Checks (Single Serial Task Coordinator + Cancellation)

    /// 按需检查四路出口与原生 UDP STUN（单一在途任务协调，旧代次结果自动丢弃）
    func runExitAndBypassCheck(
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService?,
        ipAudit: IPPrivacyAuditService?,
        triggerNote: String = "手动检查出口"
    ) {
        // 若强制保护正处于阻断/核验态，暂停向 Claude/ChatGPT 发送主动 trace 探针，防止向目标服务泄露坏出口！
        if guardPolicy.isEnforcementEnabled && guardSnapshot.state.isActivelyBlocking {
            lastObservationStatusText = "AI 出口强制保护正在阻断/核验中，已暂停向 Claude/ChatGPT 发送主动探测以防泄露"
            return
        }

        autoReprobeWorkItem?.cancel()
        autoReprobeWorkItem = nil
        activeCheckTask?.cancel()
        exitCheckGeneration &+= 1
        let expectedExitGen = exitCheckGeneration
        let expectedNetGen = networkGeneration
        isVerifyingAIRoute = true
        splitExitComparison.markAllChecking()

        if let diagnostics {
            cachedDiagnostics = diagnostics
            cachedHasLiveTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel)
            let bsd = diagnostics.detail(for: diagnostics.primaryInterfaceKind).bsdName
            if !bsd.isEmpty { cachedPrimaryPhysicalBSD = bsd }
        }
        if let ipAudit {
            cachedIPAudit = ipAudit
        }
        if !discoveredProxyPorts.isEmpty {
            cachedDiscoveredPorts = discoveredProxyPorts
        }

        let portsSnapshot = cachedDiscoveredPorts
        let hasSysProxy = !CurlHTTPProbe.activeSystemProxyArg().isEmpty
        let hasTUN = cachedHasLiveTUN
        let knownDirectV6 = diagnostics?.directPublicIPv6 ?? ""

        activeCheckTask = Task { @MainActor [weak self] in
            let splitSnap = await AISplitExitProbeEngine.probeFourWaySystemRouteAsync(
                discoveredLocalPorts: portsSnapshot,
                hasSystemProxyOrTUN: hasSysProxy || hasTUN,
                generation: expectedNetGen
            )
            if Task.isCancelled { return }

            let freshDirectV4 = (splitSnap.chinaDirect.isReady && splitSnap.chinaDirect.countryCode == "CN")
                ? splitSnap.chinaDirect.ip
                : ""
            let primaryAI = splitSnap.claudeWeb.ip.isEmpty ? splitSnap.openAIChatGPT : splitSnap.claudeWeb

            let stunSnap = await STUNLeakProbe.probeDualTrackAsync(
                knownDirectIPv4: freshDirectV4,
                knownDirectIPv6: knownDirectV6,
                proxyExitIP: primaryAI.ip,
                proxyCountryCode: primaryAI.countryCode,
                hasProxyOrTUN: hasSysProxy || hasTUN || (!primaryAI.ip.isEmpty && primaryAI.countryCode != "CN"),
                generation: expectedNetGen
            )
            if Task.isCancelled { return }

            guard let self,
                  self.exitCheckGeneration == expectedExitGen,
                  self.networkGeneration == expectedNetGen else { return }
            self.isVerifyingAIRoute = false
            self.splitExitComparison = splitSnap
            self.stunDualTrack = stunSnap
            let stamp = Fmt.timeHMSFormatter.string(from: Date())
            self.lastObservationStatusText = "最近观测时间：\(stamp)（\(triggerNote) · 同代次核验完成）"

            self.refreshPassiveLocalAuditAsync(diagnostics: diagnostics, ipAudit: ipAudit)
            self.recomputeDerivedAlertState(ipAudit: ipAudit)

            // 真实路由复核若发现 CN 直连或受限地区，立即触发状态机熔断！
            if !freshDirectV4.isEmpty {
                await self.guardCoordinator.updateKnownDirectCNIP(freshDirectV4)
            }
            if self.guardPolicy.isEnforcementEnabled {
                if splitSnap.claudeWeb.state == .directExposureRisk {
                    await self.guardCoordinator.handleRealRouteViolation(reason: .directExposureDetected(ip: splitSnap.claudeWeb.ip))
                } else if splitSnap.openAIChatGPT.state == .directExposureRisk {
                    await self.guardCoordinator.handleRealRouteViolation(reason: .directExposureDetected(ip: splitSnap.openAIChatGPT.ip))
                } else if splitSnap.claudeWeb.state == .restrictedRegionRisk {
                    await self.guardCoordinator.handleRealRouteViolation(reason: .restrictedRegion(countryCode: splitSnap.claudeWeb.countryCode, ip: splitSnap.claudeWeb.ip))
                } else if splitSnap.openAIChatGPT.state == .restrictedRegionRisk {
                    await self.guardCoordinator.handleRealRouteViolation(reason: .restrictedRegion(countryCode: splitSnap.openAIChatGPT.countryCode, ip: splitSnap.openAIChatGPT.ip))
                }
            }
        }
    }

    /// 全面检测：出口四路对照 + 原生 UDP STUN + 被动本地环境核查 + 官方接口 HTTP 延迟 + 本地监听端口
    func runFullCheckup(
        connections: [ActiveConnection],
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService
    ) {
        isRunningFullCheckup = true
        scanLocalLLMExposuresAsync()
        runGatewayHealthProbe()
        triggerProcessTableScanOffMain(
            connections: connections,
            discoveredProxyPorts: discoveredProxyPorts,
            diagnostics: diagnostics,
            force: true
        )
        runExitAndBypassCheck(
            discoveredProxyPorts: discoveredProxyPorts,
            diagnostics: diagnostics,
            ipAudit: ipAudit,
            triggerNote: "全面检测"
        )

        Task { @MainActor [weak self] in
            // 等待在途出口与网关任务均收敛后再复位总状态
            while let self, (self.isVerifyingAIRoute || self.isProbingGateways || self.isAuditingLocalEnv) {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            self?.isRunningFullCheckup = false
        }
    }

    // MARK: - Periodic Collector Hook (仅在页面打开可见时低频采样活动进程，后台零扫描)

    func evaluateSnapshot(
        connections: [ActiveConnection],
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService,
        forceProcessRefresh: Bool = false,
        isPageVisible: Bool = true
    ) {
        cachedDiagnostics = diagnostics
        cachedIPAudit = ipAudit
        cachedDiscoveredPorts = discoveredProxyPorts
        cachedHasLiveTUN = diagnostics.activeTunnels.contains(where: \.isProxyTunnel)
        checkProxyNodeSwitchIfNeeded(
            discoveredProxyPorts: discoveredProxyPorts,
            diagnostics: diagnostics,
            ipAudit: ipAudit
        )
        guard isPageVisible || forceProcessRefresh else { return }

        triggerProcessTableScanOffMain(
            connections: connections,
            discoveredProxyPorts: discoveredProxyPorts,
            diagnostics: diagnostics,
            force: forceProcessRefresh
        )
    }

    private func triggerProcessTableScanOffMain(
        connections: [ActiveConnection],
        discoveredProxyPorts: [Int],
        diagnostics: NetworkDiagnosticsService,
        force: Bool
    ) {
        let now = Date().timeIntervalSince1970
        guard !isProcessScanInFlight else { return }
        // 窗口退到后台未激活时暂停 ps + lsof 进程表轮询，保持后台接近 0% CPU；激活时按 10 秒低频采样
        guard force || (NSApp.isActive && (now - lastProcessScanTimestamp >= 10.0)) else { return }

        isProcessScanInFlight = true
        lastProcessScanTimestamp = now

        let proxyTunnels = diagnostics.activeTunnels.filter(\.isProxyTunnel)
        let tunNames = proxyTunnels.map(\.bsdName)
        let tunIPs = Set(
            proxyTunnels.map(\.ipv4).filter { !$0.isEmpty }
                + proxyTunnels.map(\.ipv6).filter { !$0.isEmpty }
        )
        let physBSD: String = {
            let b = diagnostics.detail(for: diagnostics.primaryInterfaceKind).bsdName
            return b.isEmpty ? "en0" : b
        }()
        let portsSet = Set(discoveredProxyPorts.filter { $0 > 0 } + [7890, 7897, 7891, 6152, 6153, 1080, 10808, 2080])
        let aiExit = splitExitComparison.claudeAIHandshake
        let verifiedOverseasSummary: String = {
            if aiExit.isReady && aiExit.state == .observedOverseas && !aiExit.ip.isEmpty {
                return "\(aiExit.locationLabel) \(aiExit.ip)"
            }
            return ""
        }()
        let directCNIP = (splitExitComparison.chinaDirect.isReady && splitExitComparison.chinaDirect.countryCode == "CN")
            ? splitExitComparison.chinaDirect.ip
            : (diagnostics.directPublicIP.contains(".") ? diagnostics.directPublicIP : "")

        workerQueue.async { [weak self] in
            let computed = Self.computeWatchedProcessesOffMain(
                connections: connections,
                discoveredProxyPorts: portsSet,
                tunNames: tunNames,
                tunLocalIPs: tunIPs,
                primaryPhysicalBSD: physBSD,
                verifiedOverseasSummary: verifiedOverseasSummary,
                directCNIP: directCNIP
            )
            let sampledAt = Date()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProcessScanInFlight = false
                if self.watchedProcesses != computed {
                    self.watchedProcesses = computed
                }
                self.lastProcessSampleTime = sampledAt
                self.recomputeDerivedAlertState()
            }
        }
    }

    // MARK: - Passive Off-Main Local Config & Host Consistency Audit

    func refreshPassiveLocalAuditAsync(
        diagnostics: NetworkDiagnosticsService? = nil,
        ipAudit: IPPrivacyAuditService? = nil
    ) {
        if isLocalAuditInFlight {
            hasPendingLocalAudit = true
            return
        }
        isLocalAuditInFlight = true
        isAuditingLocalEnv = true

        let hasTUN = diagnostics?.activeTunnels.contains(where: \.isProxyTunnel) ?? cachedHasLiveTUN
        let physBSD = diagnostics.map {
            let b = $0.detail(for: $0.primaryInterfaceKind).bsdName
            return b.isEmpty ? cachedPrimaryPhysicalBSD : b
        } ?? cachedPrimaryPhysicalBSD
        let ports = cachedDiscoveredPorts

        // 仅在同代次出口核验与全局画像 IP 一致时才引用城市时区，避免旧画像跨代污染
        let currentAI = splitExitComparison.claudeAIHandshake
        let exitCC = (currentAI.state != .staleAfterNetworkChange && !currentAI.countryCode.isEmpty)
            ? currentAI.countryCode
            : ""
        let exitTZ: String = {
            if let prof = ipAudit?.globalExitProfile,
               !currentAI.ip.isEmpty,
               prof.ip == currentAI.ip {
                return prof.timezone
            }
            return ""
        }()

        workerQueue.async { [weak self] in
            let cliRep = AICLIEnvironmentAuditor.auditClaudeCLISync()
            let hostRep = AICLIEnvironmentAuditor.auditHostConsistencySync(
                exitTimezoneID: exitTZ,
                exitCountryCode: exitCC,
                primaryPhysicalBSD: physBSD
            )
            let clashRep = AICLIEnvironmentAuditor.inspectClashRuntimeReadOnlySync(hasLiveTUN: hasTUN)
            let cliProxySt = Self.readMaskedClaudeCLIProxyStatusOffMain(discoveredPorts: ports, hasActiveTUN: hasTUN)

            DispatchQueue.main.async {
                guard let self else { return }
                self.isLocalAuditInFlight = false
                self.isAuditingLocalEnv = false
                if self.claudeDeepAudit != cliRep { self.claudeDeepAudit = cliRep }
                if self.hostConsistency != hostRep { self.hostConsistency = hostRep }
                if self.clashSixPillars != clashRep { self.clashSixPillars = clashRep }
                if !self.cliNetblockStatus.isBusy && self.cliNetblockStatus != clashRep.netblock {
                    self.cliNetblockStatus = clashRep.netblock
                }
                if self.claudeCLIStatus != cliProxySt { self.claudeCLIStatus = cliProxySt }
                self.rebuildRepairSuggestions(hasActiveTUN: hasTUN)
                self.recomputeDerivedAlertState(ipAudit: ipAudit)

                if self.hasPendingLocalAudit {
                    self.hasPendingLocalAudit = false
                    self.refreshPassiveLocalAuditAsync(diagnostics: diagnostics, ipAudit: ipAudit)
                }
            }
        }
    }

    func refreshClaudeCLIProxyStatus(discoveredPorts: [Int], hasActiveTUN: Bool = false) {
        cachedDiscoveredPorts = discoveredPorts
        cachedHasLiveTUN = hasActiveTUN
        refreshPassiveLocalAuditAsync()
    }

    /// 切换换节点防漏保护（Mihomo PROCESS-NAME 临时闸门，带事务回滚与运行态 /rules 校验）
    func toggleCLINetblock() {
        guard !cliNetblockStatus.isBusy else { return }
        let targetEnable = !cliNetblockStatus.isNetblocked
        cliNetblockStatus.isBusy = true

        let liveTUN = cachedHasLiveTUN
        workerQueue.async { [weak self] in
            let res = AICLIEnvironmentAuditor.setCLINetblockSync(enable: targetEnable)
            let clashRep = AICLIEnvironmentAuditor.inspectClashRuntimeReadOnlySync(hasLiveTUN: liveTUN)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cliNetblockStatus = clashRep.netblock
                self.clashSixPillars = clashRep
                self.appendLog(
                    level: res.ok ? .normal : .anomaly,
                    title: targetEnable
                        ? (res.ok ? "已开启换节点防漏保护" : "开启换节点防漏保护失败")
                        : (res.ok ? "已关闭换节点防漏保护" : "关闭换节点防漏保护失败"),
                    detail: res.message
                )
                self.recomputeDerivedAlertState()
            }
        }
    }

    /// 根据本地核查结果动态生成可预览、可仅复制、也可勾选备份应用的配置建议清单
    private func rebuildRepairSuggestions(hasActiveTUN: Bool) {
        var items: [AIRepairPlanItem] = []
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        if clashSixPillars.isClashDetected && (clashSixPillars.needsDomainOrStunRuleRepair || clashSixPillars.hasDirectFallbackInAIGroup) {
            let groupName = clashSixPillars.detectedAIGroupName
            let needDedicatedGroup = clashSixPillars.hasDirectFallbackInAIGroup
            let previewTargetGroup = needDedicatedGroup ? MihomoControllerClient.dedicatedCleanGroupName : groupName
            let snippet = MihomoControllerClient.injectAntiBanRulesIntoMergeYAML(
                yaml: "",
                groupName: previewTargetGroup,
                createDedicatedCleanGroup: needDedicatedGroup
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let vergeDir = "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"

            items.append(AIRepairPlanItem(
                id: "clash_antiban_merge",
                kind: .injectClashAntiBanMergeRules,
                title: needDedicatedGroup
                    ? "建立无 DIRECT 的「\(MihomoControllerClient.dedicatedCleanGroupName)」策略组并置顶防漏规则"
                    : "补齐 Clash / Mihomo AI 域名与 STUN 防穿透规则",
                targetPath: "\(vergeDir)/profiles/Merge.yaml（及当前运行态配置）",
                backupPath: "~/Library/Application Support/NetMeter/clash_backups/Merge.repair.bak",
                summary: needDedicatedGroup
                    ? "当前策略组「\(groupName)」包含 DIRECT 选项；将在 Merge.yaml 建立自动剔除 DIRECT 与受限地区的「\(MihomoControllerClient.dedicatedCleanGroupName)」策略组（自动继承您当前在用的海外节点），并置顶 AI 域名与 STUN UDP 拦截规则。"
                    : "将 OpenAI / Anthropic / Claude 遥测域名及 STUN UDP 穿透端口拦截置顶补充至「\(groupName)」，防止国内分流旁路泄露真实宽带 IP。",
                impactNote: "会修改上述 Clash 配置文件并热重载 Mihomo；置顶拦截全局 UDP 3478/5349/19302 端口可能影响腾讯会议、飞书、Meet、Discord 等音视频会议或联机游戏的 NAT 穿透，请按需勾选。",
                undoNote: "随时点击页面顶部的「还原 Clash 配置备份」即可精准移除新增策略组与规则。",
                manualSnippet: snippet
            ))
        }

        if claudeDeepAudit.isInstalled && claudeCLIStatus.maskedHTTPSProxy.isEmpty && !hasActiveTUN {
            let rec = claudeCLIStatus.recommendedProxyURL
            let snippet = """
            {
              "env": {
                "HTTPS_PROXY": "\(rec)",
                "HTTP_PROXY": "\(rec)"
              }
            }
            """
            items.append(AIRepairPlanItem(
                id: "claude_cli_proxy_env",
                kind: .bindClaudeSettingsProxy,
                title: "为 Claude Code CLI 配置本地代理端口 (\(rec))",
                targetPath: "\(home)/.claude/settings.json",
                backupPath: "\(home)/.claude/settings.json.netmeter.bak",
                summary: "当前未检测到虚拟网卡 (TUN)，且 ~/.claude/settings.json 未指定 HTTPS_PROXY，终端启动 claude 可能直接走物理网卡。",
                impactNote: "仅在 ~/.claude/settings.json 的 env 字段补充 HTTP_PROXY / HTTPS_PROXY，保留您原有的权限、MCP 与模型配置。",
                undoNote: "可随时点击「还原 ~/.claude 备份」恢复修改前的键值。",
                manualSnippet: snippet
            ))
        }

        let aiLane = splitExitComparison.claudeAIHandshake
        if !isStickyIPLocked && aiLane.isReady && aiLane.state == .observedOverseas && !aiLane.ip.isEmpty {
            items.append(AIRepairPlanItem(
                id: "lock_sticky_benchmark",
                kind: .lockCurrentStickyExitIP,
                title: "将当前海外出口 (\(aiLane.ip)) 设为变更提醒基准",
                targetPath: "NetMeter 本地偏好设置（不修改任何外部文件）",
                backupPath: "无需外部文件备份",
                summary: "记录当前正常的海外出口 IP 作为对照基准；后续若代理自动测速切到其他节点将及时提醒。",
                impactNote: "纯本机对比提醒，不改动任何系统网络或代理软件配置。",
                undoNote: "随时点击主卡片上的「取消」即可解除基准比对。",
                manualSnippet: nil
            ))
        }

        if repairPlanItems != items {
            repairPlanItems = items
        }
    }

    /// 执行用户在「配置建议」弹窗中明确勾选的项目
    func executeSelectedRepairs(
        selectedIDs: Set<String>,
        diagnostics: NetworkDiagnosticsService,
        ipAudit: IPPrivacyAuditService
    ) {
        let chosen = repairPlanItems.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty, !isExecutingRepair else { return }
        isExecutingRepair = true

        let recProxy = claudeCLIStatus.recommendedProxyURL
        let candidateIP = splitExitComparison.claudeAIHandshake.ip

        if chosen.contains(where: { $0.kind == .lockCurrentStickyExitIP }), !candidateIP.isEmpty {
            lockCurrentExitIP(candidateIP)
        }

        let needAsyncWork = chosen.contains { $0.kind == .injectClashAntiBanMergeRules || $0.kind == .bindClaudeSettingsProxy }
        guard needAsyncWork else {
            isExecutingRepair = false
            rebuildRepairSuggestions(hasActiveTUN: cachedHasLiveTUN)
            return
        }

        workerQueue.async { [weak self] in
            var logs: [(InsightLevel, String, String)] = []
            var didApplyClashRules = false
            for item in chosen {
                switch item.kind {
                case .injectClashAntiBanMergeRules:
                    let res = AICLIEnvironmentAuditor.applyClashAntiBanMergeRepairSync()
                    if res.ok { didApplyClashRules = true }
                    logs.append((res.ok ? .normal : .anomaly, res.ok ? "已应用 Clash 防漏策略组与规则" : "应用 Clash 规则未生效", res.message))
                case .bindClaudeSettingsProxy:
                    let res = Self.writeClaudeCLIProxyBindingSync(proxyURL: recProxy)
                    logs.append((res.ok ? .normal : .anomaly, res.ok ? "已写入 Claude CLI 代理设置" : "写入 Claude CLI 代理失败", res.message))
                case .lockCurrentStickyExitIP:
                    break
                }
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isExecutingRepair = false
                for entry in logs {
                    self.appendLog(level: entry.0, title: entry.1, detail: entry.2)
                }
                self.refreshPassiveLocalAuditAsync(diagnostics: diagnostics, ipAudit: ipAudit)
                if didApplyClashRules {
                    self.runExitAndBypassCheck(
                        discoveredProxyPorts: self.cachedDiscoveredPorts,
                        diagnostics: diagnostics,
                        ipAudit: ipAudit,
                        triggerNote: "应用防漏规则后自动复测"
                    )
                }
            }
        }
    }

    /// 手动保存 ~/.claude/settings.json 代理端口绑定（先校验 URL 与 0600 原子备份）
    func applyClaudeCLIProxyBinding(proxyURL: String) {
        let trimmed = proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        workerQueue.async { [weak self] in
            let res = Self.writeClaudeCLIProxyBindingSync(proxyURL: trimmed)
            DispatchQueue.main.async {
                guard let self else { return }
                self.appendLog(
                    level: res.ok ? .normal : .anomaly,
                    title: res.ok ? "已保存 Claude CLI 代理配置" : "保存 Claude CLI 代理失败",
                    detail: res.message
                )
                self.refreshPassiveLocalAuditAsync()
            }
        }
    }

    private nonisolated static func writeClaudeCLIProxyBindingSync(proxyURL: String) -> (ok: Bool, message: String) {
        guard let parsed = URL(string: proxyURL),
              let scheme = parsed.scheme?.lowercased(),
              ["http", "https", "socks5", "socks5h"].contains(scheme),
              let host = parsed.host, !host.isEmpty else {
            return (false, "代理地址格式无效（示例：http://127.0.0.1:7890 或 socks5://127.0.0.1:7890）。")
        }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")
        let backupURL = claudeDir.appendingPathComponent("settings.json.netmeter.bak")

        do {
            if !FileManager.default.fileExists(atPath: claudeDir.path) {
                try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }

            var rootObj: [String: Any] = [:]
            var originalPerms: UInt16 = 0o600
            let existedBefore = FileManager.default.fileExists(atPath: settingsURL.path)

            if existedBefore {
                let attrs = try? FileManager.default.attributesOfItem(atPath: settingsURL.path)
                originalPerms = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o600
                let rawData = try Data(contentsOf: settingsURL)
                guard let parsedJSON = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
                    return (false, "~/.claude/settings.json 并非标准 JSON 对象，已中止写入以保护原文件。")
                }
                rootObj = parsedJSON
            }

            if !FileManager.default.fileExists(atPath: backupURL.path) {
                var bakPayload: [String: Any] = ["_netmeterCreatedSettings": !existedBefore]
                if let existingEnv = rootObj["env"] as? [String: Any] {
                    bakPayload["env"] = existingEnv
                }
                let bakData = try JSONSerialization.data(withJSONObject: bakPayload, options: [.prettyPrinted, .sortedKeys])
                try bakData.write(to: backupURL, options: .atomic)
                _ = Darwin.chmod(backupURL.path, mode_t(0o600))
            }

            var envDict = (rootObj["env"] as? [String: Any]) ?? [:]
            envDict["HTTPS_PROXY"] = proxyURL
            envDict["HTTP_PROXY"] = proxyURL
            rootObj["env"] = envDict

            let outData = try JSONSerialization.data(
                withJSONObject: rootObj,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try outData.write(to: settingsURL, options: .atomic)
            _ = Darwin.chmod(settingsURL.path, mode_t(originalPerms))
            let masked = AICLIEnvironmentAuditor.maskSensitiveEnvValue(key: "HTTPS_PROXY", value: proxyURL)
            return (true, "已备份原键值并写入 ~/.claude/settings.json (HTTPS_PROXY = \(masked))。")
        } catch {
            return (false, "写入 ~/.claude/settings.json 失败：\(error.localizedDescription)")
        }
    }

    /// 清理旧版本或一键修复写入的 Clash 标记规则与备份
    func cleanLegacyModifications() {
        workerQueue.async { [weak self] in
            let res = AICLIEnvironmentAuditor.cleanLegacyClashMarkersSync()
            DispatchQueue.main.async {
                guard let self else { return }
                self.appendLog(
                    level: res.ok ? .normal : .anomaly,
                    title: res.ok ? "已清理旧版标记规则" : "清理旧版标记失败",
                    detail: res.message
                )
                self.refreshPassiveLocalAuditAsync()
            }
        }
    }

    func restoreClaudeCLIBackup() {
        workerQueue.async { [weak self] in
            let home = FileManager.default.homeDirectoryForCurrentUser
            let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
            let settingsURL = claudeDir.appendingPathComponent("settings.json")
            let backupURL = claudeDir.appendingPathComponent("settings.json.netmeter.bak")
            guard FileManager.default.fileExists(atPath: backupURL.path) else { return }

            var logLvl: InsightLevel = .normal
            var logMsg = "已移除旧版备份文件。"
            do {
                let bakData = try Data(contentsOf: backupURL)
                let bakRoot = (try? JSONSerialization.jsonObject(with: bakData)) as? [String: Any]
                let createdByNetMeter = (bakRoot?["_netmeterCreatedSettings"] as? Bool) == true
                let bakEnv = bakRoot?["env"] as? [String: Any]

                if FileManager.default.fileExists(atPath: settingsURL.path),
                   let curData = try? Data(contentsOf: settingsURL),
                   var curRoot = (try? JSONSerialization.jsonObject(with: curData)) as? [String: Any] {
                    var curEnv = (curRoot["env"] as? [String: Any]) ?? [:]
                    for key in ["HTTPS_PROXY", "HTTP_PROXY"] {
                        if let oldVal = bakEnv?[key] {
                            curEnv[key] = oldVal
                        } else {
                            curEnv.removeValue(forKey: key)
                        }
                    }
                    if curEnv.isEmpty && bakEnv == nil {
                        curRoot.removeValue(forKey: "env")
                    } else {
                        curRoot["env"] = curEnv
                    }
                    if createdByNetMeter && curRoot.isEmpty {
                        try FileManager.default.removeItem(at: settingsURL)
                    } else {
                        let attrs = try? FileManager.default.attributesOfItem(atPath: settingsURL.path)
                        let outData = try JSONSerialization.data(
                            withJSONObject: curRoot,
                            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                        )
                        try outData.write(to: settingsURL, options: .atomic)
                        let posix = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o600
                        _ = Darwin.chmod(settingsURL.path, mode_t(posix))
                    }
                    logMsg = "已还原 ~/.claude/settings.json 中的代理字段，并保留您的其他设置。"
                }
                try? FileManager.default.removeItem(at: backupURL)
            } catch {
                logLvl = .anomaly
                logMsg = "还原 ~/.claude/settings.json 失败：\(error.localizedDescription)"
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.appendLog(level: logLvl, title: "还原终端配置备份", detail: logMsg)
                self.refreshPassiveLocalAuditAsync()
            }
        }
    }

    // MARK: - Unified Alert, 100-Point Assessment & Sidebar Badge Derivation

    private func recomputeDerivedAlertState(ipAudit: IPPrivacyAuditService? = nil) {
        var reasons: [String] = []

        // -1. 强制出口保护失效告警（最高优先级，绝不假绿）
        if guardPolicy.isEnforcementEnabled {
            switch guardSnapshot.state {
            case .enforcementLost(let loss):
                reasons.append("AI 出口强制保护失效：\(loss.title)")
            case .recoveryRequired(let msg):
                reasons.append("AI 出口保护需要恢复配置：\(msg)")
            default:
                break
            }
        }

        // 0. 换节点防漏保护若处于开启态，清晰提醒用户换好节点后关闭恢复连接
        if cliNetblockStatus.isNetblocked {
            reasons.append("换节点防漏保护开启中（Claude CLI 当前已在代理层临时阻断，切换完节点后请关闭）")
        }

        // 1. 实测 AI 出口异常（仅基于当前代次新鲜观测结果）
        for (name, lane) in [("Claude", splitExitComparison.claudeWeb), ("ChatGPT", splitExitComparison.openAIChatGPT)] {
            guard lane.isReady, lane.state != .staleAfterNetworkChange else { continue }
            switch lane.state {
            case .directExposureRisk:
                reasons.append("\(name) 实测走国内直连出口 (\(lane.ip))")
            case .restrictedRegionRisk:
                reasons.append("\(name) 实测出口位于受限区域 (\(lane.countryCode))")
            default:
                break
            }
        }

        // 2. 变更基准提醒
        if isStickyIPLocked, !lockedStickyIP.isEmpty {
            for (name, lane) in [("Claude", splitExitComparison.claudeWeb), ("ChatGPT", splitExitComparison.openAIChatGPT)] {
                if lane.isReady, lane.state == .observedOverseas, !lane.ip.isEmpty, lane.ip != lockedStickyIP {
                    reasons.append("\(name) 出口已变更为 \(lane.ip)（不同于您设定的基准 \(lockedStickyIP)）")
                }
            }
        }

        // 3. 原生 UDP STUN 真实宽带暴露
        if stunDualTrack.isCompleted, stunDualTrack.outcome == .leakDetected {
            reasons.append("本机原生 UDP (STUN) 暴露宽带公网 IP")
        }

        // 4. 页面可见采样时观察到活跃 AI 应用存在物理直连外发
        if isPageCurrentlyVisible {
            let directApps = watchedProcesses.filter { !$0.isLocalInferenceProduct && ($0.hasSplitTelemetryLeak || ($0.relayHop != .standby && !$0.relayHop.isSafeForOverseasAI)) }
            if !directApps.isEmpty {
                let names = Array(Set(directApps.map(\.displayName))).sorted().joined(separator: "、")
                reasons.append("观察到 \(names) 存在物理网卡直连或未知接口外连")
            }
        }

        // 5. 计算 6 维 100 分账号环境与防漏综合评估（不重复渲染多余卡片，统一提供评估维度）
        let newRadar = computeFingerprintRadar(ipAudit: ipAudit)
        if fingerprintRadar != newRadar {
            fingerprintRadar = newRadar
        }

        let newBanner = reasons.first
        if activeDangerBanner != newBanner {
            activeDangerBanner = newBanner
        }

        let llmCount = localLLMExposures.filter(\.isExposedToLAN).count
        let newBadgeCount = reasons.filter { !$0.hasPrefix("换节点防漏保护开启中") }.count + llmCount
        if badgeAlertCount != newBadgeCount {
            badgeAlertCount = newBadgeCount
        }

        if let firstReason = newBanner, !firstReason.hasPrefix("换节点防漏保护开启中") {
            if isShieldEnabled && pauseUntilDate == nil && lastAlertReasonKey != firstReason {
                lastAlertReasonKey = firstReason
                appendLog(level: .anomaly, title: "出口异常提醒", detail: firstReason)
                postSystemNotification(title: "NetMeter AI 出口提醒", body: firstReason)
            }
        } else if newBanner == nil {
            lastAlertReasonKey = ""
        }
    }

    private func computeFingerprintRadar(ipAudit: IPPrivacyAuditService?) -> AIFingerprintRadarReport {
        let claude = splitExitComparison.claudeWeb
        let openai = splitExitComparison.openAIChatGPT
        let evaluated = (claude.isReady || openai.isReady)
            && claude.state != .staleAfterNetworkChange
            && openai.state != .staleAfterNetworkChange

        // 维度 1：AI 实际出口地区合规（25 分）
        let d1: AIFingerprintDimension = {
            if claude.state == .observedOverseas && openai.state == .observedOverseas {
                return AIFingerprintDimension(
                    id: "exit_region",
                    title: "AI 出口地区合规",
                    weightPoints: 25,
                    earnedPoints: 25,
                    statusBadge: "\(claude.countryCode) / \(openai.countryCode)",
                    level: .normal,
                    currentFact: "Claude (\(claude.locationLabel)) 与 ChatGPT (\(openai.locationLabel)) 均走支持地区出口",
                    advice: "保持固定海外节点，避免频繁跨洲切换"
                )
            } else if claude.state == .directExposureRisk || openai.state == .directExposureRisk {
                return AIFingerprintDimension(
                    id: "exit_region",
                    title: "AI 出口地区合规",
                    weightPoints: 25,
                    earnedPoints: 0,
                    statusBadge: "直连暴露",
                    level: .anomaly,
                    currentFact: "实测访问 Claude 或 ChatGPT 落回国内直连 IP",
                    advice: "请开启代理 TUN 虚拟网卡或检查 AI 域名分流规则"
                )
            } else if claude.state == .restrictedRegionRisk || openai.state == .restrictedRegionRisk {
                let cc: String = {
                    if claude.state == .restrictedRegionRisk && !claude.countryCode.isEmpty { return claude.countryCode }
                    if openai.state == .restrictedRegionRisk && !openai.countryCode.isEmpty { return openai.countryCode }
                    return !claude.countryCode.isEmpty ? claude.countryCode : openai.countryCode
                }()
                return AIFingerprintDimension(
                    id: "exit_region",
                    title: "AI 出口地区合规",
                    weightPoints: 25,
                    earnedPoints: 5,
                    statusBadge: "受限地区 (\(cc))",
                    level: .anomaly,
                    currentFact: "当前代理节点落地区域 (\(cc)) 不在官方支持列表内",
                    advice: "建议切换至美、日、新、英等常规支持地区节点"
                )
            } else if claude.state == .observedOverseas || openai.state == .observedOverseas {
                return AIFingerprintDimension(
                    id: "exit_region",
                    title: "AI 出口地区合规",
                    weightPoints: 25,
                    earnedPoints: 16,
                    statusBadge: "单路已确认",
                    level: .notice,
                    currentFact: "仅一路 AI 服务确认走海外，另一路连接超时或未测得",
                    advice: "点击「检查出口」确认 Claude 与 ChatGPT 双路均通畅"
                )
            } else {
                return AIFingerprintDimension(
                    id: "exit_region",
                    title: "AI 出口地区合规",
                    weightPoints: 25,
                    earnedPoints: 12,
                    statusBadge: evaluated ? "未确认" : "检测中",
                    level: .notice,
                    currentFact: "尚未完成双路 AI 边缘出口核验",
                    advice: "等待自动检测完成或手动点击右上角「检查出口」"
                )
            }
        }()

        // 维度 2：原生 UDP (STUN) 与网卡 IPv6 防旁路（20 分）
        let d2: AIFingerprintDimension = {
            var pts = 20
            var lvl: InsightLevel = .normal
            var badge = "无旁路暴露"
            if stunDualTrack.isCompleted {
                switch stunDualTrack.outcome {
                case .leakDetected:
                    pts -= 14
                    lvl = .anomaly
                    badge = "UDP 暴露真实 IP"
                case .inconclusiveTimeout:
                    pts -= 4
                    if lvl == .normal { lvl = .notice }
                    badge = "STUN 超时未决"
                case .inconclusiveNoBaseline:
                    pts -= 6
                    if lvl == .normal { lvl = .notice }
                    badge = "缺直连基线 · 待确认"
                case .staleAfterNetworkChange:
                    pts -= 4
                    if lvl == .normal { lvl = .notice }
                    badge = "切网后待复测"
                default:
                    break
                }
            } else {
                pts -= 4
                lvl = .notice
                badge = "待核验"
            }
            if hostConsistency.ipv6BypassLevel == .anomaly {
                pts -= 8
                lvl = .anomaly
                badge = "IPv6 旁路风险"
            } else if hostConsistency.ipv6BypassLevel == .notice {
                pts -= 4
                if lvl == .normal { lvl = .notice }
            }
            pts = max(0, pts)
            return AIFingerprintDimension(
                id: "udp_ipv6_bypass",
                title: "UDP 与 IPv6 防旁路",
                weightPoints: 20,
                earnedPoints: pts,
                statusBadge: badge,
                level: lvl,
                currentFact: "STUN: \(stunDualTrack.badgeText) · IPv6: \(hostConsistency.ipv6BypassBadge)",
                advice: pts == 20 ? "原生 UDP 与 IPv6 均未旁路泄露宽带地址" : "建议开启 TUN 接管 UDP，或在未配 IPv6 隧道时关闭物理网卡直连 IPv6"
            )
        }()

        // 维度 3：代理规则与 CLI 端口完备度（20 分）
        let d3: AIFingerprintDimension = {
            var pts = 20
            var lvl: InsightLevel = .normal
            var badge = "分流完备"
            if clashSixPillars.isClashDetected {
                let badCount = clashSixPillars.pillars.filter { $0.level == .anomaly }.count
                let warnCount = clashSixPillars.pillars.filter { $0.level == .notice }.count
                pts -= (badCount * 6 + warnCount * 3)
                if badCount > 0 {
                    lvl = .anomaly
                    badge = "\(badCount) 项待完善"
                } else if warnCount > 0 {
                    lvl = .notice
                    badge = "部分建议优化"
                }
            } else if !cachedHasLiveTUN && claudeCLIStatus.maskedHTTPSProxy.isEmpty {
                pts = 8
                lvl = .notice
                badge = "未见 TUN / 代理变量"
            }
            pts = max(0, min(20, pts))
            return AIFingerprintDimension(
                id: "proxy_rules",
                title: "代理分流与 CLI 通道",
                weightPoints: 20,
                earnedPoints: pts,
                statusBadge: badge,
                level: lvl,
                currentFact: clashSixPillars.isClashDetected ? clashSixPillars.evidenceSource.rawValue : claudeCLIStatus.statusMessage,
                advice: pts >= 18 ? "AI 域名与终端流量均已纳入代理保护" : "可点击顶部「配置建议」查看缺失规则片段或备份补齐"
            )
        }()

        // 维度 4：本机系统时区与节点时差（15 分）
        let d4: AIFingerprintDimension = {
            let pts: Int
            switch hostConsistency.timezoneLevel {
            case .normal: pts = 15
            case .notice: pts = 9
            case .anomaly: pts = 4
            }
            return AIFingerprintDimension(
                id: "timezone_match",
                title: "系统时区与出口对比",
                weightPoints: 15,
                earnedPoints: pts,
                statusBadge: hostConsistency.timezoneBadge,
                level: hostConsistency.timezoneLevel,
                currentFact: hostConsistency.timezoneDetail,
                advice: pts == 15 ? "本机时区与出口地区无明显跨洲反差" : "网页端高频重度使用时，优先选亚太节点可缩小时区反差"
            )
        }()

        // 维度 5：出口 IP 类型与纯净度（10 分）
        let d5: AIFingerprintDimension = {
            let primaryIP = !claude.ip.isEmpty ? claude.ip : openai.ip
            if let prof = ipAudit?.globalExitProfile, !primaryIP.isEmpty, prof.ip == primaryIP {
                if !prof.isHostingDatacenter && !prof.isProxyFlagged {
                    return AIFingerprintDimension(
                        id: "ip_purity",
                        title: "出口 IP 纯净度参考",
                        weightPoints: 10,
                        earnedPoints: 10,
                        statusBadge: "ISP 原生",
                        level: .normal,
                        currentFact: "\(prof.ipTypeBadge) · \(prof.isp.isEmpty ? prof.org : prof.isp)",
                        advice: "原生 ISP 地址风控摩擦较低"
                    )
                } else {
                    return AIFingerprintDimension(
                        id: "ip_purity",
                        title: "出口 IP 纯净度参考",
                        weightPoints: 10,
                        earnedPoints: 6,
                        statusBadge: "机房 Hosting",
                        level: .notice,
                        currentFact: "\(prof.ipTypeBadge) · \(prof.org.isEmpty ? prof.isp : prof.org)",
                        advice: "常见云机房出口建议固定单一节点使用，避免频繁跳 IP"
                    )
                }
            }
            let okOverseas = claude.state == .observedOverseas || openai.state == .observedOverseas
            return AIFingerprintDimension(
                id: "ip_purity",
                title: "出口 IP 纯净度参考",
                weightPoints: 10,
                earnedPoints: okOverseas ? 8 : 5,
                statusBadge: okOverseas ? "海外节点" : "待画像核验",
                level: okOverseas ? .normal : .notice,
                currentFact: okOverseas ? "实测走海外节点（可前往「IP 体检」页查看 ASN 属性）" : "等待出口 IP 核验后关联 ASN 类型",
                advice: "固定使用同一高质量出口比频繁更换 IP 更安全"
            )
        }()

        // 维度 6：默认浏览器语言配置信号（10 分）
        let d6: AIFingerprintDimension = {
            let pts = hostConsistency.browserLanguageLevel == .normal ? 10 : 7
            return AIFingerprintDimension(
                id: "browser_lang",
                title: "浏览器语言配置信号",
                weightPoints: 10,
                earnedPoints: pts,
                statusBadge: hostConsistency.browserLanguageBadge,
                level: hostConsistency.browserLanguageLevel,
                currentFact: hostConsistency.browserLanguageDetail,
                advice: "仅影响浏览器网页版请求头，CLI 与 API 调用不受此项影响"
            )
        }()

        let dims = [d1, d2, d3, d4, d5, d6]
        let total = dims.reduce(0) { $0 + $1.earnedPoints }
        let grade: String
        let lvl: InsightLevel
        if !evaluated {
            grade = "正在检测出口与环境…"
            lvl = .notice
        } else if d1.earnedPoints == 0 {
            grade = "存在直连暴露风险 · 请先修复出口"
            lvl = .anomaly
        } else if total >= 85 {
            grade = "环境稳健 · 适合日常使用"
            lvl = .normal
        } else if total >= 65 {
            grade = "基本可用 · 存在可优化细节"
            lvl = .notice
        } else {
            grade = "风险较高 · 建议按提示优化"
            lvl = .anomaly
        }

        return AIFingerprintRadarReport(
            isEvaluated: evaluated,
            score: total,
            gradeLabel: grade,
            level: lvl,
            dimensions: dims
        )
    }

    // MARK: - Official Endpoint HTTP Reachability & First-Byte Metrics (URLSessionTaskTransactionMetrics)

    func runGatewayHealthProbe() {
        gatewayProbeGeneration &+= 1
        let gGen = gatewayProbeGeneration
        let nGen = networkGeneration
        activeGatewayTask?.cancel()
        isProbingGateways = true
        for idx in gatewayItems.indices {
            gatewayItems[idx].isChecking = true
        }

        let snapshotTargets = gatewayItems
        activeGatewayTask = Task { @MainActor [weak self] in
            var results: [AIGatewayHealthItem] = snapshotTargets
            await withTaskGroup(of: (Int, AIGatewayHealthItem).self) { group in
                for (idx, item) in snapshotTargets.enumerated() {
                    group.addTask {
                        let updated = await Self.probeSingleGatewayWithMetrics(item)
                        return (idx, updated)
                    }
                }
                for await (idx, updated) in group {
                    results[idx] = updated
                }
            }
            guard !Task.isCancelled,
                  let self,
                  self.gatewayProbeGeneration == gGen else {
                return
            }
            if self.networkGeneration != nGen {
                for idx in self.gatewayItems.indices {
                    self.gatewayItems[idx].isChecking = false
                }
                self.isProbingGateways = false
                return
            }
            self.gatewayItems = results
            self.isProbingGateways = false
        }
    }

    /// 触发「为什么连不上」一键诊断，自动收集当前物理网卡、DNS、代理/TUN、CLI 配置主机及出口地区
    func runOneClickDiagnosis(
        preset: AIDiagnosisPreset? = nil,
        locationId: String,
        locationName: String,
        diagnostics: NetworkDiagnosticsService?
    ) {
        let diag = diagnostics ?? cachedDiagnostics
        let isEth = diag?.primaryInterfaceKind == .ethernet
        let physicalBSD = isEth
            ? (diag?.ethernetDetail.bsdName ?? cachedPrimaryPhysicalBSD)
            : (diag?.wifiDetail.bsdName ?? cachedPrimaryPhysicalBSD)
        let dnsList = isEth
            ? (diag?.ethernetDetail.dnsServers ?? [])
            : (diag?.wifiDetail.dnsServers ?? [])
        let tunOn = diag?.activeTunnels.contains(where: \.isProxyTunnel) ?? cachedHasLiveTUN

        let proxySummary: String = {
            let ports = cachedDiscoveredPorts
            if tunOn && !ports.isEmpty {
                return "TUN + 本地端口 :\(ports[0])"
            } else if tunOn {
                return "TUN 虚拟网卡接管"
            } else if !ports.isEmpty {
                return "本地代理端口 :\(ports[0])"
            }
            return "未检测到活跃代理"
        }()

        let cliBaseURL = claudeDeepAudit.envOverrides.first(where: { $0.key == "ANTHROPIC_BASE_URL" })?.maskedValue
        let exitSnap: AISplitExitLaneResult = {
            let p = preset ?? diagnosis.selectedPreset
            switch p {
            case .codexOpenAI: return splitExitComparison.openAIChatGPT
            case .claudeCode: return splitExitComparison.claudeWeb
            default: return splitExitComparison.cloudflareGlobal
            }
        }()
        let exitRegion = !exitSnap.countryCode.isEmpty
            ? "\(exitSnap.countryCode) · \(exitSnap.locationLabel)"
            : (exitSnap.isReady ? exitSnap.locationLabel : "待核验")
        let exitMaskedIP = exitSnap.ip.isEmpty ? "未测" : Fmt.maskIP(exitSnap.ip, masked: true)

        diagnosis.runOneClickDiagnosis(
            preset: preset,
            locationId: locationId,
            locationName: locationName,
            physicalInterface: physicalBSD,
            dnsServers: dnsList,
            proxyModeSummary: proxySummary,
            tunActive: tunOn,
            configuredCLIBaseURL: cliBaseURL,
            exitRegion: exitRegion,
            exitMaskedIP: exitMaskedIP,
            networkGeneration: networkGeneration
        )
    }

    private nonisolated static func probeSingleGatewayWithMetrics(_ base: AIGatewayHealthItem) async -> AIGatewayHealthItem {
        var out = base
        out.isChecking = false
        guard let url = URL(string: base.endpointURL) else {
            out.statusLabel = "地址无效"
            out.level = .anomaly
            return out
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 14.0
        cfg.timeoutIntervalForResource = 15.5
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false

        let metricsDelegate = GatewayMetricsCaptureDelegate()
        let session = URLSession(configuration: cfg, delegate: metricsDelegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        let wallStart = DispatchTime.now().uptimeNanoseconds
        do {
            let (data, resp) = try await session.data(for: req)
            let wallMs = Double(DispatchTime.now().uptimeNanoseconds - wallStart) / 1_000_000.0
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let snippet = String(decoding: data.prefix(512), as: UTF8.self).lowercased()

            // 优先取 URLSessionTaskTransactionMetrics 请求发出至收到响应头首字节耗时（真实 TTFB，不含完整正文下载）
            let measuredTTFBMs: Double = {
                if let tx = metricsDelegate.latestMetrics?.transactionMetrics.last,
                   let reqStart = tx.requestStartDate,
                   let respStart = tx.responseStartDate {
                    let ms = respStart.timeIntervalSince(reqStart) * 1000.0
                    if ms > 0 { return ms }
                }
                return wallMs
            }()

            out.ttfbMs = measuredTTFBMs
            out.httpStatus = code

            if code == 403 && (snippet.contains("unsupported_country") || snippet.contains("country") || snippet.contains("region")) {
                out.reachable = false
                out.statusLabel = String(format: "HTTP 403 地区受限 · %.0f ms", measuredTTFBMs)
                out.level = .anomaly
            } else if code == 200 {
                out.reachable = true
                out.statusLabel = String(format: "HTTP 200 可达 · 首包 %.0f ms", measuredTTFBMs)
                out.level = measuredTTFBMs < 800 ? .normal : .notice
            } else if code == 401 || code == 404 || code == 421 {
                // 未携带 API Key 访问根路径返回 401/404 说明 TLS 与反向代理网关已连通（不代表账号鉴权通过）
                out.reachable = true
                out.statusLabel = String(format: "HTTP %d 网关连通 · %.0f ms", code, measuredTTFBMs)
                out.level = measuredTTFBMs < 800 ? .normal : .notice
            } else if code == 403 || code == 429 {
                out.reachable = false
                out.statusLabel = String(format: "HTTP %d 风控/限流 · %.0f ms", code, measuredTTFBMs)
                out.level = .notice
            } else {
                out.reachable = false
                out.statusLabel = "HTTP \(code) 异常"
                out.level = .notice
            }
        } catch {
            out.reachable = false
            out.ttfbMs = nil
            out.statusLabel = "超时或不可达"
            out.level = .anomaly
        }
        return out
    }

    // MARK: - Local Inference Listening Bind Address Check (按进程名匹配，不将普通 3000/8000 Web 服务误标为大模型)

    func scanLocalLLMExposuresAsync() {
        ListeningPortsScanner.scanAsync { [weak self] allPorts in
            guard let self else { return }
            var found: [LocalLLMExposureItem] = []
            for p in allPorts {
                let lowerProc = p.rawProcess.lowercased()
                let serviceMeta: (name: String, fixCmd: String)? = {
                    if lowerProc.contains("ollama") || p.port == 11434 {
                        return ("Ollama 推理服务", "launchctl setenv OLLAMA_HOST 127.0.0.1:11434")
                    }
                    if lowerProc.contains("lmstudio") || lowerProc.contains("lm studio") || p.port == 1234 && lowerProc.contains("llm") {
                        return ("LM Studio 推理服务", "在 LM Studio -> Developer 中关闭 Serve on Local Network")
                    }
                    if lowerProc.contains("llama-server") || lowerProc.contains("llama.cpp") || lowerProc.contains("mlx_lm") {
                        return ("本地推理进程 (\(p.displayName))", "启动参数指定 --host 127.0.0.1")
                    }
                    if lowerProc.contains("vllm") {
                        return ("vLLM 推理服务", "启动参数添加 --host 127.0.0.1")
                    }
                    if p.port == 8188 && (lowerProc.contains("python") || lowerProc.contains("comfy")) {
                        return ("疑似 ComfyUI 端口 (:8188)", "启动参数改为 --listen 127.0.0.1")
                    }
                    return nil
                }()
                guard let meta = serviceMeta else { continue }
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
            let sorted = found.sorted { ($0.isExposedToLAN ? 0 : 1) < ($1.isExposedToLAN ? 0 : 1) }
            if self.localLLMExposures != sorted {
                self.localLLMExposures = sorted
                self.recomputeDerivedAlertState()
            }
        }
    }

    // MARK: - 5-Client Anti-Ban Proxy Rule Snippet Generator (UDP-Scoped STUN Rules)

    nonisolated static func generateAntiBanRules(format: ProxyRuleClientFormat, groupName: String = "AI-Fixed") -> String {
        switch format {
        case .clashMihomo:
            return """
            # NetMeter 分流参考片段（Clash / Mihomo）
            # 建议：策略组「\(groupName)」使用 select 手动固定单节点，且成员中不要包含 DIRECT
            rules:
              # 1. 仅拦截 AI 域名的 UDP 443 (QUIC/HTTP3)，使其回退稳定 TCP TLS
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,anthropic.com)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,claude.ai)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,openai.com)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,443),(DOMAIN-SUFFIX,chatgpt.com)),REJECT
              # 2. 仅针对 UDP 协议拦截常见 STUN 穿透端口（不影响同端口 TCP 业务）
              - AND,((NETWORK,UDP),(DST-PORT,3478)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,5349)),REJECT
              - AND,((NETWORK,UDP),(DST-PORT,19302)),REJECT
              # 3. 核心对话、验证、支付与遥测域名统一走同一策略组
              - DOMAIN-SUFFIX,anthropic.com,\(groupName)
              - DOMAIN-SUFFIX,claude.ai,\(groupName)
              - DOMAIN-SUFFIX,claude.com,\(groupName)
              - DOMAIN-SUFFIX,claudeusercontent.com,\(groupName)
              - DOMAIN-SUFFIX,openai.com,\(groupName)
              - DOMAIN-SUFFIX,chatgpt.com,\(groupName)
              - DOMAIN-SUFFIX,oaistatic.com,\(groupName)
              - DOMAIN-SUFFIX,oaiusercontent.com,\(groupName)
              - DOMAIN-SUFFIX,cursor.sh,\(groupName)
              - DOMAIN-SUFFIX,cursor.com,\(groupName)
              - DOMAIN-SUFFIX,statsig.com,\(groupName)
              - DOMAIN-SUFFIX,statsigapi.net,\(groupName)
              - DOMAIN-SUFFIX,featuregates.org,\(groupName)
              - DOMAIN-SUFFIX,intercom.io,\(groupName)
              - DOMAIN-SUFFIX,intercomcdn.com,\(groupName)
              - DOMAIN-SUFFIX,sentry.io,\(groupName)
              - DOMAIN-SUFFIX,stripe.com,\(groupName)
              - DOMAIN-SUFFIX,stripe.network,\(groupName)
              - DOMAIN-SUFFIX,challenges.cloudflare.com,\(groupName)
              - DOMAIN-SUFFIX,datadoghq.com,\(groupName)
              - DOMAIN-SUFFIX,browser-intake-datadoghq.com,\(groupName)
            """
        case .surge:
            return """
            # NetMeter 分流参考片段（Surge）
            [Rule]
            AND,((PROTOCOL,UDP),(DEST-PORT,443),(DOMAIN-SUFFIX,anthropic.com)),REJECT-NO-DROP
            AND,((PROTOCOL,UDP),(DEST-PORT,443),(DOMAIN-SUFFIX,claude.ai)),REJECT-NO-DROP
            AND,((PROTOCOL,UDP),(DEST-PORT,3478)),REJECT
            AND,((PROTOCOL,UDP),(DEST-PORT,5349)),REJECT
            AND,((PROTOCOL,UDP),(DEST-PORT,19302)),REJECT
            DOMAIN-SUFFIX,anthropic.com,\(groupName)
            DOMAIN-SUFFIX,claude.ai,\(groupName)
            DOMAIN-SUFFIX,claude.com,\(groupName)
            DOMAIN-SUFFIX,claudeusercontent.com,\(groupName)
            DOMAIN-SUFFIX,openai.com,\(groupName)
            DOMAIN-SUFFIX,chatgpt.com,\(groupName)
            DOMAIN-SUFFIX,oaistatic.com,\(groupName)
            DOMAIN-SUFFIX,cursor.sh,\(groupName)
            DOMAIN-SUFFIX,statsig.com,\(groupName)
            DOMAIN-SUFFIX,statsigapi.net,\(groupName)
            DOMAIN-SUFFIX,featuregates.org,\(groupName)
            DOMAIN-SUFFIX,intercom.io,\(groupName)
            DOMAIN-SUFFIX,intercomcdn.com,\(groupName)
            DOMAIN-SUFFIX,sentry.io,\(groupName)
            DOMAIN-SUFFIX,stripe.com,\(groupName)
            DOMAIN-SUFFIX,stripe.network,\(groupName)
            DOMAIN-SUFFIX,challenges.cloudflare.com,\(groupName)
            DOMAIN-SUFFIX,datadoghq.com,\(groupName)
            DOMAIN-SUFFIX,browser-intake-datadoghq.com,\(groupName)
            """
        case .shadowrocket:
            return """
            # NetMeter 分流参考片段（Shadowrocket · 注意：DEST-PORT 会同时匹配 TCP/UDP）
            DEST-PORT,3478,REJECT
            DEST-PORT,5349,REJECT
            DEST-PORT,19302,REJECT
            DOMAIN-SUFFIX,anthropic.com,\(groupName)
            DOMAIN-SUFFIX,claude.ai,\(groupName)
            DOMAIN-SUFFIX,claude.com,\(groupName)
            DOMAIN-SUFFIX,claudeusercontent.com,\(groupName)
            DOMAIN-SUFFIX,openai.com,\(groupName)
            DOMAIN-SUFFIX,chatgpt.com,\(groupName)
            DOMAIN-SUFFIX,cursor.sh,\(groupName)
            DOMAIN-SUFFIX,statsig.com,\(groupName)
            DOMAIN-SUFFIX,statsigapi.net,\(groupName)
            DOMAIN-SUFFIX,featuregates.org,\(groupName)
            DOMAIN-SUFFIX,intercom.io,\(groupName)
            DOMAIN-SUFFIX,intercomcdn.com,\(groupName)
            DOMAIN-SUFFIX,sentry.io,\(groupName)
            DOMAIN-SUFFIX,stripe.com,\(groupName)
            DOMAIN-SUFFIX,stripe.network,\(groupName)
            DOMAIN-SUFFIX,challenges.cloudflare.com,\(groupName)
            DOMAIN-SUFFIX,datadoghq.com,\(groupName)
            DOMAIN-SUFFIX,browser-intake-datadoghq.com,\(groupName)
            """
        case .singBox:
            return """
            {
              "route": {
                "rules": [
                  {
                    "network": "udp",
                    "port": [3478, 5349, 19302],
                    "action": "reject"
                  },
                  {
                    "network": "udp",
                    "port": [443],
                    "domain_suffix": ["anthropic.com", "claude.ai", "openai.com", "chatgpt.com"],
                    "action": "reject"
                  },
                  {
                    "domain_suffix": [
                      "anthropic.com", "claude.ai", "claude.com", "claudeusercontent.com",
                      "openai.com", "chatgpt.com", "oaistatic.com",
                      "cursor.sh", "statsig.com", "statsigapi.net", "featuregates.org",
                      "intercom.io", "intercomcdn.com", "sentry.io",
                      "stripe.com", "stripe.network", "challenges.cloudflare.com",
                      "datadoghq.com", "browser-intake-datadoghq.com"
                    ],
                    "outbound": "\(groupName)"
                  }
                ]
              }
            }
            """
        case .quantumultX:
            return """
            ; NetMeter 分流参考片段（Quantumult X · 仅域名规则，不含 UDP STUN 端口拦截）
            host-suffix, anthropic.com, \(groupName)
            host-suffix, claude.ai, \(groupName)
            host-suffix, claude.com, \(groupName)
            host-suffix, claudeusercontent.com, \(groupName)
            host-suffix, openai.com, \(groupName)
            host-suffix, chatgpt.com, \(groupName)
            host-suffix, cursor.sh, \(groupName)
            host-suffix, statsig.com, \(groupName)
            host-suffix, statsigapi.net, \(groupName)
            host-suffix, featuregates.org, \(groupName)
            host-suffix, intercom.io, \(groupName)
            host-suffix, intercomcdn.com, \(groupName)
            host-suffix, sentry.io, \(groupName)
            host-suffix, stripe.com, \(groupName)
            host-suffix, stripe.network, \(groupName)
            host-suffix, challenges.cloudflare.com, \(groupName)
            host-suffix, datadoghq.com, \(groupName)
            host-suffix, browser-intake-datadoghq.com, \(groupName)
            """
        }
    }

    // MARK: - Pure Off-Main Process & Socket Aggregation (120Hz Zero Main-Thread Work)

    private struct AIProcessSpec: Sendable {
        let shortBinary: String
        let displayName: String
        let roleTag: String
        let isLocalInferenceProduct: Bool
    }

    private nonisolated static func readMaskedClaudeCLIProxyStatusOffMain(
        discoveredPorts: [Int],
        hasActiveTUN: Bool
    ) -> ClaudeCLIProxyStatus {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")
        let backupURL = claudeDir.appendingPathComponent("settings.json.netmeter.bak")
        let port = discoveredPorts.first(where: { $0 > 0 }) ?? 7890

        var st = ClaudeCLIProxyStatus(
            settingsFilePath: settingsURL.path,
            fileExists: FileManager.default.fileExists(atPath: settingsURL.path),
            maskedHTTPSProxy: "",
            maskedHTTPProxy: "",
            backupExists: FileManager.default.fileExists(atPath: backupURL.path),
            recommendedProxyURL: "http://127.0.0.1:\(port)",
            statusMessage: ""
        )

        if st.fileExists,
           let data = try? Data(contentsOf: settingsURL),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let env = root["env"] as? [String: Any] {
            let rawHTTPS = (env["HTTPS_PROXY"] as? String) ?? (env["https_proxy"] as? String) ?? ""
            let rawHTTP = (env["HTTP_PROXY"] as? String) ?? (env["http_proxy"] as? String) ?? ""
            if !rawHTTPS.isEmpty {
                st.maskedHTTPSProxy = AICLIEnvironmentAuditor.maskSensitiveEnvValue(key: "HTTPS_PROXY", value: rawHTTPS)
            }
            if !rawHTTP.isEmpty {
                st.maskedHTTPProxy = AICLIEnvironmentAuditor.maskSensitiveEnvValue(key: "HTTP_PROXY", value: rawHTTP)
            }
        }

        if !st.maskedHTTPSProxy.isEmpty {
            st.statusMessage = "用户级 ~/.claude/settings.json 已配置 HTTPS_PROXY = \(st.maskedHTTPSProxy)"
        } else if hasActiveTUN {
            st.statusMessage = "未在 ~/.claude/settings.json 配置固定代理端口（当前检测到虚拟网卡在线）"
        } else {
            st.statusMessage = "未在 ~/.claude/settings.json 配置代理端口，且未见虚拟网卡在线；可在下方复制配置片段手动添加。"
        }
        return st
    }

    private nonisolated static func computeWatchedProcessesOffMain(
        connections: [ActiveConnection],
        discoveredProxyPorts: Set<Int>,
        tunNames: [String],
        tunLocalIPs: Set<String>,
        primaryPhysicalBSD: String,
        verifiedOverseasSummary: String,
        directCNIP: String
    ) -> [AIWatchedProcessItem] {
        let table = scanRunningAIProcessTableSync()
        let pidSet = Set(table.map(\.pid))
        let sockMap = scanEstablishedSocketsForPIDsSync(targetPIDs: pidSet)
        let primaryTUN = tunNames.first(where: { $0 != "utun1024" }) ?? tunNames.first ?? "utun"

        // 严格按精确 PID 关联连接，绝不用同名进程交叉借用其他无关进程的套接字！
        var connsByPID: [Int32: [ActiveConnection]] = [:]
        for c in connections {
            if let pid = c.pid, pid > 0 {
                connsByPID[pid, default: []].append(c)
            }
        }

        // 展示层按应用 displayName 聚合（例如 19 个终端里的 Antigravity 聚合成 1 行「共 19 个实例」），避免刷屏！
        var orderedNames: [String] = []
        var groupedByApp: [String: [(pid: Int32, ppid: Int32, spec: AIProcessSpec)]] = [:]
        for row in table {
            let key = row.spec.displayName
            if groupedByApp[key] == nil {
                orderedNames.append(key)
            }
            groupedByApp[key, default: []].append(row)
        }

        var results: [AIWatchedProcessItem] = []
        for appName in orderedNames {
            guard let members = groupedByApp[appName],
                  let lead = members.min(by: { $0.pid < $1.pid }) else { continue }

            var matchedProxyPort: Int? = nil
            var matchedTUN: String? = nil
            var directBSD: String? = nil
            var hasUnknownExternal = false
            var directEndpoints: [String] = []
            var seenFlowKeys = Set<String>()
            var upSum: Double = 0
            var downSum: Double = 0

            for m in members {
                for s in sockMap[m.pid] ?? [] {
                    if s.localHost.hasPrefix("fe80:") || s.remoteHost.hasPrefix("fe80:") { continue }
                    let flowKey = "\(m.pid):\(s.localHost):\(s.localPort)->\(s.remoteHost):\(s.remotePort)"
                    if s.remoteHost == "127.0.0.1" || s.remoteHost == "::1" || s.remoteHost == "localhost" {
                        if discoveredProxyPorts.contains(s.remotePort) {
                            matchedProxyPort = s.remotePort
                            seenFlowKeys.insert(flowKey)
                        }
                        continue
                    }

                    let isV6 = s.remoteHost.contains(":")
                    if LANClassifier.isLANAddress(s.remoteHost, isV6: isV6) || LANClassifier.isOverlayOrCGNAT(s.remoteHost, isV6: isV6) {
                        continue
                    }

                    seenFlowKeys.insert(flowKey)
                    if isProxyTUNAddress(s.localHost) || isProxyTUNAddress(s.remoteHost) || tunLocalIPs.contains(s.localHost) {
                        matchedTUN = primaryTUN
                    } else if !s.localHost.isEmpty {
                        directBSD = primaryPhysicalBSD
                        let ep = s.remotePort > 0 ? "\(s.remoteHost):\(s.remotePort)" : s.remoteHost
                        if !directEndpoints.contains(ep) && directEndpoints.count < 3 {
                            directEndpoints.append(ep)
                        }
                    } else {
                        hasUnknownExternal = true
                    }
                }

                for c in connsByPID[m.pid] ?? [] {
                    upSum += c.upRate
                    downSum += c.downRate
                    let rAddr = c.remoteAddress
                    let rPort = Int(c.remotePort) ?? 0
                    let iface = c.interfaceName
                    if rAddr.isEmpty || rAddr == "*" || rAddr == "0.0.0.0" { continue }
                    if rAddr == "127.0.0.1" || rAddr == "::1" || rAddr == "localhost" {
                        if discoveredProxyPorts.contains(rPort) {
                            matchedProxyPort = rPort
                            seenFlowKeys.insert("nt:\(m.pid)->127.0.0.1:\(rPort)")
                        }
                        continue
                    }
                    let isV6 = rAddr.contains(":")
                    if c.isLAN || LANClassifier.isOverlayOrCGNAT(rAddr, isV6: isV6) { continue }

                    seenFlowKeys.insert("nt:\(m.pid)->\(rAddr):\(rPort)")

                    if iface.hasPrefix("utun") || isProxyTUNAddress(rAddr) {
                        matchedTUN = iface.isEmpty ? primaryTUN : iface
                    } else if !iface.isEmpty {
                        directBSD = iface
                        let ep = rPort > 0 ? "\(rAddr):\(rPort)" : rAddr
                        if !directEndpoints.contains(ep) && directEndpoints.count < 3 {
                            directEndpoints.append(ep)
                        }
                    } else {
                        hasUnknownExternal = true
                    }
                }
            }

            let hasProxied = (matchedProxyPort != nil || matchedTUN != nil)
            let hasDirect = !directEndpoints.isEmpty
            let splitLeak = hasProxied && hasDirect

            let hop: AIRelayHopKind
            let exitDesc: String
            if hasDirect && !hasProxied {
                hop = .directPhysical(bsdName: directBSD ?? primaryPhysicalBSD)
                exitDesc = directCNIP.isEmpty
                    ? "直连目标: \(directEndpoints.joined(separator: ", "))"
                    : "⚠️ 🇨🇳 \(directCNIP)（目标 \(directEndpoints.first ?? "")）"
            } else if splitLeak {
                hop = .directPhysical(bsdName: directBSD ?? primaryPhysicalBSD)
                exitDesc = "⚠️ 混合路径（含直连 \(directEndpoints.first ?? directCNIP)）"
            } else if let port = matchedProxyPort {
                hop = .localProxy(port: port)
                exitDesc = verifiedOverseasSummary.isEmpty ? "经本机代理 127.0.0.1:\(port)" : verifiedOverseasSummary
            } else if let tun = matchedTUN {
                hop = .tunTunnel(bsdName: tun)
                exitDesc = verifiedOverseasSummary.isEmpty ? "经虚拟网卡 \(tun)" : verifiedOverseasSummary
            } else if hasUnknownExternal {
                hop = .unknownEndpoint
                exitDesc = "存在外网连接，未能确认出站网卡"
            } else {
                hop = .standby
                if lead.spec.isLocalInferenceProduct {
                    exitDesc = "本机推理服务（无外网连接）"
                } else if !tunNames.isEmpty && !verifiedOverseasSummary.isEmpty {
                    exitDesc = "待命 · 隧道默认走 \(verifiedOverseasSummary)"
                } else {
                    exitDesc = "当前采样无活动外连"
                }
            }

            results.append(AIWatchedProcessItem(
                pid: lead.pid,
                instanceCount: members.count,
                rawProcess: lead.spec.shortBinary,
                displayName: lead.spec.displayName,
                roleTag: lead.spec.roleTag,
                isLocalInferenceProduct: lead.spec.isLocalInferenceProduct,
                relayHop: hop,
                exitBadge: exitDesc,
                activeSocketCount: seenFlowKeys.count,
                directWanEndpoints: directEndpoints,
                hasSplitTelemetryLeak: splitLeak,
                upRate: upSum,
                downRate: downSum
            ))
        }

        results.sort { a, b in
            if a.hasSplitTelemetryLeak != b.hasSplitTelemetryLeak { return a.hasSplitTelemetryLeak }
            if !a.relayHop.isSafeForOverseasAI != !b.relayHop.isSafeForOverseasAI { return !a.relayHop.isSafeForOverseasAI }
            if (a.activeSocketCount > 0) != (b.activeSocketCount > 0) { return a.activeSocketCount > 0 }
            return a.displayName < b.displayName
        }
        return results
    }

    nonisolated private static func isProxyTUNAddress(_ ip: String) -> Bool {
        guard !ip.isEmpty else { return false }
        let isV6 = ip.contains(":")
        if LANClassifier.isOverlayOrCGNAT(ip, isV6: isV6) { return false }
        if LANClassifier.isFakeIP(ip, isV6: isV6) { return true }
        if !isV6 && ip.hasPrefix("172.19.") { return true }
        return false
    }

    /// 严格先提取可执行文件本身（argv[0]），再做 .app 包路径与解释器归类（修复 `vim /Applications/Claude.app/...` 参数污染归类的漏洞）
    nonisolated static func classifyAIProcessCommand(_ command: String) -> (shortBinary: String, displayName: String, roleTag: String, isLocal: Bool)? {
        guard let s = classifyAIProcess(comm: command) else { return nil }
        return (s.shortBinary, s.displayName, s.roleTag, s.isLocalInferenceProduct)
    }

    nonisolated private static func classifyAIProcess(comm: String) -> AIProcessSpec? {
        let trimmed = comm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. 提取首个可执行路径 token（仅当命令行本身以 .app/Contents/MacOS/ 开头时才按 .app 路径解析，杜绝 `vim /Applications/Claude.app/...` 参数污染）
        let executablePart: String = {
            if let macosRange = trimmed.range(of: ".app/Contents/MacOS/", options: .caseInsensitive) {
                let beforeApp = trimmed[..<macosRange.lowerBound]
                // 只有在 .app 之前没有普通命令前缀（即必须以 "/" 开头且不含 " /" 参数分隔）才视为 argv[0]
                if beforeApp.hasPrefix("/") && !beforeApp.contains(" /") {
                    let afterMacOS = trimmed[macosRange.upperBound...]
                    if let argSplit = afterMacOS.range(of: " --") ?? afterMacOS.range(of: " -") {
                        return String(trimmed[..<argSplit.lowerBound])
                    }
                    return trimmed
                }
            }
            return trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? trimmed
        }()

        let execLower = executablePart.lowercased()

        // 2. 仅针对可执行文件路径本身（而非参数！）匹配 .app 应用包
        if let appRange = execLower.range(of: ".app/contents/") {
            let bundlePrefix = String(execLower[..<appRange.lowerBound]) + ".app/"
            if bundlePrefix.contains("/antigravity.app/") {
                return AIProcessSpec(shortBinary: "agy", displayName: "Antigravity", roleTag: "AI Agent", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/claude.app/") {
                return AIProcessSpec(shortBinary: "Claude", displayName: "Claude Desktop", roleTag: "桌面客户端", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/chatgpt.app/") {
                return AIProcessSpec(shortBinary: "ChatGPT", displayName: "ChatGPT Desktop", roleTag: "桌面客户端", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/cursor.app/") {
                return AIProcessSpec(shortBinary: "Cursor", displayName: "Cursor", roleTag: "AI IDE", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/windsurf.app/") {
                return AIProcessSpec(shortBinary: "Windsurf", displayName: "Windsurf", roleTag: "AI IDE", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/cherry studio.app/") || bundlePrefix.contains("/cherrystudio.app/") {
                return AIProcessSpec(shortBinary: "CherryStudio", displayName: "Cherry Studio", roleTag: "聚合客户端", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/chatbox.app/") {
                return AIProcessSpec(shortBinary: "Chatbox", displayName: "Chatbox", roleTag: "聚合客户端", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/ollama.app/") {
                return AIProcessSpec(shortBinary: "ollama", displayName: "Ollama", roleTag: "本地推理", isLocalInferenceProduct: true)
            }
            if bundlePrefix.contains("/lm studio.app/") || bundlePrefix.contains("/lmstudio.app/") {
                return AIProcessSpec(shortBinary: "LMStudio", displayName: "LM Studio", roleTag: "本地推理", isLocalInferenceProduct: true)
            }
            if bundlePrefix.contains("/opencode.app/") {
                return AIProcessSpec(shortBinary: "opencode", displayName: "OpenCode", roleTag: "AI IDE", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/trae.app/") {
                return AIProcessSpec(shortBinary: "Trae", displayName: "Trae", roleTag: "AI IDE", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/kiro.app/") {
                return AIProcessSpec(shortBinary: "Kiro", displayName: "Kiro", roleTag: "AI IDE", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/qoder.app/") {
                return AIProcessSpec(shortBinary: "Qoder", displayName: "Qoder", roleTag: "AI IDE", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/perplexity.app/") {
                return AIProcessSpec(shortBinary: "Perplexity", displayName: "Perplexity", roleTag: "桌面客户端", isLocalInferenceProduct: false)
            }
            if bundlePrefix.contains("/poe.app/") {
                return AIProcessSpec(shortBinary: "Poe", displayName: "Poe", roleTag: "聚合客户端", isLocalInferenceProduct: false)
            }
            // 其他无关 .app（如 Chrome / VSCode / Safari）即便命令行参数出现 claude 字样也直接排除
            return nil
        }

        // 3. 解析 CLI 命令行首二进制与解释器入口
        let rawTokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard var idx = rawTokens.firstIndex(where: { !$0.isEmpty }) else { return nil }
        var execBase = (rawTokens[idx] as NSString).lastPathComponent.lowercased()

        if execBase == "env" {
            idx += 1
            while idx < rawTokens.count {
                let tok = rawTokens[idx]
                if tok.hasPrefix("-") || (tok.contains("=") && !tok.hasPrefix("/")) {
                    idx += 1
                } else {
                    break
                }
            }
            guard idx < rawTokens.count else { return nil }
            execBase = (rawTokens[idx] as NSString).lastPathComponent.lowercased()
        }

        let excludedExecs: Set<String> = [
            "cloudd", "cloudphotod", "gitstatusd", "grep", "rg", "egrep", "fgrep",
            "awk", "sed", "cat", "less", "more", "tail", "head", "vim", "nvim", "vi",
            "nano", "git", "zsh", "bash", "sh", "fish", "ps", "lsof", "pkill", "pgrep", "kill", "open"
        ]
        if excludedExecs.contains(execBase) || execBase.contains("apple") || execBase.contains("cloudd") {
            return nil
        }

        switch execBase {
        case "claude", "claude-code":
            return AIProcessSpec(shortBinary: "claude", displayName: "Claude Code CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
        case "codex":
            return AIProcessSpec(shortBinary: "codex", displayName: "OpenAI Codex CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
        case "grok":
            return AIProcessSpec(shortBinary: "grok", displayName: "Grok CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
        case "opencode":
            return AIProcessSpec(shortBinary: "opencode", displayName: "OpenCode CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
        case "antigravity", "agy":
            return AIProcessSpec(shortBinary: "agy", displayName: "Antigravity", roleTag: "AI Agent", isLocalInferenceProduct: false)
        case "aider":
            return AIProcessSpec(shortBinary: "aider", displayName: "Aider CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
        case "ollama":
            return AIProcessSpec(shortBinary: "ollama", displayName: "Ollama", roleTag: "本地推理", isLocalInferenceProduct: true)
        default:
            if execBase.hasPrefix("grok-") {
                return AIProcessSpec(shortBinary: "grok", displayName: "Grok CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
            }
            break
        }

        let isInterpreter = execBase == "node"
            || execBase == "nodejs"
            || execBase == "bun"
            || execBase == "deno"
            || execBase == "python"
            || execBase.hasPrefix("python3")

        if isInterpreter {
            // 跳过常见带参数值的解释器选项（如 -e / -c / -r / --require / --import），避免把参数值误判为入口脚本
            let valueTakingFlags: Set<String> = ["-e", "--eval", "-p", "--print", "-r", "--require", "--import", "--loader", "-c"]
            let argTokens = Array(rawTokens.dropFirst(idx + 1))
            var aIdx = 0
            while aIdx < argTokens.count {
                let rawArg = argTokens[aIdx]
                if rawArg == "-m", aIdx + 1 < argTokens.count {
                    let mod = argTokens[aIdx + 1].lowercased()
                    if mod == "aider" || mod.hasPrefix("aider.") {
                        return AIProcessSpec(shortBinary: "aider", displayName: "Aider CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
                    }
                    return nil
                }
                if valueTakingFlags.contains(rawArg) {
                    aIdx += 2
                    continue
                }
                if rawArg.hasPrefix("-") {
                    aIdx += 1
                    continue
                }
                // 找到真正的入口脚本路径
                let lowerArg = rawArg.lowercased()
                let scriptBase = (lowerArg as NSString).lastPathComponent
                if lowerArg.contains("@anthropic-ai/claude-code") || scriptBase == "claude" || scriptBase == "claude-code" {
                    return AIProcessSpec(shortBinary: "claude", displayName: "Claude Code CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
                }
                if lowerArg.contains("@openai/codex") || lowerArg.contains("codex-runtimes") || scriptBase == "codex" {
                    return AIProcessSpec(shortBinary: "codex", displayName: "OpenAI Codex CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
                }
                if lowerArg.contains("aider-chat") || scriptBase == "aider" {
                    return AIProcessSpec(shortBinary: "aider", displayName: "Aider CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
                }
                if lowerArg.contains("@xai/grok") || scriptBase == "grok" {
                    return AIProcessSpec(shortBinary: "grok", displayName: "Grok CLI", roleTag: "CLI 工具", isLocalInferenceProduct: false)
                }
                break
            }
        }
        return nil
    }

    nonisolated private static func scanRunningAIProcessTableSync() -> [(pid: Int32, ppid: Int32, spec: AIProcessSpec)] {
        guard let out = SafeProcessRunner.run(
            executable: "/bin/ps",
            arguments: ["-axo", "pid=,ppid=,command="],
            environment: ["PATH": "/bin:/usr/bin", "LC_ALL": "C"],
            timeout: 2.2,
            maxStdoutBytes: 512 * 1024
        ), !out.timedOut,
        let text = String(data: out.stdout, encoding: .utf8), !text.isEmpty else {
            return []
        }

        var rows: [(pid: Int32, ppid: Int32, spec: AIProcessSpec)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 3,
                  let pid = Int32(parts[0]),
                  let ppid = Int32(parts[1]) else { continue }
            let comm = String(parts[2])
            if let spec = classifyAIProcess(comm: comm) {
                rows.append((pid, ppid, spec))
            }
        }
        return rows
    }

    nonisolated private static func scanEstablishedSocketsForPIDsSync(targetPIDs: Set<Int32>) -> [Int32: [EstablishedSocketPair]] {
        guard !targetPIDs.isEmpty else { return [:] }
        let pidArg = targetPIDs.sorted().map(String.init).joined(separator: ",")
        guard let out = SafeProcessRunner.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-a", "-p", pidArg, "-nP", "-iTCP", "-sTCP:ESTABLISHED", "-F", "pn"],
            environment: ["PATH": "/usr/sbin:/usr/bin:/bin", "LC_ALL": "C"],
            timeout: 2.2,
            maxStdoutBytes: 256 * 1024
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

    // MARK: - Logging & System Notifications

    private func appendLog(level: InsightLevel, title: String, detail: String) {
        let entry = AIShieldEventLog(timestamp: Date(), level: level, title: title, detail: detail)
        shieldLogs.insert(entry, at: 0)
        if shieldLogs.count > 25 {
            shieldLogs.removeLast(shieldLogs.count - 25)
        }
    }

    func refreshNotificationAuthStatus() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let denied = (settings.authorizationStatus == .denied)
            DispatchQueue.main.async {
                if self?.notificationAuthDenied != denied {
                    self?.notificationAuthDenied = denied
                }
            }
        }
    }

    private func postSystemNotification(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        // 系统通知默认对公网 IP 脱敏，防止锁屏横幅直接泄露节点或宽带 IP
        let safeBody = Fmt.maskIP(body, masked: true)
        NetworkActivityLogStore.shared.record(
            category: .aiGuard,
            severity: .warning,
            title: title,
            detail: safeBody
        )
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                self?.notificationAuthDenied = (settings.authorizationStatus == .denied)
            }
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = safeBody
            content.sound = .default
            let req = UNNotificationRequest(identifier: "nm.aiguard.\(UUID().uuidString)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
    }
}

private final class GatewayMetricsCaptureDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    var latestMetrics: URLSessionTaskMetrics?
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        self.latestMetrics = metrics
    }
}

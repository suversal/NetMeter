import AppKit
import CoreWLAN
import CryptoKit
import Darwin
import Foundation
import SystemConfiguration

// MARK: - Data Models for Network Control Center

struct DNSPreset: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var subtitle: String
    var servers: [String]       // 空数组代表 DHCP 默认 ("Empty")
    var isBuiltIn: Bool = true

    var primaryIPv4: String {
        servers.first(where: { !$0.contains(":") }) ?? ""
    }

    var serversDisplay: String {
        servers.isEmpty ? "跟随路由器 DHCP 自动分配" : servers.joined(separator: " · ")
    }

    static let builtInList: [DNSPreset] = [
        DNSPreset(
            id: "dhcp",
            name: "系统默认 (DHCP)",
            subtitle: "自动跟随当前路由器或运营商下发 DNS",
            servers: []
        ),
        DNSPreset(
            id: "alidns",
            name: "阿里公共 DNS",
            subtitle: "国内访问稳定低延迟，双栈支持",
            servers: ["223.5.5.5", "223.6.6.6", "2400:3200::1"]
        ),
        DNSPreset(
            id: "dnspod",
            name: "腾讯 DNSPod",
            subtitle: "国内主流 CDN 智能调度友好",
            servers: ["119.29.29.29", "182.254.116.116"]
        ),
        DNSPreset(
            id: "cloudflare",
            name: "Cloudflare 1.1.1.1",
            subtitle: "全球任播极速隐私解析",
            servers: ["1.1.1.1", "1.0.0.1", "2606:4700:4700::1111"]
        ),
        DNSPreset(
            id: "google",
            name: "Google Public DNS",
            subtitle: "国际站点无污染标准解析",
            servers: ["8.8.8.8", "8.8.4.4", "2001:4860:4860::8888"]
        ),
        DNSPreset(
            id: "quad9",
            name: "Quad9 安全防护",
            subtitle: "自动拦截恶意域名与钓鱼节点",
            servers: ["9.9.9.9", "149.112.112.112"]
        ),
        DNSPreset(
            id: "114dns",
            name: "114 + 百度公共组",
            subtitle: "国内基础宽带通用备选",
            servers: ["114.114.114.114", "180.76.76.76"]
        ),
    ]
}

struct DNSBenchmarkResult: Identifiable, Equatable, Sendable {
    var id: String { presetId }
    let presetId: String
    let name: String
    let serverIP: String
    let avgLatencyMs: Double?
    let successCount: Int
    let totalProbes: Int
}

enum IPv6ConfigMode: String, CaseIterable, Identifiable, Sendable {
    case automatic = "自动"
    case linkLocal = "仅本地链路"
    case off = "关闭 IPv6"

    var id: String { rawValue }
}

struct ManagedNetworkService: Identifiable, Equatable, Sendable {
    var id: String { serviceName }
    let orderIndex: Int
    let serviceName: String         // 如 "Wi-Fi" / "USB 10/100/1000 LAN"
    let hardwarePort: String
    let bsdDevice: String           // 如 "en0"
    var isEnabled: Bool
    var ipv4Address: String
    var configuredDNS: [String]     // 空代表 DHCP 默认
    var ipv6Mode: IPv6ConfigMode
    var mtu: Int
}

struct SystemProxySnapshot: Equatable, Sendable {
    var serviceName: String = "Wi-Fi"
    var httpEnabled: Bool = false
    var httpHost: String = "127.0.0.1"
    var httpPort: Int = 7890

    var httpsEnabled: Bool = false
    var httpsHost: String = "127.0.0.1"
    var httpsPort: Int = 7890

    var socksEnabled: Bool = false
    var socksHost: String = "127.0.0.1"
    var socksPort: Int = 7890

    var autoProxyEnabled: Bool = false
    var autoProxyURL: String = ""

    var bypassDomains: [String] = ["127.0.0.1", "localhost", "*.local", "192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12"]

    var anyEnabled: Bool {
        httpEnabled || httpsEnabled || socksEnabled || autoProxyEnabled
    }

    var summaryLabel: String {
        if httpEnabled || httpsEnabled || socksEnabled {
            let host = httpEnabled ? httpHost : (httpsEnabled ? httpsHost : socksHost)
            let port = httpEnabled ? httpPort : (httpsEnabled ? httpsPort : socksPort)
            return "\(host):\(port)"
        }
        if autoProxyEnabled {
            return "PAC 自动代理"
        }
        return "已关闭"
    }
}

struct DeadProxyAlert: Equatable, Sendable {
    let serviceName: String
    let endpoint: String
    let detail: String
}

struct NetworkControlRecoverySnapshot: Equatable, Sendable {
    let capturedAt: Date
    let actionLabel: String
    let serviceName: String
    let configuredDNS: [String]
    let proxySnapshot: SystemProxySnapshot
}

enum SSIDProxyRuleAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case keep = "保持不变"
    case disableProxy = "自动关闭系统代理"
    case enableLocalProxy = "自动开启本地代理"

    var id: String { rawValue }
}

struct SSIDAutomationRule: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var matchSSID: String           // 具体 Wi-Fi 名称，或 "__HOTSPOT__" 匹配任意个人热点
    var isEnabled: Bool
    var dnsPresetId: String?        // nil 表示不改 DNS
    var proxyAction: SSIDProxyRuleAction
    var localProxyPort: Int

    var displayTrigger: String {
        matchSSID == "__HOTSPOT__" ? "任意手机个人热点" : "Wi‑Fi: \(matchSSID)"
    }
}

struct HostsProfile: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var isEnabled: Bool
    var content: String
    var updatedAt: Date
}

struct SystemSharingPortStatus: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let portLabel: String
    let isListening: Bool
    let isExposedToLAN: Bool
    let processHint: String
    let impactNote: String
    let settingsURLString: String
}

struct PersistedNetworkControlStore: Codable {
    var customDNSPresets: [DNSPreset] = []
    var ssidRules: [SSIDAutomationRule] = []
    var hostsProfiles: [HostsProfile] = [
        HostsProfile(
            id: "dev_local",
            name: "本地开发示例",
            isEnabled: false,
            content: "# 示例映射（勾选此方案并点击「应用到系统 Hosts」即可生效）\n# 127.0.0.1 dev.local api.dev.local",
            updatedAt: Date()
        )
    ]
    var preferredProxyHost: String = "127.0.0.1"
    var preferredProxyPort: Int = 7890
}

// MARK: - Privileged Command Helper (Standard macOS Authorization Dialog)

enum PrivilegedShellExecutor {
    struct Result: Sendable {
        let succeeded: Bool
        let output: String
        let errorMessage: String?
    }

    /// 优先尝试普通权限直接执行；仅当返回非 0 且需要管理员权限时，唤起 macOS 原生密码 / Touch ID 授权框
    static func runCommandOrElevate(
        executable: String,
        arguments: [String],
        alwaysRequireAdmin: Bool = false
    ) -> Result {
        if !alwaysRequireAdmin {
            if let direct = SafeProcessRunner.run(executable: executable, arguments: arguments, timeout: 6.0),
               !direct.timedOut,
               direct.status == 0 {
                let out = String(data: direct.stdout, encoding: .utf8) ?? ""
                return Result(succeeded: true, output: out, errorMessage: nil)
            }
        }
        let cmd = ([executable] + arguments).map(shellSingleQuote).joined(separator: " ")
        return runElevatedShellScript(cmd)
    }

    static func runElevatedShellScript(_ shellCommand: String, timeout: TimeInterval = 90.0) -> Result {
        let escapedForAppleScript = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        let source = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        // 在独立并发提权队列通过 /usr/bin/osascript 执行管理员提权弹窗，配 90 秒超时看门狗，绝不阻塞主线程或串行 workerQueue
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            return Result(succeeded: false, output: "", errorMessage: "无法唤起系统管理员授权组件")
        }

        final class ScriptBuffers: @unchecked Sendable {
            var out = Data()
            var err = Data()
            var timedOut = false
            let lock = NSLock()
        }
        let bufs = ScriptBuffers()
        let pid = proc.processIdentifier

        let watchdog = DispatchWorkItem {
            bufs.lock.lock()
            bufs.timedOut = true
            bufs.lock.unlock()
            if proc.isRunning {
                proc.terminate()
                if pid > 1 {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                        if proc.isRunning {
                            _ = Darwin.kill(pid, SIGKILL)
                        }
                    }
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(5.0, timeout), execute: watchdog)

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            bufs.lock.lock(); bufs.out = d; bufs.lock.unlock()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            bufs.lock.lock(); bufs.err = d; bufs.lock.unlock()
            group.leave()
        }
        group.wait()
        proc.waitUntilExit()
        watchdog.cancel()
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()

        bufs.lock.lock()
        let didTimeout = bufs.timedOut
        let outStr = String(data: bufs.out, encoding: .utf8) ?? ""
        let errStr = (String(data: bufs.err, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        bufs.lock.unlock()

        if didTimeout {
            return Result(succeeded: false, output: "", errorMessage: "管理员授权等待超时（\(Int(timeout)) 秒），已自动取消")
        }
        if proc.terminationStatus == 0 {
            return Result(succeeded: true, output: outStr, errorMessage: nil)
        }
        if errStr.contains("-128") || errStr.localizedCaseInsensitiveContains("User canceled") || errStr.contains("用户已取消") {
            return Result(succeeded: false, output: "", errorMessage: "已取消管理员授权")
        }
        return Result(succeeded: false, output: "", errorMessage: errStr.isEmpty ? "管理员命令执行失败（状态码 \(proc.terminationStatus)）" : errStr)
    }

    static func shellSingleQuote(_ arg: String) -> String {
        "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Main Network Control Service

@MainActor
final class NetworkControlService: ObservableObject {
    @Published var services: [ManagedNetworkService] = []
    @Published var selectedServiceName: String = "Wi-Fi"
    @Published var proxySnapshot: SystemProxySnapshot = SystemProxySnapshot()
    @Published var deadProxyAlert: DeadProxyAlert? = nil

    @Published var networkLocations: [String] = ["Automatic"]
    @Published var currentSystemLocation: String = "Automatic"
    @Published var wifiPowerOn: Bool = true
    @Published var wifiBSDName: String = "en0"

    @Published var customDNSPresets: [DNSPreset] = []
    @Published var dnsBenchmarks: [DNSBenchmarkResult] = []
    @Published var isBenchmarkingDNS: Bool = false

    @Published var ssidRules: [SSIDAutomationRule] = []
    @Published var hostsProfiles: [HostsProfile] = []
    @Published var systemHostsUnmanagedPreview: String = ""

    @Published var preferredProxyHost: String = "127.0.0.1"
    @Published var preferredProxyPort: Int = 7890
    @Published var systemSharingItems: [SystemSharingPortStatus] = []
    @Published var appFirewallEnabled: Bool? = nil

    @Published var isBusy: Bool = false
    @Published var lastRecoverySnapshot: NetworkControlRecoverySnapshot? = nil
    @Published var statusBanner: (message: String, isError: Bool)? = nil

    private let workerQueue = DispatchQueue(label: "com.local.netmeter.netcontrol", qos: .userInitiated)
    private let privilegedQueue = DispatchQueue(label: "com.local.netmeter.netcontrol.privileged", qos: .userInitiated)
    private var lastAutoAppliedSSIDKey: String = ""
    private var statusClearTask: Task<Void, Never>? = nil

    private static var configFileURL: URL {
        Database.supportDir.appendingPathComponent("network_control_config.json")
    }

    var allDNSPresets: [DNSPreset] {
        DNSPreset.builtInList + customDNSPresets
    }

    var activeService: ManagedNetworkService? {
        services.first(where: { $0.serviceName == selectedServiceName }) ?? services.first
    }

    var activePresetLabel: String {
        guard let svc = activeService else { return "默认 DNS" }
        if svc.configuredDNS.isEmpty {
            return "DHCP 默认"
        }
        let curSet = Set(svc.configuredDNS)
        if let matched = allDNSPresets.first(where: { !$0.servers.isEmpty && ($0.servers == svc.configuredDNS || Set($0.servers) == curSet) }) {
            return matched.name
        }
        return svc.configuredDNS.count > 1 ? "自定义混合 DNS (\(svc.configuredDNS.count))" : (svc.configuredDNS.first ?? "自定义 DNS")
    }

    init() {
        loadPersistedConfig()
    }

    func showFeedback(_ message: String, isError: Bool = false) {
        statusBanner = (message, isError)
        statusClearTask?.cancel()
        statusClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_600_000_000)
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    // MARK: - Persistence

    private func loadPersistedConfig() {
        try? FileManager.default.createDirectory(at: Database.supportDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Self.configFileURL),
           let decoded = try? JSONDecoder().decode(PersistedNetworkControlStore.self, from: data) {
            customDNSPresets = decoded.customDNSPresets
            ssidRules = decoded.ssidRules
            hostsProfiles = decoded.hostsProfiles
            preferredProxyHost = decoded.preferredProxyHost
            preferredProxyPort = decoded.preferredProxyPort
        } else {
            let defaults = PersistedNetworkControlStore()
            hostsProfiles = defaults.hostsProfiles
        }
    }

    private func savePersistedConfig() {
        let store = PersistedNetworkControlStore(
            customDNSPresets: customDNSPresets,
            ssidRules: ssidRules,
            hostsProfiles: hostsProfiles,
            preferredProxyHost: preferredProxyHost,
            preferredProxyPort: preferredProxyPort
        )
        let url = Self.configFileURL
        workerQueue.async {
            if let data = try? JSONEncoder().encode(store) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - Full State Refresh (Non-Blocking)

    func refreshAllAsync(preferredBSD: String = "") {
        let currentSelection = selectedServiceName
        let hintPorts = [preferredProxyPort, 7897, 7890, 6152, 10808, 1080]
        refreshSystemSharingAuditAsync()
        workerQueue.async { [weak self] in
            let snap = Self.readFullSnapshotSync(preferredBSD: preferredBSD, currentSelectedService: currentSelection, hintPorts: hintPorts)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.services != snap.services { self.services = snap.services }
                if !snap.resolvedServiceName.isEmpty && self.selectedServiceName != snap.resolvedServiceName {
                    self.selectedServiceName = snap.resolvedServiceName
                }
                if self.proxySnapshot != snap.proxy { self.proxySnapshot = snap.proxy }
                if self.deadProxyAlert != snap.deadAlert { self.deadProxyAlert = snap.deadAlert }
                if self.networkLocations != snap.locations { self.networkLocations = snap.locations }
                if self.currentSystemLocation != snap.currentLocation { self.currentSystemLocation = snap.currentLocation }
                if self.wifiPowerOn != snap.wifiOn { self.wifiPowerOn = snap.wifiOn }
                if !snap.wifiBSD.isEmpty && self.wifiBSDName != snap.wifiBSD { self.wifiBSDName = snap.wifiBSD }
                if self.systemHostsUnmanagedPreview != snap.unmanagedHosts {
                    self.systemHostsUnmanagedPreview = snap.unmanagedHosts
                }
                if snap.detectedListeningProxyPort > 0 && !snap.proxy.anyEnabled {
                    self.preferredProxyPort = snap.detectedListeningProxyPort
                }
            }
        }
    }

    func selectService(_ serviceName: String) {
        guard selectedServiceName != serviceName else { return }
        selectedServiceName = serviceName
        refreshAllAsync()
    }

    // MARK: - 1. DNS Switching, Benchmark & Cache Flush

    nonisolated static func isValidIPAddress(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return false
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, trimmed, &addr4) == 1 { return true }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &addr6) == 1 { return true }
        return false
    }

    func applyDNSPreset(_ preset: DNSPreset, serviceName: String? = nil) {
        let targetService = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        let cleanServers = preset.servers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard cleanServers.allSatisfy(Self.isValidIPAddress) else {
            showFeedback("DNS 地址格式无效（仅支持合法 IPv4 或 IPv6 地址）", isError: true)
            return
        }
        isBusy = true
        let args = ["-setdnsservers", targetService] + (cleanServers.isEmpty ? ["Empty"] : cleanServers)
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: args
            )
            // 顺带执行用户态 DNS 缓存清理
            _ = SafeProcessRunner.run(executable: "/usr/bin/dscacheutil", arguments: ["-flushcache"], timeout: 3.0)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已将「\(targetService)」DNS 切换为 \(preset.name)")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func addCustomDNSPreset(name: String, serversText: String) {
        let parsed = serversText
            .components(separatedBy: CharacterSet(charactersIn: ",; \n\r\t"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !parsed.isEmpty else {
            showFeedback("请输入预设名称与至少一个有效 DNS 地址", isError: true)
            return
        }
        if let invalid = parsed.first(where: { !Self.isValidIPAddress($0) }) {
            showFeedback("DNS 地址「\(invalid)」无效，请输入标准 IPv4 或 IPv6 地址", isError: true)
            return
        }
        let item = DNSPreset(
            id: "custom_\(Int(Date().timeIntervalSince1970))",
            name: name.trimmingCharacters(in: .whitespaces),
            subtitle: "自定义 DNS 组合",
            servers: parsed,
            isBuiltIn: false
        )
        customDNSPresets.append(item)
        savePersistedConfig()
        showFeedback("已保存自定义 DNS 预设「\(item.name)」")
    }

    func removeCustomDNSPreset(id: String) {
        customDNSPresets.removeAll { $0.id == id }
        savePersistedConfig()
    }

    func flushDNSCache(deepSystemFlush: Bool = false) {
        isBusy = true
        privilegedQueue.async { [weak self] in
            _ = SafeProcessRunner.run(executable: "/usr/bin/dscacheutil", arguments: ["-flushcache"], timeout: 3.0)
            var ok = true
            var errMsg: String? = nil
            if deepSystemFlush {
                let r = PrivilegedShellExecutor.runElevatedShellScript(
                    "/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder"
                )
                ok = r.succeeded
                errMsg = r.errorMessage
            } else {
                _ = SafeProcessRunner.run(executable: "/usr/bin/killall", arguments: ["-HUP", "mDNSResponder"], timeout: 2.0)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if ok {
                    self.showFeedback(deepSystemFlush ? "已彻底刷新系统 DNS 与 mDNSResponder 缓存" : "已刷新本机 DNS 解析缓存")
                } else if let errMsg {
                    self.showFeedback(errMsg, isError: true)
                }
            }
        }
    }

    func runDNSBenchmark() {
        guard !isBenchmarkingDNS else { return }
        isBenchmarkingDNS = true
        let candidates = allDNSPresets.filter { !$0.primaryIPv4.isEmpty }
        workerQueue.async { [weak self] in
            let routerDNS = Self.readDefaultRouterDNS()
            var results: [DNSBenchmarkResult] = []
            let domains = ["www.apple.com", "www.qq.com", "www.cloudflare.com"]

            var targets: [(id: String, name: String, ip: String)] = candidates.map {
                ($0.id, $0.name, $0.primaryIPv4)
            }
            if !routerDNS.isEmpty {
                targets.insert(("dhcp", "当前默认 (\(routerDNS))", routerDNS), at: 0)
            }

            let group = DispatchGroup()
            let lock = NSLock()
            for t in targets {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    var samples: [Double] = []
                    for dom in domains {
                        if let ms = Self.measureUDPDNSQueryMs(serverIP: t.ip, domain: dom, qtype: 1, timeoutMs: 900) {
                            samples.append(ms)
                        }
                    }
                    let avg: Double? = samples.isEmpty ? nil : (samples.reduce(0, +) / Double(samples.count))
                    let item = DNSBenchmarkResult(
                        presetId: t.id,
                        name: t.name,
                        serverIP: t.ip,
                        avgLatencyMs: avg,
                        successCount: samples.count,
                        totalProbes: domains.count
                    )
                    lock.lock()
                    results.append(item)
                    lock.unlock()
                    group.leave()
                }
            }
            group.wait()

            results.sort { a, b in
                switch (a.avgLatencyMs, b.avgLatencyMs) {
                case let (la?, lb?): return la < lb
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return a.name < b.name
                }
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.dnsBenchmarks = results
                self.isBenchmarkingDNS = false
                if let best = results.first, let ms = best.avgLatencyMs {
                    self.showFeedback(String(format: "DNS 测速完成：当前最快为 %@ (%.1f ms)", best.name, ms))
                }
            }
        }
    }

    // MARK: - 2. System Proxy & Dead-Proxy Emergency Rescue

    func setUnifiedSystemProxy(enabled: Bool, host: String? = nil, port: Int? = nil, serviceName: String? = nil) {
        let svc = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        let h = (host ?? preferredProxyHost)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let p = port ?? preferredProxyPort
        if enabled {
            guard !h.isEmpty,
                  !h.hasPrefix("-"),
                  !h.contains(where: { $0.isWhitespace || $0.isNewline || ($0.asciiValue.map { $0 < 32 } ?? false) }),
                  p > 0 && p <= 65535 else {
                showFeedback("代理地址或端口无效（端口范围 1 ~ 65535）", isError: true)
                return
            }
            preferredProxyHost = h
            preferredProxyPort = p
            savePersistedConfig()
        }

        isBusy = true
        privilegedQueue.async { [weak self] in
            // 针对目标网络服务 svc 独立采集变更前精确快照，杜绝跨服务（如当前选中 Ethernet 而对 Wi-Fi 操作）误回滚！
            let prevTargetProxy = Self.readSystemConfigurationSnapshotNative().proxiesByService[svc]
                ?? Self.readSystemProxySync(serviceName: svc)
            let qSvc = PrivilegedShellExecutor.shellSingleQuote(svc)
            let res: PrivilegedShellExecutor.Result
            if enabled {
                let pStr = String(p)
                let qHost = PrivilegedShellExecutor.shellSingleQuote(h)
                let cmds = [
                    "/usr/sbin/networksetup -setwebproxy \(qSvc) \(qHost) \(pStr)",
                    "/usr/sbin/networksetup -setsecurewebproxy \(qSvc) \(qHost) \(pStr)",
                    "/usr/sbin/networksetup -setsocksfirewallproxy \(qSvc) \(qHost) \(pStr)",
                    "/usr/sbin/networksetup -setwebproxystate \(qSvc) on",
                    "/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) on",
                    "/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) on",
                ].joined(separator: " && ")
                res = Self.runNetworkSetupBatchOrElevate(cmds)
                // 半途失败（非用户主动取消授权框）时自动按目标服务原快照回滚，杜绝遗留半开代理导致断网
                if !res.succeeded && res.errorMessage != "已取消管理员授权" {
                    Self.rollbackProxySnapshotSync(prevTargetProxy, serviceName: svc)
                }
            } else {
                res = Self.disableAllProxiesSync(serviceName: svc, preservePAC: false)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    let fmtH = h.contains(":") ? "[\(h)]" : h
                    self.showFeedback(enabled ? "已开启系统代理 (\(fmtH):\(p))" : "已关闭「\(svc)」系统代理")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                    self.refreshAllAsync()
                }
            }
        }
    }

    func disableDeadProxyImmediately() {
        let svc = deadProxyAlert?.serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        isBusy = true
        privilegedQueue.async { [weak self] in
            // 故障紧急救援仅关闭死掉的 HTTP/HTTPS/SOCKS 端口代理，保留用户可能独立配置的正常企业 PAC
            let res = Self.disableAllProxiesSync(serviceName: svc, preservePAC: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已紧急关闭「\(svc)」失效的本地端口代理")
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
                self.refreshAllAsync()
            }
        }
    }

    func setPACAutoProxy(enabled: Bool, url: String, serviceName: String? = nil) {
        let svc = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if enabled {
            guard !cleanURL.isEmpty,
                  !cleanURL.hasPrefix("-"),
                  !cleanURL.contains(where: { $0.isWhitespace || $0.isNewline }),
                  let parsed = URL(string: cleanURL),
                  let scheme = parsed.scheme?.lowercased(),
                  ["http", "https"].contains(scheme),
                  let host = parsed.host, !host.isEmpty else {
                showFeedback("PAC 地址无效（仅允许 http:// 或 https:// 合法 URL）", isError: true)
                return
            }
        }
        isBusy = true
        privilegedQueue.async { [weak self] in
            let qSvc = PrivilegedShellExecutor.shellSingleQuote(svc)
            let cmd: String
            if enabled && !cleanURL.isEmpty {
                let qURL = PrivilegedShellExecutor.shellSingleQuote(cleanURL)
                cmd = "/usr/sbin/networksetup -setautoproxyurl \(qSvc) \(qURL) && /usr/sbin/networksetup -setautoproxystate \(qSvc) on"
            } else {
                cmd = "/usr/sbin/networksetup -setautoproxystate \(qSvc) off"
            }
            let res = Self.runNetworkSetupBatchOrElevate(cmd)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback(enabled ? "已开启 PAC 自动代理配置" : "已关闭 PAC 自动代理")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func updateBypassDomains(_ domainsText: String, serviceName: String? = nil) {
        let svc = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        let items = domainsText
            .components(separatedBy: CharacterSet(charactersIn: ",;\n\r"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let invalid = items.first(where: {
            $0.hasPrefix("-") || $0.contains(where: { c in c.isWhitespace || c.isNewline || (c.asciiValue.map { $0 < 32 } ?? false) })
        }) {
            showFeedback("忽略列表条目「\(invalid)」无效（不能以 - 开头或包含空白/控制字符）", isError: true)
            return
        }
        isBusy = true
        privilegedQueue.async { [weak self] in
            let args = ["-setproxybypassdomains", svc] + (items.isEmpty ? ["Empty"] : items)
            let res = PrivilegedShellExecutor.runCommandOrElevate(executable: "/usr/sbin/networksetup", arguments: args)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已更新系统代理忽略列表（共 \(items.count) 项）")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func copyTerminalProxyCommand() -> String {
        let rawHost = (proxySnapshot.httpEnabled ? proxySnapshot.httpHost : preferredProxyHost)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let safeHost = rawHost.isEmpty ? "127.0.0.1" : rawHost
        let fmtHost = safeHost.contains(":") ? "[\(safeHost)]" : safeHost
        let port = max(1, min(65535, proxySnapshot.httpEnabled ? proxySnapshot.httpPort : preferredProxyPort))
        let qHTTP = PrivilegedShellExecutor.shellSingleQuote("http://\(fmtHost):\(port)")
        let qSOCKS = PrivilegedShellExecutor.shellSingleQuote("socks5://\(fmtHost):\(port)")
        let cmd = "export https_proxy=\(qHTTP) http_proxy=\(qHTTP) all_proxy=\(qSOCKS)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        showFeedback("已复制终端代理环境变量命令")
        return cmd
    }

    // MARK: - 3. Interface Controls (IPv6, Wi-Fi Power, DHCP Renew, MTU, Priority, System Location)

    func setIPv6Mode(_ mode: IPv6ConfigMode, serviceName: String? = nil) {
        let svc = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        let flag: String = {
            switch mode {
            case .automatic: return "-setv6automatic"
            case .linkLocal: return "-setv6linklocal"
            case .off: return "-setv6off"
            }
        }()
        isBusy = true
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: [flag, svc]
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已将「\(svc)」IPv6 设为：\(mode.rawValue)")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func setWiFiPower(_ on: Bool) {
        let bsd = wifiBSDName.isEmpty ? "en0" : wifiBSDName
        isBusy = true
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: ["-setairportpower", bsd, on ? "on" : "off"]
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.wifiPowerOn = on
                    self.showFeedback(on ? "已开启 Wi‑Fi 无线网卡" : "已关闭 Wi‑Fi 无线网卡")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func renewDHCPLease(bsdDevice: String? = nil) {
        let dev = bsdDevice ?? activeService?.bsdDevice ?? "en0"
        guard !dev.isEmpty, !dev.hasPrefix("-") else { return }
        isBusy = true
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/ipconfig",
                arguments: ["set", dev, "DHCP"],
                alwaysRequireAdmin: true
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已向路由器重新请求 \(dev) 的 DHCP 租约")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func setInterfaceMTU(_ mtu: Int, serviceName: String? = nil) {
        let svc = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        let clamped = min(9000, max(1280, mtu))
        isBusy = true
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: ["-setMTU", svc, String(clamped)]
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已将「\(svc)」MTU 调整为 \(clamped)")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func promoteServiceToTopPriority(_ serviceName: String) {
        var ordered = services.map(\.serviceName)
        guard let idx = ordered.firstIndex(of: serviceName), idx > 0 else { return }
        ordered.remove(at: idx)
        ordered.insert(serviceName, at: 0)

        isBusy = true
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: ["-ordernetworkservices"] + ordered
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已将「\(serviceName)」提升为最高路由优先级")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func switchSystemNetworkLocation(_ locationName: String) {
        let clean = locationName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("-") else { return }
        isBusy = true
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: ["-switchtolocation", clean]
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.currentSystemLocation = clean
                    self.showFeedback("已切换系统网络位置至「\(clean)」")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func createSystemNetworkLocation(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("-") else { return }
        isBusy = true
        privilegedQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: ["-createlocation", clean, "populate"]
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已创建新系统网络位置「\(clean)」")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    // MARK: - 4. SSID Scene Automation Engine

    func upsertSSIDRule(_ rule: SSIDAutomationRule) {
        if let idx = ssidRules.firstIndex(where: { $0.id == rule.id }) {
            ssidRules[idx] = rule
        } else {
            ssidRules.append(rule)
        }
        savePersistedConfig()
    }

    func deleteSSIDRule(id: String) {
        ssidRules.removeAll { $0.id == id }
        savePersistedConfig()
    }

    func handleActiveNetworkContext(ssid: String, isHotspot: Bool, interfaceName: String = "") {
        let trimmedSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSSID.isEmpty && !isHotspot {
            // 离线或断开 Wi-Fi 时重置去重键，确保后续重连可再次触发（修复 #20）
            lastAutoAppliedSSIDKey = ""
            return
        }

        let triggerKey = "\(trimmedSSID)|\(isHotspot)|\(interfaceName)"
        guard triggerKey != lastAutoAppliedSSIDKey else { return }

        let matched = ssidRules.first { rule in
            guard rule.isEnabled else { return false }
            if rule.matchSSID == "__HOTSPOT__" && isHotspot { return true }
            return !trimmedSSID.isEmpty && rule.matchSSID.caseInsensitiveCompare(trimmedSSID) == .orderedSame
        }
        guard let rule = matched else {
            lastAutoAppliedSSIDKey = triggerKey
            return
        }

        // 严格按触发连接的接口名解析目标网络服务；若已指定接口名但未唯一匹配则直接中止，绝不回退误改其他网卡（修复 #20）
        let targetServiceName: String? = {
            if !interfaceName.isEmpty {
                let byDevice = services.filter { $0.bsdDevice == interfaceName }
                return byDevice.count == 1 ? byDevice[0].serviceName : nil
            }
            let wifiServices = services.filter {
                $0.serviceName.localizedCaseInsensitiveContains("wi-fi")
                    || $0.serviceName.localizedCaseInsensitiveContains("airport")
            }
            return wifiServices.count == 1 ? wifiServices[0].serviceName : nil
        }()

        guard let resolvedService = targetServiceName else {
            showFeedback("Wi-Fi 自动化未找到唯一匹配的无线网卡服务，已跳过以防误改其他网卡", isError: true)
            return
        }

        lastAutoAppliedSSIDKey = triggerKey

        if let dnsId = rule.dnsPresetId,
           let preset = allDNSPresets.first(where: { $0.id == dnsId }) {
            applyDNSPreset(preset, serviceName: resolvedService)
        }
        switch rule.proxyAction {
        case .keep:
            break
        case .disableProxy:
            setUnifiedSystemProxy(enabled: false, serviceName: resolvedService)
        case .enableLocalProxy:
            setUnifiedSystemProxy(enabled: true, host: "127.0.0.1", port: rule.localProxyPort, serviceName: resolvedService)
        }
    }

    // MARK: - 5. Multi-Profile /etc/hosts Manager

    func addHostsProfile(name: String) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = clean.isEmpty ? "新建 Hosts 方案" : clean
        let id = "hosts_\(Int(Date().timeIntervalSince1970 * 1000))"
        let profile = HostsProfile(
            id: id,
            name: title,
            isEnabled: true,
            content: "# \(title)\n# 127.0.0.1 example.local",
            updatedAt: Date()
        )
        hostsProfiles.append(profile)
        savePersistedConfig()
        return id
    }

    func updateHostsProfile(_ updated: HostsProfile) {
        guard let idx = hostsProfiles.firstIndex(where: { $0.id == updated.id }) else { return }
        hostsProfiles[idx] = updated
        savePersistedConfig()
    }

    func deleteHostsProfile(id: String) {
        hostsProfiles.removeAll { $0.id == id }
        savePersistedConfig()
    }

    func detectHostsConflicts() -> [String] {
        var domainOwners: [String: Set<String>] = [:]
        var domainIPs: [String: Set<String>] = [:]
        for p in hostsProfiles where p.isEnabled {
            for rawLine in p.content.split(whereSeparator: \.isNewline) {
                let noComment = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                let parts = noComment.split(whereSeparator: \.isWhitespace).map(String.init)
                guard parts.count >= 2 else { continue }
                let ip = parts[0]
                for dom in parts.dropFirst() {
                    let key = dom.lowercased()
                    domainOwners[key, default: []].insert(p.name)
                    domainIPs[key, default: []].insert(ip)
                }
            }
        }
        return domainIPs.compactMap { dom, ips in
            guard ips.count > 1 else { return nil }
            let owners = domainOwners[dom]?.sorted().joined(separator: "、") ?? ""
            return "\(dom) 在「\(owners)」中指向了不同 IP（\(ips.sorted().joined(separator: " vs "))）"
        }.sorted()
    }

    func applyHostsProfilesToSystem() {
        let activeProfiles = hostsProfiles.filter(\.isEnabled)
        isBusy = true
        privilegedQueue.async { [weak self] in
            // 先在普通权限下拦截符号链接与不可读场景，严禁在读取失败时覆盖用户原有的系统 Hosts 内容
            var st = stat()
            if lstat("/etc/hosts", &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                DispatchQueue.main.async {
                    self?.isBusy = false
                    self?.showFeedback("检测到 /etc/hosts 为符号链接，出于安全保护已拒绝修改", isError: true)
                }
                return
            }
            guard let original = try? String(contentsOfFile: "/etc/hosts", encoding: .utf8), !original.isEmpty else {
                DispatchQueue.main.async {
                    self?.isBusy = false
                    self?.showFeedback("读取 /etc/hosts 失败，为保护现有配置已中止写入", isError: true)
                }
                return
            }
            guard let unmanaged = Self.stripManagedHostsBlockSafely(from: original) else {
                DispatchQueue.main.async {
                    self?.isBusy = false
                    self?.showFeedback("检测到 /etc/hosts 托管块标记不完整或重复，为保护您原有的 Hosts 条目已中止写入", isError: true)
                }
                return
            }

            var merged = unmanaged.trimmingCharacters(in: .newlines) + "\n"
            if !activeProfiles.isEmpty {
                merged += "\n# === NetMeter Hosts Managed Start ===\n"
                for p in activeProfiles {
                    let safeName = p.name
                        .replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                        .replacingOccurrences(of: "NetMeter Hosts Managed", with: "NetMeter-Profile", options: .caseInsensitive)
                    // 过滤任何包含受管块边界标记的行，杜绝恶意方案伪造 End 标记逃逸出托管区
                    let sanitizedLines = p.content
                        .components(separatedBy: .newlines)
                        .filter { !$0.localizedCaseInsensitiveContains("NetMeter Hosts Managed") }
                    let body = sanitizedLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
                    if !body.isEmpty {
                        merged += "# [方案: \(safeName)]\n\(body)\n"
                    }
                }
                merged += "# === NetMeter Hosts Managed End ===\n"
            }

            // 计算读取时的 SHA-256，并在 root 提权后比对防 90s 授权等待期 TOCTOU 覆盖，同时保留 /etc/hosts.netmeter.bak 备份
            let originalHash = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
            let b64 = Data(merged.utf8).base64EncodedString()
            let script = [
                "if [ -L /etc/hosts ] || [ -L /etc/hosts.netmeter.tmp ] || [ -L /etc/hosts.netmeter.bak ]; then echo 'ERR_SYMLINK' >&2; exit 42; fi",
                "CUR_HASH=$(/usr/bin/shasum -a 256 /etc/hosts | /usr/bin/awk '{print $1}')",
                "if [ \"$CUR_HASH\" != '\(originalHash)' ]; then echo 'ERR_HOSTS_CHANGED' >&2; exit 43; fi",
                "/bin/cp -p /etc/hosts /etc/hosts.netmeter.bak",
                "printf '%s' '\(b64)' | /usr/bin/base64 -D > /etc/hosts.netmeter.tmp",
                "/usr/sbin/chown root:wheel /etc/hosts.netmeter.tmp",
                "/bin/chmod 0644 /etc/hosts.netmeter.tmp",
                "/bin/mv -f /etc/hosts.netmeter.tmp /etc/hosts",
                "echo 'HOSTS_WRITE_OK'",
                "if /usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder 2>/dev/null; then echo 'DNS_FLUSH_OK'; else echo 'DNS_FLUSH_WARN'; fi"
            ].joined(separator: " && ")
            let res = PrivilegedShellExecutor.runElevatedShellScript(script)

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded && res.output.contains("HOSTS_WRITE_OK") {
                    if res.output.contains("DNS_FLUSH_OK") {
                        self.showFeedback("已将 \(activeProfiles.count) 个启用方案原子写入 /etc/hosts（已备份至 /etc/hosts.netmeter.bak）并刷新 DNS 缓存")
                    } else {
                        self.showFeedback("已将 \(activeProfiles.count) 个启用方案写入 /etc/hosts（mDNSResponder 缓存刷新未响应，可稍后手动清理 DNS 缓存）")
                    }
                    self.refreshAllAsync()
                } else if res.errorMessage?.contains("ERR_SYMLINK") == true {
                    self.showFeedback("检测到 /etc/hosts 为符号链接，出于安全保护已拒绝写入", isError: true)
                } else if res.errorMessage?.contains("ERR_HOSTS_CHANGED") == true {
                    self.showFeedback("授权等待期间 /etc/hosts 已被其他程序修改，为避免覆盖外部变更已中止写入，请重试", isError: true)
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    // MARK: - Low-Level Snapshot & Native UDP DNS Probe

    private struct FullControlSnapshot: Sendable {
        let services: [ManagedNetworkService]
        let resolvedServiceName: String
        let proxy: SystemProxySnapshot
        let deadAlert: DeadProxyAlert?
        let locations: [String]
        let currentLocation: String
        let wifiOn: Bool
        let wifiBSD: String
        let unmanagedHosts: String
        let detectedListeningProxyPort: Int
    }

    private nonisolated static let defaultSystemHostsHeader = """
    ##
    # Host Database
    ##
    127.0.0.1\tlocalhost
    255.255.255.255\tbroadcasthost
    ::1             localhost
    """

    /// 严格校验 Hosts 托管起止标记：遇到缺失结束标记、倒序、嵌套或重复标记一律返回 nil 中止写入，杜绝误删用户原有条目（修复 #8）
    nonisolated static func stripManagedHostsBlockSafely(from raw: String) -> String? {
        let startMarker = "# === NetMeter Hosts Managed Start ==="
        let endMarker = "# === NetMeter Hosts Managed End ==="
        var outLines: [String] = []
        var inside = false
        var blockCount = 0
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == startMarker {
                if inside || blockCount >= 1 {
                    return nil // 嵌套或重复开始标记
                }
                inside = true
                blockCount += 1
                continue
            }
            if trimmed == endMarker {
                if !inside {
                    return nil // 倒序或多余结束标记
                }
                inside = false
                continue
            }
            if !inside {
                outLines.append(line)
            }
        }
        if inside {
            return nil // 缺少结束标记
        }
        return outLines.joined(separator: "\n")
    }

    private nonisolated static func runNetworkSetupBatchOrElevate(_ joinedCmd: String) -> PrivilegedShellExecutor.Result {
        if let direct = SafeProcessRunner.run(executable: "/bin/sh", arguments: ["-c", joinedCmd], timeout: 6.0),
           !direct.timedOut,
           direct.status == 0 {
            return PrivilegedShellExecutor.Result(succeeded: true, output: String(data: direct.stdout, encoding: .utf8) ?? "", errorMessage: nil)
        }
        return PrivilegedShellExecutor.runElevatedShellScript(joinedCmd)
    }

    private nonisolated static func disableAllProxiesSync(serviceName: String, preservePAC: Bool = false) -> PrivilegedShellExecutor.Result {
        let qSvc = PrivilegedShellExecutor.shellSingleQuote(serviceName)
        var cmds = [
            "/usr/sbin/networksetup -setwebproxystate \(qSvc) off",
            "/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) off",
            "/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) off",
        ]
        if !preservePAC {
            cmds.append("/usr/sbin/networksetup -setautoproxystate \(qSvc) off")
        }
        return runNetworkSetupBatchOrElevate(cmds.joined(separator: " && "))
    }

    private nonisolated static func rollbackProxySnapshotSync(_ snap: SystemProxySnapshot, serviceName: String) {
        let qSvc = PrivilegedShellExecutor.shellSingleQuote(serviceName)
        var cmds: [String] = []
        if snap.httpEnabled && !snap.httpHost.isEmpty && snap.httpPort > 0 {
            cmds.append("/usr/sbin/networksetup -setwebproxy \(qSvc) \(PrivilegedShellExecutor.shellSingleQuote(snap.httpHost)) \(snap.httpPort)")
            cmds.append("/usr/sbin/networksetup -setwebproxystate \(qSvc) on")
        } else {
            cmds.append("/usr/sbin/networksetup -setwebproxystate \(qSvc) off")
        }
        if snap.httpsEnabled && !snap.httpsHost.isEmpty && snap.httpsPort > 0 {
            cmds.append("/usr/sbin/networksetup -setsecurewebproxy \(qSvc) \(PrivilegedShellExecutor.shellSingleQuote(snap.httpsHost)) \(snap.httpsPort)")
            cmds.append("/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) on")
        } else {
            cmds.append("/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) off")
        }
        if snap.socksEnabled && !snap.socksHost.isEmpty && snap.socksPort > 0 {
            cmds.append("/usr/sbin/networksetup -setsocksfirewallproxy \(qSvc) \(PrivilegedShellExecutor.shellSingleQuote(snap.socksHost)) \(snap.socksPort)")
            cmds.append("/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) on")
        } else {
            cmds.append("/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) off")
        }
        _ = SafeProcessRunner.run(executable: "/bin/sh", arguments: ["-c", cmds.joined(separator: " ; ")], timeout: 5.0)
    }

    private nonisolated static func readFullSnapshotSync(
        preferredBSD: String,
        currentSelectedService: String,
        hintPorts: [Int]
    ) -> FullControlSnapshot {
        // 优先走纯进程内 SystemConfiguration (SCPreferences + SCDynamicStore + CoreWLAN)，耗时 < 0.5ms 且派生 0 个子进程！
        let scSnap = readSystemConfigurationSnapshotNative()
        let parsedServices = !scSnap.services.isEmpty ? scSnap.services : parseServiceOrderSync()

        let activeService: ManagedNetworkService? = {
            if !preferredBSD.isEmpty, let byBSD = parsedServices.first(where: { $0.bsdDevice == preferredBSD && $0.isEnabled }) {
                return byBSD
            }
            if let bySel = parsedServices.first(where: { $0.serviceName == currentSelectedService }) {
                return bySel
            }
            return parsedServices.first(where: { !$0.ipv4Address.isEmpty }) ?? parsedServices.first
        }()
        let resolvedName = activeService?.serviceName ?? "Wi-Fi"
        let proxy = scSnap.proxiesByService[resolvedName] ?? readSystemProxySync(serviceName: resolvedName)

        var deadAlert: DeadProxyAlert? = nil
        let localProxyChecks: [(enabled: Bool, host: String, port: Int, proto: String)] = [
            (proxy.httpEnabled, proxy.httpHost, proxy.httpPort, "HTTP"),
            (proxy.httpsEnabled, proxy.httpsHost, proxy.httpsPort, "HTTPS"),
            (proxy.socksEnabled, proxy.socksHost, proxy.socksPort, "SOCKS5"),
        ]
        for item in localProxyChecks where item.enabled && (item.host == "127.0.0.1" || item.host.lowercased() == "localhost") && item.port > 0 {
            if !isLocalTCPPortReachable(host: "127.0.0.1", port: item.port, timeoutMs: 300) {
                deadAlert = DeadProxyAlert(
                    serviceName: resolvedName,
                    endpoint: "\(item.host):\(item.port)",
                    detail: "「\(resolvedName)」开启了系统 \(item.proto) 代理 (\(item.host):\(item.port))，但本地代理软件未运行，会导致浏览器与应用无法联网。"
                )
                break
            }
        }

        var detectedPort = 0
        for p in hintPorts where p > 0 {
            if isLocalTCPPortReachable(host: "127.0.0.1", port: p, timeoutMs: 80) {
                detectedPort = p
                break
            }
        }

        let wifiSvc = parsedServices.first(where: {
            $0.serviceName.replacingOccurrences(of: "\u{2011}", with: "-").localizedCaseInsensitiveContains("wi-fi")
                || $0.hardwarePort.replacingOccurrences(of: "\u{2011}", with: "-").localizedCaseInsensitiveContains("wi-fi")
        })
        let wifiBSD = wifiSvc?.bsdDevice ?? "en0"
        let wifiOn: Bool = {
            if let cw = CWWiFiClient.shared().interface(withName: wifiBSD) {
                return cw.powerOn()
            }
            let wifiPowerRaw = runText("/usr/sbin/networksetup", ["-getairportpower", wifiBSD]).lowercased()
            return !wifiPowerRaw.contains(": off")
        }()

        let rawHosts = (try? String(contentsOfFile: "/etc/hosts", encoding: .utf8)) ?? defaultSystemHostsHeader
        let unmanaged = (stripManagedHostsBlockSafely(from: rawHosts) ?? rawHosts).trimmingCharacters(in: .newlines)

        return FullControlSnapshot(
            services: parsedServices,
            resolvedServiceName: resolvedName,
            proxy: proxy,
            deadAlert: deadAlert,
            locations: scSnap.locations.isEmpty ? ["Automatic"] : scSnap.locations,
            currentLocation: scSnap.currentLocation.isEmpty ? "Automatic" : scSnap.currentLocation,
            wifiOn: wifiOn,
            wifiBSD: wifiBSD,
            unmanagedHosts: unmanaged,
            detectedListeningProxyPort: detectedPort
        )
    }

    /// 零子进程读取 macOS 系统网络偏好设置与动态状态库（完全替代 24 次串行 networksetup 调用）
    private nonisolated static func readSystemConfigurationSnapshotNative() -> (
        services: [ManagedNetworkService],
        proxiesByService: [String: SystemProxySnapshot],
        locations: [String],
        currentLocation: String
    ) {
        guard let prefs = SCPreferencesCreate(nil, "NetMeter.Read" as CFString, nil) else {
            return ([], [:], [], "")
        }
        let store = SCDynamicStoreCreate(nil, "NetMeter.ReadStore" as CFString, nil, nil)

        var locationNames: [String] = []
        if let allSets = SCNetworkSetCopyAll(prefs) as? [SCNetworkSet] {
            for netSet in allSets {
                if let name = SCNetworkSetGetName(netSet) as String?, !name.isEmpty {
                    locationNames.append(name)
                }
            }
        }
        guard let currentSet = SCNetworkSetCopyCurrent(prefs) else {
            return ([], [:], locationNames, "")
        }
        let currentLocName = (SCNetworkSetGetName(currentSet) as String?) ?? "Automatic"
        let orderedIDs = (SCNetworkSetGetServiceOrder(currentSet) as? [String]) ?? []
        guard let rawServices = SCNetworkSetCopyServices(currentSet) as? [SCNetworkService] else {
            return ([], [:], locationNames, currentLocName)
        }

        let sortedServices = rawServices.sorted { a, b in
            let idA = (SCNetworkServiceGetServiceID(a) as String?) ?? ""
            let idB = (SCNetworkServiceGetServiceID(b) as String?) ?? ""
            let idxA = orderedIDs.firstIndex(of: idA) ?? Int.max
            let idxB = orderedIDs.firstIndex(of: idB) ?? Int.max
            if idxA != idxB { return idxA < idxB }
            let nA = (SCNetworkServiceGetName(a) as String?) ?? ""
            let nB = (SCNetworkServiceGetName(b) as String?) ?? ""
            return nA < nB
        }

        var mtuByBSD: [String: Int] = [:]
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddrPtr) == 0, let firstIfa = ifaddrPtr {
            defer { freeifaddrs(firstIfa) }
            var cur: UnsafeMutablePointer<ifaddrs>? = firstIfa
            while let p = cur {
                let ifa = p.pointee
                if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                   let dataPtr = ifa.ifa_data {
                    let bsdName = String(cString: ifa.ifa_name)
                    let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                    let mtuVal = Int(ifData.ifi_mtu)
                    if mtuVal >= 576 && mtuVal <= 9216 {
                        mtuByBSD[bsdName] = mtuVal
                    }
                }
                cur = ifa.ifa_next
            }
        }

        var list: [ManagedNetworkService] = []
        var proxyMap: [String: SystemProxySnapshot] = [:]
        var orderIdx = 0

        for svc in sortedServices {
            guard let name = SCNetworkServiceGetName(svc) as String?, !name.isEmpty,
                  let svcID = SCNetworkServiceGetServiceID(svc) as String?,
                  let iface = SCNetworkServiceGetInterface(svc) else { continue }

            // 递归剥离多层接口封装取底层物理 BSD 名（如 en0 / en5）
            var leafIface: SCNetworkInterface = iface
            while let child = SCNetworkInterfaceGetInterface(leafIface) {
                leafIface = child
            }
            guard let bsd = SCNetworkInterfaceGetBSDName(leafIface) as String?, !bsd.isEmpty else { continue }

            let hwPort = (SCNetworkInterfaceGetLocalizedDisplayName(leafIface) as String?)
                ?? (SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?)
                ?? name
            let enabled = SCNetworkServiceGetEnabled(svc)

            var ipv4 = ""
            if let store,
               let stateV4 = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(svcID)/IPv4" as CFString) as? [String: Any],
               let addrs = stateV4["Addresses"] as? [String],
               let first = addrs.first, !first.isEmpty {
                ipv4 = first
            }

            var configuredDNS: [String] = []
            if let dnsProto = SCNetworkServiceCopyProtocol(svc, kSCNetworkProtocolTypeDNS),
               let dnsCfg = SCNetworkProtocolGetConfiguration(dnsProto) as? [String: Any],
               let servers = dnsCfg[kSCPropNetDNSServerAddresses as String] as? [String] {
                configuredDNS = servers.filter { !$0.isEmpty }
            }

            var v6Mode: IPv6ConfigMode = .automatic
            if let v6Proto = SCNetworkServiceCopyProtocol(svc, kSCNetworkProtocolTypeIPv6) {
                if !SCNetworkProtocolGetEnabled(v6Proto) {
                    v6Mode = .off
                } else if let v6Cfg = SCNetworkProtocolGetConfiguration(v6Proto) as? [String: Any],
                          let method = v6Cfg[kSCPropNetIPv6ConfigMethod as String] as? String {
                    if method == (kSCValNetIPv6ConfigMethodLinkLocal as String) {
                        v6Mode = .linkLocal
                    }
                }
            }

            let curMTU: Int32 = Int32(mtuByBSD[bsd] ?? 1500)

            var pSnap = SystemProxySnapshot(serviceName: name)
            if let pProto = SCNetworkServiceCopyProtocol(svc, kSCNetworkProtocolTypeProxies),
               let pCfg = SCNetworkProtocolGetConfiguration(pProto) as? [String: Any] {
                pSnap.httpEnabled = (pCfg[kSCPropNetProxiesHTTPEnable as String] as? Int ?? 0) != 0
                if let h = pCfg[kSCPropNetProxiesHTTPProxy as String] as? String, !h.isEmpty { pSnap.httpHost = h }
                if let p = pCfg[kSCPropNetProxiesHTTPPort as String] as? Int, p > 0 { pSnap.httpPort = p }

                pSnap.httpsEnabled = (pCfg[kSCPropNetProxiesHTTPSEnable as String] as? Int ?? 0) != 0
                if let h = pCfg[kSCPropNetProxiesHTTPSProxy as String] as? String, !h.isEmpty { pSnap.httpsHost = h }
                if let p = pCfg[kSCPropNetProxiesHTTPSPort as String] as? Int, p > 0 { pSnap.httpsPort = p }

                pSnap.socksEnabled = (pCfg[kSCPropNetProxiesSOCKSEnable as String] as? Int ?? 0) != 0
                if let h = pCfg[kSCPropNetProxiesSOCKSProxy as String] as? String, !h.isEmpty { pSnap.socksHost = h }
                if let p = pCfg[kSCPropNetProxiesSOCKSPort as String] as? Int, p > 0 { pSnap.socksPort = p }

                pSnap.autoProxyEnabled = (pCfg[kSCPropNetProxiesProxyAutoConfigEnable as String] as? Int ?? 0) != 0
                if let u = pCfg[kSCPropNetProxiesProxyAutoConfigURLString as String] as? String, !u.isEmpty {
                    pSnap.autoProxyURL = u
                }
                if let exc = pCfg[kSCPropNetProxiesExceptionsList as String] as? [String], !exc.isEmpty {
                    pSnap.bypassDomains = exc
                }
            }
            proxyMap[name] = pSnap

            orderIdx += 1
            list.append(ManagedNetworkService(
                orderIndex: orderIdx,
                serviceName: name,
                hardwarePort: hwPort,
                bsdDevice: bsd,
                isEnabled: enabled,
                ipv4Address: ipv4,
                configuredDNS: configuredDNS,
                ipv6Mode: v6Mode,
                mtu: Int(curMTU)
            ))
        }

        return (list, proxyMap, locationNames, currentLocName)
    }

    private nonisolated static func parseServiceOrderSync() -> [ManagedNetworkService] {
        let raw = runText("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
        guard !raw.isEmpty else { return [] }

        var list: [ManagedNetworkService] = []
        let lines = raw.components(separatedBy: .newlines)
        var i = 0
        var orderIdx = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("("), let closeIdx = line.firstIndex(of: ")") {
                let prefix = String(line[line.index(after: line.startIndex)..<closeIdx])
                let isDisabled = prefix == "*"
                let name = String(line[line.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)

                var hwPort = name
                var bsd = ""
                if i + 1 < lines.count {
                    let nextLine = lines[i + 1].trimmingCharacters(in: .whitespaces)
                    if nextLine.hasPrefix("(Hardware Port:") {
                        if let devRange = nextLine.range(of: "Device:") {
                            let afterDev = nextLine[devRange.upperBound...]
                            bsd = afterDev.replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
                        }
                        if let hpRange = nextLine.range(of: "Hardware Port:"),
                           let comma = nextLine.firstIndex(of: ",") {
                            hwPort = String(nextLine[hpRange.upperBound..<comma]).trimmingCharacters(in: .whitespaces)
                        }
                        i += 1
                    }
                }

                if !name.isEmpty && !bsd.isEmpty {
                    orderIdx += 1
                    let infoText = runText("/usr/sbin/networksetup", ["-getinfo", name])
                    var ipv4 = ""
                    var v6Mode: IPv6ConfigMode = .automatic
                    for l in infoText.split(whereSeparator: \.isNewline) {
                        let s = l.trimmingCharacters(in: .whitespaces)
                        if s.hasPrefix("IP address:") {
                            let v = s.dropFirst("IP address:".count).trimmingCharacters(in: .whitespaces)
                            if v != "none" && !v.isEmpty { ipv4 = v }
                        } else if s.hasPrefix("IPv6:") {
                            let v = s.dropFirst("IPv6:".count).trimmingCharacters(in: .whitespaces).lowercased()
                            if v.contains("off") { v6Mode = .off }
                            else if v.contains("link") { v6Mode = .linkLocal }
                            else { v6Mode = .automatic }
                        }
                    }

                    let dnsOut = runText("/usr/sbin/networksetup", ["-getdnsservers", name])
                    let configuredDNS: [String]
                    if dnsOut.contains("There aren't any DNS Servers") {
                        configuredDNS = []
                    } else {
                        configuredDNS = dnsOut.split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                    }

                    let mtuOut = runText("/usr/sbin/networksetup", ["-getMTU", name])
                    var mtu = 1500
                    for tok in mtuOut.split(whereSeparator: \.isWhitespace) {
                        if let v = Int(tok), v >= 576 && v <= 9216 {
                            mtu = v
                            break
                        }
                    }

                    list.append(ManagedNetworkService(
                        orderIndex: orderIdx,
                        serviceName: name,
                        hardwarePort: hwPort,
                        bsdDevice: bsd,
                        isEnabled: !isDisabled,
                        ipv4Address: ipv4,
                        configuredDNS: configuredDNS,
                        ipv6Mode: v6Mode,
                        mtu: mtu
                    ))
                }
            }
            i += 1
        }
        return list
    }

    private nonisolated static func readSystemProxySync(serviceName: String) -> SystemProxySnapshot {
        var snap = SystemProxySnapshot(serviceName: serviceName)

        let web = parseKeyValueLines(runText("/usr/sbin/networksetup", ["-getwebproxy", serviceName]))
        snap.httpEnabled = (web["Enabled"]?.lowercased() == "yes")
        if let s = web["Server"], !s.isEmpty { snap.httpHost = s }
        if let p = Int(web["Port"] ?? ""), p > 0 { snap.httpPort = p }

        let sec = parseKeyValueLines(runText("/usr/sbin/networksetup", ["-getsecurewebproxy", serviceName]))
        snap.httpsEnabled = (sec["Enabled"]?.lowercased() == "yes")
        if let s = sec["Server"], !s.isEmpty { snap.httpsHost = s }
        if let p = Int(sec["Port"] ?? ""), p > 0 { snap.httpsPort = p }

        let socks = parseKeyValueLines(runText("/usr/sbin/networksetup", ["-getsocksfirewallproxy", serviceName]))
        snap.socksEnabled = (socks["Enabled"]?.lowercased() == "yes")
        if let s = socks["Server"], !s.isEmpty { snap.socksHost = s }
        if let p = Int(socks["Port"] ?? ""), p > 0 { snap.socksPort = p }

        let auto = parseKeyValueLines(runText("/usr/sbin/networksetup", ["-getautoproxyurl", serviceName]))
        snap.autoProxyEnabled = (auto["Enabled"]?.lowercased() == "yes")
        if let u = auto["URL"], u != "(null)" { snap.autoProxyURL = u }

        let bypassRaw = runText("/usr/sbin/networksetup", ["-getproxybypassdomains", serviceName])
        if !bypassRaw.contains("There aren't any") {
            let items = bypassRaw.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !items.isEmpty { snap.bypassDomains = items }
        }
        return snap
    }

    private nonisolated static func parseKeyValueLines(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            map[k] = v
        }
        return map
    }

    private nonisolated static func runText(_ executable: String, _ args: [String], timeout: TimeInterval = 3.0) -> String {
        guard let out = SafeProcessRunner.run(executable: executable, arguments: args, timeout: timeout),
              !out.timedOut,
              let s = String(data: out.stdout, encoding: .utf8) else {
            return ""
        }
        return s
    }

    private nonisolated static func readDefaultRouterDNS() -> String {
        if let store = SCDynamicStoreCreate(nil, "NetMeter.DNS" as CFString, nil, nil),
           let dnsDict = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any],
           let addrs = dnsDict["ServerAddresses"] as? [String],
           let v4 = addrs.first(where: { !$0.contains(":") && !$0.isEmpty }) {
            return v4
        }
        let scOut = runText("/usr/sbin/scutil", ["--dns"], timeout: 2.0)
        for line in scOut.split(whereSeparator: \.isNewline) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("nameserver[0] :") {
                let ip = s.dropFirst("nameserver[0] :".count).trimmingCharacters(in: .whitespaces)
                if !ip.isEmpty && !ip.contains(":") { return ip }
            }
        }
        return ""
    }

    nonisolated static func isLocalTCPPortReachable(host: String, port: Int, timeoutMs: Int32) -> Bool {
        guard port > 0 && port <= 65535 else { return false }
        let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }

        let connectRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectRes == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, timeoutMs)
        guard pr > 0 && (pfd.revents & Int16(POLLOUT)) != 0 else { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 {
            return soError == 0
        }
        return false
    }

    /// 原生零子进程 RFC-1035 UDP DNS 测速探针（毫秒级真实 RTT）
    nonisolated static func measureUDPDNSQueryMs(serverIP: String, domain: String, qtype: UInt16 = 1, timeoutMs: Int = 900) -> Double? {
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return nil }
        defer { close(sock) }

        var tv = timeval(
            tv_sec: timeoutMs / 1000,
            tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000)
        )
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(53).bigEndian)
        guard inet_pton(AF_INET, serverIP, &addr.sin_addr) == 1 else { return nil }

        let txId = UInt16.random(in: 1...65534)
        var packet: [UInt8] = [
            UInt8(txId >> 8), UInt8(txId & 0xFF),
            0x01, 0x00, // Standard recursive query
            0x00, 0x01, // QDCOUNT = 1
            0x00, 0x00, // ANCOUNT = 0
            0x00, 0x00, // NSCOUNT = 0
            0x00, 0x00  // ARCOUNT = 0
        ]
        for label in domain.split(separator: ".") {
            let bytes = Array(label.utf8)
            guard !bytes.isEmpty && bytes.count < 64 else { return nil }
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0x00)
        packet.append(UInt8(qtype >> 8))
        packet.append(UInt8(qtype & 0xFF))
        packet.append(contentsOf: [0x00, 0x01]) // QCLASS = IN

        let t0 = DispatchTime.now().uptimeNanoseconds
        let sent = packet.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    sendto(sock, rawBuf.baseAddress, packet.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { return nil }

        var recvBuf = [UInt8](repeating: 0, count: 512)
        let n = recv(sock, &recvBuf, recvBuf.count, 0)
        let t1 = DispatchTime.now().uptimeNanoseconds
        guard n >= 12, recvBuf[0] == UInt8(txId >> 8), recvBuf[1] == UInt8(txId & 0xFF) else {
            return nil
        }
        return Double(t1 - t0) / 1_000_000.0
    }

    // MARK: - 6. VPN / TUN Crash Full Emergency Rescue & System Sharing Port Audit

    /// 在高风险系统配置变更（断网急救、清除代理、改 DNS）前保存当前快照，支持一键撤销回滚
    func captureRecoverySnapshot(actionLabel: String) {
        let svcName = activeService?.serviceName ?? selectedServiceName
        lastRecoverySnapshot = NetworkControlRecoverySnapshot(
            capturedAt: Date(),
            actionLabel: actionLabel,
            serviceName: svcName,
            configuredDNS: activeService?.configuredDNS ?? [],
            proxySnapshot: proxySnapshot
        )
    }

    /// 一键还原最近一次高风险修改前的 DNS 与系统代理配置
    func restoreLastRecoverySnapshot() {
        guard let snap = lastRecoverySnapshot else { return }
        let svc = snap.serviceName
        let p = snap.proxySnapshot
        isBusy = true
        privilegedQueue.async { [weak self] in
            let qSvc = PrivilegedShellExecutor.shellSingleQuote(svc)
            var cmds: [String] = []

            // 1. 恢复 DNS
            if snap.configuredDNS.isEmpty {
                cmds.append("/usr/sbin/networksetup -setdnsservers \(qSvc) Empty")
            } else {
                let dnsArgs = snap.configuredDNS.map(PrivilegedShellExecutor.shellSingleQuote).joined(separator: " ")
                cmds.append("/usr/sbin/networksetup -setdnsservers \(qSvc) \(dnsArgs)")
            }

            // 2. 恢复 HTTP / HTTPS / SOCKS / PAC 代理
            if p.httpEnabled && !p.httpHost.isEmpty && p.httpPort > 0 {
                cmds.append("/usr/sbin/networksetup -setwebproxy \(qSvc) \(PrivilegedShellExecutor.shellSingleQuote(p.httpHost)) \(p.httpPort)")
                cmds.append("/usr/sbin/networksetup -setwebproxystate \(qSvc) on")
            } else {
                cmds.append("/usr/sbin/networksetup -setwebproxystate \(qSvc) off")
            }

            if p.httpsEnabled && !p.httpsHost.isEmpty && p.httpsPort > 0 {
                cmds.append("/usr/sbin/networksetup -setsecurewebproxy \(qSvc) \(PrivilegedShellExecutor.shellSingleQuote(p.httpsHost)) \(p.httpsPort)")
                cmds.append("/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) on")
            } else {
                cmds.append("/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) off")
            }

            if p.socksEnabled && !p.socksHost.isEmpty && p.socksPort > 0 {
                cmds.append("/usr/sbin/networksetup -setsocksfirewallproxy \(qSvc) \(PrivilegedShellExecutor.shellSingleQuote(p.socksHost)) \(p.socksPort)")
                cmds.append("/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) on")
            } else {
                cmds.append("/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) off")
            }

            if p.autoProxyEnabled && !p.autoProxyURL.isEmpty {
                cmds.append("/usr/sbin/networksetup -setautoproxyurl \(qSvc) \(PrivilegedShellExecutor.shellSingleQuote(p.autoProxyURL))")
                cmds.append("/usr/sbin/networksetup -setautoproxystate \(qSvc) on")
            } else {
                cmds.append("/usr/sbin/networksetup -setautoproxystate \(qSvc) off")
            }

            cmds.append("/usr/bin/dscacheutil -flushcache")

            let res = Self.runNetworkSetupBatchOrElevate(cmds.joined(separator: " && "))
            _ = SafeProcessRunner.run(executable: "/usr/bin/killall", arguments: ["-HUP", "mDNSResponder"], timeout: 2.0)

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.lastRecoverySnapshot = nil
                    self.showFeedback("已还原「\(svc)」至「\(snap.actionLabel)」的 DNS 与系统代理配置")
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
                self.refreshAllAsync()
            }
        }
    }

    /// 一键清除 VPN / Clash / Surge 强退后残留的「死代理 + 198.18 劫持 DNS + 污染缓存」三联排障
    func runVPNCrashFullEmergencyRescue() {
        captureRecoverySnapshot(actionLabel: "断网急救前")
        let svc = activeService?.serviceName ?? "Wi-Fi"
        isBusy = true
        privilegedQueue.async { [weak self] in
            let qSvc = PrivilegedShellExecutor.shellSingleQuote(svc)
            let batch = [
                "/usr/sbin/networksetup -setwebproxystate \(qSvc) off",
                "/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) off",
                "/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) off",
                "/usr/sbin/networksetup -setautoproxystate \(qSvc) off",
                "/usr/sbin/networksetup -setdnsservers \(qSvc) Empty",
                "/usr/bin/dscacheutil -flushcache",
            ].joined(separator: " && ")
            let res = Self.runNetworkSetupBatchOrElevate(batch)
            _ = SafeProcessRunner.run(executable: "/usr/bin/killall", arguments: ["-HUP", "mDNSResponder"], timeout: 2.0)

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已完成断网急救：关闭「\(svc)」全部代理、恢复 DHCP 默认 DNS 并刷新解析缓存")
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
                self.refreshAllAsync()
            }
        }
    }

    /// 扫描 macOS 常见系统共享服务（AirPlay :5000 端口占用、SSH :22、SMB :445/:139、屏幕共享 :5900、CUPS 打印共享 :631）与应用防火墙状态
    func refreshSystemSharingAuditAsync() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ports = ListeningPortsScanner.scanSync()
            let fwEnabled: Bool? = {
                guard let out = SafeProcessRunner.run(
                    executable: "/usr/libexec/ApplicationFirewall/socketfilterfw",
                    arguments: ["--getglobalstate"],
                    timeout: 2.0
                ), !out.timedOut,
                let txt = String(data: out.stdout, encoding: .utf8)?.lowercased() else {
                    return nil
                }
                if txt.contains("enabled") { return true }
                if txt.contains("disabled") { return false }
                return nil
            }()

            func findPort(_ targetPorts: [Int]) -> ListeningPortItem? {
                ports.first(where: { targetPorts.contains($0.port) && $0.isExposedToLAN })
                    ?? ports.first(where: { targetPorts.contains($0.port) })
            }

            let airplayHit = findPort([5000, 7000])
            let sshHit = findPort([22])
            let smbHit = findPort([445, 139])
            let vncHit = findPort([5900, 3283])
            let cupsHit = findPort([631])

            let sshListening = (sshHit != nil) || Self.isLocalTCPPortReachable(host: "127.0.0.1", port: 22, timeoutMs: 120)
            let vncListening = (vncHit != nil)
                || Self.isLocalTCPPortReachable(host: "127.0.0.1", port: 5900, timeoutMs: 120)
                || Self.isLocalTCPPortReachable(host: "127.0.0.1", port: 3283, timeoutMs: 120)
            let smbListening = (smbHit != nil) || Self.isLocalTCPPortReachable(host: "127.0.0.1", port: 445, timeoutMs: 120)
            let airplayListening = (airplayHit != nil) || Self.isLocalTCPPortReachable(host: "127.0.0.1", port: 5000, timeoutMs: 120)

            var items: [SystemSharingPortStatus] = [
                SystemSharingPortStatus(
                    id: "airplay",
                    title: "隔空播放接收器 (AirPlay)",
                    portLabel: ":5000 / :7000",
                    isListening: airplayListening,
                    isExposedToLAN: airplayHit?.isExposedToLAN ?? airplayListening,
                    processHint: airplayHit?.displayName ?? "ControlCenter",
                    impactNote: "开启后会占用本地 5000 端口，常导致 Python Flask / .NET 本地开发启动报错",
                    settingsURLString: "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension"
                ),
                SystemSharingPortStatus(
                    id: "ssh",
                    title: "远程登录 (SSH 服务)",
                    portLabel: ":22",
                    isListening: sshListening,
                    isExposedToLAN: sshHit?.isExposedToLAN ?? sshListening,
                    processHint: sshHit?.displayName ?? "sshd",
                    impactNote: "允许局域网或公网通过终端登录本机；公共 Wi‑Fi 下若无需远程访问建议关闭",
                    settingsURLString: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"
                ),
                SystemSharingPortStatus(
                    id: "smb",
                    title: "文件共享 (SMB)",
                    portLabel: ":445",
                    isListening: smbListening,
                    isExposedToLAN: smbHit?.isExposedToLAN ?? smbListening,
                    processHint: smbHit?.displayName ?? "smbd",
                    impactNote: "向局域网广播共享文件夹；在酒店/咖啡厅公共网络下建议关闭防嗅探",
                    settingsURLString: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"
                ),
                SystemSharingPortStatus(
                    id: "vnc",
                    title: "远程管理 / 屏幕共享 (ARD/VNC)",
                    portLabel: ":5900 / :3283",
                    isListening: vncListening,
                    isExposedToLAN: vncHit?.isExposedToLAN ?? vncListening,
                    processHint: vncHit?.displayName ?? "ARDAgent / screensharingd",
                    impactNote: "开放桌面屏幕共享与 Apple 远程管理端口；闲置时关闭可收敛本机局域网暴露面",
                    settingsURLString: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"
                ),
            ]
            if let cupsHit, cupsHit.isExposedToLAN {
                items.append(SystemSharingPortStatus(
                    id: "cups",
                    title: "打印机共享 (CUPS)",
                    portLabel: ":631",
                    isListening: true,
                    isExposedToLAN: true,
                    processHint: cupsHit.displayName,
                    impactNote: "CUPS 打印服务已对局域网开放；若无需共享打印机建议在共享设置中关闭",
                    settingsURLString: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"
                ))
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.systemSharingItems = items
                self.appFirewallEnabled = fwEnabled
            }
        }
    }
}

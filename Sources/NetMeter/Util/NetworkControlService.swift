import AppKit
import Darwin
import Foundation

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

    static func runElevatedShellScript(_ shellCommand: String) -> Result {
        let escapedForAppleScript = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        var errorDict: NSDictionary?
        let runBlock = { () -> Result in
            let script = NSAppleScript(source: source)
            if let desc = script?.executeAndReturnError(&errorDict) {
                return Result(succeeded: true, output: desc.stringValue ?? "", errorMessage: nil)
            }
            let errNum = errorDict?[NSAppleScript.errorNumber] as? Int ?? -1
            if errNum == -128 {
                return Result(succeeded: false, output: "", errorMessage: "已取消管理员授权")
            }
            let msg = (errorDict?[NSAppleScript.errorMessage] as? String) ?? "执行失败（错误码 \(errNum)）"
            return Result(succeeded: false, output: "", errorMessage: msg)
        }

        if Thread.isMainThread {
            return runBlock()
        } else {
            return DispatchQueue.main.sync(execute: runBlock)
        }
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

    @Published var isBusy: Bool = false
    @Published var statusBanner: (message: String, isError: Bool)? = nil

    private let workerQueue = DispatchQueue(label: "com.local.netmeter.netcontrol", qos: .userInitiated)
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
        if let matched = allDNSPresets.first(where: { !$0.servers.isEmpty && !Set($0.servers).isDisjoint(with: curSet) }) {
            return matched.name
        }
        return svc.configuredDNS.first ?? "自定义 DNS"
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

    func applyDNSPreset(_ preset: DNSPreset, serviceName: String? = nil) {
        let targetService = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        isBusy = true
        let args = ["-setdnsservers", targetService] + (preset.servers.isEmpty ? ["Empty"] : preset.servers)
        workerQueue.async { [weak self] in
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
            .components(separatedBy: CharacterSet(charactersIn: ",; \n\t"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !parsed.isEmpty else {
            showFeedback("请输入预设名称与至少一个有效 DNS 地址", isError: true)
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
        workerQueue.async { [weak self] in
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
        let routerDNS = Self.readDefaultRouterDNS()
        workerQueue.async { [weak self] in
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
        let h = (host ?? preferredProxyHost).trimmingCharacters(in: .whitespacesAndNewlines)
        let p = port ?? preferredProxyPort
        if !h.isEmpty { preferredProxyHost = h }
        if p > 0 && p <= 65535 { preferredProxyPort = p }
        savePersistedConfig()

        isBusy = true
        workerQueue.async { [weak self] in
            let res: PrivilegedShellExecutor.Result
            if enabled {
                let pStr = String(p)
                let qSvc = PrivilegedShellExecutor.shellSingleQuote(svc)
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
            } else {
                res = Self.disableAllProxiesSync(serviceName: svc)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback(enabled ? "已开启系统代理 (\(h):\(p))" : "已关闭「\(svc)」系统代理")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func disableDeadProxyImmediately() {
        let svc = deadProxyAlert?.serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        setUnifiedSystemProxy(enabled: false, serviceName: svc)
    }

    func setPACAutoProxy(enabled: Bool, url: String, serviceName: String? = nil) {
        let svc = serviceName ?? activeService?.serviceName ?? "Wi-Fi"
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        isBusy = true
        workerQueue.async { [weak self] in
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
            .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        isBusy = true
        workerQueue.async { [weak self] in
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
        let host = proxySnapshot.httpEnabled ? proxySnapshot.httpHost : preferredProxyHost
        let port = proxySnapshot.httpEnabled ? proxySnapshot.httpPort : preferredProxyPort
        let cmd = "export https_proxy=http://\(host):\(port) http_proxy=http://\(host):\(port) all_proxy=socks5://\(host):\(port)"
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
        workerQueue.async { [weak self] in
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
        workerQueue.async { [weak self] in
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
        guard !dev.isEmpty else { return }
        isBusy = true
        workerQueue.async { [weak self] in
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
        workerQueue.async { [weak self] in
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
        workerQueue.async { [weak self] in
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
        guard !locationName.isEmpty else { return }
        isBusy = true
        workerQueue.async { [weak self] in
            let res = PrivilegedShellExecutor.runCommandOrElevate(
                executable: "/usr/sbin/networksetup",
                arguments: ["-switchtolocation", locationName]
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.currentSystemLocation = locationName
                    self.showFeedback("已切换系统网络位置至「\(locationName)」")
                    self.refreshAllAsync()
                } else if let err = res.errorMessage {
                    self.showFeedback(err, isError: true)
                }
            }
        }
    }

    func createSystemNetworkLocation(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        isBusy = true
        workerQueue.async { [weak self] in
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

    func handleActiveNetworkContext(ssid: String, isHotspot: Bool) {
        let triggerKey = "\(ssid)|\(isHotspot)"
        guard !triggerKey.isEmpty, triggerKey != "|false", triggerKey != lastAutoAppliedSSIDKey else { return }
        lastAutoAppliedSSIDKey = triggerKey

        let matched = ssidRules.first { rule in
            guard rule.isEnabled else { return false }
            if rule.matchSSID == "__HOTSPOT__" && isHotspot { return true }
            return !ssid.isEmpty && rule.matchSSID.caseInsensitiveCompare(ssid) == .orderedSame
        }
        guard let rule = matched else { return }

        if let dnsId = rule.dnsPresetId,
           let preset = allDNSPresets.first(where: { $0.id == dnsId }) {
            applyDNSPreset(preset)
        }
        switch rule.proxyAction {
        case .keep:
            break
        case .disableProxy:
            setUnifiedSystemProxy(enabled: false)
        case .enableLocalProxy:
            setUnifiedSystemProxy(enabled: true, host: "127.0.0.1", port: rule.localProxyPort)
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
        workerQueue.async { [weak self] in
            let original = (try? String(contentsOfFile: "/etc/hosts", encoding: .utf8)) ?? Self.defaultSystemHostsHeader
            let unmanaged = Self.stripManagedHostsBlock(from: original)

            var merged = unmanaged.trimmingCharacters(in: .newlines) + "\n"
            if !activeProfiles.isEmpty {
                merged += "\n# === NetMeter Hosts Managed Start ===\n"
                for p in activeProfiles {
                    let body = p.content.trimmingCharacters(in: .newlines)
                    if !body.isEmpty {
                        merged += "# [方案: \(p.name)]\n\(body)\n"
                    }
                }
                merged += "# === NetMeter Hosts Managed End ===\n"
            }

            let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("netmeter_hosts_\(ProcessInfo.processInfo.processIdentifier).tmp")
            do {
                try merged.write(to: tmpURL, atomically: true, encoding: .utf8)
            } catch {
                DispatchQueue.main.async {
                    self?.isBusy = false
                    self?.showFeedback("写入临时 Hosts 文件失败：\(error.localizedDescription)", isError: true)
                }
                return
            }
            defer { try? FileManager.default.removeItem(at: tmpURL) }

            let qTmp = PrivilegedShellExecutor.shellSingleQuote(tmpURL.path)
            let script = "/bin/cp \(qTmp) /etc/hosts && /bin/chmod 644 /etc/hosts && /usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder"
            let res = PrivilegedShellExecutor.runElevatedShellScript(script)

            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                if res.succeeded {
                    self.showFeedback("已将 \(activeProfiles.count) 个启用方案写入 /etc/hosts 并刷新 DNS 缓存")
                    self.refreshAllAsync()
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

    private nonisolated static func stripManagedHostsBlock(from raw: String) -> String {
        let startMarker = "# === NetMeter Hosts Managed Start ==="
        let endMarker = "# === NetMeter Hosts Managed End ==="
        var outLines: [String] = []
        var inside = false
        for line in raw.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces) == startMarker {
                inside = true
                continue
            }
            if line.trimmingCharacters(in: .whitespaces) == endMarker {
                inside = false
                continue
            }
            if !inside {
                outLines.append(line)
            }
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

    private nonisolated static func disableAllProxiesSync(serviceName: String) -> PrivilegedShellExecutor.Result {
        let qSvc = PrivilegedShellExecutor.shellSingleQuote(serviceName)
        let cmds = [
            "/usr/sbin/networksetup -setwebproxystate \(qSvc) off",
            "/usr/sbin/networksetup -setsecurewebproxystate \(qSvc) off",
            "/usr/sbin/networksetup -setsocksfirewallproxystate \(qSvc) off",
            "/usr/sbin/networksetup -setautoproxystate \(qSvc) off",
        ].joined(separator: " && ")
        return runNetworkSetupBatchOrElevate(cmds)
    }

    private nonisolated static func readFullSnapshotSync(
        preferredBSD: String,
        currentSelectedService: String,
        hintPorts: [Int]
    ) -> FullControlSnapshot {
        let parsedServices = parseServiceOrderSync()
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
        let proxy = readSystemProxySync(serviceName: resolvedName)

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
            if isLocalTCPPortReachable(host: "127.0.0.1", port: p, timeoutMs: 120) {
                detectedPort = p
                break
            }
        }

        let currentLoc = runText("/usr/sbin/networksetup", ["-getcurrentlocation"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let locList = runText("/usr/sbin/networksetup", ["-listlocations"])
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let wifiSvc = parsedServices.first(where: { $0.serviceName.localizedCaseInsensitiveContains("Wi-Fi") || $0.hardwarePort.localizedCaseInsensitiveContains("Wi-Fi") })
        let wifiBSD = wifiSvc?.bsdDevice ?? "en0"
        let wifiPowerRaw = runText("/usr/sbin/networksetup", ["-getairportpower", wifiBSD]).lowercased()
        let wifiOn = !wifiPowerRaw.contains(": off")

        let rawHosts = (try? String(contentsOfFile: "/etc/hosts", encoding: .utf8)) ?? defaultSystemHostsHeader
        let unmanaged = stripManagedHostsBlock(from: rawHosts).trimmingCharacters(in: .newlines)

        return FullControlSnapshot(
            services: parsedServices,
            resolvedServiceName: resolvedName,
            proxy: proxy,
            deadAlert: deadAlert,
            locations: locList.isEmpty ? ["Automatic"] : locList,
            currentLocation: currentLoc.isEmpty ? "Automatic" : currentLoc,
            wifiOn: wifiOn,
            wifiBSD: wifiBSD,
            unmanagedHosts: unmanaged,
            detectedListeningProxyPort: detectedPort
        )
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
}

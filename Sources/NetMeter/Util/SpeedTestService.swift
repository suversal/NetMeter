import Darwin
import Foundation

enum SpeedTestNodeOption: String, CaseIterable, Identifiable, Sendable {
    // 国内直连测速节点（绕过代理直连物理网卡）
    case directAppleCN = "direct_apple_cn"
    case directUSTC = "direct_ustc"
    case directAppleSequential = "direct_apple_seq"
    // 海外/代理出口测速节点（经当前系统代理/TUN 出口）
    case proxyCloudflare = "proxy_cloudflare"
    case proxyAppleGlobal = "proxy_apple_global"
    case proxyAppleSequential = "proxy_apple_seq"

    var id: String { rawValue }

    var isDirectModeNode: Bool {
        switch self {
        case .directAppleCN, .directUSTC, .directAppleSequential: return true
        case .proxyCloudflare, .proxyAppleGlobal, .proxyAppleSequential: return false
        }
    }

    static func options(bypassProxyDirect: Bool) -> [SpeedTestNodeOption] {
        bypassProxyDirect
            ? [.directAppleCN, .directUSTC, .directAppleSequential]
            : [.proxyCloudflare, .proxyAppleGlobal, .proxyAppleSequential]
    }

    static func defaultOption(bypassProxyDirect: Bool) -> SpeedTestNodeOption {
        bypassProxyDirect ? .directAppleCN : .proxyCloudflare
    }

    var title: String {
        switch self {
        case .directAppleCN: return "Apple 中国边缘（直连 · 含 RPM）"
        case .directUSTC: return "中科大国内节点（直连宽带）"
        case .directAppleSequential: return "Apple 中国边缘（直连峰值）"
        case .proxyCloudflare: return "Cloudflare 全球边缘（代理优选）"
        case .proxyAppleGlobal: return "Apple 海外边缘（代理 · 含 RPM）"
        case .proxyAppleSequential: return "Apple 海外边缘（代理峰值）"
        }
    }

    var shortTitle: String {
        switch self {
        case .directAppleCN: return "国内 · Apple 自动"
        case .directUSTC: return "国内 · 中科大"
        case .directAppleSequential: return "国内 · Apple 峰值"
        case .proxyCloudflare: return "代理 · Cloudflare"
        case .proxyAppleGlobal: return "代理 · Apple 自动"
        case .proxyAppleSequential: return "代理 · Apple 峰值"
        }
    }

    var subtitle: String {
        switch self {
        case .directAppleCN: return "绑定物理网卡直连国内 Apple CDN，测真实宽带与 RPM"
        case .directUSTC: return "test.ustc.edu.cn 国内直连下行与延迟测速"
        case .directAppleSequential: return "直连上下行独立顺序测量真实单向宽带峰值"
        case .proxyCloudflare: return "speed.cloudflare.com 实测代理链路上下行与延迟"
        case .proxyAppleGlobal: return "经代理出口走 Apple 边缘节点测吞吐与 RPM"
        case .proxyAppleSequential: return "经代理出口上下行独立顺序测量单向峰值"
        }
    }

    var icon: String {
        switch self {
        case .directAppleCN, .proxyAppleGlobal: return "apple.logo"
        case .directUSTC: return "network"
        case .directAppleSequential, .proxyAppleSequential: return "arrow.up.arrow.down.circle"
        case .proxyCloudflare: return "cloud.bolt"
        }
    }
}

struct SpeedTestResult: Equatable, Sendable {
    let timestamp: Date
    let interfaceName: String
    let bypassProxyDirect: Bool
    let nodeOption: SpeedTestNodeOption
    let testEndpoint: String
    let downloadMbps: Double
    let uploadMbps: Double
    let baseRTTMs: Double?
    let responsivenessRPM: Int
    let bufferbloatGrade: String
    let level: InsightLevel
    let adviceText: String

    var downloadBytesPerSec: Double { downloadMbps * 1_000_000.0 / 8.0 }
    var uploadBytesPerSec: Double { uploadMbps * 1_000_000.0 / 8.0 }
}

/// 支持 Apple 原生 `networkQuality`（自动并发 / 顺序峰值）与 Cloudflare 全球边缘测速的带宽体检服务
@MainActor
final class SpeedTestService: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var progressFraction: Double = 0
    @Published private(set) var latestResult: SpeedTestResult? = nil
    @Published private(set) var errorMessage: String? = nil
    @Published var bindPhysicalInterface: Bool = true {
        didSet {
            if selectedNode.isDirectModeNode != bindPhysicalInterface {
                selectedNode = SpeedTestNodeOption.defaultOption(bypassProxyDirect: bindPhysicalInterface)
            }
        }
    }
    @Published var selectedNode: SpeedTestNodeOption = .directAppleCN

    private var runningProcess: Process? = nil
    private var runningPID: Int32 = 0
    private var runningTask: Task<Void, Never>? = nil
    private var progressTimer: Timer? = nil
    private var startedAt: Date = Date()
    private var runGeneration: UInt64 = 0
    private let maxDurationSec: Double = 12.0

    func startTest(preferredPhysicalBSD: String) {
        guard !isRunning else { return }
        runGeneration &+= 1
        let gen = runGeneration
        isRunning = true
        errorMessage = nil
        progressFraction = 0.06
        startedAt = Date()

        let node = selectedNode
        let useBound = bindPhysicalInterface && !preferredPhysicalBSD.isEmpty && preferredPhysicalBSD != "—"
        let boundBSD = useBound ? preferredPhysicalBSD : ""

        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.runGeneration == gen else { return }
                let elapsed = Date().timeIntervalSince(self.startedAt)
                self.progressFraction = min(0.94, 0.06 + (elapsed / (self.maxDurationSec + 1.5)) * 0.88)
            }
        }

        if node == .proxyCloudflare {
            startCloudflareTest(gen: gen, boundBSD: boundBSD, bypassDirect: useBound)
            return
        }

        if node == .directUSTC {
            startUSTCDirectTest(gen: gen, boundBSD: boundBSD)
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
        var args = ["-c", "-M", "12"]
        if node == .directAppleSequential || node == .proxyAppleSequential {
            args.insert("-s", at: 0)
        }
        if !boundBSD.isEmpty {
            args += ["-I", boundBSD]
        }
        proc.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        self.runningProcess = proc
        self.runningPID = 0

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outRead = outPipe.fileHandleForReading
            let errRead = errPipe.fileHandleForReading
            do {
                try proc.run()
            } catch {
                try? outRead.close()
                try? errRead.close()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                DispatchQueue.main.async {
                    guard let self, self.runGeneration == gen else { return }
                    self.finishWithError("无法启动系统测速服务")
                }
                return
            }

            let pid = proc.processIdentifier
            if pid > 0 {
                _ = setpgid(pid, pid)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.runGeneration == gen else { return }
                    self.runningPID = pid
                }
            }

            final class PipeBuffer: @unchecked Sendable {
                var stdout = Data()
                var stderr = Data()
                var timedOut = false
                let lock = NSLock()
            }
            let buf = PipeBuffer()

            // 25s 硬超时看门狗：仅发送进程组信号令子进程退出并自然触发管道 EOF，绝不在并发 readToEnd() 期间提前 close 文件描述符（防 POSIX FD 复用误关竞态）
            let watchdog = DispatchWorkItem {
                buf.lock.lock()
                buf.timedOut = true
                buf.lock.unlock()
                if pid > 0 { _ = kill(-pid, SIGTERM) }
                if proc.isRunning { proc.terminate() }
                usleep(200_000)
                if pid > 0 {
                    _ = kill(-pid, SIGKILL)
                    _ = kill(pid, SIGKILL)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25.0, execute: watchdog)

            // 并发读取 stdout 与 stderr，彻底消除双管道满缓冲死锁
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = (try? outRead.readToEnd()) ?? Data()
                buf.lock.lock()
                buf.stdout = d
                buf.lock.unlock()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = (try? errRead.readToEnd()) ?? Data()
                buf.lock.lock()
                buf.stderr = d
                buf.lock.unlock()
                group.leave()
            }

            group.wait()
            proc.waitUntilExit()
            watchdog.cancel()
            try? outRead.close()
            try? errRead.close()

            buf.lock.lock()
            let stdoutData = buf.stdout
            let stderrData = buf.stderr
            let didTimeout = buf.timedOut
            buf.lock.unlock()

            let exitCode = proc.terminationStatus
            let reason = proc.terminationReason

            DispatchQueue.main.async {
                guard let self, self.runGeneration == gen else { return }
                if didTimeout {
                    self.finishWithError("测速连接超时（>25 秒），请检查当前网络连通性或代理状态")
                    return
                }
                if reason == .uncaughtSignal || !self.isRunning {
                    self.cleanupState()
                    return
                }

                if exitCode == 0, let parsed = Self.parseJSONResult(data: stdoutData, fallbackBSD: boundBSD, bypassDirect: useBound, nodeOption: node) {
                    self.latestResult = parsed
                    self.errorMessage = nil
                    self.progressFraction = 1.0
                    self.cleanupState()
                } else {
                    let errStr = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = errStr.isEmpty ? "测速未完成，请检查网络连接或暂时关闭代理后重试" : "测速失败：\(errStr.prefix(60))"
                    self.finishWithError(msg)
                }
            }
        }
    }

    func cancelTest() {
        guard isRunning else { return }
        runGeneration &+= 1
        runningTask?.cancel()
        runningTask = nil
        let pid = runningPID > 0 ? runningPID : (runningProcess?.processIdentifier ?? 0)
        if pid > 0 {
            _ = kill(-pid, SIGTERM)
        }
        if let proc = runningProcess, proc.isRunning {
            proc.terminate()
        }
        cleanupState()
    }

    private func startCloudflareTest(gen: UInt64, boundBSD: String, bypassDirect: Bool) {
        runningTask?.cancel()
        runningTask = Task { [weak self] in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 14
            config.timeoutIntervalForResource = 20
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            if bypassDirect {
                config.connectionProxyDictionary = [:]
            }
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            do {
                // 1. 延迟采样（3 次取中位数）
                var rtts: [Double] = []
                if let pingURL = URL(string: "https://speed.cloudflare.com/__down?bytes=0") {
                    for _ in 0..<3 {
                        try Task.checkCancellation()
                        let t0 = CFAbsoluteTimeGetCurrent()
                        let (_, resp) = try await session.data(from: pingURL)
                        if let http = resp as? HTTPURLResponse, (200...399).contains(http.statusCode) {
                            rtts.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                        }
                    }
                }
                let sortedRTT = rtts.sorted()
                let medianRTT = sortedRTT.isEmpty ? nil : sortedRTT[sortedRTT.count / 2]

                // 2. 下行带宽采样（16 MB）
                try Task.checkCancellation()
                guard let dlURL = URL(string: "https://speed.cloudflare.com/__down?bytes=16000000") else {
                    throw URLError(.badURL)
                }
                let dlStart = CFAbsoluteTimeGetCurrent()
                let (dlData, dlResp) = try await session.data(from: dlURL)
                guard let dlHTTP = dlResp as? HTTPURLResponse, (200..<300).contains(dlHTTP.statusCode), dlData.count >= 65_536 else {
                    let code = (dlResp as? HTTPURLResponse)?.statusCode ?? -1
                    throw NSError(domain: "NetMeter.SpeedTest", code: code, userInfo: [NSLocalizedDescriptionKey: "下载测速返回异常状态码 HTTP \(code)"])
                }
                let dlElapsed = max(0.05, CFAbsoluteTimeGetCurrent() - dlStart)
                let dlMbps = (Double(dlData.count) * 8.0 / dlElapsed) / 1_000_000.0

                // 3. 上行带宽采样（6 MB）
                try Task.checkCancellation()
                guard let ulURL = URL(string: "https://speed.cloudflare.com/__up") else {
                    throw URLError(.badURL)
                }
                var ulReq = URLRequest(url: ulURL)
                ulReq.httpMethod = "POST"
                let payload = Data(repeating: 0x5A, count: 6_000_000)
                let ulStart = CFAbsoluteTimeGetCurrent()
                let (_, ulResp) = try await session.upload(for: ulReq, from: payload)
                guard let ulHTTP = ulResp as? HTTPURLResponse, (200..<300).contains(ulHTTP.statusCode) else {
                    let code = (ulResp as? HTTPURLResponse)?.statusCode ?? -1
                    throw NSError(domain: "NetMeter.SpeedTest", code: code, userInfo: [NSLocalizedDescriptionKey: "上传测速返回异常状态码 HTTP \(code)"])
                }
                let ulElapsed = max(0.05, CFAbsoluteTimeGetCurrent() - ulStart)
                let ulMbps = (Double(payload.count) * 8.0 / ulElapsed) / 1_000_000.0

                // 此模式仅测空载 RTT 与带宽，未测满载延迟，不伪造 Bufferbloat RPM
                let (grade, level, advice): (String, InsightLevel, String) = {
                    if let r = medianRTT {
                        if r < 60 { return ("空载低延迟 · 未测缓冲膨胀", .normal, "Cloudflare 边缘节点空载延迟较低，吞吐表现正常（如需测满载缓冲膨胀请切换 Apple networkQuality）") }
                        if r < 160 { return ("空载正常 · 未测缓冲膨胀", .normal, "Cloudflare 边缘连接稳定，吞吐表现正常（未测满载缓冲膨胀）") }
                        if r < 280 { return ("空载延迟偏高 · 未测缓冲膨胀", .notice, "跨洲或代理链路空载延迟较高，建议对比切换更近节点") }
                        return ("空载延迟明显偏高", .anomaly, "当前到 Cloudflare 节点空载延迟较高，可检查线路拥塞情况")
                    }
                    return ("带宽测试完成", .normal, "已完成 Cloudflare 全球边缘节点上下行带宽测试")
                }()

                let result = SpeedTestResult(
                    timestamp: Date(),
                    interfaceName: bypassDirect ? "默认路由（仅清空系统代理，未绑网卡）" : "默认路由",
                    bypassProxyDirect: false,
                    nodeOption: .proxyCloudflare,
                    testEndpoint: "speed.cloudflare.com",
                    downloadMbps: dlMbps,
                    uploadMbps: ulMbps,
                    baseRTTMs: medianRTT,
                    responsivenessRPM: 0,
                    bufferbloatGrade: grade,
                    level: level,
                    adviceText: advice
                )

                await MainActor.run {
                    guard let self, self.runGeneration == gen else { return }
                    self.latestResult = result
                    self.errorMessage = nil
                    self.progressFraction = 1.0
                    self.cleanupState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.runGeneration == gen else { return }
                    self.cleanupState()
                }
            } catch {
                await MainActor.run {
                    guard let self, self.runGeneration == gen else { return }
                    self.finishWithError("Cloudflare 测速失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func startUSTCDirectTest(gen: UInt64, boundBSD: String) {
        runningTask?.cancel()
        runningTask = Task { [weak self] in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 14
            config.timeoutIntervalForResource = 20
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            config.connectionProxyDictionary = [:]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            do {
                // 1. 延迟采样（3 次取中位数）
                var rtts: [Double] = []
                if let pingURL = URL(string: "https://test.ustc.edu.cn/backend/empty.php") {
                    for _ in 0..<3 {
                        try Task.checkCancellation()
                        let t0 = CFAbsoluteTimeGetCurrent()
                        let (_, resp) = try await session.data(from: pingURL)
                        if let http = resp as? HTTPURLResponse, (200...399).contains(http.statusCode) {
                            rtts.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                        }
                    }
                }
                let sortedRTT = rtts.sorted()
                let medianRTT = sortedRTT.isEmpty ? nil : sortedRTT[sortedRTT.count / 2]

                // 2. 下行带宽采样（16 MB）
                try Task.checkCancellation()
                guard let dlURL = URL(string: "https://test.ustc.edu.cn/backend/garbage.php?ckSize=16") else {
                    throw URLError(.badURL)
                }
                let dlStart = CFAbsoluteTimeGetCurrent()
                let (dlData, dlResp) = try await session.data(from: dlURL)
                guard let dlHTTP = dlResp as? HTTPURLResponse, (200..<300).contains(dlHTTP.statusCode), dlData.count >= 65_536 else {
                    let code = (dlResp as? HTTPURLResponse)?.statusCode ?? -1
                    throw NSError(domain: "NetMeter.SpeedTest", code: code, userInfo: [NSLocalizedDescriptionKey: "中科大下载测速返回异常状态码 HTTP \(code)"])
                }
                let dlElapsed = max(0.05, CFAbsoluteTimeGetCurrent() - dlStart)
                let dlMbps = (Double(dlData.count) * 8.0 / dlElapsed) / 1_000_000.0

                // 3. 上行带宽采样（6 MB）
                try Task.checkCancellation()
                guard let ulURL = URL(string: "https://test.ustc.edu.cn/backend/empty.php") else {
                    throw URLError(.badURL)
                }
                var ulReq = URLRequest(url: ulURL)
                ulReq.httpMethod = "POST"
                let payload = Data(repeating: 0x5A, count: 6_000_000)
                let ulStart = CFAbsoluteTimeGetCurrent()
                let (_, ulResp) = try await session.upload(for: ulReq, from: payload)
                guard let ulHTTP = ulResp as? HTTPURLResponse, (200..<300).contains(ulHTTP.statusCode) else {
                    let code = (ulResp as? HTTPURLResponse)?.statusCode ?? -1
                    throw NSError(domain: "NetMeter.SpeedTest", code: code, userInfo: [NSLocalizedDescriptionKey: "中科大上传测速返回异常状态码 HTTP \(code)"])
                }
                let ulElapsed = max(0.05, CFAbsoluteTimeGetCurrent() - ulStart)
                let ulMbps = (Double(payload.count) * 8.0 / ulElapsed) / 1_000_000.0

                // 此模式仅测空载 RTT 与带宽，未测满载延迟，不伪造 Bufferbloat RPM
                let (grade, level, advice): (String, InsightLevel, String) = {
                    if let r = medianRTT {
                        if r < 40 { return ("空载低延迟 · 未测缓冲膨胀", .normal, "国内节点空载延迟较低，吞吐表现正常（未测满载缓冲膨胀）") }
                        if r < 90 { return ("空载正常 · 未测缓冲膨胀", .normal, "国内节点连接稳定，吞吐表现正常（未测满载缓冲膨胀）") }
                        return ("空载延迟偏高 · 未测缓冲膨胀", .notice, "国内节点空载延迟略高，可检查路由器负载或 Wi-Fi 信号")
                    }
                    return ("带宽测试完成", .normal, "已完成中科大节点上下行带宽测试")
                }()

                let result = SpeedTestResult(
                    timestamp: Date(),
                    interfaceName: "默认路由（仅清空系统代理，未绕过 TUN）",
                    bypassProxyDirect: false,
                    nodeOption: .directUSTC,
                    testEndpoint: "test.ustc.edu.cn",
                    downloadMbps: dlMbps,
                    uploadMbps: ulMbps,
                    baseRTTMs: medianRTT,
                    responsivenessRPM: 0,
                    bufferbloatGrade: grade,
                    level: level,
                    adviceText: advice
                )

                await MainActor.run {
                    guard let self, self.runGeneration == gen else { return }
                    self.latestResult = result
                    self.errorMessage = nil
                    self.progressFraction = 1.0
                    self.cleanupState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.runGeneration == gen else { return }
                    self.cleanupState()
                }
            } catch {
                await MainActor.run {
                    guard let self, self.runGeneration == gen else { return }
                    self.finishWithError("中科大直连测速失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func finishWithError(_ message: String) {
        errorMessage = message
        cleanupState()
    }

    private func cleanupState() {
        progressTimer?.invalidate()
        progressTimer = nil
        runningProcess = nil
        runningPID = 0
        runningTask = nil
        isRunning = false
    }

    private nonisolated static func parseJSONResult(
        data: Data,
        fallbackBSD: String,
        bypassDirect: Bool,
        nodeOption: SpeedTestNodeOption
    ) -> SpeedTestResult? {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        func num(_ key: String) -> Double? {
            if let d = dict[key] as? Double { return d }
            if let i = dict[key] as? Int { return Double(i) }
            if let n = dict[key] as? NSNumber { return n.doubleValue }
            return nil
        }

        let dlBps = num("dl_throughput") ?? 0
        let ulBps = num("ul_throughput") ?? 0
        guard dlBps > 0 || ulBps > 0 else { return nil }

        let dlMbps = dlBps / 1_000_000.0
        let ulMbps = ulBps / 1_000_000.0
        let baseRTT = num("base_rtt")
        let rpmVal = Int(round(num("responsiveness") ?? num("ul_responsiveness") ?? num("dl_responsiveness") ?? 0))
        let iface = (dict["interface_name"] as? String) ?? (fallbackBSD.isEmpty ? "默认路由" : fallbackBSD)
        let endpoint = ((dict["test_endpoint"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let (grade, level, advice): (String, InsightLevel, String) = {
            if rpmVal >= 800 {
                return ("优秀 · 低延迟", .normal, "满载传输时延迟依然稳定，视频会议与游戏流畅")
            } else if rpmVal >= 300 {
                return ("良好 · 响应稳定", .normal, "高负载下延迟控制良好，日常通话与浏览顺畅")
            } else if rpmVal >= 120 {
                return ("一般 · 满载延迟上升", .notice, "带宽跑满时延迟有所上升，大文件上传可能轻微影响通话")
            } else if rpmVal > 0 {
                return ("较差 · 满载易卡顿", .anomaly, "高速上传或下载时延迟明显升高，建议开启路由器智能流控 (QoS)")
            } else {
                return ("测试完成", .normal, "已完成当前网络上下行带宽测试")
            }
        }()

        return SpeedTestResult(
            timestamp: Date(),
            interfaceName: iface,
            bypassProxyDirect: bypassDirect,
            nodeOption: nodeOption,
            testEndpoint: endpoint.isEmpty ? "mensura.cdn-apple.com" : endpoint,
            downloadMbps: dlMbps,
            uploadMbps: ulMbps,
            baseRTTMs: baseRTT,
            responsivenessRPM: rpmVal,
            bufferbloatGrade: grade,
            level: level,
            adviceText: advice
        )
    }
}
